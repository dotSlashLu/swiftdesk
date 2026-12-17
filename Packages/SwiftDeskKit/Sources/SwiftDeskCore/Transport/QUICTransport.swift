// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CryptoKit
import Foundation
import Network
import Security

public enum QUICTransportError: Error, LocalizedError {
    case failedToStartListener(String)
    case connectionFailed(String)
    case missingPeerCertificate
    case timeout

    public var errorDescription: String? {
        switch self {
        case .failedToStartListener(let msg):
            return "QUIC listener failed: \(msg)"
        case .connectionFailed(let msg):
            return "QUIC connection failed: \(msg)"
        case .missingPeerCertificate:
            return "Peer TLS certificate fingerprint was not captured during handshake."
        case .timeout:
            return "Timed out waiting for QUIC connection."
        }
    }
}

/// Thread-safe holder for capturing the peer's TLS 1.3 leaf certificate SHA-256 fingerprint
/// during the `sec_protocol_options_set_verify_block` callback.
final class PeerFingerprintBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _fingerprint: Data?

    var fingerprint: Data? {
        lock.lock()
        defer { lock.unlock() }
        return _fingerprint
    }

    func set(_ data: Data) {
        lock.lock()
        _fingerprint = data
        lock.unlock()
    }
}

/// Common multiplexed `(StreamKind, Data)` tunnel abstraction shared by direct QUIC and E2EE Relay.
public protocol SessionTunnel: AnyObject, Sendable {
    var channelBinding: Data { get }
    var framingOverheadBytes: Int { get }
    func send(kind: StreamKind, payload: Data) async throws
    func receive() async throws -> (StreamKind, Data)
    func close()
}

/// Builds `NWParameters` configured for SwiftDesk's QUIC (TLS 1.3) transport.
public enum QUICParametersFactory {
    public static func serverParameters(identity: EphemeralTLSIdentity) -> NWParameters {
        let quicOptions = NWProtocolQUIC.Options(alpn: [SwiftDeskProtocol.alpn])
        quicOptions.direction = .bidirectional
        quicOptions.idleTimeout = 30_000
        quicOptions.initialMaxStreamsBidirectional = 16
        quicOptions.initialMaxStreamsUnidirectional = 16
        quicOptions.initialMaxData = 16 * 1024 * 1024
        quicOptions.initialMaxStreamDataBidirectionalLocal = 4 * 1024 * 1024
        quicOptions.initialMaxStreamDataBidirectionalRemote = 4 * 1024 * 1024

        let securityOptions = quicOptions.securityProtocolOptions
        if let secIdentity = sec_identity_create(identity.secIdentity) {
            sec_protocol_options_set_local_identity(securityOptions, secIdentity)
        }
        sec_protocol_options_set_min_tls_protocol_version(securityOptions, .TLSv13)

        let params = NWParameters(quic: quicOptions)
        params.serviceClass = .interactiveVideo
        return params
    }

    static func clientParameters(
        verifyQueue: DispatchQueue,
        fingerprintBox: PeerFingerprintBox
    ) -> NWParameters {
        let quicOptions = NWProtocolQUIC.Options(alpn: [SwiftDeskProtocol.alpn])
        quicOptions.direction = .bidirectional
        quicOptions.idleTimeout = 30_000
        quicOptions.initialMaxStreamsBidirectional = 16
        quicOptions.initialMaxStreamsUnidirectional = 16
        quicOptions.initialMaxData = 16 * 1024 * 1024
        quicOptions.initialMaxStreamDataBidirectionalLocal = 4 * 1024 * 1024
        quicOptions.initialMaxStreamDataBidirectionalRemote = 4 * 1024 * 1024

        let securityOptions = quicOptions.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(securityOptions, .TLSv13)
        sec_protocol_options_set_verify_block(securityOptions, { _, trust, completion in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
                  let leaf = chain.first else {
                completion(false)
                return
            }
            let der = SecCertificateCopyData(leaf) as Data
            let sha256 = Data(SHA256.hash(data: der))
            fingerprintBox.set(sha256)
            // Transport accepts the ephemeral cert; application-layer Ed25519 AuthHandshake
            // cryptographically authenticates the host and binds this exact certificate hash.
            completion(true)
        }, verifyQueue)

        let params = NWParameters(quic: quicOptions)
        params.serviceClass = .interactiveVideo
        return params
    }
}

/// Non-reentrant 4-tier priority FIFO sender (`control > audio > video > bulk`) for a single
/// bidirectional QUIC `NWConnection`.
private final class SerialQUICSender: @unchecked Sendable {
    private struct QueuedItem {
        let kind: StreamKind
        let payload: Data
        let continuation: CheckedContinuation<Void, Error>
    }

    private let connection: NWConnection
    private let lock = NSLock()
    private var controlQueue: [QueuedItem] = []
    private var audioQueue: [QueuedItem] = []
    private var videoQueue: [QueuedItem] = []
    private var bulkQueue: [QueuedItem] = []
    private var isDraining = false
    private var closed = false

    init(connection: NWConnection) {
        self.connection = connection
    }

    func send(kind: StreamKind, payload: Data) async throws {
        guard payload.count <= SwiftDeskProtocol.maxVideoFrameBytes else {
            throw StreamIOError.frameTooLarge(payload.count, max: SwiftDeskProtocol.maxVideoFrameBytes)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let shouldStartDrain: Bool = lock.withLock {
                if closed {
                    continuation.resume(throwing: StreamIOError.closed)
                    return false
                }
                let item = QueuedItem(kind: kind, payload: payload, continuation: continuation)
                switch kind {
                case .control:
                    controlQueue.append(item)
                case .audio:
                    audioQueue.append(item)
                case .video:
                    videoQueue.append(item)
                case .bulk:
                    bulkQueue.append(item)
                }
                if isDraining {
                    return false
                }
                isDraining = true
                return true
            }

            if shouldStartDrain {
                Task.detached(priority: .userInitiated) { [weak self] in
                    await self?.drainLoop()
                }
            }
        }
    }

    func markClosed() {
        let pending: [QueuedItem] = lock.withLock {
            closed = true
            let all = controlQueue + audioQueue + videoQueue + bulkQueue
            controlQueue.removeAll()
            audioQueue.removeAll()
            videoQueue.removeAll()
            bulkQueue.removeAll()
            return all
        }
        for item in pending {
            item.continuation.resume(throwing: StreamIOError.closed)
        }
    }

    private func drainLoop() async {
        while true {
            let next: QueuedItem? = lock.withLock {
                if closed {
                    isDraining = false
                    return nil
                }
                if !controlQueue.isEmpty {
                    return controlQueue.removeFirst()
                } else if !audioQueue.isEmpty {
                    return audioQueue.removeFirst()
                } else if !videoQueue.isEmpty {
                    return videoQueue.removeFirst()
                } else if !bulkQueue.isEmpty {
                    return bulkQueue.removeFirst()
                } else {
                    isDraining = false
                    return nil
                }
            }

            guard let item = next else { return }

            do {
                let bodyLength = UInt32(1 + item.payload.count)
                var framed = Data(capacity: 5 + item.payload.count)
                var beLen = bodyLength.bigEndian
                withUnsafeBytes(of: &beLen) { framed.append(contentsOf: $0) }
                framed.append(item.kind.rawValue)
                framed.append(item.payload)

                try await withCheckedThrowingContinuation { (writeCont: CheckedContinuation<Void, Error>) in
                    connection.send(content: framed, completion: .contentProcessed { error in
                        if let error {
                            writeCont.resume(throwing: StreamIOError.networkError(error))
                        } else {
                            writeCont.resume(returning: ())
                        }
                    })
                }
                item.continuation.resume(returning: ())
            } catch {
                item.continuation.resume(throwing: error)
                markClosed()
                return
            }
        }
    }
}

/// Represents a bidirectional QUIC (TLS 1.3) tunnel between a host and a client over a single
/// standard `NWConnection`, multiplexing `control`, `audio`, `video`, and `bulk` frames with
/// strict priority scheduling (`control > audio > video > bulk`).
///
/// Using a single bidirectional `NWConnection` instead of `NWConnectionGroup`/`NWMultiplexGroup`
/// avoids macOS `NWConnectionGroup.extract()` regressions (`POSIXError 50 ENETDOWN`) while keeping
/// full TLS 1.3 QUIC transport encryption and channel-bound Ed25519 authentication.
public final class QUICPeerTunnel: SessionTunnel, @unchecked Sendable {
    public let connection: NWConnection
    public let queue: DispatchQueue
    public let channelBinding: Data
    public var framingOverheadBytes: Int { 5 }

    private let sender: SerialQUICSender
    private let closeLock = NSLock()
    private var closed = false

    public init(connection: NWConnection, queue: DispatchQueue, channelBinding: Data) {
        self.connection = connection
        self.queue = queue
        self.channelBinding = channelBinding
        self.sender = SerialQUICSender(connection: connection)

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
    }

    public func send(kind: StreamKind, payload: Data) async throws {
        try await sender.send(kind: kind, payload: payload)
    }

    public func receive() async throws -> (StreamKind, Data) {
        let header = try await readExact(4)
        let length = try WireCodec.decodeLengthHeader(header)
        let maxBodyBytes = SwiftDeskProtocol.maxVideoFrameBytes + 1
        guard length >= 1 else {
            throw StreamIOError.invalidStreamKind(0)
        }
        guard length <= maxBodyBytes else {
            throw StreamIOError.frameTooLarge(length, max: maxBodyBytes)
        }
        let body = try await readExact(length)
        guard let rawKind = body.first, let kind = StreamKind(rawValue: rawKind) else {
            throw StreamIOError.invalidStreamKind(body.first ?? 0)
        }
        return (kind, Data(body.dropFirst()))
    }

    private func readExact(_ length: Int) async throws -> Data {
        guard length > 0 else { return Data() }
        var buffer = Data()
        buffer.reserveCapacity(length)
        while buffer.count < length {
            let remaining = length - buffer.count
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: remaining, maximumLength: remaining) { data, _, isComplete, error in
                    if let error {
                        continuation.resume(throwing: StreamIOError.networkError(error))
                        return
                    }
                    if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if isComplete {
                        continuation.resume(throwing: StreamIOError.closed)
                    } else {
                        continuation.resume(throwing: StreamIOError.closed)
                    }
                }
            }
            buffer.append(chunk)
        }
        return buffer
    }

    public func close() {
        let alreadyClosed = closeLock.withLock { () -> Bool in
            if closed { return true }
            closed = true
            return false
        }
        guard !alreadyClosed else { return }
        sender.markClosed()
        connection.cancel()
    }

    public static func waitUntilReady(_ connection: NWConnection, queue: DispatchQueue, timeoutSeconds: Double = 8.0) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = LockedFlag()
            let lastWaitError = LockedValue<String?>(nil)
            queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                if resumed.trySet() {
                    connection.cancel()
                    if let reason = lastWaitError.get(), !reason.isEmpty {
                        continuation.resume(throwing: QUICTransportError.connectionFailed("Timed out waiting for QUIC connection (\(reason))."))
                    } else {
                        continuation.resume(throwing: QUICTransportError.timeout)
                    }
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.trySet() {
                        continuation.resume(returning: ())
                    }
                case .waiting(let err):
                    lastWaitError.set(err.localizedDescription)
                case .failed(let err):
                    if resumed.trySet() {
                        continuation.resume(throwing: QUICTransportError.connectionFailed(err.localizedDescription))
                    }
                case .cancelled:
                    if resumed.trySet() {
                        continuation.resume(throwing: StreamIOError.closed)
                    }
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    public static func connect(
        to endpoint: NWEndpoint,
        queue: DispatchQueue = DispatchQueue(label: "com.swiftdesk.quic.client"),
        timeoutSeconds: Double = 8.0
    ) async throws -> QUICPeerTunnel {
        let fingerprintBox = PeerFingerprintBox()
        let params = QUICParametersFactory.clientParameters(
            verifyQueue: queue,
            fingerprintBox: fingerprintBox
        )
        let connection = NWConnection(to: endpoint, using: params)

        try await waitUntilReady(connection, queue: queue, timeoutSeconds: timeoutSeconds)

        guard let fingerprint = fingerprintBox.fingerprint else {
            connection.cancel()
            throw QUICTransportError.missingPeerCertificate
        }

        return QUICPeerTunnel(connection: connection, queue: queue, channelBinding: fingerprint)
    }
}

/// Listens for incoming QUIC sessions and optionally advertises via Bonjour on the LAN.
public final class QUICServerListener: @unchecked Sendable {
    public let listener: NWListener
    public let tlsIdentity: EphemeralTLSIdentity
    public let queue: DispatchQueue

    public var port: UInt16? {
        listener.port?.rawValue
    }

    public init(
        port: UInt16 = 0,
        bonjourName: String? = nil,
        bonjourTXT: [String: String] = [:],
        tlsIdentity: EphemeralTLSIdentity,
        queue: DispatchQueue = DispatchQueue(label: "com.swiftdesk.quic.server")
    ) throws {
        self.tlsIdentity = tlsIdentity
        self.queue = queue
        let params = QUICParametersFactory.serverParameters(identity: tlsIdentity)
        if port == 0 {
            self.listener = try NWListener(using: params)
        } else {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                throw QUICTransportError.failedToStartListener("Invalid port \(port).")
            }
            self.listener = try NWListener(using: params, on: nwPort)
        }

        if let bonjourName {
            let txtRecord = NWTXTRecord(bonjourTXT)
            listener.service = NWListener.Service(
                name: bonjourName,
                type: SwiftDeskProtocol.bonjourServiceType,
                txtRecord: txtRecord
            )
        }
    }

    public func start(
        onTunnel: @escaping @Sendable (QUICPeerTunnel) -> Void
    ) async throws -> UInt16 {
        let certHash = tlsIdentity.certificateSHA256
        let queue = self.queue

        listener.newConnectionHandler = { connection in
            Task {
                do {
                    try await QUICPeerTunnel.waitUntilReady(connection, queue: queue, timeoutSeconds: 8.0)
                    let tunnel = QUICPeerTunnel(connection: connection, queue: queue, channelBinding: certHash)
                    onTunnel(tunnel)
                } catch {
                    connection.cancel()
                }
            }
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = LockedFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.trySet() {
                        continuation.resume(returning: ())
                    }
                case .failed(let err):
                    if resumed.trySet() {
                        continuation.resume(throwing: QUICTransportError.failedToStartListener(err.localizedDescription))
                    }
                case .cancelled:
                    if resumed.trySet() {
                        continuation.resume(throwing: StreamIOError.closed)
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }

        guard let boundPort = listener.port?.rawValue else {
            throw QUICTransportError.failedToStartListener("Listener ready without an assigned port.")
        }
        return boundPort
    }

    public func stop() {
        listener.cancel()
    }
}

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false

    func trySet() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isSet { return false }
        isSet = true
        return true
    }
}

final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) { self.value = value }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

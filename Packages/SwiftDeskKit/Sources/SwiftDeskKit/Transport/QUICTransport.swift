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

/// Builds `NWParameters` configured for SwiftDesk's multiplexed QUIC (TLS 1.3) transport.
public enum QUICParametersFactory {
    public static func serverParameters(identity: EphemeralTLSIdentity) -> NWParameters {
        let quicOptions = NWProtocolQUIC.Options(alpn: [SwiftDeskProtocol.alpn])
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

/// Represents a multiplexed QUIC tunnel between a host and a client, allowing independent
/// streams (control, video, audio, bulk) to run concurrently without head-of-line blocking.
public final class QUICPeerTunnel: @unchecked Sendable {
    public let group: NWConnectionGroup
    public let queue: DispatchQueue
    public let channelBinding: Data

    private let lock = NSLock()
    private var incomingStreamHandler: (@Sendable (NWConnection) -> Void)?
    private var bufferedStreams: [NWConnection] = []

    public init(group: NWConnectionGroup, queue: DispatchQueue, channelBinding: Data) {
        self.group = group
        self.queue = queue
        self.channelBinding = channelBinding

        group.newConnectionHandler = { [weak self] connection in
            self?.handleIncomingStream(connection)
        }
    }

    private func handleIncomingStream(_ connection: NWConnection) {
        lock.lock()
        let handler = incomingStreamHandler
        if handler == nil {
            bufferedStreams.append(connection)
        }
        lock.unlock()
        handler?(connection)
    }

    public func setIncomingStreamHandler(_ handler: @escaping @Sendable (NWConnection) -> Void) {
        lock.lock()
        incomingStreamHandler = handler
        let pending = bufferedStreams
        bufferedStreams.removeAll()
        lock.unlock()
        for conn in pending {
            handler(conn)
        }
    }

    /// Opens a new bidirectional QUIC stream on this connection group and writes its `StreamKind` tag.
    public func openStream(kind: StreamKind, maxFrameBytes: Int) async throws -> QUICStreamChannel {
        let quicOptions = NWProtocolQUIC.Options(alpn: [SwiftDeskProtocol.alpn])
        quicOptions.direction = .bidirectional
        guard let conn = group.extract(connectionTo: nil, using: quicOptions) else {
            throw QUICTransportError.connectionFailed("Unable to extract multiplexed QUIC stream.")
        }
        try await Self.waitUntilReady(conn, queue: queue)
        let channel = QUICStreamChannel(connection: conn, maxFrameBytes: maxFrameBytes)
        try await channel.writeStreamKind(kind)
        return channel
    }

    public func acceptStream(_ connection: NWConnection, maxFrameBytes: Int) async throws -> (StreamKind, QUICStreamChannel) {
        try await Self.waitUntilReady(connection, queue: queue)
        let channel = QUICStreamChannel(connection: connection, maxFrameBytes: maxFrameBytes)
        let kind = try await channel.readStreamKind()
        return (kind, channel)
    }

    public func close() {
        group.cancel()
    }

    public static func waitUntilReady(_ connection: NWConnection, queue: DispatchQueue, timeoutSeconds: Double = 8.0) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = LockedFlag()
            queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                if resumed.trySet() {
                    connection.cancel()
                    continuation.resume(throwing: QUICTransportError.timeout)
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.trySet() {
                        continuation.resume(returning: ())
                    }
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
        let descriptor = NWMultiplexGroup(to: endpoint)
        let group = NWConnectionGroup(with: descriptor, using: params)
        group.newConnectionHandler = { _ in }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = LockedFlag()
            queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                if resumed.trySet() {
                    group.cancel()
                    continuation.resume(throwing: QUICTransportError.timeout)
                }
            }
            group.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.trySet() {
                        continuation.resume(returning: ())
                    }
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
            group.start(queue: queue)
        }

        guard let fingerprint = fingerprintBox.fingerprint else {
            group.cancel()
            throw QUICTransportError.missingPeerCertificate
        }

        return QUICPeerTunnel(group: group, queue: queue, channelBinding: fingerprint)
    }
}

/// Listens for incoming multiplexed QUIC sessions and optionally advertises via Bonjour on the LAN.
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

        listener.newConnectionGroupHandler = { group in
            let tunnel = QUICPeerTunnel(group: group, queue: queue, channelBinding: certHash)
            group.start(queue: queue)
            onTunnel(tunnel)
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

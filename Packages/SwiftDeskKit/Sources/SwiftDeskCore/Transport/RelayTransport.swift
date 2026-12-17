// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CryptoKit
import Foundation

public enum RelayTransportError: Error, LocalizedError {
    case invalidRelayURL(String)
    case registrationRejected(String)
    case hostOffline
    case unauthorized
    case handshakeFailed(String)
    case protocolError(String)
    case closed

    public var errorDescription: String? {
        switch self {
        case .invalidRelayURL(let raw):
            return "Invalid relay address: \(raw)"
        case .registrationRejected(let msg):
            return "Relay registration rejected: \(msg)"
        case .hostOffline:
            return "The remote Mac is currently offline on the relay server."
        case .unauthorized:
            return "Relay server rejected the access token."
        case .handshakeFailed(let msg):
            return "End-to-end encrypted relay handshake failed: \(msg)"
        case .protocolError(let msg):
            return "Relay protocol error: \(msg)"
        case .closed:
            return "Relay tunnel closed."
        }
    }
}

/// Configuration for connecting to a SwiftDesk zero-knowledge relay server.
public struct RelayServerConfiguration: Sendable, Equatable {
    public let baseURL: URL
    public let authToken: String

    public init(baseURL: URL, authToken: String = "") {
        self.baseURL = baseURL
        self.authToken = authToken
    }

    /// Parses user-entered relay addresses such as `relay.example.com`, `https://relay.example.com`,
    /// `wss://relay.example.com:8443`, or `ws://127.0.0.1:8443`.
    /// Sanitizes accidental multi-line pastes by taking the first non-empty line.
    public init?(userInput: String, authToken: String = "") {
        let firstLine = userInput
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        guard !firstLine.isEmpty,
              firstLine.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              firstLine.rangeOfCharacter(from: .controlCharacters) == nil
        else { return nil }

        let normalized: String
        if firstLine.hasPrefix("wss://") || firstLine.hasPrefix("ws://") {
            normalized = firstLine
        } else if firstLine.hasPrefix("https://") {
            normalized = "wss://" + firstLine.dropFirst("https://".count)
        } else if firstLine.hasPrefix("http://") {
            normalized = "ws://" + firstLine.dropFirst("http://".count)
        } else {
            normalized = "wss://" + firstLine
        }

        let stripped = normalized.hasSuffix("/") ? String(normalized.dropLast()) : normalized
        guard let url = URL(string: stripped), url.host != nil else { return nil }
        self.baseURL = url
        self.authToken = authToken
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
    }

    func endpointURL(path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw RelayTransportError.invalidRelayURL(baseURL.absoluteString)
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = basePath + path
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw RelayTransportError.invalidRelayURL(baseURL.absoluteString)
        }
        return url
    }

    func makeWebSocketRequest(path: String, queryItems: [URLQueryItem] = []) throws -> URLRequest {
        let url = try endpointURL(path: path, queryItems: queryItems)
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        if !authToken.isEmpty {
            req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        }
        return req
    }
}

/// Normalizes a SwiftDesk DeviceID into canonical `XXXX-XXXX-XXXX-XXXX` uppercase form.
public func normalizeDeviceID(_ raw: String) -> String {
    let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "-", with: "")
        .uppercased()
    guard cleaned.count == 16 else {
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }
    let idx4 = cleaned.index(cleaned.startIndex, offsetBy: 4)
    let idx8 = cleaned.index(idx4, offsetBy: 4)
    let idx12 = cleaned.index(idx8, offsetBy: 4)
    return "\(cleaned[..<idx4])-\(cleaned[idx4..<idx8])-\(cleaned[idx8..<idx12])-\(cleaned[idx12...])"
}

/// Returns true when the address looks like a 16-hex-char SwiftDesk Device ID (with or without dashes).
public func looksLikeDeviceID(_ raw: String) -> Bool {
    let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "-", with: "")
    guard cleaned.count == 16 else { return false }
    return cleaned.allSatisfy { $0.isHexDigit }
}

/// End-to-end encrypted (`X25519` + `HKDF-SHA256` + `ChaCha20-Poly1305`) bidirectional tunnel over
/// a spliced WebSocket connection through an untrusted SwiftDesk Relay.
///
/// The relay only sees opaque AEAD ciphertext. `channelBinding` is cryptographically bound into
/// `AuthHandshake` so neither the relay nor any network attacker can MITM or impersonate a host.
/// Truly non-reentrant FIFO encrypted sender for `URLSessionWebSocketTask`.
///
/// Swift `actor`s are reentrant across `await`, so calling `await task.send(...)` directly inside
/// an actor method would allow a small audio/control frame to overtake a large HEVC keyframe and
/// invert AEAD nonces on the wire. This class queues outbound messages behind a lock and drains
/// them from a single sequential worker task (with `.control` prioritized ahead of `.video`/`.audio`),
/// guaranteeing strictly ascending nonces on the wire.
private final class SerialEncryptedSender: @unchecked Sendable {
    private struct QueuedItem {
        let kind: StreamKind
        let payload: Data
        let continuation: CheckedContinuation<Void, Error>
    }

    private let task: URLSessionWebSocketTask
    private let sendKey: SymmetricKey
    private let lock = NSLock()
    private var controlQueue: [QueuedItem] = []
    private var audioQueue: [QueuedItem] = []
    private var videoQueue: [QueuedItem] = []
    private var bulkQueue: [QueuedItem] = []
    private var isDraining = false
    private var closed = false
    private var counter: UInt64 = 1

    init(task: URLSessionWebSocketTask, sendKey: SymmetricKey) {
        self.task = task
        self.sendKey = sendKey
    }

    func send(kind: StreamKind, payload: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let shouldStartDrain: Bool = lock.withLock {
                if closed {
                    continuation.resume(throwing: RelayTransportError.closed)
                    return false
                }
                let item = QueuedItem(kind: kind, payload: payload, continuation: continuation)
                switch kind {
                case .control:
                    controlQueue.append(item)
                case .audio:
                    audioQueue.append(item)
                case .bulk:
                    bulkQueue.append(item)
                case .video:
                    videoQueue.append(item)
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
            item.continuation.resume(throwing: RelayTransportError.closed)
        }
    }

    private func drainLoop() async {
        while true {
            let next: (QueuedItem, UInt64)? = lock.withLock {
                if closed {
                    isDraining = false
                    return nil
                }
                let item: QueuedItem
                if !controlQueue.isEmpty {
                    item = controlQueue.removeFirst()
                } else if !audioQueue.isEmpty {
                    item = audioQueue.removeFirst()
                } else if !videoQueue.isEmpty {
                    item = videoQueue.removeFirst()
                } else if !bulkQueue.isEmpty {
                    item = bulkQueue.removeFirst()
                } else {
                    isDraining = false
                    return nil
                }
                let seq = counter
                counter += 1
                return (item, seq)
            }

            guard let (item, seq) = next else { return }

            do {
                var plaintext = Data(capacity: 1 + item.payload.count)
                plaintext.append(item.kind.rawValue)
                plaintext.append(item.payload)
                let nonce = try RelayEncryptedTunnel.makeNonce(counter: seq)
                let sealed = try ChaChaPoly.seal(plaintext, using: sendKey, nonce: nonce)
                try await task.send(.data(sealed.combined))
                item.continuation.resume(returning: ())
            } catch {
                item.continuation.resume(throwing: error)
                markClosed()
                return
            }
        }
    }
}

public final class RelayEncryptedTunnel: SessionTunnel, @unchecked Sendable {
    public enum Role: Sendable {
        case client
        case host
    }

    public let channelBinding: Data
    public var framingOverheadBytes: Int { 29 } // 1-byte stream tag + 12-byte nonce + 16-byte Poly1305 tag

    private let task: URLSessionWebSocketTask
    private let session: URLSession
    private let sender: SerialEncryptedSender
    private let recvKey: SymmetricKey
    private let closeLock = NSLock()
    private let recvLock = NSLock()
    private var lastAcceptedCounter: UInt64 = 0
    private var closed = false

    private init(
        task: URLSessionWebSocketTask,
        session: URLSession,
        sendKey: SymmetricKey,
        recvKey: SymmetricKey,
        channelBinding: Data
    ) {
        self.task = task
        self.session = session
        self.sender = SerialEncryptedSender(task: task, sendKey: sendKey)
        self.recvKey = recvKey
        self.channelBinding = channelBinding
    }

    /// Connects a client to a target host via the relay and completes the X25519 E2EE handshake.
    public static func connectClient(
        relay: RelayServerConfiguration,
        targetDeviceID: String
    ) async throws -> RelayEncryptedTunnel {
        let normalizedTarget = normalizeDeviceID(targetDeviceID)
        let req = try relay.makeWebSocketRequest(
            path: "/v1/connect",
            queryItems: [URLQueryItem(name: "target", value: normalizedTarget)]
        )
        let (session, wsTask) = makeWebSocket(request: req)
        wsTask.resume()

        do {
            try await waitForRelayReady(wsTask)
            return try await performX25519Handshake(role: .client, task: wsTask, session: session)
        } catch {
            wsTask.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
            throw mapConnectError(error, wsTask: wsTask)
        }
    }

    /// Connects a host to `/v1/tunnel?token=...` in response to an incoming relay session signal.
    public static func connectHostTunnel(
        relay: RelayServerConfiguration,
        sessionToken: String
    ) async throws -> RelayEncryptedTunnel {
        let req = try relay.makeWebSocketRequest(
            path: "/v1/tunnel",
            queryItems: [URLQueryItem(name: "token", value: sessionToken)]
        )
        let (session, wsTask) = makeWebSocket(request: req)
        wsTask.resume()

        do {
            try await waitForRelayReady(wsTask)
            return try await performX25519Handshake(role: .host, task: wsTask, session: session)
        } catch {
            wsTask.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
            throw error
        }
    }

    /// Encrypts and sends a tagged `(StreamKind, payload)` message with ChaCha20-Poly1305.
    /// Serialized through `SerialEncryptedSender` so nonces strictly match wire order even under concurrent streams.
    public func send(kind: StreamKind, payload: Data) async throws {
        try await sender.send(kind: kind, payload: payload)
    }

    /// Receives, authenticates, and decrypts the next `(StreamKind, payload)` message.
    public func receive() async throws -> (StreamKind, Data) {
        while true {
            let message = try await task.receive()
            switch message {
            case .data(let combined):
                let box = try ChaChaPoly.SealedBox(combined: combined)
                guard let counter = Self.extractCounter(from: box.nonce) else {
                    throw RelayTransportError.handshakeFailed("Invalid AEAD nonce layout.")
                }
                let accepted: Bool = recvLock.withLock {
                    guard counter > lastAcceptedCounter else { return false }
                    return true
                }
                guard accepted else {
                    throw RelayTransportError.handshakeFailed("AEAD nonce replay or out-of-order frame (\(counter)).")
                }
                let plaintext = try ChaChaPoly.open(box, using: recvKey)
                recvLock.withLock {
                    if counter > lastAcceptedCounter {
                        lastAcceptedCounter = counter
                    }
                }
                guard let rawKind = plaintext.first, let kind = StreamKind(rawValue: rawKind) else {
                    throw RelayTransportError.protocolError("Unknown multiplexed stream kind in E2EE frame.")
                }
                return (kind, Data(plaintext.dropFirst()))

            case .string(let text):
                // Ignore late control strings if any, or surface relay error.
                if let err = Self.extractErrorJSON(text) {
                    throw RelayTransportError.protocolError(err)
                }
                continue

            @unknown default:
                throw RelayTransportError.closed
            }
        }
    }

    public func close() {
        let alreadyClosed = closeLock.withLock { () -> Bool in
            if closed { return true }
            closed = true
            return false
        }
        guard !alreadyClosed else { return }
        sender.markClosed()
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }

    // MARK: - X25519 + HKDF-SHA256 E2EE Setup

    private static func performX25519Handshake(
        role: Role,
        task: URLSessionWebSocketTask,
        session: URLSession
    ) async throws -> RelayEncryptedTunnel {
        let myPrivate = Curve25519.KeyAgreement.PrivateKey()
        let myPub = myPrivate.publicKey.rawRepresentation

        try await task.send(.data(myPub))
        let peerMsg = try await task.receive()
        guard case let .data(peerPubData) = peerMsg, peerPubData.count == 32 else {
            throw RelayTransportError.handshakeFailed("Peer did not send a valid 32-byte X25519 key.")
        }

        let peerPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPubData)
        let sharedSecret = try myPrivate.sharedSecretFromKeyAgreement(with: peerPub)

        let clientPub = (role == .client) ? myPub : peerPubData
        let hostPub = (role == .host) ? myPub : peerPubData
        var salt = Data(capacity: 64)
        salt.append(clientPub)
        salt.append(hostPub)

        let c2hKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("SwiftDesk-Relay-C2H-v1".utf8),
            outputByteCount: 32
        )
        let h2cKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("SwiftDesk-Relay-H2C-v1".utf8),
            outputByteCount: 32
        )
        let bindingKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("SwiftDesk-Relay-Binding-v1".utf8),
            outputByteCount: 32
        )
        let binding = bindingKey.withUnsafeBytes { Data($0) }

        return RelayEncryptedTunnel(
            task: task,
            session: session,
            sendKey: role == .client ? c2hKey : h2cKey,
            recvKey: role == .client ? h2cKey : c2hKey,
            channelBinding: binding
        )
    }

    private static func waitForRelayReady(_ task: URLSessionWebSocketTask) async throws {
        let msg = try await task.receive()
        guard case let .string(text) = msg,
              let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String
        else {
            throw RelayTransportError.protocolError("Unexpected relay readiness response.")
        }
        if type == "ready" {
            return
        }
        let reason = json["error"] as? String ?? "Relay rejected tunnel."
        throw RelayTransportError.protocolError(reason)
    }

    private static func makeWebSocket(request: URLRequest) -> (URLSession, URLSessionWebSocketTask) {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        let wsTask = session.webSocketTask(with: request)
        wsTask.maximumMessageSize = SwiftDeskProtocol.maxVideoFrameBytes + 4096
        return (session, wsTask)
    }

    static func makeNonce(counter: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = Data(repeating: 0, count: 12)
        var be = counter.bigEndian
        withUnsafeBytes(of: &be) { raw in
            bytes.replaceSubrange(4..<12, with: raw)
        }
        return try ChaChaPoly.Nonce(data: bytes)
    }

    static func extractCounter(from nonce: ChaChaPoly.Nonce) -> UInt64? {
        let data = Data(nonce)
        guard data.count == 12 else { return nil }
        guard data[0] == 0, data[1] == 0, data[2] == 0, data[3] == 0 else { return nil }
        var be: UInt64 = 0
        _ = withUnsafeMutableBytes(of: &be) { dst in
            data[4..<12].copyBytes(to: dst)
        }
        return UInt64(bigEndian: be)
    }

    private static func extractErrorJSON(_ text: String) -> String? {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["type"] as? String) == "error"
        else { return nil }
        return json["error"] as? String
    }

    private static func mapConnectError(_ error: Error, wsTask: URLSessionWebSocketTask) -> Error {
        if let http = wsTask.response as? HTTPURLResponse {
            if http.statusCode == 401 || http.statusCode == 403 {
                return RelayTransportError.unauthorized
            }
            if http.statusCode == 404 {
                return RelayTransportError.hostOffline
            }
        }
        return error
    }
}

/// Maintains a persistent `/v1/register` control connection for a macOS host with Ed25519
/// proof-of-possession and automatic exponential backoff reconnection.
public final class RelayHostRegistrar: @unchecked Sendable {
    private static let registerDomain = Data("SwiftDesk-RelayReg-v1".utf8)

    private let relay: RelayServerConfiguration
    private let identity: DeviceIdentity
    private let hostName: String
    private let onIncomingTunnel: @Sendable (RelayEncryptedTunnel) -> Void
    private let onStatusChange: (@Sendable (Bool, String?) -> Void)?

    private let lock = NSLock()
    private var loopTask: Task<Void, Never>?
    private var activeWS: URLSessionWebSocketTask?
    private var activeSession: URLSession?
    private var stopped = false

    public init(
        relay: RelayServerConfiguration,
        identity: DeviceIdentity,
        hostName: String,
        onIncomingTunnel: @escaping @Sendable (RelayEncryptedTunnel) -> Void,
        onStatusChange: (@Sendable (Bool, String?) -> Void)? = nil
    ) {
        self.relay = relay
        self.identity = identity
        self.hostName = hostName
        self.onIncomingTunnel = onIncomingTunnel
        self.onStatusChange = onStatusChange
    }

    public func start() {
        stop()
        lock.withLock { stopped = false }
        let task = Task.detached(priority: .utility) { [weak self] () -> Void in
            guard let self else { return }
            await self.runReconnectLoop()
        }
        lock.withLock { loopTask = task }
    }

    public func stop() {
        let (task, ws, session) = lock.withLock { () -> (Task<Void, Never>?, URLSessionWebSocketTask?, URLSession?) in
            stopped = true
            let t = loopTask
            let w = activeWS
            let s = activeSession
            loopTask = nil
            activeWS = nil
            activeSession = nil
            return (t, w, s)
        }
        task?.cancel()
        ws?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
    }

    private func runReconnectLoop() async {
        var backoffSeconds: Double = 1.0
        while !Task.isCancelled {
            let isStopped = lock.withLock { stopped }
            if isStopped { return }

            do {
                try await registerAndListenOnce()
                backoffSeconds = 1.0
            } catch {
                onStatusChange?(false, error.localizedDescription)
            }

            let isStoppedAfter = lock.withLock { stopped }
            if isStoppedAfter || Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: UInt64(backoffSeconds * 1_000_000_000))
            backoffSeconds = min(backoffSeconds * 2.0, 15.0)
        }
    }

    private func registerAndListenOnce() async throws {
        let req = try relay.makeWebSocketRequest(path: "/v1/register")
        let config = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: config)
        let ws = session.webSocketTask(with: req)
        lock.withLock {
            activeSession = session
            activeWS = ws
        }
        defer {
            ws.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
        }
        ws.resume()

        // Step 1: Receive Ed25519 challenge nonce
        let challengeMsg = try await ws.receive()
        guard case let .string(challengeStr) = challengeMsg,
              let challengeData = challengeStr.data(using: .utf8),
              let challengeJSON = try? JSONSerialization.jsonObject(with: challengeData) as? [String: Any],
              (challengeJSON["type"] as? String) == "challenge",
              let nonceB64 = challengeJSON["nonce"] as? String,
              let nonce = Data(base64Encoded: nonceB64)
        else {
            throw RelayTransportError.protocolError("Invalid relay registration challenge.")
        }

        // Step 2: Sign ("SwiftDesk-RelayReg-v1" || nonce) with Ed25519 private key
        var signInput = Data(capacity: Self.registerDomain.count + nonce.count)
        signInput.append(Self.registerDomain)
        signInput.append(nonce)
        let signature = try identity.sign(signInput)

        let payload: [String: String] = [
            "type": "register",
            "public_key": identity.publicKeyData.base64EncodedString(),
            "signature": signature.base64EncodedString(),
            "host_name": hostName,
            "auth_token": relay.authToken,
        ]
        let regData = try JSONSerialization.data(withJSONObject: payload)
        guard let regStr = String(data: regData, encoding: .utf8) else {
            throw RelayTransportError.protocolError("Failed to encode registration JSON.")
        }
        try await ws.send(.string(regStr))

        // Step 3: Receive registration ack
        let ackMsg = try await ws.receive()
        guard case let .string(ackStr) = ackMsg,
              let ackData = ackStr.data(using: .utf8),
              let ackJSON = try? JSONSerialization.jsonObject(with: ackData) as? [String: Any],
              let ackType = ackJSON["type"] as? String
        else {
            throw RelayTransportError.protocolError("Invalid relay registration ack.")
        }
        guard ackType == "registered" else {
            let reason = ackJSON["error"] as? String ?? "registration denied"
            throw RelayTransportError.registrationRejected(reason)
        }
        onStatusChange?(true, nil)

        // Step 4: Wait for incoming session pairing notices
        while !Task.isCancelled {
            let msg = try await ws.receive()
            guard case let .string(text) = msg,
                  let data = text.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["type"] as? String) == "incoming",
                  let sessionToken = json["session_token"] as? String,
                  !sessionToken.isEmpty
            else { continue }

            let relayCfg = self.relay
            let callback = self.onIncomingTunnel
            Task.detached(priority: .userInitiated) {
                if let tunnel = try? await RelayEncryptedTunnel.connectHostTunnel(
                    relay: relayCfg,
                    sessionToken: sessionToken
                ) {
                    callback(tunnel)
                }
            }
        }
    }
}

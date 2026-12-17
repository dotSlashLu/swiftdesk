// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CoreVideo
import Foundation
import Network
@_exported import SwiftDeskCore

public struct SwiftDeskClientConfiguration: Sendable {
    public var files: FileTransferHandlers?
    public var identity: DeviceIdentity
    public var clientName: String
    public var password: String
    public var expectedHostDeviceID: String?
    public var preferences: SessionPreferences

    public init(
        files: FileTransferHandlers? = nil,
        identity: DeviceIdentity,
        clientName: String,
        password: String = "",
        expectedHostDeviceID: String? = nil,
        preferences: SessionPreferences = SessionPreferences()
    ) {
        self.files = files
        self.identity = identity
        self.clientName = clientName
        self.password = password
        self.expectedHostDeviceID = expectedHostDeviceID
        self.preferences = preferences
    }
}

public struct ConnectedSessionInfo: Sendable, Equatable {
    public let hostDeviceID: String
    public let hostName: String
    public let displays: [DisplayDescriptor]
    public let negotiated: SessionPreferences
    public let hostCapabilities: HostCapabilities

    public init(
        hostDeviceID: String,
        hostName: String,
        displays: [DisplayDescriptor],
        negotiated: SessionPreferences,
        hostCapabilities: HostCapabilities? = nil
    ) {
        self.hostDeviceID = hostDeviceID
        self.hostName = hostName
        self.displays = displays
        self.negotiated = negotiated
        self.hostCapabilities = hostCapabilities
            ?? negotiated.hostCapabilities
            ?? HostCapabilities.inferredFromLegacy(negotiated)
    }
}

/// Connects to a `SwiftDeskHost` over multiplexed QUIC (Direct IP, Tailscale, or Bonjour LAN),
/// performs mutual Ed25519 + TLS-bound authentication, hardware-decodes HEVC/H.264 into Metal-ready
/// `CVPixelBuffer` frames, decodes AAC-ELD audio, and sends input/resize/clipboard commands.
public final class SwiftDeskClient: @unchecked Sendable {
    public let config: SwiftDeskClientConfiguration

    private let lock = NSLock()
    private var activeTunnel: (any SessionTunnel)?
    private var filePipe: FilePipe?
    private var videoDecoder: HardwareVideoDecoder?
    private var audioDecoder: AudioToolboxDecoder?
    private var tasks: [Task<Void, Never>] = []

    private var onVideoFrame: (@Sendable (DecodedVideoFrame) -> Void)?
    private var onAudioPCM: (@Sendable ([Float]) -> Void)?
    private var onClipboard: (@Sendable (ClipboardPayload) -> Void)?
    private var onDisplayList: (@Sendable ([DisplayDescriptor]) -> Void)?
    private var onCursorShape: (@Sendable (CursorShape) -> Void)?
    private var onDisconnect: (@Sendable (Error?) -> Void)?

    private var pendingResizeContinuations: [UInt64: CheckedContinuation<ViewportResizeAck, Error>] = [:]
    private var pendingPingContinuations: [UInt64: CheckedContinuation<UInt64, Error>] = [:]
    private var nextResizeRequestID: UInt64 = 1
    private var showingLockScreen = false
    private var pendingInputs: [RemoteInputEvent] = []
    private var isDrainingInputs = false
    private var receivedBytesSinceLastRead: UInt64 = 0

    public init(configuration: SwiftDeskClientConfiguration) {
        self.config = configuration
    }

    public func setCallbacks(
        onVideoFrame: @escaping @Sendable (DecodedVideoFrame) -> Void,
        onAudioPCM: (@Sendable ([Float]) -> Void)? = nil,
        onClipboard: (@Sendable (ClipboardPayload) -> Void)? = nil,
        onDisplayList: (@Sendable ([DisplayDescriptor]) -> Void)? = nil,
        onCursorShape: (@Sendable (CursorShape) -> Void)? = nil,
        onDisconnect: (@Sendable (Error?) -> Void)? = nil
    ) {
        lock.lock()
        self.onVideoFrame = onVideoFrame
        self.onAudioPCM = onAudioPCM
        self.onClipboard = onClipboard
        self.onDisplayList = onDisplayList
        self.onCursorShape = onCursorShape
        self.onDisconnect = onDisconnect
        lock.unlock()
    }

    private var requestedPreferences: SessionPreferences {
        var prefs = config.preferences
        prefs.fileTransferRequested = config.files != nil
        prefs.fileTransferAccepted = nil
        return prefs
    }

    public func sendFiles(_ urls: [URL]) async throws {
        guard let pipe = lock.withLock({ filePipe }) else { throw FileTransferError.refused }
        try await pipe.transfer.upload(urls)
    }

    public func cancelFiles() async {
        let pipe = lock.withLock { filePipe }
        await pipe?.transfer.cancel()
    }

    public func connect(host: String, port: UInt16 = SwiftDeskProtocol.defaultPort) async throws -> ConnectedSessionInfo {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw QUICTransportError.connectionFailed("Invalid port \(port).")
        }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        return try await connect(to: endpoint)
    }

    public func connect(to endpoint: NWEndpoint) async throws -> ConnectedSessionInfo {
        let quicTunnel = try await QUICPeerTunnel.connect(to: endpoint)
        return try await connectWithTunnel(quicTunnel, expectedHostID: config.expectedHostDeviceID)
    }

    /// Connects to a remote Mac over an untrusted SwiftDesk zero-knowledge relay server using
    /// end-to-end X25519 + ChaCha20-Poly1305 encryption and Ed25519 DeviceID verification.
    public func connectViaRelay(
        _ relay: RelayServerConfiguration,
        targetDeviceID: String
    ) async throws -> ConnectedSessionInfo {
        let normalizedTarget = normalizeDeviceID(targetDeviceID)
        let e2eeTunnel = try await RelayEncryptedTunnel.connectClient(
            relay: relay,
            targetDeviceID: normalizedTarget
        )
        // Pin the target DeviceID so even a malicious relay cannot substitute a different host.
        return try await connectWithTunnel(e2eeTunnel, expectedHostID: config.expectedHostDeviceID ?? normalizedTarget)
    }

    private func connectWithTunnel(
        _ tunnel: any SessionTunnel,
        expectedHostID: String?
    ) async throws -> ConnectedSessionInfo {
        do {
            // Step 1: Mutual Ed25519 + channel-bound authentication
            let clientNonce = AuthHandshake.randomBytes(32)
            let hello = ClientHello(
                clientDeviceID: config.identity.deviceID,
                clientPublicKey: config.identity.publicKeyData,
                clientName: config.clientName,
                clientNonce: clientNonce,
                preferences: requestedPreferences
            )
            try await tunnel.send(kind: .control, payload: WireCodec.encodeControl(.clientHello(hello)))

            let (k1, p1) = try await tunnel.receive()
            guard k1 == .control, case let .serverChallenge(challenge) = try WireCodec.decodeControl(p1) else {
                throw AuthHandshakeError.invalidHostIdentity
            }

            let authResponse = try AuthHandshake.verifyChallengeAndRespond(
                challenge: challenge,
                clientIdentity: config.identity,
                clientNonce: clientNonce,
                expectedHostDeviceID: expectedHostID,
                password: config.password,
                channelBinding: tunnel.channelBinding
            )
            try await tunnel.send(kind: .control, payload: WireCodec.encodeControl(.clientAuthResponse(authResponse)))

            let (k2, p2) = try await tunnel.receive()
            guard k2 == .control, case let .serverAuthResult(result) = try WireCodec.decodeControl(p2) else {
                throw AuthHandshakeError.authenticationRejected("Unexpected handshake response from host.")
            }
            guard result.accepted else {
                throw AuthHandshakeError.authenticationRejected(result.errorMessage ?? "Authentication rejected by host.")
            }

            // Step 2: Set up hardware decoders and unified multiplexed reader loop
            let vDecoder = HardwareVideoDecoder { [weak self] frame in
                guard let self else { return }
                let cb = self.lock.withLock { self.onVideoFrame }
                cb?(frame)
            }
            let aDecoder = result.negotiated.audioEnabled ? (try? AudioToolboxDecoder()) : nil

            lock.withLock {
                if let files = config.files, result.negotiated.fileTransferAccepted == true {
                    filePipe = FilePipe(files) { try await tunnel.send(kind: .bulk, payload: $0) }
                }
                self.showingLockScreen = result.displays.contains { $0.showsLockScreen == true }
                self.activeTunnel = tunnel
                self.videoDecoder = vDecoder
                self.audioDecoder = aDecoder
            }

            let readerTask = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.runTunnelReader(tunnel)
            }
            lock.withLock {
                self.tasks.append(readerTask)
            }

            let effectiveCapabilities = result.hostCapabilities
                ?? result.negotiated.hostCapabilities
                ?? HostCapabilities.inferredFromLegacy(result.negotiated)

            return ConnectedSessionInfo(
                hostDeviceID: challenge.hostDeviceID,
                hostName: challenge.hostName,
                displays: result.displays,
                negotiated: result.negotiated,
                hostCapabilities: effectiveCapabilities
            )
        } catch {
            tunnel.close()
            throw error
        }
    }

    public func sendInput(_ event: RemoteInputEvent) async throws {
        let target = lock.withLock { showingLockScreen ? event.targetingLockScreen() : event }
        try await sendControlMessage(.input(target))
    }

    /// Enqueues a remote input event on a strict FIFO serial sender with latest-only coalescing
    /// for consecutive `.mouseMove` events. Guarantees `mouseDown`/`mouseUp`/`keyDown`/`keyUp`
    /// never overtake each other while preventing 120 Hz pointer bursts from queuing over WAN relays.
    public func enqueueInput(_ event: RemoteInputEvent, lockScreenOnly: Bool = false) {
        let shouldStartDrain: Bool = lock.withLock {
            guard activeTunnel != nil else { return false }
            let target = (lockScreenOnly || showingLockScreen) ? event.targetingLockScreen() : event
            Self.appendCoalescedInput(target, to: &pendingInputs)
            if isDrainingInputs {
                return false
            }
            isDrainingInputs = true
            return true
        }
        guard shouldStartDrain else { return }
        let drainTask = Task<Void, Never>(priority: .high) { [weak self] in
            await self?.drainInputQueue()
        }
        lock.withLock {
            tasks.append(drainTask)
        }
    }

    /// Appends an input event into `queue`, replacing a trailing `.mouseMove` with the newer
    /// `.mouseMove` and summing consecutive `.scroll` deltas of the same precision mode while
    /// preserving strict ordering around all clicks, drags, and key events.
    static func appendCoalescedInput(_ event: RemoteInputEvent, to queue: inout [RemoteInputEvent]) {
        if case .mouseMove = event, let last = queue.last, case .mouseMove = last {
            queue[queue.count - 1] = event
        } else if case let .scroll(dx, dy, precise) = event,
                  let last = queue.last,
                  case let .scroll(lastDX, lastDY, lastPrecise) = last,
                  precise == lastPrecise {
            queue[queue.count - 1] = .scroll(deltaX: lastDX + dx, deltaY: lastDY + dy, isPrecise: precise)
        } else {
            queue.append(event)
        }
    }

    private func drainInputQueue() async {
        while !Task.isCancelled {
            let next: RemoteInputEvent? = lock.withLock {
                guard !pendingInputs.isEmpty else {
                    isDrainingInputs = false
                    return nil
                }
                return pendingInputs.removeFirst()
            }
            guard let event = next else { return }
            do {
                try await sendControlMessage(.input(event))
            } catch {
                lock.withLock {
                    pendingInputs.removeAll()
                    isDrainingInputs = false
                }
                return
            }
        }
        lock.withLock {
            isDrainingInputs = false
        }
    }

    public func sendClipboard(_ payload: ClipboardPayload) async throws {
        try await sendControlMessage(.clipboard(payload))
    }

    public func requestKeyframe() async throws {
        try await sendControlMessage(.requestKeyframe)
    }

    public func updateBitrate(_ bps: Int) async throws {
        try await sendControlMessage(.updateBitrate(bps: bps))
    }

    public func updateFPS(_ fps: Int) async throws {
        try await sendControlMessage(.updateFPS(fps: max(15, min(fps, 120))))
    }

    public func selectDisplay(_ displayID: UInt32) async throws {
        try await sendControlMessage(.selectDisplay(displayID: displayID))
    }

    public func requestViewportResize(
        widthPoints: Int,
        heightPoints: Int,
        scaleFactor: Double
    ) async throws -> ViewportResizeAck {
        let reqID: UInt64 = lock.withLock {
            let id = nextResizeRequestID
            nextResizeRequestID += 1
            return id
        }

        let request = ViewportResizeRequest(
            requestID: reqID,
            widthPoints: widthPoints,
            heightPoints: heightPoints,
            scaleFactor: scaleFactor
        )

        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                pendingResizeContinuations[reqID] = continuation
            }

            Task {
                do {
                    try await self.sendControlMessage(.viewportResize(request))
                } catch {
                    self.failResize(reqID, with: error)
                }
            }
        }
    }

    /// Measures round-trip latency over the control channel in milliseconds.
    public func ping() async throws -> Double {
        let sentMicros = DispatchTime.now().uptimeNanoseconds / 1_000
        let echoed = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt64, Error>) in
            lock.withLock {
                pendingPingContinuations[sentMicros] = continuation
            }

            Task {
                do {
                    try await self.sendControlMessage(.ping(timestampMicros: sentMicros))
                } catch {
                    self.failPing(sentMicros, with: error)
                }
            }
        }
        let nowMicros = DispatchTime.now().uptimeNanoseconds / 1_000
        let rttMicros = nowMicros >= echoed ? (nowMicros - echoed) : 0
        return Double(rttMicros) / 1000.0
    }

    /// Atomically returns and resets the number of payload bytes received since the last call.
    public func takeReceivedByteCount() -> UInt64 {
        lock.withLock {
            let count = receivedBytesSinceLastRead
            receivedBytesSinceLastRead = 0
            return count
        }
    }

    public func disconnect(reason: String = "Client disconnected") async {
        try? await sendControlMessage(.disconnect(reason: reason))
        teardown(error: nil)
    }

    // MARK: - Private Loops

    private func sendControlMessage(_ message: ControlMessage) async throws {
        guard let tunnel = lock.withLock({ activeTunnel }) else {
            throw StreamIOError.closed
        }
        let data = try WireCodec.encodeControl(message)
        try await tunnel.send(kind: .control, payload: data)
    }

    private func runTunnelReader(_ tunnel: any SessionTunnel) async {
        do {
            while !Task.isCancelled {
                let (kind, payload) = try await tunnel.receive()
                lock.withLock {
                    receivedBytesSinceLastRead &+= UInt64(payload.count + tunnel.framingOverheadBytes)
                }
                switch kind {
                case .control:
                    let message = try WireCodec.decodeControl(payload)
                    if handleControlMessage(message) { return }
                case .video:
                    let packet = try WireCodec.decodeVideo(payload)
                    let decoder = lock.withLock { videoDecoder }
                    try? decoder?.decode(packet)
                case .audio:
                    let packet = try WireCodec.decodeAudio(payload)
                    let (decoder, cb) = lock.withLock { (audioDecoder, onAudioPCM) }
                    if let pcm = try? decoder?.decode(packet), !pcm.isEmpty {
                        cb?(pcm)
                    }
                case .bulk:
                    lock.withLock { filePipe }?.enqueue(payload)
                }
            }
        } catch {
            teardown(error: error)
        }
    }

    /// Returns true if the session should terminate cleanly.
    private func handleControlMessage(_ message: ControlMessage) -> Bool {
        switch message {
        case .ping(let ts):
            Task { [weak self] in try? await self?.sendControlMessage(.pong(timestampMicros: ts)) }
            return false

        case .pong(let ts):
            let cont = lock.withLock { pendingPingContinuations.removeValue(forKey: ts) }
            cont?.resume(returning: ts)
            return false

        case .displayList(let displays):
            let callback = lock.withLock {
                showingLockScreen = displays.contains { $0.showsLockScreen == true }
                return onDisplayList
            }
            callback?(displays)
            return false

        case .viewportResizeAck(let ack):
            let cont = lock.withLock { pendingResizeContinuations.removeValue(forKey: ack.requestID) }
            cont?.resume(returning: ack)
            return false

        case .clipboard(let payload):
            let cb = lock.withLock { onClipboard }
            cb?(payload)
            return false

        case .cursorShape(let shape):
            let cb = lock.withLock { onCursorShape }
            cb?(shape)
            return false

        case .disconnect(let reason):
            let err: Error? = reason.isEmpty ? nil : RelayTransportError.protocolError(reason)
            teardown(error: err)
            return true

        default:
            return false
        }
    }

    private func failResize(_ reqID: UInt64, with error: Error) {
        lock.lock()
        let cont = pendingResizeContinuations.removeValue(forKey: reqID)
        lock.unlock()
        cont?.resume(throwing: error)
    }

    private func failPing(_ ts: UInt64, with error: Error) {
        lock.lock()
        let cont = pendingPingContinuations.removeValue(forKey: ts)
        lock.unlock()
        cont?.resume(throwing: error)
    }

    private func teardown(error: Error?) {
        lock.lock()
        let pipe = filePipe
        filePipe = nil
        let currentTunnel = activeTunnel
        let vDec = videoDecoder
        let runningTasks = tasks
        let resizes = pendingResizeContinuations
        let pings = pendingPingContinuations
        let disconnectCb = onDisconnect

        activeTunnel = nil
        videoDecoder = nil
        audioDecoder = nil
        showingLockScreen = false
        tasks.removeAll()
        pendingInputs.removeAll()
        isDrainingInputs = false
        pendingResizeContinuations.removeAll()
        pendingPingContinuations.removeAll()
        onDisconnect = nil
        onCursorShape = nil
        lock.unlock()

        for (_, cont) in resizes { cont.resume(throwing: error ?? StreamIOError.closed) }
        for (_, cont) in pings { cont.resume(throwing: error ?? StreamIOError.closed) }
        for t in runningTasks { t.cancel() }
        pipe?.close()
        vDec?.invalidate()
        currentTunnel?.close()
        if currentTunnel != nil {
            disconnectCb?(error)
        }
    }
}

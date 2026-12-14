// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CoreVideo
import Foundation
import Network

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
}

/// Connects to a `SwiftDeskHost` over multiplexed QUIC (Direct IP, Tailscale, or Bonjour LAN),
/// performs mutual Ed25519 + TLS-bound authentication, hardware-decodes HEVC/H.264 into Metal-ready
/// `CVPixelBuffer` frames, decodes AAC-ELD audio, and sends input/resize/clipboard commands.
public final class SwiftDeskClient: @unchecked Sendable {
    public let config: SwiftDeskClientConfiguration

    private let lock = NSLock()
    private var tunnel: QUICPeerTunnel?
    private var relayTunnel: RelayEncryptedTunnel?
    private var controlChannel: QUICStreamChannel?
    private var videoChannel: QUICStreamChannel?
    private var audioChannel: QUICStreamChannel?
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
        let tunnel = try await QUICPeerTunnel.connect(to: endpoint)
        let control = try await tunnel.openStream(
            kind: .control,
            maxFrameBytes: SwiftDeskProtocol.maxControlFrameBytes
        )

        // Step 1: Mutual Ed25519 + TLS-channel-bound authentication
        let clientNonce = AuthHandshake.randomBytes(32)
        let hello = ClientHello(
            clientDeviceID: config.identity.deviceID,
            clientPublicKey: config.identity.publicKeyData,
            clientName: config.clientName,
            clientNonce: clientNonce,
            preferences: requestedPreferences
        )
        try await control.sendControl(.clientHello(hello))

        guard case let .serverChallenge(challenge) = try await control.receiveControl() else {
            tunnel.close()
            throw AuthHandshakeError.invalidHostIdentity
        }

        let authResponse = try AuthHandshake.verifyChallengeAndRespond(
            challenge: challenge,
            clientIdentity: config.identity,
            clientNonce: clientNonce,
            expectedHostDeviceID: config.expectedHostDeviceID,
            password: config.password,
            channelBinding: tunnel.channelBinding
        )
        try await control.sendControl(.clientAuthResponse(authResponse))

        guard case let .serverAuthResult(result) = try await control.receiveControl() else {
            tunnel.close()
            throw AuthHandshakeError.authenticationRejected("Unexpected handshake response from host.")
        }
        guard result.accepted else {
            tunnel.close()
            throw AuthHandshakeError.authenticationRejected(result.errorMessage ?? "Authentication rejected by host.")
        }

        // Step 2: Set up hardware decoders and open dedicated QUIC media streams
        let vDecoder = HardwareVideoDecoder { [weak self] frame in
            guard let self else { return }
            self.lock.lock()
            let cb = self.onVideoFrame
            self.lock.unlock()
            cb?(frame)
        }
        let aDecoder = result.negotiated.audioEnabled ? (try? AudioToolboxDecoder()) : nil

        let video = try await tunnel.openStream(
            kind: .video,
            maxFrameBytes: SwiftDeskProtocol.maxVideoFrameBytes
        )
        let audio: QUICStreamChannel? = result.negotiated.audioEnabled
            ? try await tunnel.openStream(kind: .audio, maxFrameBytes: SwiftDeskProtocol.maxAudioFrameBytes)
            : nil

        lock.withLock {
            self.tunnel = tunnel
            self.controlChannel = control
            self.videoChannel = video
            self.audioChannel = audio
            self.videoDecoder = vDecoder
            self.audioDecoder = aDecoder
        }

        if let files = config.files, result.negotiated.fileTransferAccepted == true {
            let channel = try await tunnel.openStream(kind: .bulk, maxFrameBytes: FileTransfer.maxFrame)
            guard try await channel.readStreamKind() == .bulk else {
                channel.close()
                tunnel.close()
                throw FileTransferError.refused
            }
            let pipe = FilePipe(files, channel: channel) { try await channel.sendFrame($0) }
            let reader = Task { await pipe.read() }
            lock.withLock {
                filePipe = pipe
                tasks.append(reader)
            }
        }

        // Step 3: Spawn independent reader loops (zero head-of-line blocking across streams)
        let controlTask = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runControlReader(control)
        }
        let videoTask = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runVideoReader(video)
        }
        var spawned: [Task<Void, Never>] = [controlTask, videoTask]
        if let audio {
            let audioTask = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.runAudioReader(audio)
            }
            spawned.append(audioTask)
        }

        lock.withLock {
            self.tasks.append(contentsOf: spawned)
        }

        return ConnectedSessionInfo(
            hostDeviceID: challenge.hostDeviceID,
            hostName: challenge.hostName,
            displays: result.displays,
            negotiated: result.negotiated
        )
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

        do {
            // Step 1: Mutual Ed25519 + X25519-channel-bound authentication
            let clientNonce = AuthHandshake.randomBytes(32)
            let hello = ClientHello(
                clientDeviceID: config.identity.deviceID,
                clientPublicKey: config.identity.publicKeyData,
                clientName: config.clientName,
                clientNonce: clientNonce,
                preferences: requestedPreferences
            )
            try await e2eeTunnel.send(kind: .control, payload: WireCodec.encodeControl(.clientHello(hello)))

            let (k1, p1) = try await e2eeTunnel.receive()
            guard k1 == .control, case let .serverChallenge(challenge) = try WireCodec.decodeControl(p1) else {
                throw AuthHandshakeError.invalidHostIdentity
            }

            // Pin the target DeviceID so even a malicious relay cannot substitute a different host!
            let expectedHostID = config.expectedHostDeviceID ?? normalizedTarget
            let authResponse = try AuthHandshake.verifyChallengeAndRespond(
                challenge: challenge,
                clientIdentity: config.identity,
                clientNonce: clientNonce,
                expectedHostDeviceID: expectedHostID,
                password: config.password,
                channelBinding: e2eeTunnel.channelBinding
            )
            try await e2eeTunnel.send(kind: .control, payload: WireCodec.encodeControl(.clientAuthResponse(authResponse)))

            let (k2, p2) = try await e2eeTunnel.receive()
            guard k2 == .control, case let .serverAuthResult(result) = try WireCodec.decodeControl(p2) else {
                throw AuthHandshakeError.authenticationRejected("Unexpected handshake response from host.")
            }
            guard result.accepted else {
                throw AuthHandshakeError.authenticationRejected(result.errorMessage ?? "Authentication rejected by host.")
            }

            // Step 2: Set up hardware decoders and unified encrypted reader loop
            let vDecoder = HardwareVideoDecoder { [weak self] frame in
                guard let self else { return }
                let cb = self.lock.withLock { self.onVideoFrame }
                cb?(frame)
            }
            let aDecoder = result.negotiated.audioEnabled ? (try? AudioToolboxDecoder()) : nil

            lock.withLock {
                if let files = config.files, result.negotiated.fileTransferAccepted == true {
                    filePipe = FilePipe(files) { try await e2eeTunnel.send(kind: .bulk, payload: $0) }
                }
                self.relayTunnel = e2eeTunnel
                self.videoDecoder = vDecoder
                self.audioDecoder = aDecoder
            }

            let readerTask = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.runRelayReader(e2eeTunnel)
            }
            lock.withLock {
                self.tasks.append(readerTask)
            }

            return ConnectedSessionInfo(
                hostDeviceID: challenge.hostDeviceID,
                hostName: challenge.hostName,
                displays: result.displays,
                negotiated: result.negotiated
            )
        } catch {
            e2eeTunnel.close()
            throw error
        }
    }

    public func sendInput(_ event: RemoteInputEvent) async throws {
        try await sendControlMessage(.input(event))
    }

    /// Enqueues a remote input event on a strict FIFO serial sender with latest-only coalescing
    /// for consecutive `.mouseMove` events. Guarantees `mouseDown`/`mouseUp`/`keyDown`/`keyUp`
    /// never overtake each other while preventing 120 Hz pointer bursts from queuing over WAN relays.
    public func enqueueInput(_ event: RemoteInputEvent) {
        let shouldStartDrain: Bool = lock.withLock {
            guard controlChannel != nil || relayTunnel != nil else { return false }
            Self.appendCoalescedInput(event, to: &pendingInputs)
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
    /// `.mouseMove` while preserving strict ordering around all clicks, drags, scrolls, and keys.
    static func appendCoalescedInput(_ event: RemoteInputEvent, to queue: inout [RemoteInputEvent]) {
        if case .mouseMove = event, let last = queue.last, case .mouseMove = last {
            queue[queue.count - 1] = event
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
        let (ctrl, relay) = lock.withLock { (controlChannel, relayTunnel) }
        if let ctrl {
            try await ctrl.sendControl(message)
        } else if let relay {
            let data = try WireCodec.encodeControl(message)
            try await relay.send(kind: .control, payload: data)
        } else {
            throw StreamIOError.closed
        }
    }

    private func runRelayReader(_ relay: RelayEncryptedTunnel) async {
        do {
            while !Task.isCancelled {
                let (kind, payload) = try await relay.receive()
                lock.withLock {
                    receivedBytesSinceLastRead &+= UInt64(payload.count + 29) // payload + stream tag + AEAD overhead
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
            lock.withLock { onDisplayList }?(displays)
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

    private func runControlReader(_ channel: QUICStreamChannel) async {
        do {
            while !Task.isCancelled {
                let message = try await channel.receiveControl()
                if handleControlMessage(message) { return }
            }
        } catch {
            teardown(error: error)
        }
    }

    private func runVideoReader(_ channel: QUICStreamChannel) async {
        do {
            while !Task.isCancelled {
                let packet = try await channel.receiveVideo()
                lock.withLock {
                    receivedBytesSinceLastRead &+= UInt64(packet.payload.count + packet.parameterSets.count + 32)
                }
                let decoder = lock.withLock { videoDecoder }
                try? decoder?.decode(packet)
            }
        } catch {
            teardown(error: error)
        }
    }

    private func runAudioReader(_ channel: QUICStreamChannel) async {
        do {
            while !Task.isCancelled {
                let packet = try await channel.receiveAudio()
                lock.withLock {
                    receivedBytesSinceLastRead &+= UInt64(packet.payload.count + 24)
                }
                let (decoder, cb) = lock.withLock { (audioDecoder, onAudioPCM) }
                if let pcm = try? decoder?.decode(packet), !pcm.isEmpty {
                    cb?(pcm)
                }
            }
        } catch {
            // Audio stream termination does not necessarily kill video/control unless tunnel dropped.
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
        let currentTunnel = tunnel
        let currentRelay = relayTunnel
        let ctrl = controlChannel
        let vid = videoChannel
        let aud = audioChannel
        let vDec = videoDecoder
        let runningTasks = tasks
        let resizes = pendingResizeContinuations
        let pings = pendingPingContinuations
        let disconnectCb = onDisconnect

        tunnel = nil
        relayTunnel = nil
        controlChannel = nil
        videoChannel = nil
        audioChannel = nil
        videoDecoder = nil
        audioDecoder = nil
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
        ctrl?.close()
        vid?.close()
        aud?.close()
        currentTunnel?.close()
        currentRelay?.close()
        if currentTunnel != nil || currentRelay != nil {
            disconnectCb?(error)
        }
    }
}

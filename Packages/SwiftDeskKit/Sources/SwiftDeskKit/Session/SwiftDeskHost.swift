// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CoreMedia
import CoreVideo
import Foundation
import Network

/// Configuration for running a `SwiftDeskHost`.
public struct SwiftDeskHostConfiguration: @unchecked Sendable {
    public var files: FileTransferHandlers?
    public var identity: DeviceIdentity
    public var hostName: String
    public var port: UInt16
    public var password: String?
    public var trustedClientPublicKeys: Set<Data>
    public var advertiseBonjour: Bool
    public var lockScreenOnDisconnect: Bool
    public var relay: RelayServerConfiguration?
    public var onRelayStatusChange: (@Sendable (Bool, String?) -> Void)?
    public var frameSource: HostFrameSource
    public var onInputEvent: (@Sendable (RemoteInputEvent) -> Void)?
    public var onClipboard: (@Sendable (ClipboardPayload) -> Void)?

    public init(
        files: FileTransferHandlers? = nil,
        identity: DeviceIdentity,
        hostName: String,
        port: UInt16 = SwiftDeskProtocol.defaultPort,
        password: String? = nil,
        trustedClientPublicKeys: Set<Data> = [],
        advertiseBonjour: Bool = false,
        lockScreenOnDisconnect: Bool = false,
        relay: RelayServerConfiguration? = nil,
        onRelayStatusChange: (@Sendable (Bool, String?) -> Void)? = nil,
        frameSource: HostFrameSource,
        onInputEvent: (@Sendable (RemoteInputEvent) -> Void)? = nil,
        onClipboard: (@Sendable (ClipboardPayload) -> Void)? = nil
    ) {
        self.files = files
        self.identity = identity
        self.hostName = hostName
        self.port = port
        self.password = password
        self.trustedClientPublicKeys = trustedClientPublicKeys
        self.advertiseBonjour = advertiseBonjour
        self.lockScreenOnDisconnect = lockScreenOnDisconnect
        self.relay = relay
        self.onRelayStatusChange = onRelayStatusChange
        self.frameSource = frameSource
        self.onInputEvent = onInputEvent
        self.onClipboard = onClipboard
    }
}

/// Hosts remote desktop sessions over multiplexed QUIC with Ed25519 authentication,
/// VideoToolbox hardware encoding, AudioToolbox AAC-ELD audio, and adaptive virtual display resizing.
public final class SwiftDeskHost: @unchecked Sendable {
    public let config: SwiftDeskHostConfiguration
    private let lock = NSLock()
    private var listener: QUICServerListener?
    private var relayRegistrar: RelayHostRegistrar?
    private var activeSessions: [UUID: ActivePeerSession] = [:]
    private var activeRelaySessions: [UUID: ActiveRelayPeerSession] = [:]
    private var _boundPort: UInt16?

    public var boundPort: UInt16? {
        lock.lock()
        defer { lock.unlock() }
        return _boundPort
    }

    public init(configuration: SwiftDeskHostConfiguration) {
        self.config = configuration
    }

    @discardableResult
    public func start() async throws -> UInt16 {
        let tlsIdentity = try EphemeralTLSIdentity.generate(commonName: config.hostName)
        let bonjourName = config.advertiseBonjour ? config.hostName : nil
        let txt = ["device_id": config.identity.deviceID, "proto": "\(SwiftDeskProtocol.version)"]

        let serverListener = try QUICServerListener(
            port: config.port,
            bonjourName: bonjourName,
            bonjourTXT: txt,
            tlsIdentity: tlsIdentity
        )

        let port = try await serverListener.start { [weak self] tunnel in
            self?.handleIncomingTunnel(tunnel)
        }

        var registrar: RelayHostRegistrar?
        if let relayConfig = config.relay {
            let reg = RelayHostRegistrar(
                relay: relayConfig,
                identity: config.identity,
                hostName: config.hostName,
                onIncomingTunnel: { [weak self] relayTunnel in
                    self?.handleIncomingRelayTunnel(relayTunnel)
                },
                onStatusChange: config.onRelayStatusChange
            )
            reg.start()
            registrar = reg
        }

        lock.withLock {
            self.listener = serverListener
            self.relayRegistrar = registrar
            self._boundPort = port
        }
        return port
    }

    public func stop() async {
        let (currentListener, currentRegistrar, sessions, relaySessions) = lock.withLock {
            () -> (QUICServerListener?, RelayHostRegistrar?, [ActivePeerSession], [ActiveRelayPeerSession]) in
            let l = listener
            let r = relayRegistrar
            listener = nil
            relayRegistrar = nil
            _boundPort = nil
            let s = Array(activeSessions.values)
            let rs = Array(activeRelaySessions.values)
            activeSessions.removeAll()
            activeRelaySessions.removeAll()
            return (l, r, s, rs)
        }

        currentRegistrar?.stop()
        currentListener?.stop()
        for session in sessions {
            await session.stop(hostStopping: true)
        }
        for session in relaySessions {
            await session.stop(hostStopping: true)
        }
        await config.frameSource.stop()
    }

    private func handleIncomingRelayTunnel(_ tunnel: RelayEncryptedTunnel) {
        let sessionID = UUID()
        let session = ActiveRelayPeerSession(
            id: sessionID,
            tunnel: tunnel,
            config: config
        ) { [weak self] finishedID -> Bool in
            guard let self else { return true }
            return self.lock.withLock {
                _ = self.activeRelaySessions.removeValue(forKey: finishedID)
                return self.activeSessions.isEmpty && self.activeRelaySessions.isEmpty
            }
        }
        lock.withLock {
            activeRelaySessions[sessionID] = session
        }
        session.start()
    }

    private func handleIncomingTunnel(_ tunnel: QUICPeerTunnel) {
        let sessionID = UUID()
        let session = ActivePeerSession(
            id: sessionID,
            tunnel: tunnel,
            config: config
        ) { [weak self] finishedID -> Bool in
            guard let self else { return true }
            return self.lock.withLock {
                _ = self.activeSessions.removeValue(forKey: finishedID)
                return self.activeSessions.isEmpty && self.activeRelaySessions.isEmpty
            }
        }
        lock.lock()
        activeSessions[sessionID] = session
        lock.unlock()
        session.start()
    }
}

/// Manages a single authenticated remote peer connected over a multiplexed `QUICPeerTunnel`.
private final class ActivePeerSession: @unchecked Sendable {
    let id: UUID
    private let tunnel: QUICPeerTunnel
    private let config: SwiftDeskHostConfiguration
    /// Removes this session from the host registry and returns `true` iff no other session is active.
    private let onFinished: @Sendable (UUID) -> Bool

    private let lock = NSLock()
    private var controlChannel: QUICStreamChannel?
    private var videoChannel: QUICStreamChannel?
    private var audioChannel: QUICStreamChannel?
    private var videoEncoder: HardwareVideoEncoder?
    private var audioEncoder: AudioToolboxEncoder?
    #if os(macOS)
    private var cursorMonitor: CursorMonitor?
    #endif
    private var isAuthenticated = false
    private var filePipe: FilePipe?
    private let rate = AdaptiveVideoRate()
    private var displayWorker: Task<Void, Never>?
    private let displayRequests = AsyncStream.makeStream(of: ControlMessage.self, bufferingPolicy: .bufferingOldest(64))
    private var negotiated = SessionPreferences()
    private var videoSendQueue = AsyncPacketSender<VideoPacket>(capacity: 4)
    private var audioSendQueue = AsyncPacketSender<AudioPacket>(capacity: 32)
    private var tasks: [Task<Void, Never>] = []
    private var stopped = false

    init(
        id: UUID,
        tunnel: QUICPeerTunnel,
        config: SwiftDeskHostConfiguration,
        onFinished: @escaping @Sendable (UUID) -> Bool
    ) {
        self.id = id
        self.tunnel = tunnel
        self.config = config
        self.onFinished = onFinished
    }

    func start() {
        tunnel.setIncomingStreamHandler { [weak self] rawConn in
            guard let self else { return }
            let task = Task {
                await self.handleIncomingStream(rawConn)
            }
            self.trackTask(task)
        }
    }

    func stop(hostStopping: Bool = false) async {
        let snapshot = lock.withLock { () -> ([Task<Void, Never>], HardwareVideoEncoder?, QUICStreamChannel?, QUICStreamChannel?, QUICStreamChannel?, Bool)? in
            if stopped { return nil }
            stopped = true
            let wasAuthed = isAuthenticated
            let runningTasks = tasks
            tasks.removeAll()
            let enc = videoEncoder
            videoEncoder = nil
            audioEncoder = nil
            let ctrl = controlChannel
            let vid = videoChannel
            let aud = audioChannel
            controlChannel = nil
            videoChannel = nil
            audioChannel = nil
            return (runningTasks, enc, ctrl, vid, aud, wasAuthed)
        }
        guard let (runningTasks, enc, ctrl, vid, aud, wasAuthenticated) = snapshot else { return }

        videoSendQueue.finish()
        audioSendQueue.finish()
        #if os(macOS)
        let curMon = lock.withLock { () -> CursorMonitor? in
            let m = cursorMonitor
            cursorMonitor = nil
            return m
        }
        curMon?.stop()
        #endif
        lock.withLock { filePipe }?.close()
        displayRequests.continuation.finish()
        enc?.invalidate()
        ctrl?.close()
        vid?.close()
        aud?.close()
        tunnel.close()
        for t in runningTasks { t.cancel() }
        let worker = lock.withLock { displayWorker }
        worker?.cancel()
        await worker?.value
        let isLastSession = onFinished(id)
        if isLastSession {
            await config.frameSource.stop()
            #if os(macOS)
            if !hostStopping, wasAuthenticated, config.lockScreenOnDisconnect, config.frameSource is ScreenCaptureEngine {
                try? await Task.sleep(nanoseconds: 200_000_000)
                // Re-check right before locking in case the user reconnected immediately.
                if onFinished(id) {
                    ScreenCaptureEngine.lockScreen()
                }
            }
            #endif
        }
    }

    private func trackTask(_ task: Task<Void, Never>) {
        lock.lock()
        if stopped {
            lock.unlock()
            task.cancel()
            return
        }
        tasks.append(task)
        lock.unlock()
    }

    private func handleIncomingStream(_ rawConn: NWConnection) async {
        do {
            let (kind, channel) = try await tunnel.acceptStream(
                rawConn,
                maxFrameBytes: SwiftDeskProtocol.maxVideoFrameBytes
            )
            switch kind {
            case .control:
                await runControlStream(channel)
            case .video:
                await attachVideoStream(channel)
            case .audio:
                await attachAudioStream(channel)
            case .bulk:
                let pipe = lock.withLock { () -> FilePipe? in
                    guard !stopped, isAuthenticated, negotiated.fileTransferAccepted == true,
                          filePipe == nil, let files = config.files else { return nil }
                    let pipe = FilePipe(files, channel: channel) { try await channel.sendFrame($0) }
                    filePipe = pipe
                    return pipe
                }
                guard let pipe else { channel.close(); return }
                // The control stream may overtake the bulk stream. Confirm attachment
                // before the viewer can dispatch the first remote copy shortcut.
                do { try await channel.writeRaw(Data([StreamKind.bulk.rawValue])) }
                catch { pipe.close(); return }
                await pipe.read()
            }
        } catch {
            // Stream closed or failed before classification.
        }
    }

    private func runControlStream(_ channel: QUICStreamChannel) async {
        lock.withLock { controlChannel = channel }

        do {
            // Step 1: Expect ClientHello
            guard case let .clientHello(hello) = try await channel.receiveControl() else {
                try? await channel.sendControl(.serverAuthResult(ServerAuthResult(accepted: false, errorMessage: "Expected ClientHello.")))
                await stop()
                return
            }

            let requiresPassword = !(config.password ?? "").isEmpty
            let challenge = try AuthHandshake.makeServerChallenge(
                hostIdentity: config.identity,
                hostName: config.hostName,
                clientHello: hello,
                requiresPassword: requiresPassword,
                channelBinding: tunnel.channelBinding
            )
            try await channel.sendControl(.serverChallenge(challenge))

            // Step 2: Expect ClientAuthResponse
            guard case let .clientAuthResponse(authResp) = try await channel.receiveControl() else {
                try? await channel.sendControl(.serverAuthResult(ServerAuthResult(accepted: false, errorMessage: "Expected ClientAuthResponse.")))
                await stop()
                return
            }

            do {
                try AuthHandshake.verifyClientResponse(
                    authResp,
                    clientHello: hello,
                    challenge: challenge,
                    expectedPassword: config.password,
                    trustedClientPublicKeys: config.trustedClientPublicKeys,
                    channelBinding: tunnel.channelBinding
                )
            } catch {
                try? await channel.sendControl(.serverAuthResult(ServerAuthResult(accepted: false, errorMessage: error.localizedDescription)))
                await stop()
                return
            }

            let displays = await config.frameSource.availableDisplays()
            var negotiatedPrefs = hello.preferences
            negotiatedPrefs.fileTransferAccepted = config.files != nil && negotiatedPrefs.fileTransferRequested == true
            lock.withLock {
                self.negotiated = negotiatedPrefs
                self.isAuthenticated = true
            }

            try await channel.sendControl(.serverAuthResult(
                ServerAuthResult(
                    accepted: true,
                    errorMessage: nil,
                    displays: displays,
                    negotiated: negotiatedPrefs
                )
            ))

            #if os(macOS)
            if config.frameSource is ScreenCaptureEngine {
                let monitor = CursorMonitor()
                lock.withLock { self.cursorMonitor = monitor }
                monitor.start { [weak self] shape in
                    guard let self else { return }
                    let task = Task<Void, Never> {
                        try? await channel.sendControl(.cursorShape(shape))
                    }
                    self.trackTask(task)
                }
            }
            #endif

            // Step 3: Control loop
            while !Task.isCancelled {
                let message = try await channel.receiveControl()
                try await handleControlMessage(message, on: channel)
            }
        } catch {
            await stop()
        }
    }

    private func handleControlMessage(_ message: ControlMessage, on channel: QUICStreamChannel) async throws {
        switch message {
        case .pong(let timestamp):
            rate.pong(timestamp)
        case .ping(let ts):
            let task = Task<Void, Never> {
                try? await channel.sendControl(.pong(timestampMicros: ts))
            }
            trackTask(task)

        case .input(let event):
            if case .keyDown(8, let modifiers, _) = event, modifiers == .command,
               let copy = config.files?.copiedFiles, let pipe = lock.withLock({ filePipe }) {
                let result = await copy()
                Task {
                    let urls = await result.value
                    if !urls.isEmpty { try? await pipe.transfer.upload(urls) }
                }
            }
            config.onInputEvent?(event)

        case .clipboard(let payload):
            config.onClipboard?(payload)

        case .requestKeyframe:
            let enc = lock.withLock { videoEncoder }
            enc?.requestKeyframe()
            config.frameSource.reemitLastFrame()

        case .updateBitrate(let bps):
            let enc = lock.withLock { videoEncoder }
            enc?.updateBitrate(bps)
            config.frameSource.reemitLastFrame()

        case .updateFPS(let fps):
            displayRequests.continuation.yield(.updateFPS(fps: rate.setFPS(fps)))

        case .viewportResize, .selectDisplay:
            displayRequests.continuation.yield(message)

        case .disconnect:
            await stop()

        default:
            break
        }
    }

    private func attachVideoStream(_ channel: QUICStreamChannel) async {
        let prefs: SessionPreferences? = lock.withLock {
            guard isAuthenticated else { return nil }
            videoChannel = channel
            return negotiated
        }
        guard let prefs else {
            channel.close()
            return
        }

        // Start media capture pipeline now that the video stream is ready.
        await startMediaPipeline(preferences: prefs)

        // Pump encoded VideoPackets out onto the QUIC video stream.
        var nextIndex: UInt64? = 0
        for await packet in videoSendQueue.stream {
            if !packet.isKeyframe && nextIndex != packet.frameIndex {
                if nextIndex != nil {
                    nextIndex = nil
                    self.lock.withLock { self.videoEncoder }?.requestKeyframe()
                    self.config.frameSource.reemitLastFrame()
                }
                continue
            }
            nextIndex = packet.frameIndex &+ 1
            do {
                let start = DispatchTime.now().uptimeNanoseconds
                try await channel.sendVideo(packet)
                rate.recordSend(since: start)
            } catch {
                break
            }
        }
        await stop()
    }

    private func attachAudioStream(_ channel: QUICStreamChannel) async {
        let authed = lock.withLock { () -> Bool in
            guard isAuthenticated else { return false }
            audioChannel = channel
            return true
        }
        guard authed else {
            channel.close()
            return
        }

        for await packet in audioSendQueue.stream {
            do {
                try await channel.sendAudio(packet)
            } catch {
                break
            }
        }
    }

    private func startMediaPipeline(preferences: SessionPreferences) async {
        let displays = await config.frameSource.availableDisplays()
        let initial = displays.first(where: { $0.isPrimary && !$0.isVirtual }) ?? displays.first
        let initialWidth = initial?.width ?? 1280
        let initialHeight = initial?.height ?? 720
        let initialScale = UInt16(((initial?.scaleFactor ?? 2.0) * 100.0).rounded())

        do {
            let fps = rate.setFPS(preferences.targetFPS)
            let encoder = try HardwareVideoEncoder(
                configuration: HardwareVideoEncoder.Configuration(
                    codec: preferences.preferredCodec,
                    width: initialWidth,
                    height: initialHeight,
                    scaleFactorPercent: initialScale,
                    fps: fps,
                    bitrateBps: preferences.initialBitrateBps
                )
            ) { [weak self] packet in
                guard let self else { return }
                if !self.videoSendQueue.enqueue(packet) {
                    self.rate.recordDrop()
                }
            }

            let aEncoder = preferences.audioEnabled ? (try? AudioToolboxEncoder()) : nil

            lock.withLock {
                self.videoEncoder = encoder
                self.audioEncoder = aEncoder
            }

            try await config.frameSource.start(
                displayID: initial?.id,
                targetFPS: fps,
                audioEnabled: preferences.audioEnabled,
                onVideoFrame: { [weak self] pixelBuffer, pts, _ in
                    guard let self else { return }
                    self.lock.lock()
                    let activeEncoder = self.videoEncoder
                    self.lock.unlock()
                    try? activeEncoder?.encode(pixelBuffer: pixelBuffer, presentationTime: pts)
                },
                onAudioPCM: { [weak self] pcm, ptsMicros in
                    guard let self else { return }
                    self.lock.lock()
                    let activeAudio = self.audioEncoder
                    self.lock.unlock()
                    if let packet = try? activeAudio?.encode(pcmFloatInterleaved: pcm, presentationTimeMicros: ptsMicros),
                       !packet.payload.isEmpty {
                        self.audioSendQueue.enqueue(packet)
                    }
                }
            )
            let requests = displayRequests
            let source = config.frameSource
            #if os(macOS)
            (source as? ScreenCaptureEngine)?.onDeferredResize = { request in
                requests.continuation.yield(.viewportResize(request))
            }
            #endif
            let worker = Task { [weak self] in
                await processDisplayRequests(requests.stream, source: source, encoder: encoder) { [weak self] message in
                    guard let channel = self?.lock.withLock({ self?.controlChannel }) else { return }
                    try await channel.sendControl(message)
                }
            }
            lock.withLock {
                if stopped { worker.cancel() } else { displayWorker = worker }
            }
            let feedback = rate
            trackTask(Task { [weak self] in
                await feedback.monitor(encoder: encoder, updateFPS: { fps in
                    requests.continuation.yield(.updateFPS(fps: fps))
                }) { [weak self] message in
                    guard let channel = self?.lock.withLock({ self?.controlChannel }) else { return }
                    try await channel.sendControl(message)
                }
            })
        } catch {
            let ctrl = lock.withLock { controlChannel }
            try? await ctrl?.sendControl(.disconnect(reason: "Host capture error: \(error.localizedDescription)"))
            await stop()
        }
    }

}

/// Process changes in order after capture starts, independently of the input reader.
private func processDisplayRequests(
    _ requests: AsyncStream<ControlMessage>, source: HostFrameSource, encoder: HardwareVideoEncoder,
    send: @Sendable (ControlMessage) async throws -> Void
) async {
    for await message in requests {
        guard !Task.isCancelled else { return }
        var ack: ViewportResizeAck?
        switch message {
        case .updateFPS(let fps):
            encoder.updateFPS(fps)
            await source.updateTargetFPS(fps)
            continue
        case .viewportResize(let request):
            ack = await source.resizeViewport(request)
        case .selectDisplay(let id):
            // A hot-unplug can race the selection. Report the actual layout even on failure.
            try? await source.selectPhysicalDisplay(id)
        default:
            continue
        }
        guard !Task.isCancelled else { return }
        try? await send(.displayList(await source.availableDisplays()))
        if let ack { try? await send(.viewportResizeAck(ack)) }
        encoder.requestKeyframe()
        source.reemitLastFrame()
    }
}

/// A bounded queue keeps recent packets. Video pumps request a keyframe after a gap.
private final class AsyncPacketSender<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<Element>.Continuation?

    let stream: AsyncStream<Element>

    init(capacity: Int) {
        var captured: AsyncStream<Element>.Continuation?
        self.stream = AsyncStream<Element>(bufferingPolicy: .bufferingNewest(max(1, capacity))) { cont in
            captured = cont
        }
        self.continuation = captured
    }

    @discardableResult
    func enqueue(_ element: Element) -> Bool {
        lock.lock()
        let cont = continuation
        lock.unlock()
        if case .dropped = cont?.yield(element) { return false }
        return true
    }

    func finish() {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.finish()
    }
}

/// Manages a single authenticated remote peer connected through a zero-knowledge `RelayEncryptedTunnel`.
/// Uses the exact same Ed25519 + channel-bound `AuthHandshake`, `HardwareVideoEncoder`, and `AudioToolboxEncoder`
/// as direct QUIC sessions, with control-priority sending so input never stalls behind video frames.
private final class ActiveRelayPeerSession: @unchecked Sendable {
    let id: UUID
    private let tunnel: RelayEncryptedTunnel
    private let config: SwiftDeskHostConfiguration
    /// Removes this session from the host registry and returns `true` iff no other session is active.
    private let onFinished: @Sendable (UUID) -> Bool

    private let lock = NSLock()
    private var videoEncoder: HardwareVideoEncoder?
    private var audioEncoder: AudioToolboxEncoder?
    #if os(macOS)
    private var cursorMonitor: CursorMonitor?
    #endif
    private var filePipe: FilePipe?
    private let rate = AdaptiveVideoRate()
    private var displayWorker: Task<Void, Never>?
    private let displayRequests = AsyncStream.makeStream(of: ControlMessage.self, bufferingPolicy: .bufferingOldest(64))
    private var negotiated = SessionPreferences()
    private var videoQueue = AsyncPacketSender<VideoPacket>(capacity: 3)
    private var audioQueue = AsyncPacketSender<AudioPacket>(capacity: 32)
    private var tasks: [Task<Void, Never>] = []
    private var isAuthenticated = false
    private var stopped = false

    init(
        id: UUID,
        tunnel: RelayEncryptedTunnel,
        config: SwiftDeskHostConfiguration,
        onFinished: @escaping @Sendable (UUID) -> Bool
    ) {
        self.id = id
        self.tunnel = tunnel
        self.config = config
        self.onFinished = onFinished
    }

    func start() {
        let task = Task<Void, Never> { [weak self] in
            await self?.runSession()
        }
        lock.withLock { tasks.append(task) }
    }

    func stop(hostStopping: Bool = false) async {
        let snapshot = lock.withLock { () -> ([Task<Void, Never>], HardwareVideoEncoder?, Bool)? in
            if stopped { return nil }
            stopped = true
            let wasAuthed = isAuthenticated
            let running = tasks
            tasks.removeAll()
            let enc = videoEncoder
            videoEncoder = nil
            audioEncoder = nil
            return (running, enc, wasAuthed)
        }
        guard let (running, enc, wasAuthenticated) = snapshot else { return }

        videoQueue.finish()
        audioQueue.finish()
        #if os(macOS)
        let curMon = lock.withLock { () -> CursorMonitor? in
            let m = cursorMonitor
            cursorMonitor = nil
            return m
        }
        curMon?.stop()
        #endif
        lock.withLock { filePipe }?.close()
        displayRequests.continuation.finish()
        enc?.invalidate()
        tunnel.close()
        for t in running { t.cancel() }
        let worker = lock.withLock { displayWorker }
        worker?.cancel()
        await worker?.value
        let isLastSession = onFinished(id)
        if isLastSession {
            await config.frameSource.stop()
            #if os(macOS)
            if !hostStopping, wasAuthenticated, config.lockScreenOnDisconnect, config.frameSource is ScreenCaptureEngine {
                try? await Task.sleep(nanoseconds: 200_000_000)
                // Re-check right before locking in case the user reconnected immediately.
                if onFinished(id) {
                    ScreenCaptureEngine.lockScreen()
                }
            }
            #endif
        }
    }

    private func sendControl(_ msg: ControlMessage) async throws {
        let data = try WireCodec.encodeControl(msg)
        try await tunnel.send(kind: .control, payload: data)
    }

    private func runSession() async {
        do {
            // Step 1: Expect ClientHello over E2EE control channel
            let (kind1, payload1) = try await tunnel.receive()
            guard kind1 == .control,
                  case let .clientHello(hello) = try WireCodec.decodeControl(payload1)
            else {
                try? await sendControl(.serverAuthResult(ServerAuthResult(accepted: false, errorMessage: "Expected ClientHello.")))
                await stop()
                return
            }

            let requiresPassword = !(config.password ?? "").isEmpty
            let challenge = try AuthHandshake.makeServerChallenge(
                hostIdentity: config.identity,
                hostName: config.hostName,
                clientHello: hello,
                requiresPassword: requiresPassword,
                channelBinding: tunnel.channelBinding
            )
            try await sendControl(.serverChallenge(challenge))

            // Step 2: Expect ClientAuthResponse
            let (kind2, payload2) = try await tunnel.receive()
            guard kind2 == .control,
                  case let .clientAuthResponse(authResp) = try WireCodec.decodeControl(payload2)
            else {
                try? await sendControl(.serverAuthResult(ServerAuthResult(accepted: false, errorMessage: "Expected ClientAuthResponse.")))
                await stop()
                return
            }

            do {
                try AuthHandshake.verifyClientResponse(
                    authResp,
                    clientHello: hello,
                    challenge: challenge,
                    expectedPassword: config.password,
                    trustedClientPublicKeys: config.trustedClientPublicKeys,
                    channelBinding: tunnel.channelBinding
                )
            } catch {
                try? await sendControl(.serverAuthResult(ServerAuthResult(accepted: false, errorMessage: error.localizedDescription)))
                await stop()
                return
            }

            let displays = await config.frameSource.availableDisplays()
            var prefs = hello.preferences
            prefs.fileTransferAccepted = config.files != nil && prefs.fileTransferRequested == true
            lock.withLock {
                self.negotiated = prefs
                self.isAuthenticated = true
                if let files = config.files, prefs.fileTransferAccepted == true {
                    filePipe = FilePipe(files) { [tunnel] in try await tunnel.send(kind: .bulk, payload: $0) }
                }
            }

            try await sendControl(.serverAuthResult(
                ServerAuthResult(
                    accepted: true,
                    errorMessage: nil,
                    displays: displays,
                    negotiated: prefs
                )
            ))

            // Step 3: Start media capture + sender pumps
            await startMediaPipeline(preferences: prefs, displays: displays)

            #if os(macOS)
            if config.frameSource is ScreenCaptureEngine {
                let monitor = CursorMonitor()
                lock.withLock { self.cursorMonitor = monitor }
                monitor.start { [weak self] shape in
                    guard let self else { return }
                    let task = Task<Void, Never> { [weak self] in
                        try? await self?.sendControl(.cursorShape(shape))
                    }
                    self.trackTask(task)
                }
            }
            #endif

            let videoPump = Task<Void, Never> { [weak self] in
                guard let self else { return }
                var nextIndex: UInt64? = 0
                for await packet in self.videoQueue.stream {
                    if !packet.isKeyframe && nextIndex != packet.frameIndex {
                        if nextIndex != nil {
                            nextIndex = nil
                            self.lock.withLock { self.videoEncoder }?.requestKeyframe()
                            self.config.frameSource.reemitLastFrame()
                        }
                        continue
                    }
                    nextIndex = packet.frameIndex &+ 1
                    let encoded = WireCodec.encodeVideo(packet)
                    do {
                        let start = DispatchTime.now().uptimeNanoseconds
                        try await self.tunnel.send(kind: .video, payload: encoded)
                        self.rate.recordSend(since: start)
                    } catch {
                        break
                    }
                }
                await self.stop()
            }
            let audioPump = Task<Void, Never> { [weak self] in
                guard let self else { return }
                for await packet in self.audioQueue.stream {
                    let encoded = WireCodec.encodeAudio(packet)
                    do {
                        try await self.tunnel.send(kind: .audio, payload: encoded)
                    } catch {
                        break
                    }
                }
            }
            lock.withLock {
                tasks.append(videoPump)
                tasks.append(audioPump)
            }

            // Step 4: Control message reader loop
            while !Task.isCancelled {
                let (kind, payload) = try await tunnel.receive()
                if kind == .bulk {
                    lock.withLock { filePipe }?.enqueue(payload)
                    continue
                }
                guard kind == .control else { continue }
                let msg = try WireCodec.decodeControl(payload)
                try await handleControlMessage(msg)
            }
        } catch {
            await stop()
        }
    }

    private func trackTask(_ task: Task<Void, Never>) {
        lock.lock()
        if stopped {
            lock.unlock()
            task.cancel()
            return
        }
        tasks.append(task)
        lock.unlock()
    }

    private func handleControlMessage(_ message: ControlMessage) async throws {
        switch message {
        case .pong(let timestamp):
            rate.pong(timestamp)
        case .ping(let ts):
            // Never block the incoming control reader loop on outbound pong writes so
            // mouse/keyboard input stays responsive even during heavy video keyframes.
            let task = Task<Void, Never> { [weak self] in
                try? await self?.sendControl(.pong(timestampMicros: ts))
            }
            trackTask(task)
        case .input(let event):
            if case .keyDown(8, let modifiers, _) = event, modifiers == .command,
               let copy = config.files?.copiedFiles, let pipe = lock.withLock({ filePipe }) {
                let result = await copy()
                Task {
                    let urls = await result.value
                    if !urls.isEmpty { try? await pipe.transfer.upload(urls) }
                }
            }
            config.onInputEvent?(event)
        case .clipboard(let payload):
            config.onClipboard?(payload)
        case .requestKeyframe:
            lock.withLock { videoEncoder }?.requestKeyframe()
            config.frameSource.reemitLastFrame()
        case .updateBitrate(let bps):
            lock.withLock { videoEncoder }?.updateBitrate(bps)
            config.frameSource.reemitLastFrame()
        case .updateFPS(let fps):
            displayRequests.continuation.yield(.updateFPS(fps: rate.setFPS(fps)))
        case .viewportResize, .selectDisplay:
            displayRequests.continuation.yield(message)

        case .disconnect:
            await stop()
        default:
            break
        }
    }

    private func startMediaPipeline(preferences: SessionPreferences, displays: [DisplayDescriptor]) async {
        let initial = displays.first(where: { $0.isPrimary && !$0.isVirtual }) ?? displays.first
        let initialWidth = initial?.width ?? 1280
        let initialHeight = initial?.height ?? 720
        let initialScale = UInt16(((initial?.scaleFactor ?? 2.0) * 100.0).rounded())

        do {
            let fps = rate.setFPS(preferences.targetFPS)
            let encoder = try HardwareVideoEncoder(
                configuration: HardwareVideoEncoder.Configuration(
                    codec: preferences.preferredCodec,
                    width: initialWidth,
                    height: initialHeight,
                    scaleFactorPercent: initialScale,
                    fps: fps,
                    bitrateBps: preferences.initialBitrateBps
                )
            ) { [weak self] packet in
                guard let self else { return }
                if !self.videoQueue.enqueue(packet) {
                    self.rate.recordDrop()
                }
            }
            let aEncoder = preferences.audioEnabled ? (try? AudioToolboxEncoder()) : nil

            lock.withLock {
                self.videoEncoder = encoder
                self.audioEncoder = aEncoder
            }

            try await config.frameSource.start(
                displayID: initial?.id,
                targetFPS: fps,
                audioEnabled: preferences.audioEnabled,
                onVideoFrame: { [weak self] pixelBuffer, pts, _ in
                    guard let self else { return }
                    try? self.lock.withLock { self.videoEncoder }?.encode(pixelBuffer: pixelBuffer, presentationTime: pts)
                },
                onAudioPCM: { [weak self] pcm, ptsMicros in
                    guard let self else { return }
                    if let packet = try? self.lock.withLock({ self.audioEncoder })?.encode(pcmFloatInterleaved: pcm, presentationTimeMicros: ptsMicros),
                       !packet.payload.isEmpty {
                        self.audioQueue.enqueue(packet)
                    }
                }
            )
            let requests = displayRequests
            let source = config.frameSource
            #if os(macOS)
            (source as? ScreenCaptureEngine)?.onDeferredResize = { request in
                requests.continuation.yield(.viewportResize(request))
            }
            #endif
            let worker = Task { [weak self] in
                await processDisplayRequests(requests.stream, source: source, encoder: encoder) { [weak self] message in
                    try await self?.sendControl(message)
                }
            }
            lock.withLock {
                if stopped { worker.cancel() } else { displayWorker = worker }
            }
            let feedback = rate
            trackTask(Task { [weak self] in
                await feedback.monitor(encoder: encoder, updateFPS: { fps in
                    requests.continuation.yield(.updateFPS(fps: fps))
                }) { [weak self] message in
                    try await self?.sendControl(message)
                }
            })
        } catch {
            try? await sendControl(.disconnect(reason: "Host capture error: \(error.localizedDescription)"))
            await stop()
        }
    }
}

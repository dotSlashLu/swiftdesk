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
    #if DEBUG
    var onVideoEncoderCreated: (@Sendable (HardwareVideoEncoder) -> Void)? = nil
    #endif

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
            self?.handleIncomingSessionTunnel(tunnel)
        }

        var registrar: RelayHostRegistrar?
        if let relayConfig = config.relay {
            let reg = RelayHostRegistrar(
                relay: relayConfig,
                identity: config.identity,
                hostName: config.hostName,
                onIncomingTunnel: { [weak self] relayTunnel in
                    self?.handleIncomingSessionTunnel(relayTunnel)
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
        let (currentListener, currentRegistrar, sessions) = lock.withLock {
            () -> (QUICServerListener?, RelayHostRegistrar?, [ActivePeerSession]) in
            let l = listener
            let r = relayRegistrar
            listener = nil
            relayRegistrar = nil
            _boundPort = nil
            let s = Array(activeSessions.values)
            activeSessions.removeAll()
            return (l, r, s)
        }

        currentRegistrar?.stop()
        currentListener?.stop()
        for session in sessions {
            await session.stop(hostStopping: true)
        }
        await config.frameSource.stop()
    }

    private func handleIncomingSessionTunnel(_ tunnel: any SessionTunnel) {
        let sessionID = UUID()
        let session = ActivePeerSession(
            id: sessionID,
            tunnel: tunnel,
            config: config
        ) { [weak self] finishedID -> Bool in
            guard let self else { return true }
            return self.lock.withLock {
                _ = self.activeSessions.removeValue(forKey: finishedID)
                return self.activeSessions.isEmpty
            }
        }
        lock.withLock {
            activeSessions[sessionID] = session
        }
        session.start()
    }
}

private enum DisplayRequest: Sendable {
    case fps(Int)
    case viewport(ViewportResizeRequest)
    case physical(UInt32)
    case screenLockChanged
}

/// Process changes in order after capture starts, independently of the input reader.
private func processDisplayRequests(
    _ requests: AsyncStream<DisplayRequest>, source: HostFrameSource, encoder: HardwareVideoEncoder,
    send: @Sendable (ControlMessage) async throws -> Void
) async {
    for await message in requests {
        guard !Task.isCancelled else { return }
        var ack: ViewportResizeAck?
        switch message {
        case .fps(let fps):
            encoder.updateFPS(fps)
            await source.updateTargetFPS(fps)
            continue
        case .viewport(let request):
            ack = await source.resizeViewport(request)
        case .physical(let id):
            // A hot-unplug can race the selection. Report the actual layout even on failure.
            try? await source.selectPhysicalDisplay(id)
        case .screenLockChanged:
            #if os(macOS)
            await (source as? ScreenCaptureEngine)?.showLockScreenDisplayIfNeeded()
            #endif
        }
        guard !Task.isCancelled else { return }
        try? await send(.displayList(await source.availableDisplays()))
        if case .screenLockChanged = message {
            // Re-emit a frame so clients waiting on the new display revision aren't stalled on a static lock screen.
            source.reemitLastFrame()
        }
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

/// Manages a single authenticated remote peer connected over any multiplexed `SessionTunnel`
/// (direct QUIC TLS 1.3 or zero-knowledge E2EE Relay).
/// Uses channel-bound Ed25519 `AuthHandshake`, `HardwareVideoEncoder`, `AudioToolboxEncoder`,
/// and priority-scheduled multiplexing (`control > audio > video > bulk`).
private final class ActivePeerSession: @unchecked Sendable {
    let id: UUID
    private let tunnel: any SessionTunnel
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
    private let displayRequests = AsyncStream.makeStream(of: DisplayRequest.self, bufferingPolicy: .bufferingOldest(64))
    private var negotiated = SessionPreferences()
    private var videoQueue = AsyncPacketSender<VideoPacket>(capacity: 3)
    private var audioQueue = AsyncPacketSender<AudioPacket>(capacity: 32)
    private var tasks: [Task<Void, Never>] = []
    private var isAuthenticated = false
    private var stopped = false
    private var hostStopping = false
    private var stopTask: Task<Void, Never>?

    init(
        id: UUID,
        tunnel: any SessionTunnel,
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
        let task = lock.withLock { () -> Task<Void, Never>? in
            if hostStopping { self.hostStopping = true }
            if stopped { return stopTask }
            stopped = true
            let wasAuthed = isAuthenticated
            let running = tasks
            tasks.removeAll()
            let enc = videoEncoder
            videoEncoder = nil
            audioEncoder = nil
            // Run teardown in an uncancelled task so cancelling `running` never aborts
            // display restoration or screen-lock delays when stop() is called from a session task.
            let cleanup = Task<Void, Never> { [self] in
                defer { lock.withLock { self.stopTask = nil } }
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
                    if !lock.withLock({ self.hostStopping }), wasAuthed, config.lockScreenOnDisconnect,
                       config.frameSource is ScreenCaptureEngine {
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        // Re-check right before locking in case the user reconnected immediately.
                        if !lock.withLock({ self.hostStopping }), onFinished(id) {
                            ScreenCaptureEngine.lockScreen()
                        }
                    }
                    #endif
                }
            }
            stopTask = cleanup
            return cleanup
        }
        await task?.value
    }

    /// Best-effort disconnect notice bounded by `timeout` so a wedged tunnel cannot block `stop()`.
    /// `tunnel.send` ignores Task cancellation until `tunnel.close()`, so avoid `withTaskGroup`
    /// (which waits for all child tasks to exit before returning).
    private func sendDisconnectBriefly(_ reason: String, timeout: Duration = .seconds(1)) async {
        final class OnceResume: @unchecked Sendable {
            private let lock = NSLock()
            private var cont: CheckedContinuation<Void, Never>?
            init(_ cont: CheckedContinuation<Void, Never>) { self.cont = cont }
            func resume() {
                let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                    defer { cont = nil }
                    return cont
                }
                c?.resume()
            }
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let once = OnceResume(cont)
            let timer = Task<Void, Never> {
                try? await Task.sleep(for: timeout)
                once.resume()
            }
            Task<Void, Never> { [weak self] in
                try? await self?.sendControl(.disconnect(reason: reason))
                timer.cancel()
                once.resume()
            }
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
            prefs.inputAllowed = config.onInputEvent != nil
            #if os(macOS)
            if config.frameSource is ScreenCaptureEngine {
                prefs.inputAllowed = config.onInputEvent != nil && InputInjector.hasPostEventPermission()
            }
            #endif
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
            guard !lock.withLock({ stopped }) else { return }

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
            guard lock.withLock({ negotiated.inputAllowed == true }) else { return }
            let allowFileCopy: Bool
            #if os(macOS)
            allowFileCopy = !(config.frameSource is ScreenCaptureEngine && ScreenCaptureEngine.isScreenLocked())
            #else
            allowFileCopy = true
            #endif
            if allowFileCopy, case .keyDown(8, let modifiers, _) = event, modifiers == .command,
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
            displayRequests.continuation.yield(.fps(rate.setFPS(fps)))
        case .viewportResize(let request):
            displayRequests.continuation.yield(.viewport(request))
        case .selectDisplay(let id):
            displayRequests.continuation.yield(.physical(id))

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
            #if DEBUG
            config.onVideoEncoderCreated?(encoder)
            #endif
            let aEncoder = preferences.audioEnabled ? (try? AudioToolboxEncoder()) : nil

            let alreadyStopped = lock.withLock { () -> Bool in
                if stopped { return true }
                self.videoEncoder = encoder
                self.audioEncoder = aEncoder
                return false
            }
            if alreadyStopped {
                encoder.invalidate()
                return
            }

            try await config.frameSource.start(
                displayID: initial?.id,
                targetFPS: fps,
                audioEnabled: preferences.audioEnabled,
                onVideoFrame: { [weak self, weak encoder] pixelBuffer, pts, _ in
                    encoder?.submit(pixelBuffer: pixelBuffer, presentationTime: pts) { [weak self] error in
                        Task { [weak self] in
                            guard let self else { return }
                            await self.sendDisconnectBriefly("Host video error: \(error.localizedDescription)")
                            await self.stop()
                        }
                    }
                },
                onAudioPCM: { [weak self] pcm, ptsMicros in
                    guard let self else { return }
                    if let packet = try? self.lock.withLock({ self.audioEncoder })?.encode(pcmFloatInterleaved: pcm, presentationTimeMicros: ptsMicros),
                       !packet.payload.isEmpty {
                        self.audioQueue.enqueue(packet)
                    }
                }
            )
            if lock.withLock({ stopped }) {
                encoder.invalidate()
                if onFinished(id) {
                    // Run in an uncancelled task since `runSession` was already cancelled by `stop()`.
                    await Task<Void, Never> { await config.frameSource.stop() }.value
                }
                return
            }
            let requests = displayRequests
            let source = config.frameSource
            #if os(macOS)
            if let capture = source as? ScreenCaptureEngine {
                capture.onDeferredResize = { request in
                    requests.continuation.yield(.viewport(request))
                }
                trackTask(Task {
                    var reportedLocked = displays.contains { $0.showsLockScreen == true }
                    while !Task.isCancelled {
                        let locked = ScreenCaptureEngine.isScreenLocked()
                        if locked != reportedLocked {
                            switch requests.continuation.yield(.screenLockChanged) {
                            case .enqueued: reportedLocked = locked
                            case .dropped: break
                            case .terminated: return
                            @unknown default: return
                            }
                        }
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                })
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
                    requests.continuation.yield(.fps(fps))
                }) { [weak self] message in
                    if encoder.isStalled {
                        if let self {
                            await self.sendDisconnectBriefly("Host video error: \(VideoCodecError.encodingTimedOut.localizedDescription)")
                            await self.stop()
                        }
                        throw VideoCodecError.encodingTimedOut
                    }
                    try await self?.sendControl(message)
                }
            })
        } catch {
            if !lock.withLock({ stopped }) {
                await sendDisconnectBriefly("Host capture error: \(error.localizedDescription)")
            }
            await stop()
        }
    }
}

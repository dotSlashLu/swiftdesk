// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CoreMedia
import CoreVideo
import Foundation
import Network
import OSLog
import SwiftDeskCore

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
    public var runtime: any HostRuntime
    public var policy: HostPolicy
    public var onInputEvent: (@Sendable (RemoteInputEvent) -> Void)?
    public var onClipboard: (@Sendable (ClipboardPayload) -> Void)?
    public var onActiveSessionsChanged: (@Sendable ([HostSessionSummary]) -> Void)?
    #if DEBUG
    public var onVideoEncoderCreated: (@Sendable (HardwareVideoEncoder) -> Void)? = nil
    #endif

    public var frameSource: HostFrameSource { runtime.frameSource }

    /// Primary initializer injecting an explicit `HostRuntime` and `HostPolicy`.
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
        runtime: any HostRuntime,
        policy: HostPolicy? = nil,
        onInputEvent: (@Sendable (RemoteInputEvent) -> Void)? = nil,
        onClipboard: (@Sendable (ClipboardPayload) -> Void)? = nil,
        onActiveSessionsChanged: (@Sendable ([HostSessionSummary]) -> Void)? = nil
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
        self.runtime = runtime
        var resolvedPolicy = policy ?? HostPolicy(
            allowAudio: true,
            allowInput: true,
            allowAdaptiveDisplay: true,
            allowDisplaySwitching: true,
            allowClipboard: true,
            allowFileTransfer: files != nil,
            lockScreenOnDisconnect: lockScreenOnDisconnect
        )
        if lockScreenOnDisconnect {
            resolvedPolicy.lockScreenOnDisconnect = true
        }
        self.policy = resolvedPolicy
        self.onInputEvent = onInputEvent
        self.onClipboard = onClipboard
        self.onActiveSessionsChanged = onActiveSessionsChanged
    }

    /// Backward-compatible initializer accepting a `HostFrameSource` directly.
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
        let adapter = FrameSourceHostRuntime(
            frameSource: frameSource,
            edition: .synthetic,
            capabilities: HostCapabilities(
                edition: .synthetic,
                screenCapture: true,
                systemAudio: true,
                remoteInput: onInputEvent != nil,
                adaptiveDisplay: true,
                hiDPI: true,
                displaySwitching: true,
                clipboard: onClipboard != nil,
                fileTransfer: files != nil,
                lockScreenOnDisconnect: false,
                physicalDisplayManagement: false,
                cursorShapeSync: false
            ),
            onInputEvent: onInputEvent,
            onClipboard: onClipboard
        )
        self.init(
            files: files,
            identity: identity,
            hostName: hostName,
            port: port,
            password: password,
            trustedClientPublicKeys: trustedClientPublicKeys,
            advertiseBonjour: advertiseBonjour,
            lockScreenOnDisconnect: lockScreenOnDisconnect,
            relay: relay,
            onRelayStatusChange: onRelayStatusChange,
            runtime: adapter,
            policy: HostPolicy(
                allowAudio: true,
                allowInput: onInputEvent != nil,
                allowAdaptiveDisplay: true,
                allowDisplaySwitching: true,
                allowClipboard: onClipboard != nil,
                allowFileTransfer: files != nil,
                lockScreenOnDisconnect: lockScreenOnDisconnect
            ),
            onInputEvent: onInputEvent,
            onClipboard: onClipboard
        )
    }
}

/// Hosts remote desktop sessions over multiplexed QUIC with Ed25519 authentication,
/// VideoToolbox hardware encoding, AudioToolbox AAC-ELD audio, and capability-negotiated
/// runtime behavior.
public final class SwiftDeskHost: @unchecked Sendable {
    public let config: SwiftDeskHostConfiguration
    private let lock = NSLock()
    private var listener: QUICServerListener?
    private var relayRegistrar: RelayHostRegistrar?
    private var activeSessions: [UUID: ActivePeerSession] = [:]
    // A disconnected peer may still be restoring the desktop when the app quits.
    private var drainingSessions: [UUID: ActivePeerSession] = [:]
    private var sessionSummaries: [UUID: HostSessionSummary] = [:]
    // A pending handshake is not a viewer. Only a new authenticated viewer
    // or stopping the host can supersede a pending disconnect lock.
    private var lastViewerDisconnect: UUID?
    private var _boundPort: UInt16?
    private var acceptingSessions = false

    public var boundPort: UInt16? {
        lock.withLock { _boundPort }
    }

    public var activeSessionCount: Int {
        lock.withLock { sessionSummaries.count }
    }

    public func currentSessions() -> [HostSessionSummary] {
        lock.withLock {
            Array(sessionSummaries.values).sorted { $0.connectedAt < $1.connectedAt }
        }
    }

    public init(configuration: SwiftDeskHostConfiguration) {
        self.config = configuration
    }

    @discardableResult
    public func start() async throws -> UInt16 {
        let tlsIdentity = try EphemeralTLSIdentity.generate(commonName: config.hostName)
        let bonjourName = config.advertiseBonjour ? config.hostName : nil
        let txt = [
            "device_id": config.identity.deviceID,
            "proto": "\(SwiftDeskProtocol.version)",
            "edition": config.runtime.edition.rawValue,
        ]

        let serverListener = try QUICServerListener(
            port: config.port,
            bonjourName: bonjourName,
            bonjourTXT: txt,
            tlsIdentity: tlsIdentity
        )

        lock.withLock { acceptingSessions = true }
        let port: UInt16
        do {
            port = try await serverListener.start { [weak self] tunnel in
                self?.handleIncomingSessionTunnel(tunnel)
            }
        } catch {
            lock.withLock { acceptingSessions = false }
            serverListener.stop()
            throw error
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

    public func disconnectSession(_ id: UUID, reason: String = "Disconnected by host") async {
        let session = lock.withLock { activeSessions[id] }
        await session?.disconnectByHost(reason: reason)
    }

    public func disconnectAllSessions(reason: String = "Disconnected by host") async {
        let sessions = lock.withLock { Array(activeSessions.values) }
        for session in sessions {
            await session.disconnectByHost(reason: reason)
        }
    }

    /// Close admission atomically with the idle check. An in-flight handshake
    /// or a viewer still cleaning up keeps the existing listener until the next poll.
    public func reserveIdleShutdownForHandoff() -> Bool {
        lock.withLock {
            guard acceptingSessions, activeSessions.isEmpty, drainingSessions.isEmpty else { return false }
            acceptingSessions = false
            return true
        }
    }

    public func stop() async {
        let (currentListener, currentRegistrar, sessions) = lock.withLock {
            () -> (QUICServerListener?, RelayHostRegistrar?, [ActivePeerSession]) in
            let l = listener
            let r = relayRegistrar
            acceptingSessions = false
            lastViewerDisconnect = nil
            listener = nil
            relayRegistrar = nil
            _boundPort = nil
            let s = Array(activeSessions.values) + Array(drainingSessions.values)
            activeSessions.removeAll()
            drainingSessions.removeAll()
            sessionSummaries.removeAll()
            return (l, r, s)
        }

        config.onActiveSessionsChanged?([])
        currentRegistrar?.stop()
        currentListener?.stop()
        for session in sessions {
            await session.stop(hostStopping: true)
        }
        config.runtime.setDeferredResizeHandler(nil)
        await config.runtime.frameSource.stop()
    }

    private func handleIncomingSessionTunnel(_ tunnel: any SessionTunnel) {
        let sessionID = UUID()
        let session = ActivePeerSession(
            id: sessionID,
            tunnel: tunnel,
            config: config,
            isLastViewerDisconnect: { [weak self] id in
                guard let self else { return false }
                return self.lock.withLock { self.acceptingSessions && self.lastViewerDisconnect == id }
            },
            onCleanupComplete: { [weak self] id in
                guard let self else { return }
                self.lock.withLock { self.drainingSessions[id] = nil }
            },
            onAuthenticated: { [weak self] summary in
                guard let self else { return }
                let snapshot = self.lock.withLock { () -> [HostSessionSummary] in
                    guard self.acceptingSessions, self.activeSessions[summary.id] != nil else { return [] }
                    self.lastViewerDisconnect = nil
                    self.sessionSummaries[summary.id] = summary
                    return Array(self.sessionSummaries.values).sorted { $0.connectedAt < $1.connectedAt }
                }
                self.config.onActiveSessionsChanged?(snapshot)
            }
        ) { [weak self] finishedID -> Bool in
            guard let self else { return false }
            let (lastViewer, snapshot, hadSummary) = self.lock.withLock { () -> (Bool, [HostSessionSummary], Bool) in
                if let session = self.activeSessions.removeValue(forKey: finishedID) {
                    self.drainingSessions[finishedID] = session
                }
                let removed = self.sessionSummaries.removeValue(forKey: finishedID) != nil
                let list = Array(self.sessionSummaries.values).sorted { $0.connectedAt < $1.connectedAt }
                let lastViewer = self.acceptingSessions && removed && list.isEmpty
                if lastViewer { self.lastViewerDisconnect = finishedID }
                return (lastViewer, list, removed)
            }
            if hadSummary {
                self.config.onActiveSessionsChanged?(snapshot)
            }
            return lastViewer
        }
        let accepted = lock.withLock {
            guard acceptingSessions else { return false }
            activeSessions[sessionID] = session
            return true
        }
        if accepted { session.start() } else { tunnel.close() }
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
    _ requests: AsyncStream<DisplayRequest>,
    runtime: any HostRuntime,
    capabilities: HostCapabilities,
    encoder: HardwareVideoEncoder,
    send: @Sendable (ControlMessage) async throws -> Void
) async {
    let source = runtime.frameSource
    for await message in requests {
        guard !Task.isCancelled else { return }
        var ack: ViewportResizeAck?
        switch message {
        case .fps(let fps):
            encoder.updateFPS(fps)
            await source.updateTargetFPS(fps)
            continue
        case .viewport(let request):
            if capabilities.adaptiveDisplay {
                ack = await source.resizeViewport(request)
            } else {
                ack = ViewportResizeAck(
                    requestID: request.requestID,
                    accepted: false,
                    actualWidth: 0,
                    actualHeight: 0,
                    actualScaleFactor: request.scaleFactor,
                    errorMessage: "Adaptive virtual displays are not supported by this host."
                )
            }
        case .physical(let id):
            if capabilities.displaySwitching {
                // A hot-unplug can race the selection. Report the actual layout even on failure.
                try? await source.selectPhysicalDisplay(id)
            }
        case .screenLockChanged:
            await runtime.handleScreenLockChanged()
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
private final class ActivePeerSession: @unchecked Sendable {
    let id: UUID
    private let tunnel: any SessionTunnel
    private let config: SwiftDeskHostConfiguration
    private let onCleanupComplete: @Sendable (UUID) -> Void
    private let onAuthenticated: @Sendable (HostSessionSummary) -> Void
    private let isLastViewerDisconnect: @Sendable (UUID) -> Bool
    /// Called once to remove the session. Only the final authenticated viewer owns teardown.
    private let onFinished: @Sendable (UUID) -> Bool

    private let lock = NSLock()
    private var videoEncoder: HardwareVideoEncoder?
    private var audioEncoder: AudioToolboxEncoder?
    private var stopCursorMonitor: (@Sendable () -> Void)?
    private var filePipe: FilePipe?
    private let rate = AdaptiveVideoRate()
    private var displayWorker: Task<Void, Never>?
    private let displayRequests = AsyncStream.makeStream(of: DisplayRequest.self, bufferingPolicy: .bufferingOldest(64))
    private var negotiated = SessionPreferences()
    private var effectiveCapabilities = HostCapabilities.basicDefault
    private var videoQueue = AsyncPacketSender<VideoPacket>(capacity: 3)
    private var audioQueue = AsyncPacketSender<AudioPacket>(capacity: 32)
    private var tasks: [Task<Void, Never>] = []
    private var stopped = false
    private var hostStopping = false
    private var stopTask: Task<Void, Never>?

    init(
        id: UUID,
        tunnel: any SessionTunnel,
        config: SwiftDeskHostConfiguration,
        isLastViewerDisconnect: @escaping @Sendable (UUID) -> Bool,
        onCleanupComplete: @escaping @Sendable (UUID) -> Void,
        onAuthenticated: @escaping @Sendable (HostSessionSummary) -> Void,
        onFinished: @escaping @Sendable (UUID) -> Bool
    ) {
        self.id = id
        self.tunnel = tunnel
        self.config = config
        self.isLastViewerDisconnect = isLastViewerDisconnect
        self.onCleanupComplete = onCleanupComplete
        self.onAuthenticated = onAuthenticated
        self.onFinished = onFinished
    }

    func start() {
        let task = Task<Void, Never> { [weak self] in
            await self?.runSession()
        }
        lock.withLock { tasks.append(task) }
    }

    func disconnectByHost(reason: String) async {
        await sendDisconnectBriefly(reason)
        await stop()
    }

    func stop(hostStopping: Bool = false) async {
        let task = lock.withLock { () -> Task<Void, Never>? in
            if hostStopping { self.hostStopping = true }
            if stopped { return stopTask }
            stopped = true
            let caps = effectiveCapabilities
            let running = tasks
            tasks.removeAll()
            let enc = videoEncoder
            videoEncoder = nil
            audioEncoder = nil
            let cleanup = Task<Void, Never> { [self] in
                defer {
                    onCleanupComplete(id)
                    lock.withLock { self.stopTask = nil }
                }
                videoQueue.finish()
                audioQueue.finish()
                let stopCursor = lock.withLock { () -> (@Sendable () -> Void)? in
                    let fn = stopCursorMonitor
                    stopCursorMonitor = nil
                    return fn
                }
                stopCursor?()
                lock.withLock { filePipe }?.close()
                displayRequests.continuation.finish()
                enc?.invalidate()
                tunnel.close()
                for t in running { t.cancel() }
                let worker = lock.withLock { displayWorker }
                worker?.cancel()
                await worker?.value
                if onFinished(id) {
                    config.runtime.setDeferredResizeHandler(nil)
                    await config.runtime.frameSource.stop()
                    if caps.lockScreenOnDisconnect {
                        await self.lockAfterDisplayRestore()
                    } else if config.policy.lockScreenOnDisconnect {
                        Self.logger.error("Disconnect lock requested but unavailable on this host")
                    }
                }
            }
            stopTask = cleanup
            return cleanup
        }
        await task?.value
    }

    private static let logger = Logger(subsystem: "ScreenSwoop", category: "DisconnectLock")

    // Display reconfiguration can outlive SCStream.stopCapture and virtual
    // display destruction. A request alone does not confirm a locked desktop.
    @MainActor
    private func lockAfterDisplayRestore() async {
        let runtime = config.runtime
        do {
            try await Task.sleep(for: .milliseconds(350))
            for attempt in 1...3 {
                guard isLastViewerDisconnect(id) else { return }
                if !runtime.isScreenLocked() {
                    Self.logger.notice("Requesting disconnect lock, attempt \(attempt)")
                    runtime.lockScreenOnDisconnect()
                }
                for _ in 0..<4 {
                    try await Task.sleep(for: .milliseconds(150))
                    guard isLastViewerDisconnect(id) else { return }
                    if runtime.isScreenLocked() {
                        Self.logger.notice("Disconnect lock confirmed")
                        return
                    }
                }
            }
            Self.logger.error("Desktop lock not confirmed after three attempts")
        } catch { return }
    }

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

            let displays = await config.runtime.frameSource.availableDisplays()
            let runtimeCaps = config.runtime.currentCapabilities()
            let hasClipboardHandler = config.onClipboard != nil || runtimeCaps.clipboard
            let effective = runtimeCaps.negotiated(
                policy: config.policy,
                clientRequested: hello.preferences,
                hasFileHandlers: config.files != nil,
                hasClipboardHandler: hasClipboardHandler
            )

            var prefs = hello.preferences
            prefs.audioEnabled = effective.systemAudio
            prefs.clipboardEnabled = effective.clipboard
            prefs.fileTransferAccepted = effective.fileTransfer
            prefs.inputAllowed = effective.remoteInput
            prefs.adaptiveDisplay = effective.adaptiveDisplay
            prefs.hiDPIAllowed = effective.hiDPI
            prefs.displaySwitchingAllowed = effective.displaySwitching
            prefs.hostCapabilities = effective

            lock.withLock {
                self.negotiated = prefs
                self.effectiveCapabilities = effective
                if let files = config.files, effective.fileTransfer {
                    filePipe = FilePipe(files) { [tunnel] in try await tunnel.send(kind: .bulk, payload: $0) }
                }
            }

            onAuthenticated(HostSessionSummary(
                id: id,
                clientDeviceID: hello.clientDeviceID,
                clientName: hello.clientName,
                capabilities: effective
            ))

            try await sendControl(.serverAuthResult(
                ServerAuthResult(
                    accepted: true,
                    errorMessage: nil,
                    displays: displays,
                    negotiated: prefs,
                    hostCapabilities: effective
                )
            ))

            // Step 3: Start media capture + sender pumps
            await startMediaPipeline(preferences: prefs, capabilities: effective, displays: displays)
            guard !lock.withLock({ stopped }) else { return }

            if effective.cursorShapeSync {
                let stopCursor = config.runtime.startCursorMonitoring { [weak self] shape in
                    guard let self else { return }
                    let task = Task<Void, Never> { [weak self] in
                        try? await self?.sendControl(.cursorShape(shape))
                    }
                    self.trackTask(task)
                }
                lock.withLock { self.stopCursorMonitor = stopCursor }
            }

            let videoPump = Task<Void, Never> { [weak self] in
                guard let self else { return }
                var nextIndex: UInt64? = 0
                for await packet in self.videoQueue.stream {
                    if !packet.isKeyframe && nextIndex != packet.frameIndex {
                        if nextIndex != nil {
                            nextIndex = nil
                            self.lock.withLock { self.videoEncoder }?.requestKeyframe()
                            self.config.runtime.frameSource.reemitLastFrame()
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
                    if lock.withLock({ effectiveCapabilities.fileTransfer }) {
                        lock.withLock { filePipe }?.enqueue(payload)
                    }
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
        let caps = lock.withLock { effectiveCapabilities }
        switch message {
        case .pong(let timestamp):
            rate.pong(timestamp)
        case .ping(let ts):
            let task = Task<Void, Never> { [weak self] in
                try? await self?.sendControl(.pong(timestampMicros: ts))
            }
            trackTask(task)
        case .input(let event):
            // Server-side authoritative enforcement: read-only / Basic hosts strictly drop all input.
            guard caps.remoteInput else { return }
            let allowFileCopy = caps.fileTransfer && !config.runtime.isScreenLocked()
            if allowFileCopy, case .keyDown(8, let modifiers, _) = event, modifiers == .command,
               let copy = config.files?.copiedFiles, let pipe = lock.withLock({ filePipe }) {
                let result = await copy()
                Task {
                    let urls = await result.value
                    if !urls.isEmpty { try? await pipe.transfer.upload(urls) }
                }
            }
            if let overrideHandler = config.onInputEvent {
                overrideHandler(event)
            } else {
                config.runtime.injectInput(event)
            }
        case .clipboard(let payload):
            // Server-side authoritative enforcement: unauthorized clipboard writes are strictly rejected.
            guard caps.clipboard else { return }
            if let overrideHandler = config.onClipboard {
                overrideHandler(payload)
            } else {
                config.runtime.applyRemoteClipboard(payload)
            }
        case .requestKeyframe:
            lock.withLock { videoEncoder }?.requestKeyframe()
            config.runtime.frameSource.reemitLastFrame()
        case .updateBitrate(let bps):
            lock.withLock { videoEncoder }?.updateBitrate(bps)
            config.runtime.frameSource.reemitLastFrame()
        case .updateFPS(let fps):
            displayRequests.continuation.yield(.fps(rate.setFPS(fps)))
        case .viewportResize(let request):
            if caps.adaptiveDisplay {
                displayRequests.continuation.yield(.viewport(request))
            } else {
                // Immediately and explicitly reject unsupported adaptive display resize requests.
                let rejected = ViewportResizeAck(
                    requestID: request.requestID,
                    accepted: false,
                    actualWidth: 0,
                    actualHeight: 0,
                    actualScaleFactor: request.scaleFactor,
                    errorMessage: "Adaptive virtual displays are not supported by this host."
                )
                let task = Task<Void, Never> { [weak self] in
                    try? await self?.sendControl(.viewportResizeAck(rejected))
                }
                trackTask(task)
            }
        case .selectDisplay(let id):
            guard caps.displaySwitching else { return }
            displayRequests.continuation.yield(.physical(id))
        case .disconnect:
            await stop()
        default:
            break
        }
    }

    private func startMediaPipeline(
        preferences: SessionPreferences,
        capabilities: HostCapabilities,
        displays: [DisplayDescriptor]
    ) async {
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
            let audioActive = preferences.audioEnabled && capabilities.systemAudio
            let aEncoder = audioActive ? (try? AudioToolboxEncoder()) : nil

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

            try await config.runtime.frameSource.start(
                displayID: initial?.id,
                targetFPS: fps,
                audioEnabled: audioActive,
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
                // A suspended ScreenCaptureKit start must not block host shutdown.
                // Stop a late stream independently of the cancelled session task.
                if lock.withLock({ hostStopping }) || isLastViewerDisconnect(id) {
                    await Task<Void, Never> { await config.runtime.frameSource.stop() }.value
                }
                return
            }
            let requests = displayRequests
            let runtime = config.runtime
            runtime.setDeferredResizeHandler { request in
                requests.continuation.yield(.viewport(request))
            }
            if capabilities.edition == .full {
                trackTask(Task {
                    var reportedLocked = displays.contains { $0.showsLockScreen == true }
                    while !Task.isCancelled {
                        let locked = runtime.isScreenLocked()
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
            let worker = Task { [weak self] in
                await processDisplayRequests(
                    requests.stream,
                    runtime: runtime,
                    capabilities: capabilities,
                    encoder: encoder
                ) { [weak self] message in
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

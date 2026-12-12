import Combine
import CoreGraphics
import OSLog
import UIKit

private let displayLogger = Logger(subsystem: "com.swiftdesk.mobile", category: "display")

struct RemoteDisplay: Decodable, Identifiable, Equatable {
    let id: Int32
    let name: String
    let width: Int
    let height: Int

    var title: String { "Display \(id + 1)" }
}

struct RemoteDisplayLayout: Equatable {
    var displays: [RemoteDisplay] = []
    var current: Int32 = 0
    var revision: UInt64 = 0
    var virtualDisplay = ""
    var locked = false
    var deferred = false

    var isFitted: Bool {
        !virtualDisplay.isEmpty && displays.contains { $0.id == current && $0.name == virtualDisplay }
    }

    var activeDisplay: RemoteDisplay? {
        displays.first { $0.id == current }
    }

    var physicalDisplays: [RemoteDisplay] {
        displays.filter { virtualDisplay.isEmpty || $0.name != virtualDisplay }
    }
}

struct RemoteFocusRect: Decodable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int

    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

struct RemoteFocus {
    let request: UInt64
    let display: Int32
    let field: CGRect?
    let caret: CGRect?
    let secure: Bool
}

struct MobileFrame {
    let image: CGImage
    let desktopSize: CGSize
    let origin: CGPoint
    let display: Int32
    let displayRevision: UInt64

    init?(_ frame: SDMobileFrame) {
        let width = Int(frame.width), height = Int(frame.height), stride = Int(frame.stride)
        guard let pixels = frame.data, width > 0, height > 0, frame.source_width > 0,
              frame.source_height > 0, stride == width * 4,
              frame.length == stride * height else { return nil }
        let bytes = Data(bytes: pixels, count: frame.length)
        guard let provider = CGDataProvider(data: bytes as CFData),
              let color = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: stride, space: color,
                                  bitmapInfo: .byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        self.image = image
        desktopSize = CGSize(width: Int(frame.source_width), height: Int(frame.source_height))
        origin = CGPoint(x: Int(frame.origin_x), y: Int(frame.origin_y))
        display = frame.display
        displayRevision = frame.display_revision
    }
}

private struct MobileEvent: Decodable {
    let type: String
    let message: String?
    let name: String?
    let input: Bool?
    let textFocus: Bool?
    let adaptiveDisplay: Bool?
    let fitAvailable: Bool?
    let transport: String?
    let secured: Bool?
    let fps: Int?
    let rttMs: Int?
    let displays: [RemoteDisplay]?
    let display: Int32?
    let displayRevision: UInt64?
    let virtualDisplay: String?
    let displayLocked: Bool?
    let displayDeferred: Bool?
    let request: UInt64?
    let field: RemoteFocusRect?
    let caret: RemoteFocusRect?
    let secure: Bool?
}

/// Maintains one frame in flight to the main thread. View updates never queue
/// a series of outdated images while UIKit is laying out the keyboard.
private final class MobileCallbacks: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: MobileFrame?
    private var scheduled = false
    let deliverEvent: @MainActor (MobileEvent) -> Void
    let deliverFrame: @MainActor (MobileFrame) -> Void

    init(event: @escaping @MainActor (MobileEvent) -> Void, frame: @escaping @MainActor (MobileFrame) -> Void) {
        deliverEvent = event
        deliverFrame = frame
    }

    func frame(_ frame: MobileFrame) {
        lock.lock()
        latest = frame
        let enqueue = !scheduled
        scheduled = true
        lock.unlock()
        guard enqueue else { return }
        DispatchQueue.main.async { [self] in
            lock.lock()
            let frame = latest
            latest = nil
            scheduled = false
            lock.unlock()
            if let frame { deliverFrame(frame) }
        }
    }
}

@MainActor
final class MobileSession: ObservableObject {
    enum Phase: Equatable {
        case idle, connecting, authenticating, verification, awaitingFrame, viewing
        case suspended, reconnecting, reconnectFailed(String)
        case failed(String)
    }

    enum DisplayChange: Equatable {
        case idle, waiting, failed(String)
    }

    enum DisplayAction: Equatable {
        case fit(CGSize), physical(RemoteDisplay?)
    }

    private struct ResumeContext {
        let address: String
        let password: String
        let clientID: String
        let server: MobileServerConfig
        let forceRelay: Bool
        var fps: Int32
        var quality: MobileImageQuality
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var name = ""
    @Published private(set) var inputAllowed = false
    @Published private(set) var supportsFocus = false
    @Published private(set) var displayLayout = RemoteDisplayLayout()
    @Published private(set) var displayChange = DisplayChange.idle
    @Published private(set) var verificationError: String?
    @Published private(set) var transport = "Direct IP"
    @Published private(set) var secured = false
    @Published private(set) var liveFPS: Int = 0
    @Published private(set) var rttMs: Int?
    private(set) var supportsAdaptiveDisplay = false
    private(set) var fitAvailable = false
    private(set) var lastDisplayAction: DisplayAction?
    private(set) var latestFrame: MobileFrame?
    let frames = PassthroughSubject<MobileFrame, Never>()
    let focus = PassthroughSubject<RemoteFocus, Never>()

    private var handle: OpaquePointer?
    private var generation = UUID()
    private var displayRequest: UInt64 = 0
    private var displayRequestStartedAt: ContinuousClock.Instant?
    private var displayTimeout: Task<Void, Never>?
    private var diagnosticLines: [String] = []
    private var resumeContext: ResumeContext?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var inBackground = false
    private var suspendedAt: Date?
    private var isResumingInPlace = false
    private var reconnectAttempt = 0
    private var reconnectRetryTask: Task<Void, Never>?
    private static let displayTimeoutDuration: Duration = .seconds(25)
    private static let maxDiagnosticLines = 120
    private static let autoReconnectWindow: TimeInterval = 30 * 60
    private static let transientRetryDelay: Duration = .milliseconds(1500)
    private static let maxAutoReconnectAttempts = 2

    var showsDesktop: Bool {
        switch phase {
        case .awaitingFrame, .viewing, .suspended, .reconnecting, .reconnectFailed:
            return true
        case .idle, .connecting, .authenticating, .verification, .failed:
            return false
        }
    }
    var canReconnect: Bool { resumeContext != nil }
    var acceptingInput: Bool { phase == .viewing && inputAllowed }
    var canTargetDisplay: Bool {
        acceptingInput && displayChange != .waiting && latestFrame?.displayRevision == displayLayout.revision
    }

    func connect(
        address: String,
        password: String,
        clientID: String,
        server: MobileServerConfig = MobileServerConfig(),
        forceRelay: Bool = false,
        fps: Int32 = 60,
        quality: MobileImageQuality = .balanced
    ) {
        close()
        diagnosticLines.removeAll()
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        name = trimmed
        let ctx = ResumeContext(
            address: trimmed,
            password: password,
            clientID: clientID,
            server: server,
            forceRelay: forceRelay,
            fps: fps,
            quality: quality
        )
        resumeContext = ctx
        recordDiagnostic(
            "connect address=\(name) customServer=\(server.isSelfHostedActive) forceRelay=\(forceRelay) fps=\(fps) quality=\(quality.title)"
        )
        phase = .connecting
        startNativeSession(with: ctx, onStartFailure: { [weak self] in
            self?.phase = .failed("Couldn’t start the connection.")
        })
    }

    func reconnectInPlace(manual: Bool = false) {
        guard let ctx = resumeContext else {
            phase = .reconnectFailed("Session timed out while SwiftDesk was in the background.")
            return
        }
        reconnectRetryTask?.cancel()
        reconnectRetryTask = nil
        generation = UUID()
        sd_mobile_close(handle)
        handle = nil
        displayTimeout?.cancel()
        displayRequest = 0
        displayRequestStartedAt = nil
        lastDisplayAction = nil
        displayChange = .idle
        displayLayout = RemoteDisplayLayout()
        inputAllowed = false
        liveFPS = 0
        rttMs = nil
        verificationError = nil
        if manual { reconnectAttempt = 0 }
        reconnectAttempt += 1
        isResumingInPlace = true
        phase = .reconnecting
        recordDiagnostic("reconnectInPlace attempt=\(reconnectAttempt) manual=\(manual) address=\(ctx.address)")
        startNativeSession(with: ctx, onStartFailure: { [weak self] in
            self?.isResumingInPlace = false
            self?.phase = .reconnectFailed("Couldn’t restart the connection.")
        })
    }

    func handleDidEnterBackground() {
        inBackground = true
        guard handle != nil, showsDesktop || phase == .connecting || phase == .authenticating else { return }
        recordDiagnostic("app entered background; requesting keep-alive background task")
        beginKeepAliveBackgroundTask()
    }

    func handleDidBecomeActive() {
        inBackground = false
        endKeepAliveBackgroundTask()
        reconnectRetryTask?.cancel()
        reconnectRetryTask = nil

        switch phase {
        case .viewing, .awaitingFrame:
            guard handle != nil else {
                if resumeContext != nil { reconnectInPlace(manual: true) }
                return
            }
            recordDiagnostic("app returned to foreground; session stayed alive")
            if let frame = latestFrame {
                frames.send(frame)
            }
        case .suspended:
            let elapsed = suspendedAt.map { Date().timeIntervalSince($0) } ?? 0
            if resumeContext != nil, elapsed <= Self.autoReconnectWindow {
                recordDiagnostic("app returned to foreground after \(Int(elapsed))s suspend; auto-reconnecting")
                reconnectInPlace(manual: true)
            } else {
                recordDiagnostic("suspended session expired after \(Int(elapsed))s")
                resumeContext = nil
                suspendedAt = nil
                phase = .reconnectFailed("Session timed out while SwiftDesk was in the background.")
            }
        case .reconnecting:
            if handle == nil, resumeContext != nil {
                reconnectInPlace(manual: true)
            }
        default:
            break
        }
    }

    private func startNativeSession(with ctx: ResumeContext, onStartFailure: () -> Void) {
        let id = generation
        let callbacks = MobileCallbacks(event: { [weak self] event in
            guard let self, self.generation == id else { return }
            self.receive(event)
        }, frame: { [weak self] frame in
            guard let self, self.generation == id, self.showsDesktop,
                  frame.displayRevision >= self.displayLayout.revision else { return }
            self.latestFrame = frame
            if self.phase == .awaitingFrame || self.phase == .reconnecting {
                self.phase = .viewing
            }
            if !self.inBackground {
                self.frames.send(frame)
            }
        })
        let context = Unmanaged.passRetained(callbacks).toOpaque()
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "SwiftDesk for iPad" : "SwiftDesk for iPhone"
        let rs = ctx.server.effectiveRendezvousServer
        let relay = ctx.server.effectiveRelayServer
        let key = ctx.server.effectivePublicKey
        handle = rs.withCString { rsPtr in
            relay.withCString { relayPtr in
                key.withCString { keyPtr in
                    var opts = SDMobileOptions(
                        rendezvous_server: rsPtr,
                        relay_server: relayPtr,
                        key: keyPtr,
                        force_relay: ctx.forceRelay,
                        fps: ctx.fps,
                        quality: ctx.quality.rawValue
                    )
                    return sd_mobile_start_ex(ctx.address, ctx.password, ctx.clientID, device, &opts, context, { context, data, length in
                        guard let context, let data,
                              let event = try? JSONDecoder().decode(MobileEvent.self, from: Data(bytes: data, count: length)) else { return }
                        let callbacks = Unmanaged<MobileCallbacks>.fromOpaque(context).takeUnretainedValue()
                        DispatchQueue.main.async { callbacks.deliverEvent(event) }
                    }, { context, frame in
                        guard let context, let frame, let image = MobileFrame(frame.pointee) else { return }
                        Unmanaged<MobileCallbacks>.fromOpaque(context).takeUnretainedValue().frame(image)
                    }, { context in
                        if let context { Unmanaged<MobileCallbacks>.fromOpaque(context).release() }
                    })
                }
            }
        }
        if handle == nil { onStartFailure() }
    }

    private func beginKeepAliveBackgroundTask() {
        endKeepAliveBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "SwiftDesk.SessionKeepAlive") { [weak self] in
            DispatchQueue.main.async {
                self?.handleBackgroundTaskExpired()
            }
        }
    }

    private func endKeepAliveBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        let taskID = backgroundTask
        backgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(taskID)
    }

    private func handleBackgroundTaskExpired() {
        recordDiagnostic("background keep-alive task expired")
        endKeepAliveBackgroundTask()
        if showsDesktop, resumeContext != nil {
            suspendForBackground(reason: "background time expired")
        } else if handle != nil {
            close()
        }
    }

    private func suspendForBackground(reason: String) {
        recordDiagnostic("suspending session (\(reason))")
        reconnectRetryTask?.cancel()
        reconnectRetryTask = nil
        endKeepAliveBackgroundTask()
        generation = UUID()
        sd_mobile_close(handle)
        handle = nil
        displayTimeout?.cancel()
        displayRequestStartedAt = nil
        lastDisplayAction = nil
        displayChange = .idle
        inputAllowed = false
        liveFPS = 0
        rttMs = nil
        isResumingInPlace = false
        if suspendedAt == nil { suspendedAt = Date() }
        phase = .suspended
    }

    func updateStreamOptions(fps: Int32, quality: MobileImageQuality) {
        resumeContext?.fps = fps
        resumeContext?.quality = quality
        guard phase == .viewing || phase == .awaitingFrame else { return }
        recordDiagnostic("updateStreamOptions fps=\(fps) quality=\(quality.title)")
        _ = sd_mobile_set_options(handle, fps, quality.rawValue)
    }

    func close() {
        reconnectRetryTask?.cancel()
        reconnectRetryTask = nil
        endKeepAliveBackgroundTask()
        generation = UUID()
        sd_mobile_close(handle)
        handle = nil
        resumeContext = nil
        suspendedAt = nil
        isResumingInPlace = false
        reconnectAttempt = 0
        latestFrame = nil
        phase = .idle
        displayTimeout?.cancel()
        displayRequest = 0
        displayRequestStartedAt = nil
        lastDisplayAction = nil
        displayChange = .idle
        displayLayout = RemoteDisplayLayout()
        inputAllowed = false
        supportsFocus = false
        supportsAdaptiveDisplay = false
        fitAvailable = false
        transport = "Direct IP"
        secured = false
        liveFPS = 0
        rttMs = nil
        verificationError = nil
    }

    func verify(_ code: String) {
        guard phase == .verification, sd_mobile_verify(handle, code) else { return }
        verificationError = nil
        phase = .authenticating
    }

    private func receive(_ event: MobileEvent) {
        switch event.type {
        case "connected":
            isResumingInPlace = false
            reconnectAttempt = 0
            suspendedAt = nil
            reconnectRetryTask?.cancel()
            reconnectRetryTask = nil
            if let host = event.name, !host.isEmpty { name = host }
            inputAllowed = event.input ?? false
            supportsFocus = event.textFocus ?? false
            supportsAdaptiveDisplay = event.adaptiveDisplay ?? false
            fitAvailable = event.fitAvailable ?? false
            if let t = event.transport, !t.isEmpty { transport = t }
            secured = event.secured ?? false
            recordDiagnostic(
                "connected host=\(name) transport=\(transport) secured=\(secured) input=\(inputAllowed) adaptive=\(supportsAdaptiveDisplay) fitAvailable=\(fitAvailable) focus=\(supportsFocus)"
            )
            phase = .awaitingFrame
        case "stats":
            if let fps = event.fps { liveFPS = fps }
            if let rtt = event.rttMs { rttMs = rtt }
            if let t = event.transport, !t.isEmpty { transport = t }
            if let s = event.secured { secured = s }
        case "verification":
            isResumingInPlace = false
            reconnectAttempt = 0
            verificationError = event.message
            phase = .verification
        case "permission":
            inputAllowed = event.input ?? false
            recordDiagnostic("permission input=\(inputAllowed)")
        case "displays":
            let layout = RemoteDisplayLayout(displays: event.displays ?? [], current: event.display ?? 0,
                                             revision: event.displayRevision ?? 0,
                                             virtualDisplay: event.virtualDisplay ?? "",
                                             locked: event.displayLocked ?? false,
                                             deferred: event.displayDeferred ?? false)
            displayLayout = layout
            let req = event.request ?? 0
            let list = layout.displays.map { "\($0.id):\($0.name)(\($0.width)x\($0.height))" }.joined(separator: ",")
            var elapsedNote = ""
            if req != 0, req == displayRequest, let started = displayRequestStartedAt {
                let elapsed = ContinuousClock.now - started
                let ms = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
                elapsedNote = " elapsed=\(ms)ms"
            }
            recordDiagnostic(
                "displays req=\(req)/\(displayRequest)\(elapsedNote) cur=\(layout.current) fitted=\(layout.isFitted) virtual='\(layout.virtualDisplay)' rev=\(layout.revision) locked=\(layout.locked) deferred=\(layout.deferred) list=[\(list)] err='\(event.message ?? "")'"
            )
            if req != 0, req == displayRequest {
                displayTimeout?.cancel()
                displayRequestStartedAt = nil
                if let message = event.message, !message.isEmpty {
                    displayChange = .failed(message)
                } else {
                    displayChange = .idle
                }
            }
        case "debug":
            if let message = event.message, !message.isEmpty {
                recordDiagnostic("core: \(message)")
            }
        case "focus":
            if let request = event.request, let display = event.display {
                focus.send(RemoteFocus(request: request, display: display, field: event.field?.rect,
                                       caret: event.caret?.rect, secure: event.secure ?? false))
            }
        case "error":
            handleConnectionError(event.message ?? "The connection ended.")
        default:
            break
        }
    }

    private func handleConnectionError(_ message: String) {
        recordDiagnostic("error inBackground=\(inBackground) resuming=\(isResumingInPlace) attempt=\(reconnectAttempt) msg=\(message)")
        let authFailure = Self.isAuthFailure(message)

        if inBackground, resumeContext != nil, (showsDesktop || isResumingInPlace), !authFailure {
            suspendForBackground(reason: "connection ended in background: \(message)")
            return
        }

        if isResumingInPlace {
            if authFailure {
                close()
                phase = .failed(message)
                return
            }
            if reconnectAttempt < Self.maxAutoReconnectAttempts, resumeContext != nil {
                generation = UUID()
                sd_mobile_close(handle)
                handle = nil
                phase = .reconnecting
                reconnectRetryTask?.cancel()
                reconnectRetryTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: Self.transientRetryDelay)
                    guard !Task.isCancelled, let self, !self.inBackground, self.phase == .reconnecting else { return }
                    self.reconnectInPlace(manual: false)
                }
                return
            }
            generation = UUID()
            sd_mobile_close(handle)
            handle = nil
            isResumingInPlace = false
            displayTimeout?.cancel()
            displayChange = .idle
            inputAllowed = false
            liveFPS = 0
            rttMs = nil
            phase = .reconnectFailed(message)
            return
        }

        if showsDesktop, resumeContext != nil, !authFailure, !Self.isPeerManualClose(message) {
            reconnectInPlace(manual: true)
            return
        }

        close()
        phase = .failed(message)
    }

    private static func isAuthFailure(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("password")
            || lower.contains("wrong")
            || lower.contains("approval mode")
            || lower.contains("denied")
            || lower.contains("not allowed")
            || lower.contains("unauthorized")
    }

    private static func isPeerManualClose(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("peer close")
            || lower.contains("closed manually")
            || lower.contains("mac disconnected")
    }

    func click(_ point: CGPoint, button: Int32, count: UInt8 = 1, modifiers: UInt8 = 0) {
        guard acceptingInput else { return }
        checkInput(sd_mobile_click(handle, button, coordinate(point.x), coordinate(point.y), count, modifiers))
    }

    func mouse(_ point: CGPoint, kind: Int32, button: Int32, modifiers: UInt8 = 0) {
        guard acceptingInput else { return }
        let accepted = sd_mobile_mouse(handle, kind, button, coordinate(point.x), coordinate(point.y), modifiers)
        if kind != 0 { checkInput(accepted) }
    }

    func scroll(dx: Int32, dy: Int32, modifiers: UInt8) {
        guard acceptingInput else { return }
        _ = sd_mobile_scroll(handle, dx, dy, modifiers)
    }

    func key(_ code: UInt16, down: Bool, modifiers: UInt8) {
        guard acceptingInput else { return }
        checkInput(sd_mobile_key(handle, code, down, modifiers))
    }

    func tapKey(_ code: UInt16, modifiers: UInt8 = 0) {
        key(code, down: true, modifiers: modifiers)
        key(code, down: false, modifiers: modifiers)
    }

    func text(_ text: String) {
        guard acceptingInput else { return }
        let utf8 = Array(text.utf8)
        guard !utf8.isEmpty else { return }
        utf8.withUnsafeBufferPointer { checkInput(sd_mobile_text(handle, $0.baseAddress, $0.count)) }
    }

    func requestFocus(_ request: UInt64, display: Int32) {
        guard canTargetDisplay, supportsFocus else { return }
        _ = sd_mobile_focus(handle, request, display)
    }

    @discardableResult
    func fit(to viewport: CGSize) -> Bool {
        guard fitAvailable, acceptingInput, !displayLayout.locked else {
            recordDiagnostic(
                "fit skipped fitAvailable=\(fitAvailable) acceptingInput=\(acceptingInput) locked=\(displayLayout.locked) target=\(Int(viewport.width))x\(Int(viewport.height))"
            )
            return false
        }
        return changeDisplay(acknowledged: true, action: .fit(viewport)) {
            recordDiagnostic("tx fit req=\($0) target=\(Int(viewport.width))x\(Int(viewport.height))")
            return sd_mobile_fit(handle, $0, Int32(viewport.width), Int32(viewport.height))
        }
    }

    func selectDisplay(_ display: RemoteDisplay?) {
        guard display?.id != displayLayout.current || displayLayout.isFitted else { return }
        let acknowledged = supportsAdaptiveDisplay && (display == nil || display?.name.isEmpty == false)
        changeDisplay(acknowledged: acknowledged, action: .physical(display)) {
            recordDiagnostic("tx physical req=\($0) id=\(display?.id ?? -1) name='\(display?.name ?? "")' ack=\(acknowledged)")
            return sd_mobile_display(handle, $0, display?.id ?? -1, display?.name ?? "")
        }
    }

    func dismissDisplayError() {
        if case .failed = displayChange {
            displayChange = .idle
        }
    }

    func recordDiagnostic(_ message: String) {
        let timestamp = Self.logTimestampFormatter.string(from: Date())
        let line = "[\(timestamp)] \(message)"
        diagnosticLines.append(line)
        if diagnosticLines.count > Self.maxDiagnosticLines {
            diagnosticLines.removeFirst(diagnosticLines.count - Self.maxDiagnosticLines)
        }
        displayLogger.info("\(message, privacy: .public)")
    }

    func diagnosticReport() -> String {
        let device = UIDevice.current
        let displays = displayLayout.displays.map { "\($0.id):\($0.name)(\($0.width)x\($0.height))" }.joined(separator: ", ")
        let frameInfo = latestFrame.map {
            "display=\($0.display) rev=\($0.displayRevision) desktop=\(Int($0.desktopSize.width))x\(Int($0.desktopSize.height)) img=\($0.image.width)x\($0.image.height)"
        } ?? "none"
        let header = [
            "SwiftDesk Mobile Display Diagnostics",
            "Device: \(device.model) (\(device.systemName) \(device.systemVersion))",
            "Host: \(name)",
            "Capabilities: adaptive=\(supportsAdaptiveDisplay) fitAvailable=\(fitAvailable) input=\(inputAllowed)",
            "State: phase=\(String(describing: phase)) change=\(String(describing: displayChange)) lastReq=\(displayRequest)",
            "Layout: current=\(displayLayout.current) fitted=\(displayLayout.isFitted) virtual='\(displayLayout.virtualDisplay)' rev=\(displayLayout.revision) locked=\(displayLayout.locked) deferred=\(displayLayout.deferred) displays=[\(displays)]",
            "LatestFrame: \(frameInfo)",
            "--- Timeline ---",
        ]
        return (header + diagnosticLines).joined(separator: "\n")
    }

    private static let logTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    @discardableResult
    private func changeDisplay(acknowledged: Bool, action: DisplayAction, send: (UInt64) -> Bool) -> Bool {
        guard phase == .viewing, displayChange != .waiting else { return false }
        displayTimeout?.cancel()
        displayRequest += 1
        lastDisplayAction = action
        guard send(displayRequest) else {
            recordDiagnostic("tx display change failed req=\(displayRequest)")
            displayChange = .failed("The display change couldn’t be sent. Try again.")
            return false
        }
        displayChange = acknowledged ? .waiting : .idle
        displayRequestStartedAt = acknowledged ? .now : nil
        if acknowledged {
            let expected = displayRequest
            displayTimeout = Task { [weak self] in
                try? await Task.sleep(for: Self.displayTimeoutDuration)
                guard !Task.isCancelled, let self, self.displayRequest == expected, self.displayChange == .waiting else { return }
                self.recordDiagnostic("display change timed out req=\(expected) after \(Self.displayTimeoutDuration)")
                self.displayRequestStartedAt = nil
                self.displayChange = .failed("The Mac didn’t respond to the display change in time. Check host logs or try again.")
            }
        }
        return true
    }

    private func checkInput(_ accepted: Bool) {
        guard !accepted else { return }
        if resumeContext != nil, showsDesktop {
            suspendForBackground(reason: "input channel closed")
            if !inBackground { reconnectInPlace(manual: true) }
            return
        }
        close()
        phase = .failed("The Mac is no longer receiving input. Connect again to continue.")
    }

    private func coordinate(_ point: CGFloat) -> Int32 { Int32(clamping: Int(point.rounded(.down))) }

    deinit { sd_mobile_close(handle) }
}

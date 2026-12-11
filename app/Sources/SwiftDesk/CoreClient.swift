import AppKit
import Foundation
import Combine

struct CoreStatus: Equatable {
    var app: String
    var version: String
    var id: String
    var platform: String
    var hostRunning: Bool
    var screenLocked: Bool
    var singleDisplay: Bool
    var virtualDisplayID: String
    var temporaryPassword: String
    var permanentPasswordSet: Bool
    var approveMode: String
}

struct LoginHelperPermission: Decodable, Equatable {
    let helperAvailable: Bool
    let ready: Bool
    let canRequest: Bool
    let message: String?

    enum CodingKeys: String, CodingKey {
        case helperAvailable = "helper_available"
        case ready
        case canRequest = "can_request"
        case message
    }
}

struct NetworkSettings: Equatable {
    static let defaultDirectAccessPort = 21118

    var rendezvous = ""
    var relay = ""
    var api = ""
    var key = ""
    var allowWebSocket = false
    var allowInsecureTLS = false
    var disableUDP = false
    var directAccessEnabled = false
    var directAccessPort = ""

    var trimmedDirectAccessPort: String {
        directAccessPort.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var directAccessPortIsValid: Bool {
        let port = trimmedDirectAccessPort
        return port.isEmpty || (UInt16(port) ?? 0) > 0
    }
}

struct PeerDisplay: Equatable, Identifiable {
    var id: Int
    var width: Int
    var height: Int
    var x: Int
    var y: Int
    var scale: Double
    var name: String
}

struct RemoteDisplayState: Equatable {
    let current: Int
    let virtualDisplayID: String
    let screenLocked: Bool
    let physicalDisplaysDisabled: Bool
    let deferred: Bool
}

struct SessionQuality: Equatable {
    var fps: [String: Int] = [:]
    var speed: String?
    var delay: Int?
    var codec: String?

    func description(for display: Int, l10n: Localization) -> String {
        [codec, fps[String(display)].map { l10n("%@ fps", String($0)) }, speed, delay.map { "\($0) ms" }]
            .compactMap { $0 }
            .joined(separator: " · ")
    }
}

struct VideoFrame {
    var session: UUID?
    var display: Int
    var displayName: String
    var width: Int
    var height: Int
    var stride: Int
    var seq: UInt32
    /// Opaque BGRA pixels, including any padding at the end of each row (empty when `shm != nil`).
    var data: Data
    /// Zero-copy shared-memory backing when negotiated with `swiftdesk-core`.
    var shm: ShmFrameRef? = nil

    var byteCount: Int {
        stride * height
    }

    func makeImage(shouldInterpolate: Bool = true) -> CGImage? {
        let backing: Data
        if let shm {
            guard let copied = shm.ring.copySlotData(slot: shm.slot, byteCount: byteCount) else { return nil }
            backing = copied
        } else {
            backing = data
        }
        guard let provider = CGDataProvider(data: backing as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)
        )
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: stride,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: shouldInterpolate,
            intent: .defaultIntent
        )
    }
}

/// The UI-side client of the local core service. Everything the app does to a
/// remote machine goes through here; the app holds no session state of its own.
@MainActor
final class CoreClient: ObservableObject {
    static let shared = CoreClient()

    @Published private(set) var connected = false
    @Published private(set) var status: CoreStatus?
    @Published private(set) var peerID: String = ""
    @Published private(set) var sessionID: UUID?
    @Published private(set) var sessionReady = false
    @Published private(set) var passwordRequested = false
    @Published private(set) var connectionState: String = "idle"
    @Published private(set) var sessionQuality = SessionQuality()
    @Published private(set) var lastError: LocalizedMessage?
    @Published private(set) var restartingCore = false
    @Published private(set) var hostServiceError: LocalizedMessage?
    @Published private(set) var remoteInputAllowed = true
    @Published var showInsecurePrompt = false
    @Published private(set) var displays: [PeerDisplay] = []
    @Published private(set) var remoteDisplayState: RemoteDisplayState?
    @Published private(set) var displayError: LocalizedMessage?
    @Published private(set) var peerSupportsAdaptiveDisplay = false
    @Published private(set) var peerHostname = ""
    @Published private(set) var logLines: [String] = []
    var isPreview = false

    var hasRemoteSession: Bool { sessionID != nil || connectionState == "connecting" }

    var connectionMessage: LocalizedMessage {
        if let sessionTransport, connectionState == sessionTransport.description { return sessionTransport }
        return LocalizedMessage(connectionState)
    }

    var onFrame: ((VideoFrame) -> Void)?
    var onConnected: (() -> Void)?
    var onSessionClosed: (() -> Void)?

    private let socket = SocketClient()
    private var shmRing: ShmVideoRing?
    private var nextRequestID = 1
    private var displayRequestID = 0
    private var pending: [Int: (Result<Any, Error>) -> Void] = [:]
    private var coreLaunchAttempted = false
    private var connectingToCore = false
    private var coreProcess: Process?
    private var lastLoggedFrame: String?
    private var lastVideoDiagnostic: String?
    private var sessionTransport: LocalizedMessage?
    private static let logTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    init() {
        socket.onJSON = { [weak self] data in
            self?.handle(data)
        }
        socket.onVideo = { [weak self] data in
            self?.handleVideo(data)
        }
        socket.onShmVideo = { [weak self] data in
            self?.handleShmVideo(data)
        }
        socket.onClose = { [weak self] in
            guard let self else { return }
            self.connected = false
            self.status = nil
            self.shmRing = nil
            self.clearSession()
            self.connectionState = "core disconnected"
            let callbacks = self.pending.values
            self.pending.removeAll()
            callbacks.forEach { $0(.failure(CoreError.notConnected)) }
            if self.restartingCore {
                self.coreProcess = nil
                self.coreLaunchAttempted = false
                Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    self.connect()
                }
            }
        }
    }

    func log(_ message: String) {
        let line = "\(Self.logTime.string(from: Date()))  \(message)"
        DispatchQueue.main.async {
            self.logLines.append(line)
            if self.logLines.count > 300 {
                self.logLines.removeFirst(self.logLines.count - 300)
            }
        }
    }

    func setPermanentPassword(_ password: String, completion: ((Bool) -> Void)? = nil) {
        request("host.set_password", ["password": password]) { result in
            if case .failure(let error) = result {
                self.lastError = LocalizedMessage(error: error)
                completion?(false)
            } else {
                self.lastError = nil
                completion?(true)
            }
            self.request("status") { result in
                if case .success(let value) = result, let dict = value as? [String: Any] {
                    self.applyStatus(dict)
                }
            }
        }
    }

    func keyboardPermission(requestAccess: Bool, completion: @escaping (LoginHelperPermission?) -> Void) {
        guard connected, !isPreview else {
            completion(nil)
            return
        }
        let method = requestAccess ? "host.request_keyboard_permission" : "host.keyboard_permission"
        request(method) { result in
            guard case .success(let value) = result,
                  let dict = value as? [String: Any],
                  let helperAvailable = dict["helper_available"] as? Bool,
                  let ready = dict["ready"] as? Bool,
                  let canRequest = dict["can_request"] as? Bool
            else {
                completion(nil)
                return
            }
            completion(LoginHelperPermission(
                helperAvailable: helperAvailable,
                ready: ready,
                canRequest: canRequest,
                message: dict["message"] as? String
            ))
        }
    }

    func usePasswordApproval(completion: @escaping (Bool) -> Void) {
        request("host.use_password_approval") { result in
            if case .failure(let error) = result {
                self.lastError = LocalizedMessage(error: error)
                completion(false)
            } else {
                self.lastError = nil
                self.refreshStatus()
                completion(true)
            }
        }
    }

    func hostPermissions(requesting permission: HostPermission? = nil,
                         completion: @escaping (Result<HostPermissionSnapshot, Error>) -> Void) {
        let method = permission == nil ? "host.permissions" : "host.request_permission"
        let params = permission.map { ["permission": $0.rawValue] } ?? [:]
        request(method, params, logRequest: permission != nil) { result in
            completion(result.flatMap { value in
                do {
                    let data = try JSONSerialization.data(withJSONObject: value)
                    return .success(try JSONDecoder().decode(HostPermissionSnapshot.self, from: data))
                } catch { return .failure(error) }
            })
        }
    }

    func restartCore() {
        guard connected, !restartingCore, !isPreview else { return }
        closeSession()
        restartingCore = true
        hostServiceError = nil
        lastError = nil
        request("core.shutdown") { result in
            if case .failure(let error) = result, self.connected {
                self.restartingCore = false
                self.hostServiceError = LocalizedMessage("Couldn’t restart the host service. %@", LocalizedMessage(error: error))
            }
        }
        Task {
            try? await Task.sleep(for: .seconds(12))
            if restartingCore {
                restartingCore = false
                hostServiceError = "The host service did not restart. Quit and reopen SwiftDesk, then check permissions again."
            }
        }
    }

    func usePreviewStatus() {
        connected = true
        status = CoreStatus(
            app: "SwiftDesk",
            version: "0.1.0",
            id: "160634991",
            platform: "macOS",
            hostRunning: true,
            screenLocked: false,
            singleDisplay: false,
            virtualDisplayID: "",
            temporaryPassword: "••••••",
            permanentPasswordSet: true,
            approveMode: "both"
        )
    }

    func refreshStatus() {
        guard connected, !isPreview else { return }
        request("status", logRequest: false) { result in
            if case .success(let value) = result { self.applyStatus(value) }
        }
    }

    func loadNetworkSettings(completion: @escaping (Result<NetworkSettings, Error>) -> Void) {
        request("settings.get") { result in
            completion(result.flatMap { value in
                guard let dict = value as? [String: Any] else {
                    return .failure(CoreError.requestFailed("Couldn’t load network settings."))
                }
                return .success(NetworkSettings(
                    rendezvous: dict["custom-rendezvous-server"] as? String ?? "",
                    relay: dict["relay-server"] as? String ?? "",
                    api: dict["api-server"] as? String ?? "",
                    key: dict["key"] as? String ?? "",
                    allowWebSocket: (dict["allow-websocket"] as? String) == "Y",
                    allowInsecureTLS: (dict["allow-insecure-tls-fallback"] as? String) == "Y",
                    disableUDP: (dict["disable-udp"] as? String) == "Y",
                    directAccessEnabled: (dict["direct-server"] as? String) == "Y",
                    directAccessPort: dict["direct-access-port"] as? String ?? ""
                ))
            })
        }
    }

    func saveNetworkSettings(_ network: NetworkSettings, completion: @escaping (Result<Void, Error>) -> Void) {
        let values: [String: String] = [
            "custom-rendezvous-server": network.rendezvous.trimmingCharacters(in: .whitespacesAndNewlines),
            "relay-server": network.relay.trimmingCharacters(in: .whitespacesAndNewlines),
            "api-server": network.api.trimmingCharacters(in: .whitespacesAndNewlines),
            "key": network.key.trimmingCharacters(in: .whitespacesAndNewlines),
            "allow-websocket": network.allowWebSocket ? "Y" : "N",
            "allow-insecure-tls-fallback": network.allowInsecureTLS ? "Y" : "N",
            "disable-udp": network.disableUDP ? "Y" : "N",
            "direct-server": network.directAccessEnabled ? "Y" : "N",
            "direct-access-port": network.trimmedDirectAccessPort,
        ]
        log("saving network settings")
        request("settings.set", ["values": values]) { result in
            completion(result.map { _ in
                self.lastError = nil
                self.log("network settings saved")
            })
        }
    }

    func copyCoreLogToPasteboard() {
        let url = URL(fileURLWithPath: NSString(string: "~/Library/Logs/SwiftDesk/core.log").expandingTildeInPath)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            log("core log not found at \(url.path)")
            return
        }
        let tail = text.split(separator: "\n").suffix(240).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(tail, forType: .string)
        log("copied last 240 lines of core log")
    }

    func usePreviewLog(_ lines: [String]) {
        logLines = lines
    }

    func clearLog() {
        logLines.removeAll()
    }

    func noteFrame(width: Int, height: Int) {
        let size = "\(width)x\(height)"
        guard size != lastLoggedFrame else { return }
        lastLoggedFrame = size
        log("video frame \(size)")
    }

    func shutdownCore() {
        guard !isPreview else { return }
        log("app terminating; stopping core")
        if connected {
            request("core.shutdown")
            // The core releases held keys and restores physical displays before exiting.
            // Do not kill it before it can process this queued control write.
            socket.flush()
        } else {
            coreProcess?.terminate()
        }
        coreProcess = nil
    }

    func connect() {
        guard !connected, !connectingToCore else { return }
        if coreProcess?.isRunning != true { coreLaunchAttempted = false }
        connectingToCore = true
        log("opening UI socket")
        if tryConnect() {
            connectingToCore = false
            log("core UI socket connected")
            return
        }
        Task { @MainActor in
            defer { self.connectingToCore = false }
            // An existing core may still be starting. Launching a second one races it for
            // the socket; the loser starts a host server and steals incoming sessions.
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(150))
                if self.tryConnect() { return }
            }
            self.log("core not answering; launching bundled core")
            self.launchCoreIfNeeded()
            for _ in 0..<25 {
                try? await Task.sleep(for: .milliseconds(160))
                if self.tryConnect() { return }
            }
            self.lastError = "SwiftDesk core did not start"
            self.hostServiceError = "The host service did not start. Check that SwiftDesk.app includes its connection service, then reconnect."
            self.log("core did not start: \(self.lastError ?? "")")
        }
    }

    @discardableResult
    private func tryConnect() -> Bool {
        do {
            try socket.connect()
            connected = true
            lastError = nil
            request("hello") { result in
                if case .success(let value) = result {
                    self.applyStatus(value)
                    self.restartingCore = false
                    self.hostServiceError = nil
                    self.enableShmVideo()
                }
            }
            return true
        } catch {
            connected = false
            lastError = LocalizedMessage(error: error)
            return false
        }
    }

    /// Starts the bundled core when nothing answers on the socket. Closing the
    /// main window leaves it running; quitting the app stops it.
    private func launchCoreIfNeeded() {
        guard !coreLaunchAttempted else { return }
        coreLaunchAttempted = true
        let candidates = [
            Bundle.main.executableURL?.deletingLastPathComponent()
                .appendingPathComponent("swiftdesk-core"),
            FileManager.default.currentDirectoryPath.hasPrefix("/")
                ? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                    .appendingPathComponent("core/target/debug/swiftdesk-core")
                : nil,
        ].compactMap { $0 }

        guard let binary = candidates.first(where: {
            FileManager.default.isExecutableFile(atPath: $0.path)
        }) else {
            return
        }
        let process = Process()
        process.executableURL = binary
        // Keep the core's diagnostics: a capture or decoder failure otherwise leaves the
        // controller on "waiting for the first frame" with nothing to inspect.
        let logDirectory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/SwiftDesk", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: logDirectory,
            withIntermediateDirectories: true
        )
        let logURL = logDirectory.appendingPathComponent("core.log")
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        let logHandle = try? FileHandle(forWritingTo: logURL)
        logHandle?.seekToEndOfFile()
        process.standardOutput = logHandle ?? FileHandle.nullDevice
        process.standardError = logHandle ?? FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment
        environment["RUST_LOG"] = environment["RUST_LOG"] ?? "info"
        process.environment = environment
        coreProcess = process
        log("launching core: \(binary.path)")
        do {
            try process.run()
        } catch {
            lastError = LocalizedMessage("Failed to start the core: %@", LocalizedMessage(error: error))
        }
    }

    func startSession(peer: String, password: String, forceRelay: Bool) {
        guard !peer.isEmpty else {
            lastError = "Enter an ID or address"
            return
        }
        guard connected else {
            lastError = "SwiftDesk is disconnected. Open the app again to reconnect."
            return
        }
        log("session.start peer=\(peer) relay=\(forceRelay)")
        peerID = peer
        passwordRequested = false
        lastError = nil
        connectionState = "connecting"
        request("session.start", [
            "peer_id": peer,
            "password": password,
            "force_relay": forceRelay,
        ]) { result in
            switch result {
            case .success(let value):
                if let dict = value as? [String: Any],
                   let id = dict["session_id"] as? String,
                   let uuid = UUID(uuidString: id), self.sessionID == nil {
                    if self.connectionState == "connecting" {
                        self.sessionID = uuid
                    } else {
                        self.request("session.close", ["session_id": id], completion: { _ in })
                    }
                }
            case .failure(let error):
                self.connectionState = "failed"
                self.lastError = LocalizedMessage(error: error)
            }
        }
    }

    func continueInsecureConnection() {
        guard let id = sessionID else { return }
        showInsecurePrompt = false
        lastError = nil
        request("session.continue_insecure", ["session_id": id.uuidString]) { _ in }
    }

    func rejectInsecureConnection() {
        guard let id = sessionID else { return }
        showInsecurePrompt = false
        connectionState = "rejected"
        request("session.reject_insecure", ["session_id": id.uuidString]) { _ in }
    }

    func closeSession() {
        if let id = sessionID {
            request("session.close", ["session_id": id.uuidString], completion: { _ in })
        }
        clearSession()
        lastError = nil
        connectionState = "idle"
    }

    private func clearSession() {
        remoteInputAllowed = true
        sessionReady = false
        passwordRequested = false
        sessionID = nil
        sessionTransport = nil
        sessionQuality = SessionQuality()
        displays = []
        peerSupportsAdaptiveDisplay = false
        peerHostname = ""
        remoteDisplayState = nil
        displayError = nil
        onSessionClosed?()
    }

    /// Request a virtual display resolution that matches the viewer's aspect ratio.
    func sendViewport(session id: UUID, width: Int, height: Int) {
        guard sessionID == id, sessionReady, width > 0, height > 0 else { return }
        displayRequestID += 1
        let requestID = displayRequestID
        displayError = nil
        request("session.viewport", [
            "session_id": id.uuidString,
            "request_id": displayRequestID,
            "width": width,
            "height": height,
        ]) { result in
            guard self.sessionID == id, self.displayRequestID == requestID else { return }
            if case .failure(let error) = result { self.displayError = LocalizedMessage(error: error) }
        }
    }

    func setFPS(_ fps: Int) {
        guard let id = sessionID else { return }
        request("session.set_fps", ["session_id": id.uuidString, "fps": fps], completion: { _ in })
    }

    private func enableShmVideo() {
        guard connected, !isPreview else { return }
        request("video.enable_shm", logRequest: false) { result in
            guard case .success(let value) = result,
                  let dict = value as? [String: Any],
                  let path = dict["path"] as? String,
                  let slots = dict["slots"] as? Int,
                  let slotSize = dict["slot_size"] as? Int,
                  let generation = dict["generation"] as? Int
            else { return }
            do {
                self.shmRing = try ShmVideoRing(
                    path: path,
                    slots: slots,
                    slotSize: slotSize,
                    generation: UInt32(generation)
                )
                self.log("zero-copy shm video enabled (\(slots)x\(slotSize / (1024 * 1024)) MiB)")
            } catch {
                self.shmRing = nil
                self.log("shm video unavailable, using socket fallback: \(error.localizedDescription)")
            }
        }
    }

    @discardableResult
    func sendInput(_ event: [String: Any]) -> Bool {
        guard connected, let id = sessionID, remoteInputAllowed else { return false }
        let payload: [String: Any] = [
            "method": "session.input",
            "params": ["session_id": id.uuidString, "event": event],
        ]
        // High-frequency pointer movement is coalesced when the socket write queue is busy,
        // while preserving strict ordering around button/modifier transitions.
        if (event["type"] as? String) == "mouse_move" {
            let button = event["button"] as? String ?? ""
            let down = (event["down"] as? Bool) == true ? "1" : "0"
            let mods = [
                (event["command"] as? Bool) == true ? "M" : "",
                (event["ctrl"] as? Bool) == true ? "C" : "",
                (event["alt"] as? Bool) == true ? "A" : "",
                (event["shift"] as? Bool) == true ? "S" : "",
            ].joined()
            socket.sendMouseMoveJSON(payload, coalesceKey: "\(button):\(down):\(mods)")
        } else {
            socket.sendJSON(payload)
        }
        return true
    }

    func useRemotePhysicalDisplay(_ name: String = "") {
        guard let id = sessionID, sessionReady else { return }
        displayRequestID += 1
        displayError = nil
        request("session.physical_display", [
            "session_id": id.uuidString,
            "request_id": displayRequestID,
            "name": name,
        ], completion: { _ in })
    }

    // MARK: - Transport

    private func request(
        _ method: String,
        _ params: [String: Any] = [:],
        logRequest: Bool = true,
        completion: ((Result<Any, Error>) -> Void)? = nil
    ) {
        guard connected else {
            completion?(.failure(CoreError.notConnected))
            return
        }
        let id = nextRequestID
        nextRequestID += 1
        if let completion {
            pending[id] = completion
            Task {
                try? await Task.sleep(for: .seconds(20))
                self.pending.removeValue(forKey: id)?(.failure(CoreError.requestFailed("The host service did not respond. Try again.")))
            }
        }
        if logRequest { log("→ \(method)") }
        socket.sendJSON(["id": id, "method": method, "params": params])
    }

    func handle(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        if let id = object["id"] as? Int {
            let completion = pending.removeValue(forKey: id)
            if let error = object["error"] as? [String: Any] {
                let message = error["message"] as? String ?? "request failed"
                completion?(.failure(CoreError.requestFailed(message)))
                lastError = LocalizedMessage(message)
                log("← \(message)")
            } else {
                completion?(.success(object["result"] ?? NSNull()))
            }
            return
        }
        guard let event = object["event"] as? String,
              let payload = object["data"] as? [String: Any]
        else { return }
        if event != "session.quality" {
            log("← event \(event)")
        }
        handleEvent(event, payload)
    }

    private func handleEvent(_ event: String, _ data: [String: Any]) {
        // A reconnect can leave the previous session's close/connected events in flight.
        // They must not clear or drive the session the viewer is now showing.
        if event.hasPrefix("session."),
           let sid = data["session_id"] as? String,
           let eventID = UUID(uuidString: sid)
        {
            if let current = sessionID {
                if eventID != current {
                    log("ignored stale \(event) for \(sid)")
                    return
                }
            } else if event == "session.opened", connectionState == "connecting" {
                sessionID = eventID
            } else {
                log("ignored \(event) with no active session")
                return
            }
        }
        switch event {
        case "session.opened":
            connectionState = "connecting"
        case "session.first_frame":
            connectionState = sessionTransport?.description ?? "connected"
            lastError = nil
        case "session.connected":
            connectionState = sessionTransport?.description ?? "connected"
            sessionReady = true
            passwordRequested = false
            log("session connected (\(data["conn_type"] as? String ?? "?"))")
            onConnected?()
        case "session.peer_info":
            peerHostname = data["hostname"] as? String ?? ""
            peerSupportsAdaptiveDisplay = data["adaptive_display"] as? Bool ?? false
        case "session.permission":
            if data["name"] as? String == "keyboard", let allowed = data["value"] as? Bool {
                remoteInputAllowed = allowed
            }
        case "session.displays", "session.switch_display":
            applyDisplays(data["displays"])
        case "session.display_state":
            applyDisplays(data["displays"])
            remoteDisplayState = RemoteDisplayState(
                current: data["current"] as? Int ?? 0,
                virtualDisplayID: data["virtual_display_id"] as? String ?? "",
                screenLocked: data["screen_locked"] as? Bool ?? false,
                physicalDisplaysDisabled: data["physical_displays_disabled"] as? Bool ?? false,
                deferred: data["deferred"] as? Bool ?? false
            )
            let requestID = data["request_id"] as? Int ?? 0
            if requestID == 0 || requestID == displayRequestID {
                if let error = data["error"] as? String, !error.isEmpty {
                    displayError = LocalizedMessage(error)
                } else if requestID != 0 {
                    if lastError == displayError { lastError = nil }
                    displayError = nil
                }
            }
        case "session.closed":
            connectionState = "closed"
            let reason = data["reason"] as? String ?? ""
            log("session closed: \(reason)")
            if !reason.isEmpty {
                lastError = LocalizedMessage(reason)
            } else if sessionReady {
                lastError = nil
            } else if lastError == nil {
                lastError = "The connection closed before the remote screen opened."
            }
            clearSession()
        case "session.msgbox":
            let kind = data["kind"] as? String
            let text = data["text"] as? String
            if kind == "input-password" || kind == "re-input-password" {
                passwordRequested = true
                lastError = kind == "re-input-password"
                    ? "The password was rejected. Enter the current password from the host."
                    : "Enter the connection password shown on the host."
            } else if kind == "insecure-connection-nocancel-hasclose" || text == "conn-e2ee-unavailable-tip" {
                lastError = "Connected without verified end-to-end encryption."
                log("warning: \(text ?? "insecure connection")")
            } else if kind == "success" {
                // "Connected, waiting for image..." is progress, not an error. Leaving it in
                // lastError made a closed session look connected at the bottom of the window.
                lastError = nil
            } else {
                let message = text.flatMap { $0.isEmpty ? nil : $0 } ?? data["title"] as? String
                lastError = message.map { LocalizedMessage($0) }
                if kind == "error" {
                    connectionState = "error"
                }
            }
        case "session.connection_type":
            if let direct = data["direct"] as? Bool, let stream = data["stream"] as? String {
                let transport = LocalizedMessage("connected · %@ (%@)", LocalizedMessage(stream), direct ? "direct" : "relay")
                sessionTransport = transport
                connectionState = transport.description
                log(connectionState)
            }
        case "session.quality":
            var updated = sessionQuality
            if let fps = data["fps"] as? [String: Int], !fps.isEmpty { updated.fps = fps }
            if let speed = data["speed"] as? String { updated.speed = speed }
            if let delay = data["delay"] as? Int, delay > 0 { updated.delay = delay }
            if let codec = data["codec"] as? String { updated.codec = codec }
            if updated != sessionQuality { sessionQuality = updated }
        default:
            break
        }
    }

    private func applyDisplays(_ value: Any?) {
        guard let list = value as? [[String: Any]] else { return }
        let snapshot = list.enumerated().map { index, item in
            PeerDisplay(
                id: index,
                width: item["width"] as? Int ?? 0,
                height: item["height"] as? Int ?? 0,
                x: item["x"] as? Int ?? 0,
                y: item["y"] as? Int ?? 0,
                scale: item["scale"] as? Double ?? 1,
                name: item["name"] as? String ?? ""
            )
        }
        if snapshot != displays {
            log("displays: \(snapshot.count)")
            displays = snapshot
        }
    }

    private func handleVideo(_ data: Data) {
        guard data.count >= 36 else {
            if lastVideoDiagnostic != "short" {
                lastVideoDiagnostic = "short"
                log("video frame dropped: only \(data.count) bytes")
            }
            return
        }
        let sessionBytes = data.prefix(16)
        let session = UUID(uuid: (
            sessionBytes[sessionBytes.startIndex],
            sessionBytes[sessionBytes.startIndex + 1],
            sessionBytes[sessionBytes.startIndex + 2],
            sessionBytes[sessionBytes.startIndex + 3],
            sessionBytes[sessionBytes.startIndex + 4],
            sessionBytes[sessionBytes.startIndex + 5],
            sessionBytes[sessionBytes.startIndex + 6],
            sessionBytes[sessionBytes.startIndex + 7],
            sessionBytes[sessionBytes.startIndex + 8],
            sessionBytes[sessionBytes.startIndex + 9],
            sessionBytes[sessionBytes.startIndex + 10],
            sessionBytes[sessionBytes.startIndex + 11],
            sessionBytes[sessionBytes.startIndex + 12],
            sessionBytes[sessionBytes.startIndex + 13],
            sessionBytes[sessionBytes.startIndex + 14],
            sessionBytes[sessionBytes.startIndex + 15]
        ))
        let base = data.startIndex + 16
        func u32(_ offset: Int) -> UInt32 {
            UInt32(data[base + offset]) << 24
                | UInt32(data[base + offset + 1]) << 16
                | UInt32(data[base + offset + 2]) << 8
                | UInt32(data[base + offset + 3])
        }
        let width = Int(u32(0))
        let height = Int(u32(4))
        let stride = Int(u32(8))
        let seq = u32(12)
        let display = Int(u32(16))
        guard width > 0, height > 0, stride >= width * 4 else {
            let diagnostic = "invalid \(width)x\(height) stride \(stride)"
            if lastVideoDiagnostic != diagnostic {
                lastVideoDiagnostic = diagnostic
                log("video frame dropped: \(diagnostic)")
            }
            return
        }
        let pixelsStart = base + 20
        let (pixelCount, overflow) = stride.multipliedReportingOverflow(by: height)
        guard !overflow, pixelCount <= data.endIndex - pixelsStart else {
            let diagnostic = "truncated \(width)x\(height) stride \(stride) bytes \(data.count)"
            if lastVideoDiagnostic != diagnostic {
                lastVideoDiagnostic = diagnostic
                log("video frame dropped: \(diagnostic)")
            }
            return
        }
        let pixelsEnd = pixelsStart + pixelCount
        let pixels = data[pixelsStart..<pixelsEnd]
        let displayName = String(decoding: data[pixelsEnd...], as: UTF8.self)
        let size = "\(width)x\(height)"
        if lastVideoDiagnostic != size {
            lastVideoDiagnostic = size
            log("video frame received: \(size) stride \(stride) bytes \(data.count)")
        }
        let frame = VideoFrame(
            session: session,
            display: display,
            displayName: displayName,
            width: width,
            height: height,
            stride: stride,
            seq: seq,
            data: pixels
        )
        guard sessionID == session else { return }
        if let state = remoteDisplayState, displays.indices.contains(state.current) {
            let selected = displays[state.current]
            guard display == state.current,
                  displayName.isEmpty || displayName == selected.name else { return }
        }
        onFrame?(frame)
    }

    private func handleShmVideo(_ data: Data) {
        guard data.count >= 48, let ring = shmRing else { return }
        let session = UUID(uuid: (
            data[data.startIndex],
            data[data.startIndex + 1],
            data[data.startIndex + 2],
            data[data.startIndex + 3],
            data[data.startIndex + 4],
            data[data.startIndex + 5],
            data[data.startIndex + 6],
            data[data.startIndex + 7],
            data[data.startIndex + 8],
            data[data.startIndex + 9],
            data[data.startIndex + 10],
            data[data.startIndex + 11],
            data[data.startIndex + 12],
            data[data.startIndex + 13],
            data[data.startIndex + 14],
            data[data.startIndex + 15]
        ))
        guard sessionID == session else { return }

        let base = data.startIndex + 16
        func u32(_ offset: Int) -> UInt32 {
            UInt32(data[base + offset]) << 24
                | UInt32(data[base + offset + 1]) << 16
                | UInt32(data[base + offset + 2]) << 8
                | UInt32(data[base + offset + 3])
        }
        let width = Int(u32(0))
        let height = Int(u32(4))
        let stride = Int(u32(8))
        let seq = u32(12)
        let display = Int(u32(16))
        let slot = Int(u32(20))
        let generation = u32(24)
        let _ = u32(28) // pixel_format (0 = BGRA8)

        guard generation == ring.generation,
              width > 0, height > 0, stride >= width * 4,
              slot >= 0, slot < ring.slots
        else { return }
        let (pixelCount, overflow) = stride.multipliedReportingOverflow(by: height)
        guard !overflow, pixelCount <= ring.slotSize else { return }

        let nameStart = base + 32
        let displayName = nameStart < data.endIndex
            ? String(decoding: data[nameStart..<data.endIndex], as: UTF8.self)
            : ""

        if let state = remoteDisplayState, displays.indices.contains(state.current) {
            let selected = displays[state.current]
            guard display == state.current,
                  displayName.isEmpty || displayName == selected.name else { return }
        }

        let size = "\(width)x\(height) (shm)"
        if lastVideoDiagnostic != size {
            lastVideoDiagnostic = size
            log("video frame received: \(size) stride \(stride)")
        }

        let frame = VideoFrame(
            session: session,
            display: display,
            displayName: displayName,
            width: width,
            height: height,
            stride: stride,
            seq: seq,
            data: Data(),
            shm: ShmFrameRef(ring: ring, slot: slot, generation: generation)
        )
        onFrame?(frame)
    }

    private func applyStatus(_ value: Any) {
        guard let dict = value as? [String: Any] else { return }
        let updated = CoreStatus(
            app: dict["app"] as? String ?? "SwiftDesk",
            version: dict["version"] as? String ?? "",
            id: dict["id"] as? String ?? "",
            platform: dict["platform"] as? String ?? "",
            hostRunning: dict["host_running"] as? Bool ?? false,
            screenLocked: dict["screen_locked"] as? Bool ?? false,
            singleDisplay: dict["single_display"] as? Bool ?? false,
            virtualDisplayID: dict["virtual_display_id"] as? String ?? "",
            temporaryPassword: dict["temporary_password"] as? String ?? "",
            permanentPasswordSet: dict["permanent_password_set"] as? Bool ?? false,
            approveMode: dict["approve_mode"] as? String ?? ""
        )
        if updated != status { status = updated }
    }
}

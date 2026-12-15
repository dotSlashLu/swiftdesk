// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import CoreVideo
import Foundation
import Network
import SwiftDeskKit

enum CoreError: LocalizedError {
    case notConnected
    case requestFailed(String)

    var message: LocalizedMessage {
        switch self {
        case .notConnected:
            return "SwiftDesk engine is not running."
        case .requestFailed(let detail):
            return LocalizedMessage(detail)
        }
    }

    var errorDescription: String? {
        message.description
    }
}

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
    var hostPreferences: HostPreferences? = nil

    var hostingPaused: Bool { hostPreferences?.incomingEnabled == false }

    var hostStatusTitle: String {
        if hostingPaused { return "Hosting paused" }
        return hostRunning ? "Host running" : "Host stopped"
    }
}

enum RemoteAudioPreference {
    static let storageKey = "defaultRemoteAudioEnabled"
    static let defaultValue = true
}

enum HostPasswordMode: String, CaseIterable {
    case both, temporary, permanent

    var title: String {
        switch self {
        case .both: "Temporary or permanent"
        case .temporary: "Temporary only"
        case .permanent: "Permanent only"
        }
    }
}

enum IncomingPermission: String, CaseIterable {
    case keyboard = "enable-keyboard"
    case clipboard = "enable-clipboard"
    case audio = "enable-audio"
    case fileTransfer = "enable-file-transfer"
    case camera = "enable-camera"
    case portForwarding = "enable-tunnel"

    var title: String {
        switch self {
        case .keyboard: "Keyboard and mouse"
        case .clipboard: "Clipboard sync"
        case .audio: "Remote audio"
        case .fileTransfer: "File transfer"
        case .camera: "Camera access"
        case .portForwarding: "Port forwarding"
        }
    }
}

struct HostPreferences: Equatable {
    let incomingEnabled: Bool
    let passwordMode: HostPasswordMode
    let permissions: [String: Bool]
}

struct NetworkSettings: Equatable {
    static let defaultDirectAccessPort = Int(SwiftDeskProtocol.defaultPort)

    var relay = ""
    var relayToken = ""
    var directAccessEnabled = true
    var directAccessPort = ""
    var lanDiscoveryEnabled = false

    var trimmedDirectAccessPort: String {
        directAccessPort.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var directAccessPortIsValid: Bool {
        let port = trimmedDirectAccessPort
        return port.isEmpty || (UInt16(port) ?? 0) > 0
    }
}

struct PeerDisplay: Equatable, Identifiable {
    var id: Int { Int(displayID) }
    var displayID: UInt32
    var width: Int
    var height: Int
    var x: Int
    var y: Int
    var scale: Double
    var name: String
    var isPrimary = false
    var isVirtual = false
}

extension PeerDisplay {
    init(_ descriptor: DisplayDescriptor) {
        self.init(displayID: descriptor.id, width: descriptor.width, height: descriptor.height,
                  x: 0, y: 0, scale: descriptor.scaleFactor, name: descriptor.name,
                  isPrimary: descriptor.isPrimary, isVirtual: descriptor.isVirtual)
    }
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
    /// Raw BGRA pixel bytes (empty when backed by zero-copy `pixelBuffer`).
    var data: Data
    /// Zero-copy `IOSurface`-backed `CVPixelBuffer` produced by `VideoToolbox`.
    var pixelBuffer: CVPixelBuffer? = nil

    var byteCount: Int {
        stride * height
    }

    func makeImage(shouldInterpolate: Bool = true) -> CGImage? {
        if let pixelBuffer {
            CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let w = CVPixelBufferGetWidth(pixelBuffer)
            let h = CVPixelBufferGetHeight(pixelBuffer)
            let copied = Data(bytes: base, count: rowBytes * h)
            guard let provider = CGDataProvider(data: copied as CFData),
                  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
            else { return nil }
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.union(
                CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)
            )
            return CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: rowBytes, space: colorSpace, bitmapInfo: bitmapInfo,
                provider: provider, decode: nil, shouldInterpolate: shouldInterpolate,
                intent: .defaultIntent
            )
        }

        guard let provider = CGDataProvider(data: data as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)
        )
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: stride, space: colorSpace, bitmapInfo: bitmapInfo,
            provider: provider, decode: nil, shouldInterpolate: shouldInterpolate,
            intent: .defaultIntent
        )
    }
}

/// Native in-process engine coordinator powered by `SwiftDeskKit` (QUIC + CryptoKit + VideoToolbox + ScreenCaptureKit).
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
    @Published private(set) var connectingToCore = false
    @Published private(set) var hostServiceError: LocalizedMessage?
    @Published private(set) var savingHostPreference = false
    @Published private(set) var hostPreferenceError: LocalizedMessage?
    @Published private(set) var directAccessEnabled: Bool?
    @Published private(set) var directAccessPort: String = ""
    @Published private(set) var savingDirectAccess = false
    @Published private(set) var directAccessError: LocalizedMessage?
    @Published private(set) var remoteInputAllowed = true
    @Published private(set) var remoteAudioAllowed = true
    @Published private(set) var remoteClipboardAllowed = true
    @Published private(set) var remoteFileTransferAllowed = true
    @Published private(set) var sessionAudioEnabled = RemoteAudioPreference.defaultValue
    @Published private(set) var clipboardMode = ClipboardSyncMode.defaultValue
    @Published private(set) var clipboardFileSyncEnabled = ClipboardFileSyncPreference.defaultValue
    @Published var showInsecurePrompt = false
    @Published private(set) var displays: [PeerDisplay] = []
    @Published private(set) var remoteDisplayState: RemoteDisplayState?
    @Published private(set) var displayError: LocalizedMessage?
    @Published private(set) var peerSupportsAdaptiveDisplay = false
    @Published private(set) var peerHostname = ""
    @Published private(set) var logLines: [String] = []
    @Published private(set) var discoveredHosts: [DiscoveredHost] = []
    var isPreview = false

    var hasRemoteSession: Bool { sessionID != nil || connectionState == "connecting" }

    var connectionMessage: LocalizedMessage {
        if let sessionTransport, connectionState == sessionTransport.description { return sessionTransport }
        return LocalizedMessage(connectionState)
    }

    var onFrame: ((VideoFrame) -> Void)?
    var onCursorData: ((RemoteCursorData) -> Void)?
    var onCursorID: ((String) -> Void)?
    var onRemoteClipboard: (([ClipboardWireItem]) -> Void)?
    var onFileProgress: ((ClipboardFileProgress) -> Void)?
    private var fileStatus: ClipboardFileProgress?
    private var upload: Task<Void, Never>?
    private var fileCancellation: Task<Void, Never>?
    private var uploadPaths: [String] = []
    private var pasteAfterUpload = false
    var onRemoteClipboardFiles: (() -> Void)?
    var onConnected: (() -> Void)?
    var onSessionClosed: (() -> Void)?

    // MARK: - Native SwiftDeskKit Engine State

    private let defaults = UserDefaults.standard
    private let identity: DeviceIdentity
    private var hostServer: SwiftDeskHost?
    private var hostCaptureEngine: ScreenCaptureEngine?
    private let inputInjector = InputInjector()
    private let hostClipboard = SystemClipboardBridge()
    private var browserGeneration = UUID()
    private var bonjourBrowser: BonjourHostBrowser?

    private var activeClient: SwiftDeskClient?
    private var mockLoopbackHost: SwiftDeskHost?
    private let audioPlayer = MacAudioPlayer()
    private var statsTask: Task<Void, Never>?
    private var firstFrameTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?

    private var temporaryPassword: String
    private var displayRequestID = 0
    private var frameSequence: UInt32 = 0
    private var framesInSecond = 0
    private var lastFrameSize: CGSize = .zero
    private var lastLoggedFrame: String?
    private var sessionTransport: LocalizedMessage?
    private var clipboardSequence: UInt64 = 0

    private enum Keys {
        static let incomingEnabled = "native.host.incomingEnabled"
        static let passwordMode = "native.host.passwordMode"
        static let permanentPassword = "native.host.permanentPassword"
        static let directAccessEnabled = "native.network.directAccessEnabled"
        static let directAccessPort = "native.network.directAccessPort"
        static let lanDiscovery = "native.network.lanDiscovery"
        static let relayServer = "native.network.relayServer"
        static let relayToken = "native.network.relayToken"
        static let permissionPrefix = "native.host.perm."
    }

    private static let logTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    init() {
        let identityURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SwiftDesk/device-identity.key")
        self.identity = (try? DeviceIdentity.loadOrCreate(at: identityURL)) ?? DeviceIdentity()
        self.temporaryPassword = Self.generateTemporaryPassword()
    }

    private static func generateTemporaryPassword() -> String {
        let chars = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
        let bytes = AuthHandshake.randomBytes(6)
        return String(bytes.map { chars[Int($0) % chars.count] })
    }

    // MARK: - Logging

    func log(_ message: String) {
        let line = "\(Self.logTime.string(from: Date()))  \(message)"
        Self.appendToLogFile(line)
        DispatchQueue.main.async {
            self.logLines.append(line)
            if self.logLines.count > 300 {
                self.logLines.removeFirst(self.logLines.count - 300)
            }
        }
    }

    private static let logFileQueue = DispatchQueue(label: "com.swiftdesk.logfile", qos: .utility)

    private static func appendToLogFile(_ line: String) {
        let url = coreLogURL
        logFileQueue.async {
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = Data((line + "\n").utf8)
            if FileManager.default.fileExists(atPath: url.path),
               let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    static var coreLogURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/SwiftDesk/swiftdesk.log")
    }

    func copyCoreLogToPasteboard() {
        let text = logLines.suffix(240).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        log("copied last \(min(240, logLines.count)) log lines to clipboard")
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

    // MARK: - Engine Lifecycle (In-Process SwiftDeskKit)

    func connect() {
        guard !isPreview else { return }
        guard !connected, !connectingToCore else { return }
        connectingToCore = true
        hostServiceError = nil
        lastError = nil

        let incomingEnabled = defaults.object(forKey: Keys.incomingEnabled) as? Bool ?? true
        let directEnabled = defaults.object(forKey: Keys.directAccessEnabled) as? Bool ?? true
        let lanEnabled = defaults.object(forKey: Keys.lanDiscovery) as? Bool ?? false
        directAccessEnabled = directEnabled
        directAccessPort = defaults.string(forKey: Keys.directAccessPort) ?? ""

        if lanEnabled {
            startBonjourBrowser()
        }

        Task { @MainActor in
            defer { self.connectingToCore = false }
            self.connected = true
            self.restartingCore = false
            self.publishStatus(hostRunning: false)
            if incomingEnabled && directEnabled {
                await self.startHostServer()
            } else {
                self.log("native SwiftDeskKit engine ready (hosting paused)")
            }
        }
    }

    func shutdownCore() {
        guard !isPreview else { return }
        log("stopping native SwiftDeskKit engine")
        closeSession()
        bonjourBrowser?.stop()
        bonjourBrowser = nil
        discoveredHosts = []
        let host = hostServer
        hostServer = nil
        Task { await host?.stop() }
        connected = false
    }

    func restartCore() {
        guard connected, !restartingCore, !isPreview else { return }
        restartingCore = true
        hostServiceError = nil
        closeSession()
        Task { @MainActor in
            await stopHostServer()
            let incomingEnabled = defaults.object(forKey: Keys.incomingEnabled) as? Bool ?? true
            let directEnabled = defaults.object(forKey: Keys.directAccessEnabled) as? Bool ?? true
            if incomingEnabled && directEnabled {
                await startHostServer()
            }
            restartingCore = false
            log("native host service restarted")
        }
    }

    func refreshStatus() {
        guard connected, !isPreview else { return }
        publishStatus(hostRunning: hostServer != nil)
    }

    private func startBonjourBrowser() {
        bonjourBrowser?.stop()
        let generation = UUID()
        browserGeneration = generation
        let browser = BonjourHostBrowser { [weak self] hosts in
            Task { @MainActor in
                guard let self, self.bonjourBrowser != nil, self.browserGeneration == generation else { return }
                // Filter out our own Mac's advertisement.
                self.discoveredHosts = hosts.filter { $0.deviceID != self.identity.deviceID }
            }
        }
        browser.start()
        bonjourBrowser = browser
    }

    private func configuredRelay() -> RelayServerConfiguration? {
        let host = (defaults.string(forKey: Keys.relayServer) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let token = (defaults.string(forKey: Keys.relayToken) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return RelayServerConfiguration(userInput: host, authToken: token)
    }

    private func startHostServer() async {
        await stopHostServer()
        let portString = (defaults.string(forKey: Keys.directAccessPort) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let desiredPort = UInt16(portString) ?? SwiftDeskProtocol.defaultPort
        let lanDiscovery = defaults.object(forKey: Keys.lanDiscovery) as? Bool ?? false
        let effectivePassword = currentHostPassword()
        let relayConfig = configuredRelay()

        let capture = ScreenCaptureEngine()
        let injector = inputInjector
        capture.onActiveDisplayChanged = { [weak self] displayID in
            injector.setActiveDisplay(displayID)
            let bounds = CGDisplayBounds(displayID)
            Task { @MainActor in
                self?.log("host active display=\(displayID) bounds=\(Int(bounds.origin.x)),\(Int(bounds.origin.y)) \(Int(bounds.width))x\(Int(bounds.height))")
            }
        }
        hostCaptureEngine = capture
        let clipboard = hostClipboard
        let hostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName

        let permissions = currentHostPreferences().permissions
        let allowFiles = permissions[IncomingPermission.clipboard.rawValue] == true &&
            permissions[IncomingPermission.fileTransfer.rawValue] == true
        let files = FileTransferHandlers(
            allowed: { [weak self] in
                let prefs = self?.currentHostPreferences().permissions
                return prefs?[IncomingPermission.clipboard.rawValue] == true &&
                    prefs?[IncomingPermission.fileTransfer.rawValue] == true
            },
            receive: { ClipboardPolicy.writeFiles($0, to: .general) },
            copiedFiles: {
                guard permissions[IncomingPermission.keyboard.rawValue] == true else { return Task { [] } }
                let before = NSPasteboard.general.changeCount
                return Task { @MainActor in
                    for _ in 0..<15 {
                        try? await Task.sleep(for: .milliseconds(50))
                        guard !Task.isCancelled else { return [] }
                        if NSPasteboard.general.changeCount != before {
                            if case .files(let paths) = ClipboardPolicy.inspect(pasteboard: .general) {
                                return paths.map { URL(fileURLWithPath: $0) }
                            }
                            break
                        }
                    }
                    return []
                }
            }
        )
        let host = SwiftDeskHost(
            configuration: SwiftDeskHostConfiguration(
                files: allowFiles ? files : nil,
                identity: identity,
                hostName: hostName,
                port: desiredPort,
                password: effectivePassword,
                advertiseBonjour: lanDiscovery,
                lockScreenOnDisconnect: true,
                relay: relayConfig,
                onRelayStatusChange: { [weak self] online, err in
                    Task { @MainActor in
                        if online {
                            self?.log("relay connected (\(relayConfig?.baseURL.absoluteString ?? "")) as \(self?.identity.deviceID ?? "")")
                        } else if let err {
                            self?.log("relay status: \(err)")
                        }
                    }
                },
                frameSource: capture,
                onInputEvent: { event in
                    if permissions[IncomingPermission.keyboard.rawValue] == true { injector.inject(event) }
                },
                onClipboard: { payload in
                    if permissions[IncomingPermission.clipboard.rawValue] == true { clipboard.applyRemotePayload(payload) }
                }
            )
        )

        do {
            let boundPort = try await host.start()
            hostServer = host
            hostServiceError = nil
            publishStatus(hostRunning: true)
            let relayNote = relayConfig.map { " + relay \($0.baseURL.absoluteString)" } ?? ""
            let ax = InputInjector.hasAccessibilityPermission()
            let post = InputInjector.hasPostEventPermission()
            let scr = ScreenCaptureEngine.hasScreenRecordingPermission()
            log("native QUIC host listening on UDP port \(boundPort)\(relayNote) (ID \(identity.deviceID), perm scr=\(scr) ax=\(ax) post=\(post))")
        } catch {
            hostServer = nil
            hostServiceError = LocalizedMessage(error: error)
            publishStatus(hostRunning: false)
            log("failed to start QUIC host: \(error.localizedDescription)")
        }
    }

    private func stopHostServer() async {
        let current = hostServer
        hostServer = nil
        if let current {
            await current.stop()
        }
        publishStatus(hostRunning: false)
    }

    private func currentHostPassword() -> String {
        let mode = HostPasswordMode(rawValue: defaults.string(forKey: Keys.passwordMode) ?? "") ?? .both
        let permanent = defaults.string(forKey: Keys.permanentPassword) ?? ""
        switch mode {
        case .permanent:
            return permanent.isEmpty ? temporaryPassword : permanent
        case .temporary:
            return temporaryPassword
        case .both:
            return permanent.isEmpty ? temporaryPassword : permanent
        }
    }

    private func currentHostPreferences() -> HostPreferences {
        let incoming = defaults.object(forKey: Keys.incomingEnabled) as? Bool ?? true
        let mode = HostPasswordMode(rawValue: defaults.string(forKey: Keys.passwordMode) ?? "") ?? .both
        var perms: [String: Bool] = [:]
        for perm in IncomingPermission.allCases {
            let key = Keys.permissionPrefix + perm.rawValue
            perms[perm.rawValue] = defaults.object(forKey: key) as? Bool ?? true
        }
        return HostPreferences(incomingEnabled: incoming, passwordMode: mode, permissions: perms)
    }

    private func publishStatus(hostRunning: Bool) {
        let prefs = currentHostPreferences()
        let permanent = defaults.string(forKey: Keys.permanentPassword) ?? ""
        let updated = CoreStatus(
            app: "SwiftDesk",
            version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0",
            id: identity.deviceID,
            platform: "macOS",
            hostRunning: hostRunning && prefs.incomingEnabled,
            screenLocked: false,
            singleDisplay: false,
            virtualDisplayID: "",
            temporaryPassword: temporaryPassword,
            permanentPasswordSet: !permanent.isEmpty,
            approveMode: prefs.passwordMode.rawValue,
            hostPreferences: prefs
        )
        if updated != status { status = updated }
    }

    // MARK: - Host Settings & Permissions

    func setPermanentPassword(_ password: String, completion: ((Bool) -> Void)? = nil) {
        defaults.set(password, forKey: Keys.permanentPassword)
        lastError = nil
        publishStatus(hostRunning: hostServer != nil)
        Task { @MainActor in
            if hostServer != nil {
                await startHostServer()
            }
            completion?(true)
        }
    }

    func usePasswordApproval(completion: @escaping (Bool) -> Void) {
        defaults.set(HostPasswordMode.both.rawValue, forKey: Keys.passwordMode)
        publishStatus(hostRunning: hostServer != nil)
        completion(true)
    }

    func hostPermissions(
        requesting permission: HostPermission? = nil,
        completion: @escaping (Result<HostPermissionSnapshot, Error>) -> Void
    ) {
        if let permission {
            switch permission {
            case .screenRecording:
                _ = ScreenCaptureEngine.requestScreenRecordingPermission()
            case .accessibility:
                let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(opts)
                _ = CGRequestPostEventAccess()
            }
        }

        let snapshot = HostPermissionSnapshot(
            screenRecording: ScreenCaptureEngine.hasScreenRecordingPermission(),
            accessibility: InputInjector.hasAccessibilityPermission(),
            inputControl: InputInjector.hasPostEventPermission()
        )
        completion(.success(snapshot))
    }

    func setHostPreference(_ name: String, value: Any) {
        guard connected, !isPreview else { return }
        savingHostPreference = true
        hostPreferenceError = nil
        if name == "incoming_enabled", let enabled = value as? Bool {
            defaults.set(enabled, forKey: Keys.incomingEnabled)
            Task { @MainActor in
                let directEnabled = defaults.object(forKey: Keys.directAccessEnabled) as? Bool ?? true
                if enabled && directEnabled {
                    await startHostServer()
                } else {
                    await stopHostServer()
                }
                savingHostPreference = false
            }
            return
        }
        if name == "password_mode", let mode = value as? String {
            defaults.set(mode, forKey: Keys.passwordMode)
            publishStatus(hostRunning: hostServer != nil)
            Task { @MainActor in
                if hostServer != nil { await startHostServer() }
                savingHostPreference = false
            }
            return
        }
        if let boolVal = value as? Bool {
            defaults.set(boolVal, forKey: Keys.permissionPrefix + name)
            if hostServer != nil {
                Task { @MainActor in await startHostServer() }
            }
            publishStatus(hostRunning: hostServer != nil)
        }
        savingHostPreference = false
    }

    func setIncomingEnabled(_ enabled: Bool) {
        if isPreview {
            if var current = status, let prefs = current.hostPreferences {
                current.hostPreferences = HostPreferences(
                    incomingEnabled: enabled,
                    passwordMode: prefs.passwordMode,
                    permissions: prefs.permissions
                )
                current.hostRunning = enabled
                status = current
            }
            return
        }
        setHostPreference("incoming_enabled", value: enabled)
    }

    func refreshDirectAccessState() {
        guard connected, !isPreview else { return }
        directAccessEnabled = defaults.object(forKey: Keys.directAccessEnabled) as? Bool ?? true
        directAccessPort = defaults.string(forKey: Keys.directAccessPort) ?? ""
    }

    func setDirectAccessEnabled(_ enabled: Bool) {
        if isPreview {
            directAccessEnabled = enabled
            return
        }
        defaults.set(enabled, forKey: Keys.directAccessEnabled)
        directAccessEnabled = enabled
        directAccessError = nil
        Task { @MainActor in
            let incoming = defaults.object(forKey: Keys.incomingEnabled) as? Bool ?? true
            if enabled && incoming {
                await startHostServer()
            } else {
                await stopHostServer()
            }
        }
    }

    func usePreviewStatus(
        incomingEnabled: Bool = true,
        permanentPasswordSet: Bool = true,
        directAccessEnabled: Bool = true
    ) {
        connected = true
        self.directAccessEnabled = directAccessEnabled
        self.directAccessPort = ""
        status = CoreStatus(
            app: "SwiftDesk",
            version: "0.1.0",
            id: "A4F9-2B1C-8E3D-7F01",
            platform: "macOS",
            hostRunning: incomingEnabled,
            screenLocked: false,
            singleDisplay: false,
            virtualDisplayID: "",
            temporaryPassword: "••••••",
            permanentPasswordSet: permanentPasswordSet,
            approveMode: "both",
            hostPreferences: HostPreferences(
                incomingEnabled: incomingEnabled,
                passwordMode: .both,
                permissions: Dictionary(uniqueKeysWithValues: IncomingPermission.allCases.map { ($0.rawValue, true) })
            )
        )
    }

    func loadNetworkSettings(completion: @escaping (Result<NetworkSettings, Error>) -> Void) {
        let relayStr = defaults.string(forKey: Keys.relayServer) ?? ""
        let tokenStr = defaults.string(forKey: Keys.relayToken) ?? ""
        let settings = NetworkSettings(
            relay: relayStr,
            relayToken: tokenStr,
            directAccessEnabled: defaults.object(forKey: Keys.directAccessEnabled) as? Bool ?? true,
            directAccessPort: defaults.string(forKey: Keys.directAccessPort) ?? "",
            lanDiscoveryEnabled: defaults.object(forKey: Keys.lanDiscovery) as? Bool ?? false
        )
        directAccessEnabled = settings.directAccessEnabled
        directAccessPort = settings.trimmedDirectAccessPort
        directAccessError = nil
        completion(.success(settings))
    }

    func saveNetworkSettings(_ network: NetworkSettings, completion: @escaping (Result<Void, Error>) -> Void) {
        let chosenRelay = network.relay.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(chosenRelay, forKey: Keys.relayServer)
        defaults.set(network.relayToken.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.relayToken)
        defaults.set(network.directAccessEnabled, forKey: Keys.directAccessEnabled)
        defaults.set(network.trimmedDirectAccessPort, forKey: Keys.directAccessPort)
        defaults.set(network.lanDiscoveryEnabled, forKey: Keys.lanDiscovery)

        directAccessEnabled = network.directAccessEnabled
        directAccessPort = network.trimmedDirectAccessPort
        directAccessError = nil
        lastError = nil

        if network.lanDiscoveryEnabled {
            startBonjourBrowser()
        } else {
            bonjourBrowser?.stop()
            bonjourBrowser = nil
            discoveredHosts = []
        }

        Task { @MainActor in
            let incoming = defaults.object(forKey: Keys.incomingEnabled) as? Bool ?? true
            if network.directAccessEnabled && incoming {
                await startHostServer()
            } else {
                await stopHostServer()
            }
            log("network settings saved")
            completion(.success(()))
        }
    }

    // MARK: - Remote Viewer Session (SwiftDeskClient over QUIC)

    func startSession(
        peer: String,
        password: String,
        rememberPassword: Bool = false,
        useSavedPassword: Bool? = nil,
        forceRelay: Bool,
        audioEnabled: Bool = RemoteAudioPreference.defaultValue,
        clipboardMode: ClipboardSyncMode = ClipboardSyncMode.defaultValue,
        fileCopyPaste: Bool = ClipboardFileSyncPreference.defaultValue,
        imageQuality: StreamImageQuality = .balanced,
        targetFPS: Int = 60
    ) {
        let trimmedPeer = SavedHosts.normalize(peer)
        guard !trimmedPeer.isEmpty else {
            lastError = "Enter a Mac address or select a discovered Mac."
            return
        }
        guard connected else {
            lastError = "SwiftDesk is disconnected. Open the app again to reconnect."
            return
        }

        closeSession()
        let newSessionID = UUID()
        sessionID = newSessionID
        peerID = trimmedPeer
        remoteAudioAllowed = true
        remoteClipboardAllowed = true
        remoteFileTransferAllowed = false
        sessionAudioEnabled = audioEnabled
        self.clipboardMode = clipboardMode
        self.clipboardFileSyncEnabled = fileCopyPaste
        passwordRequested = false
        lastError = nil
        displayError = nil
        connectionState = "connecting"
        log("session.start peer=\(trimmedPeer) audio=\(audioEnabled) quality=\(imageQuality.rpcValue)")

        if isPreview {
            return
        }

        connectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var usedSavedCredential = false
            do {
                let bitrate = Self.bitrate(for: imageQuality)
                let clampedFPS = max(15, min(targetFPS, 120))
                let prefs = SessionPreferences(
                    preferredCodec: .hevc,
                    targetFPS: clampedFPS,
                    initialBitrateBps: bitrate,
                    audioEnabled: audioEnabled,
                    clipboardEnabled: clipboardMode.isEnabled,
                    adaptiveDisplay: true
                )

                var targetEndpoint: NWEndpoint?
                var useRelayConfig: RelayServerConfiguration?
                var effectivePassword = password

                var discoveredID: String?
                if trimmedPeer.lowercased() == "mock" {
                    let mockIdentity = DeviceIdentity()
                    let mockHost = SwiftDeskHost(
                        configuration: SwiftDeskHostConfiguration(
                            identity: mockIdentity,
                            hostName: "Mock Mac (QUIC Loopback)",
                            port: 0,
                            password: "",
                            advertiseBonjour: false,
                            frameSource: SyntheticFrameSource(width: 1280, height: 720, scaleFactor: 2.0)
                        )
                    )
                    let port = try await mockHost.start()
                    self.mockLoopbackHost = mockHost
                    targetEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
                    effectivePassword = ""
                } else if !forceRelay, let bonjourMatch = self.discoveredHosts.first(where: {
                    $0.deviceID.caseInsensitiveCompare(trimmedPeer) == .orderedSame
                }) {
                    targetEndpoint = bonjourMatch.endpoint
                    discoveredID = bonjourMatch.deviceID
                } else if looksLikeDeviceID(trimmedPeer) || forceRelay {
                    guard let relayCfg = self.configuredRelay() else {
                        throw CoreError.requestFailed("Configure your SwiftDesk Relay server in Settings → Network to connect by Device ID.")
                    }
                    useRelayConfig = relayCfg
                } else {
                    targetEndpoint = try Self.parseEndpoint(trimmedPeer)
                }

                let isMockPeer = trimmedPeer.lowercased() == "mock"
                let canLoadSavedPassword = (useSavedPassword ?? rememberPassword) && !isMockPeer
                let canSavePassword = rememberPassword && !isMockPeer
                if canLoadSavedPassword, password.isEmpty {
                    do {
                        if let saved = try ConnectionCredential.load(for: trimmedPeer) {
                            effectivePassword = saved.password
                            if !saved.hostDeviceID.isEmpty {
                                discoveredID = saved.hostDeviceID
                            }
                            usedSavedCredential = true
                        }
                    } catch {
                        self.log("Could not load saved password: \(error.localizedDescription)")
                    }
                }

                let client = SwiftDeskClient(
                    configuration: SwiftDeskClientConfiguration(
                        files: self.fileHandlers(for: newSessionID),
                        identity: self.identity,
                        clientName: Host.current().localizedName ?? "SwiftDesk Mac",
                        password: effectivePassword,
                        expectedHostDeviceID: discoveredID,
                        preferences: prefs
                    )
                )

                let player = self.audioPlayer
                player.muted = !audioEnabled
                client.setCallbacks(
                    onVideoFrame: { [weak self] decoded in
                        Task { @MainActor in
                            self?.handleDecodedFrame(decoded, session: newSessionID)
                        }
                    },
                    onAudioPCM: { pcm in
                        player.enqueuePCM(pcm)
                    },
                    onClipboard: { [weak self] payload in
                        Task { @MainActor in
                            self?.handleRemoteClipboard(payload)
                        }
                    },
                    onDisplayList: { [weak self] list in
                        Task { @MainActor in
                            guard let self, self.sessionID == newSessionID else { return }
                            self.applyDisplayList(list)
                        }
                    },
                    onCursorShape: { [weak self] shape in
                        Task { @MainActor in
                            self?.handleRemoteCursorShape(shape)
                        }
                    },
                    onDisconnect: { [weak self] err in
                        Task { @MainActor in
                            guard let self, self.sessionID == newSessionID else { return }
                            if let err {
                                self.lastError = LocalizedMessage(error: err)
                            }
                            self.connectionState = "closed"
                            self.clearSession()
                        }
                    }
                )

                let info: ConnectedSessionInfo
                let isRelayPath: Bool
                if let relayCfg = useRelayConfig {
                    isRelayPath = true
                    info = try await client.connectViaRelay(relayCfg, targetDeviceID: trimmedPeer)
                } else if let endpoint = targetEndpoint {
                    isRelayPath = false
                    info = try await client.connect(to: endpoint)
                } else {
                    throw CoreError.requestFailed("Unable to resolve connection target.")
                }

                guard !Task.isCancelled, self.sessionID == newSessionID else {
                    await client.disconnect()
                    return
                }

                self.activeClient = client
                self.remoteFileTransferAllowed = info.negotiated.fileTransferAccepted == true
                self.peerHostname = info.hostName
                self.peerSupportsAdaptiveDisplay = true
                self.applyDisplayList(info.displays)
                let transport = LocalizedMessage(isRelayPath ? "connected · Relay (E2EE)" : "connected · QUIC (direct)")
                self.sessionTransport = transport
                self.connectionState = transport.description
                self.sessionQuality = SessionQuality(fps: [:], speed: nil, delay: nil, codec: "HEVC")
                self.sessionReady = true
                self.passwordRequested = false
                self.lastError = nil
                self.log("connected to \(info.hostName) (\(info.hostDeviceID)) via \(isRelayPath ? "E2EE Relay" : "Direct QUIC") + HEVC")
                if canSavePassword, !password.isEmpty {
                    do {
                        try ConnectionCredential(password: password, hostDeviceID: info.hostDeviceID).save(for: trimmedPeer)
                    } catch {
                        self.log("Could not save the connection password: \(error.localizedDescription)")
                    }
                }
                self.onConnected?()
                self.watchFirstFrame(for: newSessionID)
                self.startStatsLoop(for: newSessionID, client: client)
            } catch let authErr as AuthHandshakeError {
                guard self.sessionID == newSessionID else { return }
                switch authErr {
                case .authenticationRejected(let reason):
                    self.passwordRequested = true
                    self.lastError = LocalizedMessage(reason)
                    self.connectionState = "authentication required"
                case .unexpectedHostDeviceID where usedSavedCredential:
                    self.passwordRequested = true
                    self.lastError = LocalizedMessage(error: authErr)
                    self.connectionState = "authentication required"
                default:
                    self.clearSession()
                    self.lastError = LocalizedMessage(error: authErr)
                    self.connectionState = "failed"
                }
                self.log("auth failed: \(authErr.localizedDescription)")
            } catch {
                guard self.sessionID == newSessionID else { return }
                self.clearSession()
                self.lastError = LocalizedMessage(error: error)
                self.connectionState = "failed"
                self.log("session failed: \(error.localizedDescription)")
            }
        }
    }

    func continueInsecureConnection() {
        showInsecurePrompt = false
    }

    func rejectInsecureConnection() {
        showInsecurePrompt = false
        closeSession()
    }

    func closeSession() {
        connectTask?.cancel()
        connectTask = nil
        statsTask?.cancel()
        statsTask = nil
        audioPlayer.stop()

        let client = activeClient
        activeClient = nil
        let mockHost = mockLoopbackHost
        mockLoopbackHost = nil

        if client != nil || mockHost != nil {
            Task {
                await client?.disconnect()
                await mockHost?.stop()
            }
        }
        clearSession()
        lastError = nil
        connectionState = "idle"
    }

    private func clearSession() {
        firstFrameTask?.cancel()
        firstFrameTask = nil
        upload?.cancel()
        upload = nil
        uploadPaths = []
        fileStatus = nil
        pasteAfterUpload = false
        remoteInputAllowed = true
        remoteAudioAllowed = true
        remoteClipboardAllowed = true
        remoteFileTransferAllowed = true
        sessionAudioEnabled = RemoteAudioPreference.defaultValue
        clipboardMode = ClipboardSyncMode.defaultValue
        clipboardFileSyncEnabled = ClipboardFileSyncPreference.defaultValue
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
        framesInSecond = 0
        lastFrameSize = .zero
        onSessionClosed?()
    }

    // MARK: - Adaptive Display, Quality, Audio, Clipboard, Input

    func sendViewport(
        session id: UUID,
        width: Int,
        height: Int,
        hidpi: RetinaSharpness = .auto,
        clientScale: CGFloat = 1,
        clientPhysicalSize: CGSize = .zero
    ) {
        guard sessionID == id, sessionReady, width > 0, height > 0 else { return }
        displayRequestID += 1
        let reqID = displayRequestID
        displayError = nil

        guard let client = activeClient else { return }
        let effectiveScale: Double
        switch hidpi {
        case .off: effectiveScale = 1.0
        case .on: effectiveScale = 2.0
        case .auto: effectiveScale = max(1.0, Double(clientScale))
        }

        Task { @MainActor [weak self] in
            do {
                let ack = try await client.requestViewportResize(
                    widthPoints: width,
                    heightPoints: height,
                    scaleFactor: effectiveScale
                )
                self?.applyResizeOutcome(
                    session: id,
                    requestID: reqID,
                    error: ack.accepted ? nil : (ack.errorMessage ?? "The virtual display could not resize")
                )
            } catch {
                self?.applyResizeOutcome(session: id, requestID: reqID, error: error.localizedDescription)
            }
        }
    }

    /// Applies an adaptive resize outcome while ensuring stale responses never overwrite newer ones.
    func applyResizeOutcome(session id: UUID, requestID: Int, error: String?) {
        guard sessionID == id else { return }
        guard requestID == 0 || requestID == displayRequestID else { return }
        if let error, !error.isEmpty {
            displayError = LocalizedMessage(error)
        } else if requestID != 0 {
            if lastError == displayError { lastError = nil }
            displayError = nil
        }
    }

    /// Preview/test helper to mark a session connected without opening a network socket.
    func simulatePreviewSessionConnected(session id: UUID) {
        sessionID = id
        sessionReady = true
        peerSupportsAdaptiveDisplay = true
        connectionState = "connected"
    }

    func setFPS(_ fps: Int) {
        let clamped = max(15, min(fps, 120))
        log("target fps updated to \(clamped)")
        guard let client = activeClient else { return }
        Task { try? await client.updateFPS(clamped) }
    }

    func setImageQuality(_ quality: StreamImageQuality) {
        guard let client = activeClient else { return }
        let bps = Self.bitrate(for: quality)
        Task { try? await client.updateBitrate(bps) }
    }

    func setSessionAudioEnabled(_ enabled: Bool) {
        guard sessionID != nil, remoteAudioAllowed else { return }
        sessionAudioEnabled = enabled
        audioPlayer.muted = !enabled
    }

    func setSessionClipboard(mode: ClipboardSyncMode, fileSync: Bool) {
        clipboardMode = mode
        clipboardFileSyncEnabled = fileSync
        if !fileSync || !mode.allowsOutgoing { cancelClipboardFilePaste() }
    }

    func pushClipboard(_ items: [ClipboardWireItem]) {
        guard let client = activeClient, sessionReady, remoteClipboardAllowed, !items.isEmpty else { return }
        clipboardSequence += 1
        let seq = clipboardSequence
        if let textItem = items.first(where: { $0.format == "text" }), let text = textItem.text {
            let payload = ClipboardPayload(kind: .plainText, data: Data(text.utf8), sequence: seq)
            Task { try? await client.sendClipboard(payload) }
        } else if let imgItem = items.first(where: { $0.format == "image_png" }),
                  let b64 = imgItem.base64,
                  let data = Data(base64Encoded: b64)
        {
            let payload = ClipboardPayload(kind: .pngImage, data: data, sequence: seq)
            Task { try? await client.sendClipboard(payload) }
        }
    }

    private func fileHandlers(for session: UUID) -> FileTransferHandlers {
        FileTransferHandlers(allowed: { [weak self] in
            guard let self else { return false }
            return sessionID == session && clipboardFileSyncEnabled && clipboardMode.isEnabled
        }, receive: { [weak self] urls in
            guard let self, sessionID == session, clipboardMode.allowsIncoming, clipboardFileSyncEnabled,
                  ClipboardPolicy.writeFiles(urls, to: .general) else { return false }
            onRemoteClipboardFiles?()
            return true
        }, progress: { [weak self] progress in
            guard let self, sessionID == session else { return }
            let status = ClipboardFileProgress(
                active: !progress.finished && !progress.canceled && progress.error == nil,
                percent: progress.totalBytes > 0 ? Double(progress.bytes) / Double(progress.totalBytes) : 0,
                completedBytes: progress.bytes, totalBytes: progress.totalBytes, fileCount: progress.count,
                completedFiles: progress.completed, currentFile: progress.name, isFinished: progress.finished,
                isCanceled: progress.canceled, isFailed: progress.error != nil, error: progress.error)
            fileStatus = status
            onFileProgress?(status)
        })
    }

    @discardableResult
    func pushClipboardFiles(_ paths: [String], paste: Bool = false) -> Bool {
        guard let client = activeClient, sessionReady, clipboardMode.allowsOutgoing,
              clipboardFileSyncEnabled, remoteFileTransferAllowed, !paths.isEmpty, upload == nil else { return false }
        let cancellation = fileCancellation
        uploadPaths = paths
        pasteAfterUpload = paste
        upload = Task { [weak self] in
            defer {
                if !Task.isCancelled, self?.activeClient === client {
                    self?.upload = nil
                    self?.uploadPaths = []
                    self?.pasteAfterUpload = false
                }
            }
            do {
                await cancellation?.value
                try Task.checkCancellation()
                try await client.sendFiles(paths.map { URL(fileURLWithPath: $0) })
                guard !Task.isCancelled, let self, self.activeClient === client else { return }
                if self.pasteAfterUpload { self.pasteFiles(client) }
            } catch {
                if !Task.isCancelled { self?.log("File transfer: " + error.localizedDescription) }
            }
        }
        return true
    }

    func deferFilePasteIfNeeded(_ paths: [String]) -> Bool {
        guard upload != nil else { return false }
        if uploadPaths != paths {
            cancelClipboardFilePaste()
            return false
        }
        pasteAfterUpload = true
        return true
    }

    private func pasteFiles(_ client: SwiftDeskClient) {
        guard remoteInputAllowed, clipboardFileSyncEnabled, clipboardMode.allowsOutgoing else { return }
        client.enqueueInput(.keyDown(keyCode: 9, modifiers: .command, characters: nil))
        client.enqueueInput(.keyUp(keyCode: 9, modifiers: .command))
    }

    func fetchClipboardFileStatus() async -> ClipboardFileProgress? { fileStatus }

    func cancelClipboardFilePaste() {
        upload?.cancel()
        upload = nil
        uploadPaths = []
        pasteAfterUpload = false
        if let client = activeClient {
            let previous = fileCancellation
            fileCancellation = Task {
                await previous?.value
                await client.cancelFiles()
            }
        }
    }

    @discardableResult
    func sendInput(_ event: [String: Any]) -> Bool {
        guard connected, sessionID != nil, remoteInputAllowed, let client = activeClient else { return false }
        guard let translated = translateInputEvent(event) else { return false }
        client.enqueueInput(translated)
        return true
    }

    func useRemotePhysicalDisplay(_ id: UInt32? = nil) {
        guard let client = activeClient, sessionReady else { return }
        let target = id ?? displays.first { $0.isPrimary && !$0.isVirtual }?.displayID ?? 0
        displayRequestID += 1
        Task {
            do { try await client.selectDisplay(target) }
            catch { if activeClient === client { displayError = LocalizedMessage(error.localizedDescription) } }
        }
    }

    private func applyDisplayList(_ list: [DisplayDescriptor]) {
        let active = list.first { $0.isActive == true } ?? list.first { $0.isPrimary } ?? list.first
        displays = list.map(PeerDisplay.init)
        remoteDisplayState = RemoteDisplayState(
            current: Int(active?.id ?? 0),
            virtualDisplayID: list.first { $0.isVirtual }?.name ?? "",
            screenLocked: false,
            physicalDisplaysDisabled: list.contains { !$0.isVirtual && $0.isDisabled == true },
            deferred: false
        )
    }

    // MARK: - Private Helpers

    // Keep this deadline independent of ping and keyframe writes. Both can hang
    // while a relay connection is still alive but no picture is arriving.
    func watchFirstFrame(for id: UUID, retryAfter: Duration = .seconds(3),
                         timeout: Duration = .seconds(20)) {
        firstFrameTask?.cancel()
        guard lastFrameSize == .zero else { return }
        firstFrameTask = Task { [weak self] in
            let clock = ContinuousClock()
            let start = clock.now
            for delay in [retryAfter, retryAfter * 3, timeout] {
                do { try await clock.sleep(until: start + min(delay, timeout)) }
                catch { return }
                guard let self, !Task.isCancelled, self.sessionID == id,
                      self.lastFrameSize == .zero else { return }
                if delay >= timeout || clock.now >= start + timeout {
                    self.log("Timed out waiting for first decoded video frame")
                    self.closeSession()
                    self.connectionState = "failed"
                    self.lastError = "Timed out waiting for the remote screen. Please reconnect."
                    return
                }
                if let client = self.activeClient {
                    Task { try? await client.requestKeyframe() }
                }
            }
        }
    }

    private func handleDecodedFrame(_ decoded: DecodedVideoFrame, session: UUID) {
        guard sessionID == session else { return }
        if firstFrameTask != nil {
            firstFrameTask?.cancel()
            firstFrameTask = nil
        }
        frameSequence &+= 1
        framesInSecond += 1
        lastFrameSize = CGSize(width: decoded.width, height: decoded.height)

        let rowBytes = CVPixelBufferGetBytesPerRow(decoded.pixelBuffer)
        let frame = VideoFrame(
            session: session,
            display: remoteDisplayState?.current ?? 0,
            displayName: displays.first { $0.id == remoteDisplayState?.current }?.name ?? "",
            width: decoded.width,
            height: decoded.height,
            stride: rowBytes,
            seq: frameSequence,
            data: Data(),
            pixelBuffer: decoded.pixelBuffer
        )
        onFrame?(frame)
    }

    private func handleRemoteCursorShape(_ shape: CursorShape) {
        if let rgba = shape.rgba {
            let data = RemoteCursorData(
                id: shape.id,
                width: shape.width,
                height: shape.height,
                hotX: shape.hotX,
                hotY: shape.hotY,
                scale: shape.scale,
                rgba: rgba
            )
            onCursorData?(data)
        } else {
            onCursorID?(shape.id)
        }
    }

    private func handleRemoteClipboard(_ payload: ClipboardPayload) {
        guard clipboardMode.isEnabled else { return }
        switch payload.kind {
        case .plainText:
            if let text = String(data: payload.data, encoding: .utf8) {
                onRemoteClipboard?([ClipboardWireItem(format: "text", text: text)])
            }
        case .pngImage:
            onRemoteClipboard?([ClipboardWireItem(format: "image_png", base64: payload.data.base64EncodedString())])
        }
    }

    private func startStatsLoop(for id: UUID, client: SwiftDeskClient) {
        statsTask?.cancel()
        statsTask = Task { @MainActor [weak self] in
            let clock = ContinuousClock()
            var lastTick = clock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.sessionID == id else { return }
                let now = clock.now
                let elapsed = lastTick.duration(to: now)
                lastTick = now
                let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                let rawFrames = self.framesInSecond
                self.framesInSecond = 0
                let receivedBytes = client.takeReceivedByteCount()
                let fps = elapsedSeconds > 0.1 ? Int((Double(rawFrames) / elapsedSeconds).rounded()) : rawFrames
                let bytesPerSec = elapsedSeconds > 0.1 ? Double(receivedBytes) / elapsedSeconds : Double(receivedBytes)
                let speedText = Self.formatSpeed(bytesPerSecond: bytesPerSec)
                let delayMs = (try? await client.ping()).map { max(1, Int($0.rounded())) }
                let displayKey = String(self.remoteDisplayState?.current ?? 0)
                self.sessionQuality = SessionQuality(
                    fps: [displayKey: fps],
                    speed: speedText,
                    delay: delayMs ?? self.sessionQuality.delay,
                    codec: "HEVC"
                )
            }
        }
    }

    /// Translates UI input event dictionaries into typed `SwiftDeskKit.RemoteInputEvent` values.
    func translateInputEvent(_ dict: [String: Any]) -> RemoteInputEvent? {
        guard let type = dict["type"] as? String else { return nil }
        let mods = parseModifiers(dict)
        let refW = max(1.0, lastFrameSize.width > 0 ? lastFrameSize.width : Double(displays.first?.width ?? 1))
        let refH = max(1.0, lastFrameSize.height > 0 ? lastFrameSize.height : Double(displays.first?.height ?? 1))

        switch type {
        case "mouse_move":
            let x = Double(dict["x"] as? Int ?? 0) / refW
            let y = Double(dict["y"] as? Int ?? 0) / refH
            return .mouseMove(x: x, y: y)

        case "mouse_button":
            let x = Double(dict["x"] as? Int ?? 0) / refW
            let y = Double(dict["y"] as? Int ?? 0) / refH
            let btn = parseMouseButton(dict["button"] as? String ?? "left")
            let down = dict["down"] as? Bool ?? true
            let clickCount = max(1, dict["click_count"] as? Int ?? 1)
            return down ? .mouseDown(button: btn, x: x, y: y, clickCount: clickCount) : .mouseUp(button: btn, x: x, y: y)

        case "mouse_wheel":
            let dx = Double(dict["dx"] as? Int ?? 0)
            let dy = Double(dict["dy"] as? Int ?? 0)
            let precise = dict["precise"] as? Bool ?? true
            return .scroll(deltaX: dx, deltaY: dy, isPrecise: precise)

        case "key":
            guard let rawCode = dict["chr"] as? Int ?? dict["code"] as? Int ?? dict["key_code"] as? Int else {
                if let text = dict["unicode"] as? String, !text.isEmpty {
                    return .textInput(text: text)
                }
                return nil
            }
            let code = UInt16(clamping: rawCode)
            let down = dict["down"] as? Bool ?? true
            return down ? .keyDown(keyCode: code, modifiers: mods, characters: nil) : .keyUp(keyCode: code, modifiers: mods)

        case "unicode", "text":
            if let text = dict["text"] as? String, !text.isEmpty {
                return .textInput(text: text)
            }
            return nil

        default:
            return nil
        }
    }

    private func parseMouseButton(_ raw: String) -> RemoteInputEvent.MouseButton {
        switch raw.lowercased() {
        case "right": return .right
        case "middle", "wheel": return .middle
        default: return .left
        }
    }

    private func parseModifiers(_ dict: [String: Any]) -> RemoteInputEvent.Modifiers {
        var mods: RemoteInputEvent.Modifiers = []
        if dict["shift"] as? Bool == true { mods.insert(.shift) }
        if dict["ctrl"] as? Bool == true { mods.insert(.control) }
        if dict["alt"] as? Bool == true { mods.insert(.option) }
        if dict["command"] as? Bool == true { mods.insert(.command) }
        if dict["capslock"] as? Bool == true { mods.insert(.capsLock) }
        return mods
    }

    static func formatSpeed(bytesPerSecond: Double) -> String {
        let clamped = max(0.0, bytesPerSecond)
        if clamped < 1024 {
            return "\(Int(clamped.rounded())) B/s"
        } else if clamped < 1024 * 1024 {
            return "\(Int((clamped / 1024.0).rounded())) KB/s"
        } else {
            return String(format: "%.1f MB/s", clamped / (1024.0 * 1024.0))
        }
    }

    private static func bitrate(for quality: StreamImageQuality) -> Int {
        switch quality {
        case .best: return 24_000_000      // 24 Mbps (~3.0 MB/s, ideal for LAN / fiber)
        case .balanced: return 8_000_000   // 8 Mbps  (~1.0 MB/s, crisp Retina on WAN)
        case .low: return 2_500_000        // 2.5 Mbps (~312 KB/s, smooth on tight WAN / mobile)
        }
    }

    private static func parseEndpoint(_ address: String) throws -> NWEndpoint {
        // Support IPv6 [host]:port, host:port, or plain host/IP (default port 24800).
        if address.hasPrefix("["), let closeIdx = address.firstIndex(of: "]") {
            let host = String(address[address.index(after: address.startIndex)..<closeIdx])
            let after = address[address.index(after: closeIdx)...]
            let portVal: UInt16
            if after.hasPrefix(":"), let parsed = UInt16(after.dropFirst()) {
                portVal = parsed
            } else {
                portVal = SwiftDeskProtocol.defaultPort
            }
            return .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: portVal)!)
        }

        let parts = address.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2, let portVal = UInt16(parts[1]), portVal > 0 {
            return .hostPort(host: NWEndpoint.Host(String(parts[0])), port: NWEndpoint.Port(rawValue: portVal)!)
        }
        return .hostPort(
            host: NWEndpoint.Host(address),
            port: NWEndpoint.Port(rawValue: SwiftDeskProtocol.defaultPort)!
        )
    }
}

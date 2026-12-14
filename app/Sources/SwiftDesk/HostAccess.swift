import AppKit
import Combine
import Foundation

enum HostPermission: String, CaseIterable, Identifiable, Codable {
    case screenRecording = "screen_recording"
    case accessibility
    case loginHelper = "login_helper"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .screenRecording: "Screen Recording"
        case .accessibility: "Accessibility & input"
        case .loginHelper: "Lock-screen keyboard"
        }
    }
    var icon: String {
        switch self {
        case .screenRecording: "rectangle.inset.filled.and.person.filled"
        case .accessibility: "cursorarrow.motionlines"
        case .loginHelper: "lock.laptopcomputer"
        }
    }
    var purpose: String {
        switch self {
        case .screenRecording: "Lets an authorized connection see this Mac’s screen."
        case .accessibility: "Lets an authorized connection click, type and control apps."
        case .loginHelper: "Adds keyboard input at the macOS lock and login screens."
        }
    }
    var withoutAccess: String {
        switch self {
        case .screenRecording: "Without it, a remote desktop connection cannot display your screen. You can still connect to other Macs."
        case .accessibility: "Without it, screen sharing is view-only. Grant Screen Recording separately to share a picture."
        case .loginHelper: "You can skip this for everyday desktop control. Remote keyboard input at the lock or login screen may be unavailable. FileVault startup unlock is not supported."
        }
    }
}

struct HostPermissionSnapshot: Decodable, Equatable {
    let screenRecording: Bool
    let accessibility: Bool
    let inputControl: Bool
    let helperInstalled: Bool
    let keyboard: LoginHelperPermission

    enum CodingKeys: String, CodingKey {
        case screenRecording = "screen_recording"
        case accessibility
        case inputControl = "input_control"
        case helperInstalled = "helper_installed"
        case keyboard
    }

    func granted(_ permission: HostPermission) -> Bool {
        switch permission {
        case .screenRecording: screenRecording
        case .accessibility: accessibility && inputControl
        case .loginHelper: helperInstalled && keyboard.helperAvailable && keyboard.ready
        }
    }

    var readyForControl: Bool { screenRecording && granted(.accessibility) }

    var summary: String {
        if readyForControl { return "Ready for remote control" }
        if screenRecording { return "Ready for view-only sharing" }
        return "Screen sharing needs permission"
    }
}

@MainActor
final class HostAccess: ObservableObject {
    @Published private(set) var snapshot: HostPermissionSnapshot?
    @Published private(set) var checking = false
    @Published private(set) var requesting: HostPermission?
    @Published private(set) var installing = false
    @Published private(set) var restartingHelper = false
    @Published private(set) var lastChecked: Date?
    @Published private(set) var error: LocalizedMessage?
    @Published private(set) var operationError: LocalizedMessage?
    @Published var expanded: HostPermission? {
        didSet { defaults?.set(expanded?.rawValue, forKey: "hostSetup.expanded") }
    }
    @Published private(set) var pendingPermission: HostPermission? {
        didSet { defaults?.set(pendingPermission?.rawValue, forKey: "hostSetup.pending") }
    }

    private let core: CoreClient
    private let defaults: UserDefaults?
    private var generation = UUID()

    init(core: CoreClient, defaults: UserDefaults? = .standard) {
        self.core = core
        self.defaults = defaults
        expanded = defaults?.string(forKey: "hostSetup.expanded").flatMap(HostPermission.init(rawValue:))
            ?? .screenRecording
        pendingPermission = defaults?.string(forKey: "hostSetup.pending").flatMap(HostPermission.init(rawValue:))
    }

    var busy: Bool { checking || requesting != nil || installing || restartingHelper || core.restartingCore }

    func refresh() {
        guard core.connected, !busy, !core.isPreview else { return }
        checking = true
        let token = generation
        core.hostPermissions { [weak self] result in
            guard let self, self.generation == token else { return }
            self.checking = false
            self.apply(result)
        }
    }

    func disconnected() {
        generation = UUID()
        checking = false
        requesting = nil
        snapshot = nil
        lastChecked = nil
    }

    func request(_ permission: HostPermission) {
        guard core.connected, !busy, !core.isPreview else { return }
        expanded = permission
        pendingPermission = permission
        requesting = permission
        error = nil
        operationError = nil
        let token = generation
        if permission == .loginHelper {
            core.keyboardPermission(requestAccess: true) { [weak self] result in
                guard let self, self.generation == token else { return }
                self.requesting = nil
                if result == nil { self.error = "Couldn’t reach the login helper. Check its installation, then try again." }
                self.refresh()
            }
        } else {
            core.hostPermissions(requesting: permission) { [weak self] result in
                guard let self, self.generation == token else { return }
                self.requesting = nil
                self.apply(result)
            }
        }
    }

    private func apply(_ result: Result<HostPermissionSnapshot, Error>) {
        switch result {
        case .success(let snapshot):
            applySnapshot(snapshot)
        case .failure(let error):
            // A stale "Allowed" label must not survive a failed check.
            snapshot = nil
            lastChecked = nil
            self.error = LocalizedMessage("Couldn’t check permissions. %@", LocalizedMessage(error: error))
        }
    }

    func applySnapshot(_ snapshot: HostPermissionSnapshot) {
        let previous = self.snapshot
        self.snapshot = snapshot
        lastChecked = Date()
        error = nil
        let completedPending = pendingPermission.flatMap { snapshot.granted($0) ? $0 : nil }
        if completedPending != nil { pendingPermission = nil }

        // Auto-advance guided setup once a required permission becomes active.
        let screenJustGranted = (previous?.granted(.screenRecording) == false || completedPending == .screenRecording)
            && snapshot.granted(.screenRecording)
        let controlJustGranted = (previous?.granted(.accessibility) == false || completedPending == .accessibility)
            && snapshot.granted(.accessibility)

        if (screenJustGranted || (previous == nil && expanded == .screenRecording && snapshot.granted(.screenRecording))),
           !snapshot.granted(.accessibility) {
            expanded = .accessibility
        } else if controlJustGranted, snapshot.readyForControl, expanded == .accessibility {
            expanded = nil
        }
    }

    func openSettings(for permission: HostPermission) {
        expanded = permission
        let pane: String
        switch permission {
        case .screenRecording: pane = "com.apple.preference.security?Privacy_ScreenCapture"
        case .accessibility, .loginHelper: pane = Self.inputSettingsPane
        }
        guard let url = URL(string: "x-apple.systempreferences:\(pane)"), NSWorkspace.shared.open(url) else {
            error = "Open System Settings → Privacy & Security to manage this permission."
            return
        }
        if snapshot?.granted(permission) != true { pendingPermission = permission }
    }

    static var hasSplitInputSettings: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        )
    }

    static var inputSettingsPane: String {
        hasSplitInputSettings
            ? "com.apple.settings.PrivacySecurity.extension"
            : "com.apple.preference.security?Privacy_Accessibility"
    }

    static var inputSettingsName: String {
        if hasSplitInputSettings { return "System & App Protection Override" }
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 { return "Device Control and Data Access" }
        return "Accessibility"
    }

    func installHelper(l10n: Localization) {
        guard !busy, !core.isPreview else { return }
        guard let installer = Bundle.main.url(forResource: "install-login-helper", withExtension: "sh"),
              Bundle.main.bundleURL.pathExtension == "app" else {
            operationError = "The helper installer is missing. Open a complete SwiftDesk.app built with scripts/build-app.sh."
            return
        }
        installing = true
        error = nil
        operationError = nil
        pendingPermission = .loginHelper
        let command = "/bin/bash \(Self.shellQuote(installer.path)) \(Self.shellQuote(Bundle.main.bundleURL.path))"
        let prompt = l10n("SwiftDesk needs administrator approval to install its optional lock-screen keyboard helper.")
        let source = "do shell script \(Self.appleScriptQuote(command)) with prompt \(Self.appleScriptQuote(prompt)) with administrator privileges"
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> LocalizedMessage? in
                var details: NSDictionary?
                guard let script = NSAppleScript(source: source) else { return "Couldn’t prepare the helper installer." }
                script.executeAndReturnError(&details)
                guard let details else { return nil }
                if (details[NSAppleScript.errorNumber] as? Int) == -128 { return "Installation canceled. You can set up the helper later." }
                if let message = details[NSAppleScript.errorMessage] as? String { return LocalizedMessage(message) }
                return "The helper could not be installed."
            }.value
            installing = false
            refresh()
            operationError = result
        }
    }

    func restartHelper() {
        guard !busy, !core.isPreview else { return }
        restartingHelper = true
        error = nil
        operationError = nil
        let domain = "gui/\(getuid())/com.swiftdesk.loginhelper"
        Task {
            let success = await Task.detached(priority: .userInitiated) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                process.arguments = ["kickstart", "-k", domain]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    process.waitUntilExit()
                    return process.terminationStatus == 0
                } catch { return false }
            }.value
            restartingHelper = false
            try? await Task.sleep(for: .milliseconds(500))
            refresh()
            if !success { operationError = "Couldn’t restart the current session’s helper. Try reinstalling it." }
        }
    }

    func usePreview(_ snapshot: HostPermissionSnapshot) {
        self.snapshot = snapshot
        lastChecked = Date()
    }

    private static func shellQuote(_ string: String) -> String {
        "'" + string.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func appleScriptQuote(_ string: String) -> String {
        "\"" + string.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

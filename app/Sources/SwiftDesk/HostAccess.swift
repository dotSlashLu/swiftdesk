import AppKit
import Combine
import Foundation

enum HostPermission: String, CaseIterable, Identifiable, Codable {
    case screenRecording = "screen_recording"
    case accessibility

    var id: String { rawValue }
    var title: String {
        switch self {
        case .screenRecording: "Screen Recording"
        case .accessibility: "Accessibility & input"
        }
    }
    var icon: String {
        switch self {
        case .screenRecording: "rectangle.inset.filled.and.person.filled"
        case .accessibility: "cursorarrow.motionlines"
        }
    }
    var purpose: String {
        switch self {
        case .screenRecording: "Lets an authorized connection see this Mac’s screen."
        case .accessibility: "Lets an authorized connection click, type and control apps."
        }
    }
    var withoutAccess: String {
        switch self {
        case .screenRecording: "Without it, a remote desktop connection cannot display your screen. You can still connect to other Macs."
        case .accessibility: "Without it, screen sharing is view-only. Grant Screen Recording separately to share a picture."
        }
    }
}

struct HostPermissionSnapshot: Decodable, Equatable {
    let screenRecording: Bool
    let accessibility: Bool
    let inputControl: Bool

    enum CodingKeys: String, CodingKey {
        case screenRecording = "screen_recording"
        case accessibility
        case inputControl = "input_control"
    }

    func granted(_ permission: HostPermission) -> Bool {
        switch permission {
        case .screenRecording: screenRecording
        case .accessibility: accessibility && inputControl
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
    @Published private(set) var lastChecked: Date?
    @Published private(set) var error: LocalizedMessage?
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

    var busy: Bool { checking || requesting != nil || core.restartingCore }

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
        let token = generation
        core.hostPermissions(requesting: permission) { [weak self] result in
            guard let self, self.generation == token else { return }
            self.requesting = nil
            self.apply(result)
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
        case .accessibility: pane = Self.inputSettingsPane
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

    func usePreview(_ snapshot: HostPermissionSnapshot) {
        self.snapshot = snapshot
        lastChecked = Date()
    }
}

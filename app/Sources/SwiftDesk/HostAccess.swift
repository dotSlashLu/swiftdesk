import AppKit
import Combine
import Foundation
import ScreenSwoopCommon
import SwiftDeskCore
import SwiftDeskHostIntegration

/// A full host can own the listener before it can show a screen or accept input.
enum ExternalHostSharing {
    case unknown, needsScreen, needsControl, needsAppControl, inputDisabled, full

    init(_ status: LocalHostStatusSnapshot?) {
        guard let status, status.isSharing, status.edition == .full,
              let grants = status.permissionState else {
            self = .unknown
            return
        }
        if !grants.readyForScreenSharing {
            self = .needsScreen
        } else if status.allowsInput == false {
            self = .inputDisabled
        } else if !grants.readyForRemoteControl {
            // FullHostRuntime can still post input events without AX trust.
            self = grants.supportsInputPermissions && grants.postEvents ? .needsAppControl : .needsControl
        } else {
            self = status.allowsInput == true ? .full : .unknown
        }
    }

    var title: String {
        switch self {
        case .unknown: "Sharing permissions unavailable"
        case .needsScreen: "Screen sharing needs permission"
        case .needsAppControl: "App control access is missing."
        case .needsControl, .inputDisabled: "Ready for view-only sharing"
        case .full: "Full sharing is active."
        }
    }

    var detail: String {
        switch self {
        case .unknown: "Open %@ to check sharing permissions."
        case .needsScreen: "Open %@ and allow Screen Recording to share this Mac’s screen."
        case .needsControl, .needsAppControl: "Open %@ and allow Accessibility & input to enable remote control."
        case .inputDisabled: "Keyboard and mouse control is turned off in %@."
        case .full: "%@ allows remote devices to view and control this Mac."
        }
    }
}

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

    enum InputRequest {
        case postEvents, appControl
    }

    var nextInputRequest: InputRequest? {
        if !inputControl { return .postEvents }
        return accessibility ? nil : .appControl
    }

    var partialInputStatus: String? {
        guard accessibility != inputControl else { return nil }
        return accessibility ? "Keyboard and mouse access is missing." : "App control access is missing."
    }

    var summary: String {
        if readyForControl { return "Ready for remote control" }
        if screenRecording { return "Ready for view-only sharing" }
        return "Screen sharing needs permission"
    }
}

extension HostPermissionSnapshot {
    init(_ grants: HostPermissionState) {
        self.init(screenRecording: grants.screenRecording, accessibility: grants.accessibility,
                  inputControl: grants.supportsInputPermissions && grants.postEvents)
    }
}

@MainActor
public final class HostAccess: ObservableObject {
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
    let hostPID: Int32?
    private let defaults: UserDefaults?
    private var generation = UUID()
    private var lastInputRequest: HostPermissionSnapshot.InputRequest?
    private var activationObserver: AnyCancellable?

    init(core: CoreClient, defaults: UserDefaults? = .standard, hostPID: Int32? = nil) {
        self.core = core
        self.hostPID = hostPID
        self.defaults = defaults
        expanded = defaults?.string(forKey: "hostSetup.expanded").flatMap(HostPermission.init(rawValue:))
            ?? .screenRecording
        pendingPermission = defaults?.string(forKey: "hostSetup.pending").flatMap(HostPermission.init(rawValue:))
        activationObserver = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.refresh() }
    }

    var supportsInputPermissions: Bool {
        hostPID != nil || core.localHostEdition == .full
    }

    var supportedPermissions: [HostPermission] {
        supportsInputPermissions ? HostPermission.allCases : [.screenRecording]
    }

    var isReadyForEmbeddedHost: Bool {
        guard let snapshot else { return false }
        return supportsInputPermissions ? snapshot.readyForControl : snapshot.screenRecording
    }

    var busy: Bool { checking || requesting != nil }

    func offersPermissionRequest(_ permission: HostPermission) -> Bool {
        guard supportedPermissions.contains(permission) else { return false }
        guard let snapshot, !snapshot.granted(permission) else { return false }
        if permission == .accessibility, snapshot.partialInputStatus != nil {
            return lastInputRequest != snapshot.nextInputRequest
        }
        return pendingPermission != permission
    }

    func showsReopenGuidance(for permission: HostPermission) -> Bool {
        guard supportedPermissions.contains(permission) else { return false }
        guard let snapshot, !snapshot.granted(permission) else { return false }
        return pendingPermission == permission || (permission == .accessibility && snapshot.accessibility)
    }

    func refresh() {
        guard core.connected, !busy, !core.isPreview else { return }
        checking = true
        if let hostPID {
            Task {
                await core.refreshPeerLocalHosts()
                checking = false
                updateManagedPermissions(pid: hostPID)
            }
            return
        }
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
        guard core.connected, !busy, !core.isPreview, offersPermissionRequest(permission) else { return }
        expanded = permission
        pendingPermission = permission
        if permission == .accessibility { lastInputRequest = snapshot?.nextInputRequest }
        requesting = permission
        error = nil
        if let hostPID {
            let kind: HostPermissionKind = permission == .screenRecording ? .screenRecording
                : snapshot?.nextInputRequest == .postEvents ? .postEvents : .accessibility
            Task {
                let sent = await core.controlHost(.requestPermission(kind), pid: hostPID)
                requesting = nil
                if !sent {
                    pendingPermission = nil
                    lastInputRequest = nil
                }
                updateManagedPermissions(pid: hostPID)
            }
            return
        }
        let token = generation
        core.hostPermissions(requesting: permission) { [weak self] result in
            guard let self, self.generation == token else { return }
            self.requesting = nil
            self.apply(result)
        }
    }

    private func updateManagedPermissions(pid: Int32) {
        guard let host = core.managedHost, host.id == pid else {
            disconnected()
            return
        }
        applySnapshot(HostPermissionSnapshot(host.grants))
    }

    private func apply(_ result: Result<HostPermissionSnapshot, Error>) {
        switch result {
        case .success(let snapshot):
            applySnapshot(snapshot)
        case .failure(let error):
            snapshot = nil
            lastChecked = nil
            self.error = LocalizedMessage("Couldn’t check permissions. %@", LocalizedMessage(error: error))
        }
    }

    func applySnapshot(_ snapshot: HostPermissionSnapshot) {
        let previous = self.snapshot
        if snapshot.granted(.accessibility) { lastInputRequest = nil }
        self.snapshot = snapshot
        lastChecked = Date()
        error = nil
        let completedPending = pendingPermission.flatMap { snapshot.granted($0) ? $0 : nil }
        if completedPending != nil { pendingPermission = nil }

        let screenJustGranted = (previous?.granted(.screenRecording) == false || completedPending == .screenRecording)
            && snapshot.granted(.screenRecording)
        let controlJustGranted = (previous?.granted(.accessibility) == false || completedPending == .accessibility)
            && snapshot.granted(.accessibility)

        if supportsInputPermissions {
            if (screenJustGranted || (previous == nil && expanded == .screenRecording && snapshot.granted(.screenRecording))),
               !snapshot.granted(.accessibility) {
                expanded = .accessibility
            } else if controlJustGranted, snapshot.readyForControl, expanded == .accessibility {
                expanded = nil
            }
        } else if screenJustGranted, expanded == .screenRecording {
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

    var canRelaunchAutomatically: Bool {
        hostPID != nil || core.profile.relaunchApp != nil
    }

    func reopenApp() {
        guard !busy, !core.isPreview else { return }
        if let hostPID {
            Task { await core.controlHost(.restart, pid: hostPID) }
        } else if let relaunch = core.profile.relaunchApp {
            if !relaunch() {
                error = "Quit and reopen ScreenSwoop, then check permissions again."
            }
        } else {
            // In App Sandbox (Mac App Store), never spawn external shell processes.
            // Guide the user to quit and reopen ScreenSwoop directly.
            error = "Quit and reopen ScreenSwoop, then check permissions again."
        }
    }

    static var hasSplitInputSettings: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        )
    }

    static let inputSettingsPane = "com.apple.preference.security?Privacy_Accessibility"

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

import AppKit
import SwiftUI

/// Shared by the host workspace and Settings, so both show the same live permission state.
struct HostSetupView: View {
    enum Mode {
        case full
        case guided
    }

    var mode: Mode = .full
    @EnvironmentObject private var core: CoreClient
    @EnvironmentObject private var access: HostAccess
    @Environment(\.l10n) private var l10n
    @State private var showsHelperSetup = false
    @State private var confirmsRestart = false
    @State private var showsOptionalHelper = false

    private var primaryPermissions: [HostPermission] {
        mode == .guided ? [.screenRecording, .accessibility] : HostPermission.allCases
    }

    private var completedRequiredCount: Int {
        guard core.connected, let snapshot = access.snapshot else { return 0 }
        return (snapshot.granted(.screenRecording) ? 1 : 0) + (snapshot.granted(.accessibility) ? 1 : 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 10) {
                        Text(l10n(mode == .guided ? "Set up remote access" : "Choose your access"))
                            .font(DeskStyle.sectionTitle)
                        if mode == .guided, core.connected, access.snapshot != nil {
                            StatusBadge(
                                title: l10n("%@ of 2 done", String(completedRequiredCount)),
                                color: completedRequiredCount == 2 ? .green : DeskStyle.accent,
                                icon: completedRequiredCount == 2 ? "checkmark.circle.fill" : "circle.fill"
                            )
                        }
                    }
                    Text(l10n(mode == .guided
                              ? "Complete these two permissions so another device can view and control this Mac."
                              : "Enable only what you need. Each permission is yours to decide."))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button { access.refresh() } label: {
                    Label(l10n("Check again"), systemImage: "arrow.clockwise")
                }
                .disabled(!core.connected || access.busy)
            }

            DeskCard(padding: 0) {
                VStack(spacing: 0) {
                    ForEach(Array(primaryPermissions.enumerated()), id: \.element.id) { index, permission in
                        permissionRow(permission, stepNumber: mode == .guided ? index + 1 : nil)
                        if index < primaryPermissions.count - 1 { Divider().padding(.leading, 66) }
                    }
                }
            }

            if mode == .guided {
                DisclosureGroup(isExpanded: $showsOptionalHelper) {
                    DeskCard(padding: 0) {
                        permissionRow(.loginHelper, stepNumber: nil)
                    }
                    .padding(.top, 10)
                } label: {
                    HStack(spacing: 8) {
                        Text(l10n("Optional · Lock-screen keyboard"))
                            .fontWeight(.medium)
                        Text(l10n(statusTitle(.loginHelper)))
                            .font(DeskStyle.detail)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: showsOptionalHelper) { _, expanded in
                    if expanded { access.expanded = .loginHelper }
                }
            }

            if let error = access.error {
                Label(l10n.message(error), systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let error = access.operationError {
                Label(l10n.message(error), systemImage: "info.circle")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if let error = core.hostServiceError {
                Label(l10n.message(error), systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if core.restartingCore {
                HStack(spacing: 9) {
                    ProgressView().controlSize(.small)
                    Text(l10n("Restarting the host service… Your setup will resume here."))
                        .font(DeskStyle.detail).foregroundStyle(.secondary)
                }
            } else if !core.connected {
                HStack {
                    Label(l10n("Connect the host service to check permissions."), systemImage: "bolt.slash")
                        .font(DeskStyle.detail).foregroundStyle(.secondary)
                    Spacer()
                    Button(l10n("Reconnect")) { core.connect() }
                }
            } else if let lastChecked = access.lastChecked {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.2.circlepath").accessibilityHidden(true)
                    Text(l10n("Checked %@ · Updates when you return from System Settings",
                              lastChecked.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(l10n.locale))))
                }
                .font(DeskStyle.detail).foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented: $showsHelperSetup) { helperSetup }
        .confirmationDialog(l10n("Restart the host service?"), isPresented: $confirmsRestart) {
            Button(l10n("Restart Host Service")) { core.restartCore() }
            Button(l10n("Cancel"), role: .cancel) {}
        } message: {
            Text(l10n("Remote connections to this Mac will end. Saved Macs and your setup progress will be kept, and permission checks will resume automatically."))
        }
        .onChange(of: core.connected, initial: true) { _, connected in
            if connected { access.refresh() } else { access.disconnected() }
        }
        .onChange(of: core.restartingCore) { _, restarting in
            if !restarting, core.connected { access.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !core.connected, !core.restartingCore { core.connect() }
            core.refreshStatus()
            access.refresh()
        }
        .task {
            guard !core.isPreview else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                access.refresh()
                core.refreshStatus()
            }
        }
    }

    private func permissionRow(_ permission: HostPermission, stepNumber: Int?) -> some View {
        let expanded = access.expanded == permission
        let allowed = access.snapshot?.granted(permission) == true
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { access.expanded = expanded ? nil : permission }
            } label: {
                HStack(alignment: .center, spacing: 12) {
                    Group {
                        if let stepNumber {
                            if allowed {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 20, weight: .medium))
                                    .foregroundStyle(.green)
                            } else {
                                Text("\(stepNumber)")
                                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                                    .foregroundStyle(DeskStyle.accent)
                                    .frame(width: 26, height: 26)
                                    .background(DeskStyle.accent.opacity(0.11), in: Circle())
                            }
                        } else {
                            Image(systemName: permission.icon)
                                .font(.system(size: 18, weight: .medium))
                                .foregroundStyle(allowed ? Color.green : DeskStyle.accent)
                        }
                    }
                    .frame(width: 36, height: 40)
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(l10n(permission.title)).fontWeight(.semibold)
                            if permission == .loginHelper {
                                Text(l10n("OPTIONAL")).font(.system(size: 11, weight: .semibold)).tracking(0.7)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text(l10n(permission.purpose)).font(DeskStyle.detail).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    StatusBadge(title: l10n(statusTitle(permission)), color: statusColor(permission),
                                icon: allowed ? "checkmark.circle.fill" : "circle.fill")
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 18).padding(.vertical, 17)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(l10n("%@, %@", l10n(permission.title), l10n(statusTitle(permission))))
            .accessibilityHint(l10n(expanded ? "Hide setup steps" : "Show setup steps"))
            .accessibilityValue(l10n(expanded ? "Expanded" : "Collapsed"))

            if expanded {
                VStack(alignment: .leading, spacing: 13) {
                    Text(l10n(permission.withoutAccess))
                        .font(DeskStyle.detail).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if !allowed {
                        setupSteps(permission)
                        if permission == .loginHelper, let message = access.snapshot?.keyboard.message {
                            Text(l10n(message)).font(DeskStyle.detail).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else if permission == .loginHelper {
                        Text(l10n("Keyboard permission is verified for the helper in your current desktop session."))
                            .font(DeskStyle.detail).foregroundStyle(.secondary)
                    }

                    HStack(spacing: 10) {
                        if allowed {
                            Button(l10n("Manage in System Settings…")) { access.openSettings(for: permission) }
                        } else {
                            primaryAction(permission)
                            if permission != .loginHelper || access.snapshot?.helperInstalled == true {
                                Button(l10n("Open Settings…")) { access.openSettings(for: permission) }
                                    .disabled(!core.connected || access.busy)
                            }
                        }
                        if access.requesting == permission || (permission == .loginHelper && (access.installing || access.restartingHelper)) {
                            ProgressView().controlSize(.small)
                        }
                        Spacer(minLength: 0)
                    }

                    if access.pendingPermission == permission, !allowed {
                        pendingGuidance(permission)
                    }

                    if permission == .loginHelper, access.snapshot?.helperInstalled == true {
                        DisclosureGroup(l10n("Helper maintenance")) {
                            HStack(spacing: 12) {
                                Button(l10n("Restart Helper")) { access.restartHelper() }
                                Button(l10n("Reinstall Helper…")) { showsHelperSetup = true }
                            }
                            .disabled(access.busy || !core.connected)
                            .padding(.top, 8)
                        }
                        .font(DeskStyle.detail).foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 66).padding(.trailing, 20).padding(.bottom, 20)
            }
        }
    }

    @ViewBuilder
    private func primaryAction(_ permission: HostPermission) -> some View {
        switch permission {
        case .screenRecording, .accessibility:
            Button(l10n(access.pendingPermission == permission ? "Request Again…" : "Allow Access…")) { access.request(permission) }
                .buttonStyle(.borderedProminent)
                .disabled(!core.connected || access.busy || access.snapshot == nil)
        case .loginHelper:
            if access.snapshot?.helperInstalled != true {
                Button(l10n("Set Up Helper…")) { showsHelperSetup = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(!core.connected || access.busy || access.snapshot == nil)
            } else if access.snapshot?.keyboard.canRequest == true {
                Button(l10n("Allow Keyboard Input…")) { access.request(.loginHelper) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!core.connected || access.busy)
            } else if access.snapshot?.keyboard.helperAvailable == true {
                Button(l10n("Allow in Settings…")) { access.openSettings(for: .loginHelper) }
                    .buttonStyle(.borderedProminent).disabled(access.busy)
            } else {
                Button(l10n("Check Helper")) { access.refresh() }.disabled(access.busy || !core.connected)
            }
        }
    }

    private func setupSteps(_ permission: HostPermission) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            switch permission {
            case .screenRecording:
                step(1, l10n("Open Privacy & Security → Screen Recording (or Screen & System Audio Recording)."))
                step(2, l10n("Enable SwiftDesk. If macOS offers Quit & Reopen, follow that prompt."))
                step(3, l10n("Return here. We’ll check whether the running host can share your screen."))
            case .accessibility:
                step(1, l10n("Open Privacy & Security → %@.", l10n(HostAccess.inputSettingsName)))
                step(2, l10n(HostAccess.hasSplitInputSettings
                     ? "Allow SwiftDesk to control apps and post input. Accessibility may also need to be enabled."
                     : "Enable SwiftDesk. macOS may ask you to unlock the settings first."))
                step(3, l10n("Return here to verify both app control and keyboard input."))
                if access.snapshot?.accessibility == true, access.snapshot?.inputControl == false {
                    Text(l10n("App control is allowed. Keyboard and mouse event access is still missing; Allow Access requests that permission next."))
                        .font(DeskStyle.detail).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            case .loginHelper:
                step(1, l10n(access.snapshot?.helperInstalled == true
                     ? "The helper is installed. Its keyboard permission is separate from SwiftDesk’s."
                     : "Install the optional helper. macOS will ask for administrator approval."))
                step(2, l10n("Allow com.swiftdesk.loginhelper under %@.", l10n(HostAccess.inputSettingsName)))
                step(3, l10n("Return here to verify the helper in your current desktop session."))
                if access.snapshot?.helperInstalled == true {
                    if access.snapshot?.keyboard.helperAvailable == false {
                        Text(l10n("Keep this Mac unlocked during setup. If the helper was disabled in General → Login Items & Extensions, enable it there and check again."))
                            .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 6) {
                        Text(l10n("Can’t find the helper?")).font(DeskStyle.detail).foregroundStyle(.secondary)
                        Button(l10n("Show File")) {
                            NSWorkspace.shared.activateFileViewerSelecting([
                                URL(fileURLWithPath: "/Library/PrivilegedHelperTools/com.swiftdesk.loginhelper")
                            ])
                        }
                        .buttonStyle(.link).font(DeskStyle.detail)
                    }
                    Text(l10n("In the settings file picker, press ⇧⌘G and enter /Library/PrivilegedHelperTools/com.swiftdesk.loginhelper."))
                        .font(DeskStyle.detail).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(number)").font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary).frame(width: 16, height: 16)
                .background(.primary.opacity(0.055), in: Circle())
                .accessibilityHidden(true)
            Text(text).font(DeskStyle.detail).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func pendingGuidance(_ permission: HostPermission) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(l10n("Access is not active yet"), systemImage: "clock")
                .font(DeskStyle.detail.weight(.medium)).foregroundStyle(.orange)
            Text(l10n(permission == .loginHelper
                 ? "After enabling the helper in System Settings, check again. If it still needs access, restart the helper."
                 : "After enabling SwiftDesk in System Settings, check again. If access still isn’t active, restart the host service. Your progress is saved."))
                .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button(l10n("Check Again")) { access.refresh() }
                Button(l10n(permission == .loginHelper ? "Restart Helper" : "Restart Host Service…")) {
                    if permission == .loginHelper { access.restartHelper() } else { confirmsRestart = true }
                }
            }
            .disabled(access.busy || !core.connected)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
    }

    private func statusTitle(_ permission: HostPermission) -> String {
        guard core.connected else {
            if core.restartingCore { return "Restarting" }
            return core.connectingToCore ? "Checking" : "Unavailable"
        }
        guard let snapshot = access.snapshot else { return access.checking ? "Checking" : "Unknown" }
        if snapshot.granted(permission) { return "Allowed" }
        if permission == .loginHelper {
            if !snapshot.helperInstalled { return "Not installed" }
            if !snapshot.keyboard.helperAvailable { return "Not reachable" }
        }
        return "Needs access"
    }

    private func statusColor(_ permission: HostPermission) -> Color {
        guard core.connected, let snapshot = access.snapshot else { return .secondary }
        if snapshot.granted(permission) { return .green }
        if permission == .loginHelper, !snapshot.helperInstalled { return .secondary }
        return .orange
    }

    private var helperSetup: some View {
        VStack(alignment: .leading, spacing: 20) {
            Image(systemName: "lock.laptopcomputer")
                .font(.system(size: 30, weight: .light)).foregroundStyle(DeskStyle.accent)
                .frame(width: 64, height: 64)
                .background(DeskStyle.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
            VStack(alignment: .leading, spacing: 8) {
                Text(l10n("Keyboard access, even when locked."))
                    .font(.title2.weight(.semibold))
                Text(l10n("Install a small, signed helper that runs in the macOS login and desktop sessions. It forwards keyboard events for authorized connections; it does not store your login password."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 12) {
                Label(l10n("Administrator approval to install the helper"), systemImage: "person.badge.key")
                Label(l10n("A separate keyboard permission in System Settings"), systemImage: "hand.raised")
                Label(l10n("No Mac restart needed for installation"), systemImage: "checkmark.circle")
            }
            Text(l10n("Optional. You can continue using unlocked desktop control without this helper. FileVault startup unlock is not supported."))
                .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Button(l10n("Not Now")) { showsHelperSetup = false }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(l10n("Install Helper…")) {
                    showsHelperSetup = false
                    access.installHelper(l10n: l10n)
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .padding(30).frame(width: 440).font(DeskStyle.body).tint(DeskStyle.accent)
    }
}

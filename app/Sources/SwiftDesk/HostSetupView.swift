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
    @State private var confirmsRestart = false

    private var primaryPermissions: [HostPermission] {
        HostPermission.allCases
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

            if let error = access.error {
                Label(l10n.message(error), systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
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
                        Text(l10n(permission.title)).fontWeight(.semibold)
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
                    }

                    HStack(spacing: 10) {
                        if allowed {
                            Button(l10n("Manage in System Settings…")) { access.openSettings(for: permission) }
                        } else {
                            primaryAction(permission)
                            Button(l10n("Open Settings…")) { access.openSettings(for: permission) }
                                .disabled(!core.connected || access.busy)
                        }
                        if access.requesting == permission {
                            ProgressView().controlSize(.small)
                        }
                        Spacer(minLength: 0)
                    }

                    if access.pendingPermission == permission, !allowed {
                        pendingGuidance(permission)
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
            Text(l10n("After enabling SwiftDesk in System Settings, check again. If access still isn’t active, restart the host service. Your progress is saved."))
                .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button(l10n("Check Again")) { access.refresh() }
                Button(l10n("Restart Host Service…")) {
                    confirmsRestart = true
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
        return "Needs access"
    }

    private func statusColor(_ permission: HostPermission) -> Color {
        guard core.connected, let snapshot = access.snapshot else { return .secondary }
        if snapshot.granted(permission) { return .green }
        return .orange
    }
}

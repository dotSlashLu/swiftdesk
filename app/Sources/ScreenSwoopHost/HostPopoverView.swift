// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import AppKit
import ScreenSwoopCommon
import ServiceManagement
import SwiftDeskCore
import SwiftDeskHostCore
import SwiftDeskHostIntegration
import SwiftUI

private extension HostHandoff {
    var message: String? {
        switch self {
        case .waitForAccess: return "Allow Screen Recording and Accessibility to switch from view-only sharing."
        case .waitForViewer: return "Full sharing will start when the last viewer disconnects."
        case .waitForRelease: return "Switching to ScreenSwoop Host…"
        default: return nil
        }
    }
}

private struct HostTemporaryPasswordRow: View {
    @ObservedObject var controller: HostServiceController
    @Environment(\.l10n) private var l10n
    @State private var showTempPassword = false
    @State private var copiedPass = false

    var body: some View {
        if controller.preferences.passwordMode == .temporary || !controller.permanentPasswordSet {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n("Temporary password")).font(.caption).foregroundStyle(.secondary)
                    Text(showTempPassword ? controller.temporaryPassword : "••••••")
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                }
                Spacer()
                Button { showTempPassword.toggle() } label: {
                    Image(systemName: showTempPassword ? "eye.slash" : "eye")
                }.buttonStyle(.borderless)
                .help(l10n(showTempPassword ? "Hide password" : "Show password"))
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(controller.temporaryPassword, forType: .string)
                    copiedPass = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedPass = false }
                } label: {
                    Image(systemName: copiedPass ? "checkmark" : "doc.on.doc")
                }.buttonStyle(.borderless)
                .help(l10n("Copy Temporary Password"))
                Button { controller.regenerateTemporaryPassword() } label: {
                    Image(systemName: "arrow.clockwise")
                }.buttonStyle(.borderless)
            }
            .onDisappear { showTempPassword = false }
        }
    }
}

struct HostMenuBarPopoverView: View {
    @ObservedObject var controller: HostServiceController
    let appDelegate: HostAppDelegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.l10n) private var l10n
    @State private var copiedID = false

    private var statusTitle: String {
        if controller.handoff.message != nil { return "Pending" }
        if controller.ownershipConflict != nil { return "Port conflict" }
        if controller.isHostingPaused { return "Hosting paused" }
        if !controller.isRunning { return "Host stopped" }
        if !controller.activeSessions.isEmpty {
            return "\(controller.activeSessions.count) active"
        }
        return controller.permissionState.readyForRemoteControl ? "Ready" : "Needs permission"
    }

    private var statusColor: Color {
        if controller.ownershipConflict != nil { return .orange }
        if controller.isHostingPaused || !controller.isRunning { return .secondary }
        if !controller.permissionState.readyForScreenSharing { return .orange }
        return .green
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                BrandMark().frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(l10n("ScreenSwoop Host")).font(.headline)
                    Text(l10n(controller.permissionState.readyForRemoteControl ? "Ready for remote control" : controller.permissionState.readyForScreenSharing ? "Ready for view-only sharing" : "Screen sharing needs permission"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                StatusBadge(title: l10n(statusTitle), color: statusColor)
            }

            Divider()

            HStack {
                Text(l10n("Allow incoming connections")).fontWeight(.medium)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { controller.preferences.incomingEnabled },
                    set: { controller.setIncomingEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
            }

            if let error = controller.serviceError {
                Label(l10n.message(error), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n("Device ID")).font(.caption).foregroundStyle(.secondary)
                        Text(controller.identity.deviceID)
                            .font(.system(size: 14, weight: .semibold, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(controller.identity.deviceID, forType: .string)
                        copiedID = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedID = false }
                    } label: {
                        Image(systemName: copiedID ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                }

                HostTemporaryPasswordRow(controller: controller)
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))

            if !controller.activeSessions.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(l10n("Active connections")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Spacer()
                        Button(l10n("Disconnect All")) {
                            controller.disconnectAllSessions()
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                    ForEach(controller.activeSessions) { session in
                        HStack {
                            Image(systemName: "person.wave.2.fill").foregroundStyle(.green)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(session.clientName.isEmpty ? session.clientDeviceID : session.clientName)
                                    .font(.caption.weight(.medium))
                                Text(session.clientDeviceID)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(l10n("Disconnect")) {
                                controller.disconnectSession(session.id)
                            }
                            .controlSize(.small)
                        }
                    }
                }
                .padding(10)
                .background(.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }

            if !controller.permissionState.readyForRemoteControl {
                VStack(alignment: .leading, spacing: 6) {
                    if !controller.permissionState.screenRecording {
                        HStack {
                            Label(l10n("Screen Recording"), systemImage: "exclamationmark.circle.fill")
                                .font(.caption).foregroundStyle(.orange)
                            Spacer()
                            Button(l10n("Allow…")) { _ = controller.requestPermission(.screenRecording) }
                                .controlSize(.small)
                        }
                    }
                    if !controller.permissionState.postEvents || !controller.permissionState.accessibility {
                        HStack {
                            Label(l10n("Accessibility & input"), systemImage: "exclamationmark.circle.fill")
                                .font(.caption).foregroundStyle(.orange)
                            Spacer()
                            Button(l10n("Allow…")) {
                                if !controller.permissionState.postEvents {
                                    _ = controller.requestPermission(.postEvents)
                                } else {
                                    _ = controller.requestPermission(.accessibility)
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                }
                .padding(10)
                .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }

            Divider()

            HStack {
                Button(l10n("Host Settings…")) {
                    appDelegate.openSettingsWindow = openWindow
                    appDelegate.openConfigurationWindow()
                }
                Spacer()
                Button(l10n("Quit")) {
                    NSApp.terminate(nil)
                }
            }
        }
        .padding(16)
        .frame(width: 340)
        .onAppear {
            _ = controller.refreshPermissions()
            Task { await controller.refreshPeerHosts() }
        }
    }
}

struct HostSettingsWindowView: View {
    @ObservedObject var controller: HostServiceController
    @Environment(\.l10n) private var l10n
    @AppStorage(AppLanguage.storageKey) private var appLanguage = AppLanguage.system
    @State private var newPermanentPassword = ""
    @State private var passwordSaved = false
    @State private var networkDraft = NetworkSettings()
    @State private var networkBaseline = NetworkSettings()
    @State private var networkSaveOutcome: NetworkSettingsSaveOutcome?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 12) {
                    BrandMark().frame(width: 40, height: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n("ScreenSwoop Host")).font(.title2.weight(.semibold))
                        Text(l10n("Standalone full remote desktop host with adaptive Retina virtual displays."))
                            .font(DeskStyle.detail).foregroundStyle(.secondary)
                    }
                    Spacer()
                    StatusBadge(
                        title: l10n(controller.handoff.message != nil ? "Pending" : controller.isRunning ? "Host running" : controller.isHostingPaused ? "Hosting paused" : "Host stopped"),
                        color: controller.isRunning && !controller.isHostingPaused ? .green : .secondary
                    )
                }

                if let message = controller.handoff.message {
                    Label(l10n(message), systemImage: "clock")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let error = controller.serviceError {
                    Label(l10n.message(error), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // Identity & Status
                DeskCard {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Text(l10n("Connect to this Mac")).font(DeskStyle.sectionTitle)
                            Spacer()
                            Toggle(l10n("Allow incoming connections"), isOn: Binding(
                                get: { controller.preferences.incomingEnabled },
                                set: { controller.setIncomingEnabled($0) }
                            ))
                            .toggleStyle(.switch)
                        }

                        HStack(spacing: 18) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(l10n("Device ID")).font(DeskStyle.detail).foregroundStyle(.secondary)
                                Text(controller.identity.deviceID)
                                    .font(.system(size: 18, weight: .semibold, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                            Spacer()
                            if let port = controller.boundPort {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(l10n("UDP port")).font(DeskStyle.detail).foregroundStyle(.secondary)
                                    Text(String(port)).font(.system(size: 16, weight: .medium, design: .monospaced))
                                }
                            }
                        }

                        HostTemporaryPasswordRow(controller: controller)

                        if !controller.activeSessions.isEmpty {
                            Divider()
                            HStack {
                                Text(l10n("Active connections (%@)", String(controller.activeSessions.count)))
                                    .fontWeight(.medium)
                                Spacer()
                                Button(l10n("Disconnect All")) {
                                    controller.disconnectAllSessions()
                                }
                            }
                            ForEach(controller.activeSessions) { session in
                                HStack {
                                    Text(session.clientName.isEmpty ? session.clientDeviceID : "\(session.clientName) (\(session.clientDeviceID))")
                                        .font(DeskStyle.detail)
                                    Spacer()
                                    Button(l10n("Disconnect")) {
                                        controller.disconnectSession(session.id)
                                    }
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                }

                // Permissions
                DeskCard {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Text(l10n("Permissions")).font(DeskStyle.sectionTitle)
                            Spacer()
                            Button(l10n("Check again")) {
                                _ = controller.refreshPermissions()
                            }
                        }

                        permissionRow(
                            title: "Screen Recording",
                            granted: controller.permissionState.screenRecording,
                            pane: "com.apple.preference.security?Privacy_ScreenCapture",
                            requestAction: { _ = controller.requestPermission(.screenRecording) }
                        )
                        Divider()
                        permissionRow(
                            title: "Accessibility & input",
                            granted: controller.permissionState.accessibility && controller.permissionState.postEvents,
                            pane: "com.apple.preference.security?Privacy_Accessibility",
                            requestAction: {
                                if !controller.permissionState.postEvents {
                                    _ = controller.requestPermission(.postEvents)
                                } else {
                                    _ = controller.requestPermission(.accessibility)
                                }
                            }
                        )
                    }
                }

                // Security
                DeskCard {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(l10n("Security")).font(DeskStyle.sectionTitle)

                        Picker(l10n("Accepted passwords"), selection: Binding(
                            get: { controller.preferences.passwordMode },
                            set: { controller.setPasswordMode($0) }
                        )) {
                            ForEach(HostPasswordMode.allCases, id: \.self) { mode in
                                Text(l10n(mode.title)).tag(mode)
                                    .disabled(mode == .permanent && !controller.permanentPasswordSet)
                            }
                        }

                        HStack(spacing: 8) {
                            ConnectionPasswordField(
                                prompt: l10n("New permanent password"),
                                text: $newPermanentPassword,
                                contentType: .newPassword,
                                onSubmit: savePermanentPassword
                            )
                            Button(l10n("Set"), action: savePermanentPassword)
                                .buttonStyle(.borderedProminent)
                                .disabled(newPermanentPassword.isEmpty)
                        }
                        if passwordSaved {
                            Label(l10n("Permanent password saved"), systemImage: "checkmark.circle.fill")
                                .font(DeskStyle.detail).foregroundStyle(.green)
                        }

                        Divider()

                        ForEach([IncomingPermission.keyboard, .audio, .clipboard, .fileTransfer], id: \.self) { perm in
                            Toggle(l10n(perm.title), isOn: Binding(
                                get: { controller.preferences.permissions[perm.rawValue] == true },
                                set: { controller.setPermission(perm, enabled: $0) }
                            ))
                            .toggleStyle(.switch)
                        }
                    }
                }

                // Network & Relay
                DeskCard {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(l10n("Network & Self-Hosted Relay")).font(DeskStyle.sectionTitle)
                        TextField(l10n("Relay"), text: $networkDraft.relay, prompt: Text("relay.example.com"))
                            .textFieldStyle(.roundedBorder)
                        ConnectionPasswordField(
                            prompt: l10n("Optional access token"),
                            text: $networkDraft.relayToken,
                            contentType: nil
                        )
                        Toggle(l10n("Allow direct connections to this Mac"), isOn: $networkDraft.directAccessEnabled)
                            .toggleStyle(.switch)
                        TextField(
                            l10n("UDP port"),
                            text: $networkDraft.directAccessPort,
                            prompt: Text(l10n("Default (%@)", String(NetworkSettings.defaultDirectAccessPort)))
                        )
                        .textFieldStyle(.roundedBorder)
                        Toggle(l10n("Discover Macs and advertise this Mac"), isOn: $networkDraft.lanDiscoveryEnabled)
                            .toggleStyle(.switch)

                        if let error = networkSaveOutcome?.error {
                            Label(l10n.message(LocalizedMessage(error: error)), systemImage: "exclamationmark.circle")
                                .font(DeskStyle.detail).foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        HStack {
                            if controller.relayConnected {
                                Label(l10n("Relay connected"), systemImage: "checkmark.circle.fill")
                                    .font(DeskStyle.detail).foregroundStyle(.green)
                            } else if let err = controller.relayError {
                                Label(err, systemImage: "exclamationmark.circle")
                                    .font(DeskStyle.detail).foregroundStyle(.orange)
                            } else if networkSaveOutcome == .applied {
                                Label(l10n("Applied"), systemImage: "checkmark.circle.fill")
                                    .font(DeskStyle.detail).foregroundStyle(.green)
                            }
                            Spacer()
                            Button(l10n("Apply")) {
                                let outcome = controller.saveNetworkSettings(networkDraft, changingFrom: networkBaseline)
                                networkSaveOutcome = outcome
                                if outcome != .unavailable {
                                    networkDraft = controller.networkSettings
                                    networkBaseline = controller.networkSettings
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!networkDraft.directAccessPortIsValid)
                        }
                    }
                }

                // Startup & Language
                DeskCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(l10n("Startup & Language")).font(DeskStyle.sectionTitle)
                        LaunchAtLoginToggle(title: "Start ScreenSwoop Host at login", service: .mainApp)
                        Divider()
                        Picker(l10n("Language"), selection: $appLanguage) {
                            ForEach(AppLanguage.allCases, id: \.self) { language in
                                Text(language == .system ? l10n(language.name) : language.name).tag(language)
                            }
                        }
                    }
                }
                HStack {
                    Spacer()
                    Button(l10n("Quit ScreenSwoop Host")) { NSApp.terminate(nil) }
                }
            }
            .padding(24)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            networkDraft = controller.networkSettings
            networkBaseline = controller.networkSettings
            networkSaveOutcome = nil
            _ = controller.refreshPermissions()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            _ = controller.refreshPermissions()
        }
    }

    private func permissionRow(
        title: String,
        granted: Bool,
        pane: String,
        requestAction: @escaping () -> Void
    ) -> some View {
        HStack {
            Text(l10n(title)).fontWeight(.medium)
            Spacer()
            StatusBadge(
                title: l10n(granted ? "Allowed" : "Needs access"),
                color: granted ? .green : .orange,
                icon: granted ? "checkmark.circle.fill" : "circle.fill"
            )
            if !granted {
                Button(l10n("Allow…"), action: requestAction)
            }
            Button(l10n("Settings…")) {
                if let url = URL(string: "x-apple.systempreferences:\(pane)") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    private func savePermanentPassword() {
        guard !newPermanentPassword.isEmpty else { return }
        controller.setPermanentPassword(newPermanentPassword)
        newPermanentPassword = ""
        passwordSaved = true
    }
}

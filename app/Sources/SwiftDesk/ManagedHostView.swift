// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import AppKit
import ScreenSwoopCommon
import SwiftDeskCore
import SwiftDeskHostIntegration
import SwiftUI

/// Selection is independent of listener ownership. A paused Host must remain
/// manageable, and actions must stay bound to the process we authenticated.
struct ManagedHost: Identifiable {
    let app: DiscoveredScreenSwoopApp
    let status: LocalHostStatusSnapshot
    let grants: HostPermissionState
    let incoming: Bool
    var id: Int32 { status.pid }

    init?(_ peer: PeerHostOverview) {
        let app = peer.app
        guard app.isRunning, app.trust.isTrusted, app.channel == .standaloneHost,
              let status = peer.status, status.pid == app.runningPID,
              status.bundleIdentifier == app.bundleIdentifier, status.channel == app.channel,
              status.edition == .full, status.controlAvailable == true,
              let incoming = status.incomingEnabled, let grants = status.permissionState else { return nil }
        self.app = app
        self.status = status
        self.incoming = incoming
        self.grants = grants
    }

    var statusTitle: String {
        if !incoming { return "Hosting paused" }
        if status.awaitingStoreRelease == true { return "Switching to ScreenSwoop Host…" }
        if !status.isSharing { return "Host stopped" }
        return ExternalHostSharing(status).title
    }
}

struct ManagedHostView: View {
    let host: ManagedHost
    @EnvironmentObject private var core: CoreClient
    @Environment(\.l10n) private var l10n
    @State private var copiedID = false
    @State private var copiedPassword = false
    @State private var regenerated = false
    @State private var confirmsQuit = false
    @State private var confirmsRegeneration = false
    @State private var showPassword = false
    @State private var revealedPassword: String?
    @State private var revealFailed = false

    private var ready: Bool { host.status.isSharing && host.grants.readyForRemoteControl && host.status.allowsInput == true }
    private var needsSetup: Bool { host.incoming && !host.grants.readyForRemoteControl }

    var body: some View {
        VStack(alignment: .leading, spacing: 25) {
            heading
            if needsSetup { ManagedHostSetup(core: core, host: host, mode: .guided) }
            identity
            if !needsSetup {
                DisclosureGroup(l10n("Permissions")) {
                    ManagedHostSetup(core: core, host: host).padding(.top, 14)
                }
            }
            SettingsView(inlineHostOptions: true)
            lifecycle
        }
        .confirmationDialog(l10n("Quit ScreenSwoop Host"), isPresented: $confirmsQuit) {
            Button(l10n("Quit ScreenSwoop Host"), role: .destructive) { send(.quit) }
        } message: { Text(l10n("Active remote connections will end.")) }
        .confirmationDialog(l10n("Generate a new temporary password?"), isPresented: $confirmsRegeneration) {
            Button(l10n("Generate"), role: .destructive) {
                hidePassword()
                let pid = host.id
                Task {
                    if await core.controlHost(.regenerateTemporaryPassword, pid: pid) {
                        regenerated = true
                        try? await Task.sleep(for: .seconds(2))
                        regenerated = false
                    }
                }
            }
        } message: { Text(l10n("Active remote connections will end.")) }
    }

    private var heading: some View {
        let title: String
        let subtitle: String
        if !host.incoming {
            title = "Sharing is paused."
            subtitle = "Turn on incoming connections when you want another Mac or iPad to connect to this Mac."
        } else if needsSetup {
            title = host.status.isSharing && host.grants.screenRecording ? host.statusTitle : "Finish setup to share this Mac."
            subtitle = "Grant access to ScreenSwoop Host. You can manage sharing here."
        } else if !host.status.isSharing {
            title = host.statusTitle
            subtitle = core.directAccessEnabled == false ? "Allow direct connections to this Mac" : "ScreenSwoop Host"
        } else if !ready {
            title = host.statusTitle
            subtitle = l10n(ExternalHostSharing(host.status).detail, l10n("ScreenSwoop Host"))
        } else {
            title = "Share on your terms."
            subtitle = "This Mac is ready. Share your ID and password with someone you trust."
        }
        return WorkspaceHeading(eyebrow: l10n("Share This Mac"), title: l10n(title), subtitle: l10n(subtitle), sketch: .share)
    }

    private var identity: some View {
        DeskCard {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(l10n("Connect to this Mac")).font(DeskStyle.sectionTitle)
                    Spacer()
                    if core.managingHost { ProgressView().controlSize(.small) }
                    Toggle(l10n(core.basicHostingActive ? "Use ScreenSwoop Host" : "Allow incoming connections"), isOn: Binding(
                        get: { host.incoming }, set: { send(.setIncoming($0)) }
                    ))
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("host.incoming-connections")
                }
                if !host.incoming && !host.status.isSharing {
                    Button(l10n("Use built-in view-only sharing")) { core.setIncomingEnabled(true) }
                        .buttonStyle(.link).font(DeskStyle.detail)
                } else if core.basicHostingActive {
                    Label(l10n(core.basicSessionCount > 0 ? "Full sharing will start when the last viewer disconnects."
                               : "Allow Screen Recording and Accessibility to switch from view-only sharing."), systemImage: "eye")
                        .font(DeskStyle.detail).foregroundStyle(.secondary)
                } else if host.incoming && core.directAccessEnabled == false {
                    Button(l10n("Allow direct connections to this Mac")) { core.setDirectAccessEnabled(true) }
                } else if host.status.hasServiceError == true {
                    HStack {
                        Label(l10n("Host service is unavailable"), systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                        Spacer()
                        Button(l10n("Retry")) { send(.setIncoming(true)) }
                    }
                }
                if !needsSetup, let error = core.managementError {
                    Label(l10n.message(error), systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                }
                if host.status.isSharing {
                    Divider()
                    HStack(alignment: .top, spacing: 18) {
                        deviceID
                        if host.status.isUsingTemporaryPassword == true {
                            Rectangle().fill(DeskStyle.border).frame(width: 1, height: 56)
                            temporaryPassword
                        } else if core.status?.permanentPasswordSet == true {
                            Label(l10n("A permanent connection password is set."), systemImage: "key.horizontal")
                                .font(DeskStyle.detail).foregroundStyle(.secondary)
                        }
                    }
                    HStack(spacing: 14) {
                        if let port = host.status.listeningPort {
                            Text(l10n("%@: %@", l10n("UDP port"), String(port))).monospacedDigit()
                        }
                        if host.status.relayConnected == true { Label(l10n("Relay connected"), systemImage: "checkmark.circle") }
                        Spacer()
                        if ready {
                            StatusBadge(title: l10n("Ready for remote control"), color: .green, icon: "checkmark.circle.fill")
                        }
                    }.font(DeskStyle.detail).foregroundStyle(.secondary)
                }
                if host.status.activeSessionCount > 0 {
                    Divider()
                    sessions
                }
            }
            .disabled(core.managingHost)
        }
    }

    private var deviceID: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(l10n("Device ID")).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button {
                    NSPasteboard.general.clearContents()
                    copiedID = NSPasteboard.general.setString(host.status.deviceID, forType: .string)
                } label: { Image(systemName: copiedID ? "checkmark" : "doc.on.doc") }
                .help(l10n("Copy Device ID")).accessibilityLabel(l10n("Copy Device ID"))
                .task(id: copiedID) {
                    guard copiedID else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    copiedID = false
                }
            }.buttonStyle(.borderless)
            Text(host.status.deviceID).font(.system(size: 23, weight: .medium, design: .monospaced))
                .textSelection(.enabled).lineLimit(1).minimumScaleFactor(0.6)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var temporaryPassword: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(l10n("Temporary password")).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button {
                    if showPassword { hidePassword() } else { showPassword = true }
                } label: { Image(systemName: showPassword ? "eye.slash" : "eye") }
                    .accessibilityLabel(l10n(showPassword ? "Hide password" : "Show password"))
                    .help(l10n(showPassword ? "Hide password" : "Show password"))
                Button { confirmsRegeneration = true } label: { Image(systemName: "arrow.clockwise") }
                    .help(l10n("Generate a new temporary password?"))
                    .accessibilityLabel(l10n("Generate a new temporary password?"))
                Button {
                    let pid = host.id
                    Task {
                        copiedPassword = await core.controlHost(.copyTemporaryPassword, pid: pid)
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedPassword = false
                    }
                } label: { Image(systemName: copiedPassword ? "checkmark" : "doc.on.doc") }
                .help(l10n("Copy Temporary Password")).accessibilityLabel(l10n("Copy Temporary Password"))
            }.buttonStyle(.borderless)
            if revealFailed {
                Text(l10n("The host service did not respond. Try again.")).font(DeskStyle.detail).foregroundStyle(.orange)
            } else if let revealedPassword, showPassword {
                Text(verbatim: revealedPassword).font(.system(size: 23, weight: .medium, design: .monospaced))
                    .privacySensitive()
            } else if regenerated || copiedPassword {
                Text(l10n(copiedPassword ? "Copied" : "New password generated")).foregroundStyle(.green)
            } else {
                Text("••••••").font(.system(size: 23, weight: .medium, design: .monospaced))
                    .accessibilityLabel(l10n("Hidden password"))
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
        .task(id: showPassword) {
            guard showPassword else { return }
            revealFailed = false
            let password = await LocalHostControlClient.revealTemporaryPassword(of: host.app)
            guard !Task.isCancelled, core.managedHost?.id == host.id, showPassword else { return }
            guard let password else {
                revealFailed = true
                showPassword = false
                return
            }
            revealedPassword = password
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled { hidePassword() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in hidePassword() }
        .onDisappear { hidePassword() }
    }

    private func hidePassword() {
        showPassword = false
        revealedPassword = nil
        revealFailed = false
    }

    @ViewBuilder private var sessions: some View {
        HStack {
            Text(l10n("Active sessions")).fontWeight(.semibold)
            Text(String(host.status.activeSessionCount)).monospacedDigit()
            Spacer()
            Button(l10n("Disconnect All")) { send(.disconnectAll) }
        }
        ForEach(host.status.sessions ?? []) { session in
            HStack {
                Text(session.clientName).lineLimit(1).truncationMode(.middle)
                Text(session.clientDeviceID).monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button(l10n("Disconnect")) { send(.disconnect(session.id)) }
            }.font(DeskStyle.detail)
        }
    }

    private var lifecycle: some View {
        HStack {
            if let enabled = host.status.launchAtLogin {
                Toggle(l10n("Start ScreenSwoop Host at login"), isOn: Binding(
                    get: { enabled }, set: { send(.setLaunchAtLogin($0)) }
                ))
            }
            Spacer()
            Button(l10n("Quit ScreenSwoop Host")) {
                if host.status.activeSessionCount > 0 { confirmsQuit = true }
                else { send(.quit) }
            }
        }.disabled(core.managingHost).font(DeskStyle.detail)
    }

    private func send(_ command: HostControlCommand) {
        let pid = host.id
        Task { await core.controlHost(command, pid: pid) }
    }
}

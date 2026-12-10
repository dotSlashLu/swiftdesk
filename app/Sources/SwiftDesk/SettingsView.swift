import AppKit
import SwiftUI

private let settingsLabelWidth: CGFloat = 152

enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case network
    case security
    case permissions
    case log
    case about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .network: "Network"
        case .security: "Security"
        case .permissions: "Permissions"
        case .log: "Log"
        case .about: "About"
        }
    }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .network: "network"
        case .security: "lock.shield"
        case .permissions: "hand.raised"
        case .log: "doc.text.magnifyingglass"
        case .about: "info.circle"
        }
    }

    var subtitle: String {
        switch self {
        case .general: "App language, remote display and host service settings."
        case .network: "Choose the servers this Mac uses to connect."
        case .security: "Who can connect, and how they prove it."
        case .permissions: "Choose what a connection can do on this Mac."
        case .log: "Connection events and errors from this core."
        case .about: "Version and build information."
        }
    }
}

struct SettingsView: View {
    var previewTab: SettingsTab? = nil
    private var activeTab: SettingsTab { previewTab ?? tab }
    @EnvironmentObject private var core: CoreClient
    @Environment(\.l10n) private var l10n
    @AppStorage("settingsTab") private var tab = SettingsTab.network
    @AppStorage(AppLanguage.storageKey) private var appLanguage = AppLanguage.system
    @State private var savedNetwork = NetworkSettings()
    @State private var didLoad = false
    @State private var showKey = false
    @State private var savedPulse = false
    @State private var newPermanentPassword = ""
    @State private var passwordSaved = false
    @State private var settingPassword = false
    @State private var changingApproval = false
    @AppStorage(AdaptiveResolution.storageKey) private var adaptiveResolution = AdaptiveResolution.standard

    private var isDirty: Bool { core.network != savedNetwork }

    private var keyIsValid: Bool {
        let key = core.network.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return true }
        guard let data = Data(base64Encoded: key) else { return false }
        return data.count == 32
    }

    private var isSelfHosted: Bool {
        !core.network.rendezvous.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detail
        }
        .frame(width: 860, height: 640)
        .font(DeskStyle.body)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            if core.isPreview {
                savedNetwork = core.network
                didLoad = true
            } else {
                core.loadNetworkSettings()
            }
        }
        .onChange(of: core.network) { _, newValue in
            if !didLoad && newValue != NetworkSettings() {
                savedNetwork = newValue
                didLoad = true
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                BrandMark()
                    .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text("SwiftDesk")
                        .font(DeskStyle.sectionTitle)
                    Text(l10n("Settings"))
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 14)

            List(selection: Binding(get: { activeTab }, set: { if previewTab == nil { tab = $0 } })) {
                ForEach(SettingsTab.allCases) { item in
                    Label(l10n(item.title), systemImage: item.icon)
                        .tag(item)
                }
            }
            .listStyle(.sidebar)

            Divider()
            HStack(spacing: 6) {
                Circle()
                    .fill(core.status?.hostRunning == true ? Color.green : Color.orange)
                    .frame(width: 6, height: 6)
                Text(l10n(core.status?.hostRunning == true ? "Host running" : "Host stopped"))
                    .font(DeskStyle.detail)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(width: 200)
        .background(.ultraThinMaterial)
    }

    private var detail: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    switch activeTab {
                    case .general: generalPane
                    case .network: networkPane
                    case .security: securityPane
                    case .permissions: HostSetupView()
                    case .log: logPane
                    case .about: aboutPane
                    }
                }
                .padding(.horizontal, 26)
                .padding(.top, 24)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if activeTab == .network {
                footer
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(l10n(activeTab.title))
                .font(.title2.weight(.semibold))
            Text(l10n(activeTab.subtitle))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Network

    private var networkPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Image(systemName: isSelfHosted ? "server.rack" : "globe")
                    .font(DeskStyle.detail)
                Text(l10n(isSelfHosted ? "Self-hosted" : "RustDesk public network"))
                    .font(DeskStyle.detail.weight(.medium))
                if isSelfHosted, let host = core.network.rendezvous.split(separator: ":").first {
                    Text("· \(host)")
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .foregroundStyle(.secondary)

            SettingsCard(l10n("Server")) {
                SettingsField(
                    l10n("ID server"),
                    placeholder: "hbbs.example.com",
                    text: $core.network.rendezvous
                )
                SettingsDivider()
                SettingsField(
                    l10n("Relay"),
                    placeholder: l10n("Optional — hbbr.example.com"),
                    text: $core.network.relay
                )
                SettingsDivider()
                SettingsField(
                    l10n("API"),
                    placeholder: l10n("Optional — https://api.example.com"),
                    text: $core.network.api
                )
            }

            SettingsCard(l10n("Encryption")) {
                HStack(spacing: 8) {
                    Text(l10n("Public key"))
                        .frame(width: settingsLabelWidth, alignment: .leading)
                        .foregroundStyle(.secondary)
                    Group {
                        if showKey {
                            TextField(l10n("Printed by hbbs"), text: $core.network.key)
                                .font(DeskStyle.body.monospaced())
                        } else {
                            SecureField(l10n("Printed by hbbs"), text: $core.network.key)
                                .font(DeskStyle.body.monospaced())
                        }
                    }
                    .textFieldStyle(.roundedBorder)

                    Button {
                        showKey.toggle()
                    } label: {
                        Image(systemName: showKey ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .help(l10n(showKey ? "Hide key" : "Show key"))

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(core.network.key, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .help(l10n("Copy key"))

                    Image(systemName: keyIsValid ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(keyIsValid ? Color.green : Color.orange)
                        .help(l10n(keyIsValid ? "Key looks valid" : "Expected a base64 32-byte key"))
                }
                .padding(.vertical, 4)

                Text(l10n("The public key printed by hbbs. It is not a secret, but it must match on both sides."))
                    .font(DeskStyle.detail)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
            }

            DisclosureGroup {
                VStack(alignment: .leading, spacing: 10) {
                    SettingsToggle(l10n("Allow WebSocket"), isOn: $core.network.allowWebSocket)
                    SettingsToggle(l10n("Allow insecure TLS fallback"), isOn: $core.network.allowInsecureTLS)
                    SettingsToggle(l10n("Disable UDP"), isOn: $core.network.disableUDP)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 8)
            } label: {
                HStack {
                    Text(l10n("Transport"))
                        .fontWeight(.medium)
                    Spacer()
                    Text(transportSummary)
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var transportSummary: String {
        var parts: [String] = []
        if core.network.allowWebSocket { parts.append("WebSocket") }
        if core.network.allowInsecureTLS { parts.append(l10n("TLS fallback")) }
        if core.network.disableUDP { parts.append(l10n("UDP off")) }
        return parts.isEmpty ? l10n("Default") : parts.joined(separator: " · ")
    }

    // MARK: - General

    private var generalPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsCard(l10n("Language")) {
                Picker(l10n("Language"), selection: $appLanguage) {
                    ForEach(AppLanguage.allCases, id: \.self) { language in
                        Text(language == .system ? l10n(language.name) : language.name).tag(language)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
            }

            SettingsCard(l10n("Adaptive Resolution")) {
                AdaptiveResolutionPicker(selection: $adaptiveResolution)
                Text(l10n("Applies to remote sessions set to Fit to window."))
                    .font(DeskStyle.detail)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
            }

            SettingsCard(l10n("This Mac")) {
                SettingsValueRow(l10n("Device ID"), value: core.status?.id ?? "—", monospaced: true, copyable: true)
                SettingsDivider()
                SettingsValueRow(
                    l10n("Temporary password"),
                    value: core.status?.temporaryPassword.isEmpty == false ? "••••••" : "—",
                    monospaced: true,
                    copyable: false
                )
                SettingsDivider()
                SettingsValueRow(
                    l10n("Permanent password"),
                    value: l10n(core.status?.permanentPasswordSet == true ? "Configured" : "Not set")
                )
            }

            SettingsCard(l10n("Host service")) {
                SettingsValueRow(
                    l10n("Status"),
                    value: l10n(core.status?.hostRunning == true ? "Running" : "Stopped")
                )
                if core.status?.screenLocked == true {
                    Label(l10n("The host screen is locked. Unlock it to control apps and move windows."), systemImage: "lock.fill")
                        .font(DeskStyle.detail)
                        .foregroundStyle(.orange)
                }
                SettingsDivider()
                SettingsValueRow(l10n("Approval"), value: approvalMode)
                SettingsDivider()
                SettingsValueRow(l10n("Core version"), value: core.status?.version ?? "—", monospaced: true)
            }
        }
    }

    private var approvalMode: String {
        core.status.map { l10n($0.approveMode.capitalized) } ?? "—"
    }

    // MARK: - Security

    private var securityPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsCard(l10n("Permanent password")) {
                HStack(spacing: 8) {
                    SecureField(l10n("New permanent password"), text: $newPermanentPassword)
                        .textFieldStyle(.roundedBorder)
                        .disabled(settingPassword)
                    Button(l10n("Set")) {
                        settingPassword = true
                        passwordSaved = false
                        core.setPermanentPassword(newPermanentPassword) { success in
                            settingPassword = false
                            guard success else { return }
                            newPermanentPassword = ""
                            passwordSaved = true
                        }
                    }
                    .disabled(newPermanentPassword.isEmpty || !core.connected || settingPassword)
                    if settingPassword { ProgressView().controlSize(.small) }
                }
                .padding(.vertical, 4)
                if passwordSaved {
                    Label(l10n("Permanent password saved"), systemImage: "checkmark.circle.fill")
                        .font(DeskStyle.detail).foregroundStyle(.green)
                }
                if let error = core.lastError {
                    Text(l10n.message(error)).font(DeskStyle.detail).foregroundStyle(.orange).textSelection(.enabled)
                }
                Text(l10n("Used for unattended access. This is a connection password, separate from your macOS login password."))
                    .font(DeskStyle.detail)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
            }
            .onChange(of: newPermanentPassword) { _, value in
                if !value.isEmpty { passwordSaved = false }
            }

            SettingsCard(l10n("Approval")) {
                SettingsValueRow(l10n("Mode"), value: approvalMode)
                if core.status?.approveMode == "click" {
                    Button(l10n("Use Password Approval")) {
                        changingApproval = true
                        core.usePasswordApproval { _ in changingApproval = false }
                    }
                    .disabled(!core.connected || changingApproval)
                    .padding(.top, 10)
                }
                Text(l10n("Use a connection password. Manual click-to-approve is not available yet."))
                    .font(DeskStyle.detail)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
            }
        }
    }

    // MARK: - Log

    private var logPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(core.logLines.joined(separator: "\n"), forType: .string)
                } label: {
                    Label(l10n("Copy"), systemImage: "doc.on.doc")
                }
                .disabled(core.logLines.isEmpty)
                Button {
                    core.clearLog()
                } label: {
                    Label(l10n("Clear"), systemImage: "trash")
                }
                .disabled(core.logLines.isEmpty)
                Spacer()
                Button {
                    core.copyCoreLogToPasteboard()
                } label: {
                    Label(l10n("Copy core log"), systemImage: "doc.text")
                }
                Button {
                    let path = NSString(string: "~/Library/Logs/SwiftDesk/core.log").expandingTildeInPath
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                } label: {
                    Label(l10n("Open core log"), systemImage: "arrow.up.right.square")
                }
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if core.logLines.isEmpty {
                        Text(l10n("No events yet. Connect to a peer to populate this log."))
                            .font(DeskStyle.detail)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    } else {
                        ForEach(Array(core.logLines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(DeskStyle.detail.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(10)
            }
            .frame(maxHeight: 300)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07))
            )

            Text(l10n("Events · %@", core.logLines.count.formatted(.number.locale(l10n.locale))))
                .font(DeskStyle.detail)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - About

    private var aboutPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 3) {
                    Text("SwiftDesk")
                        .font(.title3.weight(.semibold))
                    Text(l10n("A Mac-only RustDesk core with a native Swift UI."))
                        .foregroundStyle(.secondary)
                }
            }

            SettingsCard(l10n("Version")) {
                SettingsValueRow(l10n("App"), value: core.status?.version ?? "—", monospaced: true)
                SettingsDivider()
                SettingsValueRow(l10n("Protocol"), value: "RustDesk 1.5.4", monospaced: true)
                SettingsDivider()
                SettingsValueRow(l10n("Platform"), value: core.status?.platform ?? "macOS", monospaced: true)
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 10) {
            if !keyIsValid {
                Label(l10n("Key must be 32 bytes of base64."), systemImage: "exclamationmark.triangle.fill")
                    .font(DeskStyle.detail)
                    .foregroundStyle(.orange)
            } else if savedPulse {
                Label(l10n("Applied"), systemImage: "checkmark.circle.fill")
                    .font(DeskStyle.detail)
                    .foregroundStyle(.green)
            } else if isDirty {
                Text(l10n("Unsaved changes"))
                    .font(DeskStyle.detail)
                    .foregroundStyle(.secondary)
            } else {
                Text(l10n("Changes are applied to new connections."))
                    .font(DeskStyle.detail)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(l10n("Revert")) {
                core.network = savedNetwork
            }
            .disabled(!isDirty)
            Button(l10n("Apply")) {
                let pending = core.network
                core.saveNetworkSettings { success in
                    guard success else { return }
                    savedNetwork = pending
                    withAnimation(.easeOut(duration: 0.2)) { savedPulse = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                        withAnimation(.easeIn(duration: 0.2)) { savedPulse = false }
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!isDirty || !keyIsValid)
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 12)
        .background(.bar)
    }
}

// MARK: - Components

private struct SettingsCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(DeskStyle.detail.weight(.semibold))
                .foregroundStyle(.secondary)
                .tracking(0.6)
            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07))
            )
        }
    }
}

private struct SettingsField: View {
    let label: String
    let placeholder: String
    @Binding var text: String

    init(_ label: String, placeholder: String, text: Binding<String>) {
        self.label = label
        self.placeholder = placeholder
        self._text = text
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .frame(width: settingsLabelWidth, alignment: .leading)
                .foregroundStyle(.secondary)
            TextField(placeholder, text: $text)
                .textFieldStyle(.roundedBorder)
        }
        .padding(.vertical, 3)
    }
}

private struct SettingsValueRow: View {
    @Environment(\.l10n) private var l10n
    let label: String
    let value: String
    var monospaced = false
    var copyable = false

    init(_ label: String, value: String, monospaced: Bool = false, copyable: Bool = false) {
        self.label = label
        self.value = value
        self.monospaced = monospaced
        self.copyable = copyable
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .frame(width: settingsLabelWidth, alignment: .leading)
                .foregroundStyle(.secondary)
            Text(value)
                .font(monospaced ? DeskStyle.body.monospaced() : DeskStyle.body)
                .textSelection(.enabled)
                .lineLimit(1)
            Spacer(minLength: 0)
            if copyable {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help(l10n("Copy"))
            }
        }
        .padding(.vertical, 5)
    }
}

private struct SettingsToggle: View {
    let title: String
    @Binding var isOn: Bool

    init(_ title: String, isOn: Binding<Bool>) {
        self.title = title
        self._isOn = isOn
    }

    var body: some View {
        Toggle(title, isOn: $isOn)
            .toggleStyle(.switch)
    }
}

private struct SettingsDivider: View {
    var body: some View {
        Divider()
            .padding(.leading, settingsLabelWidth + 8)
    }
}

import AppKit
import ScreenSwoopCommon
import SwiftDeskCore
import SwiftDeskHostIntegration
import SwiftUI

enum HomePage: String { case connect, host }

struct HomeView: View {
    private enum Field: Hashable { case peerID, password }
    private enum Credential: Equatable { case deviceID, password }
    private struct EditorRequest: Identifiable {
        let id = UUID()
        var host: SavedHost?
    }

    @Binding var page: HomePage
    let waitingForSession: Bool
    @Binding var peerID: String
    @Binding var password: String
    @Binding var forceRelay: Bool
    @Binding var rememberHost: Bool
    let connect: () -> Void

    @EnvironmentObject private var core: CoreClient
    @EnvironmentObject private var hosts: SavedHosts
    @EnvironmentObject private var access: HostAccess
    @Environment(\.openSettings) private var openSettings
    @Environment(\.l10n) private var l10n
    @AppStorage("settingsTab") private var settingsTab = SettingsTab.network
    @FocusState private var focusedField: Field?
    @State private var showsConnectionOptions = false
    @State private var showsPassword = false
    @State private var showsConnectPassword = false
    @State private var copied: Credential?
    @State private var search = ""
    @State private var favoritesOnly = false
    @State private var editor: EditorRequest?
    @State private var removingHost: SavedHost?
    @State private var credentialRemovalError: String?
    @State private var confirmsRemoval = false
    @State private var showsPasswordEditor = false
    @State private var newPermanentPassword = ""
    @State private var savingPermanentPassword = false
    @State private var permanentPasswordSaved = false
    @State private var showsReadyPermissions = false
    @State private var showsPausedPermissions = false

    private var hostRunning: Bool { core.connected && core.status?.hostRunning == true }
    private var hostingPaused: Bool {
        guard core.connected, core.activeExternalFullHost == nil else { return false }
        if let host = core.managedHost, !core.basicHostingActive { return !host.incoming }
        return core.status?.hostingPaused == true
    }
    private var hostReady: Bool { hostRunning && !hostingPaused && access.isReadyForEmbeddedHost }
    private var isBasicHostEdition: Bool { core.localHostEdition == .basic }
    private var matchingHosts: [SavedHost] { hosts.matching(search, favoritesOnly: favoritesOnly) }
    private var effectiveDirectAccessPort: String {
        core.directAccessPort.isEmpty ? String(NetworkSettings.defaultDirectAccessPort) : core.directAccessPort
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            GeometryReader { geometry in
                ScrollView {
                    VStack(alignment: .leading, spacing: 25) {
                        switch page {
                        case .connect:
                            WorkspaceHeading(title: l10n("A little closer to every Mac."),
                                             subtitle: l10n("Find the device ID under Share This Mac on the remote device."),
                                             sketch: .connect)
                            connectionCard
                            if !core.discoveredHosts.isEmpty {
                                DeskCard {
                                    VStack(alignment: .leading, spacing: 12) {
                                        Text(l10n("Local network discovery")).font(DeskStyle.sectionTitle)
                                        ForEach(core.discoveredHosts) { host in
                                            Button {
                                                if peerID != host.deviceID { password = "" }
                                                peerID = host.deviceID
                                                forceRelay = false
                                                connect()
                                            } label: {
                                                HStack {
                                                    Label(host.name, systemImage: "desktopcomputer").lineLimit(1)
                                                    Spacer()
                                                    Text(host.deviceID).font(DeskStyle.detail.monospaced()).foregroundStyle(.secondary)
                                                    Image(systemName: "arrow.up.right").foregroundStyle(DeskStyle.accent)
                                                }.contentShape(Rectangle())
                                            }.buttonStyle(.plain).disabled(!core.connected || waitingForSession)
                                        }
                                    }
                                }
                            }
                            savedMacs
                        case .host:
                            if core.restartingHost {
                                ProgressView(l10n("Switching to ScreenSwoop Host…"))
                            } else if let host = core.managedHost, host.incoming || !core.basicHostingActive {
                                ManagedHostView(host: host).id(host.id)
                            } else if let activeExternal = core.activeExternalFullHost, isBasicHostEdition {
                                let sharing = ExternalHostSharing(activeExternal.status)
                                let appName = l10n(activeExternal.app.channel == .standaloneHost ? "ScreenSwoop Host" : "ScreenSwoop")
                                WorkspaceHeading(
                                    eyebrow: l10n("Share This Mac"),
                                    title: l10n(sharing.title),
                                    subtitle: l10n(sharing.detail, appName),
                                    sketch: .share
                                )
                                externalHostStatusCard(activeExternal, appName: appName)
                            } else if isBasicHostEdition && core.isTransferringHosting {
                                ProgressView(l10n("Switching to ScreenSwoop Host…"))
                            } else if hostingPaused {
                                WorkspaceHeading(eyebrow: l10n("Share This Mac"), title: l10n("Sharing is paused."),
                                                 subtitle: l10n("Turn on incoming connections when you want another Mac or iPad to connect to this Mac."),
                                                 sketch: .share)
                                if isBasicHostEdition {
                                    storeCompanionCard
                                }
                                pausedHostingCard
                                pausedPermissionsDisclosure
                            } else if hostReady {
                                WorkspaceHeading(
                                    eyebrow: l10n("Share This Mac"),
                                    title: l10n(isBasicHostEdition ? "View-only sharing is ready." : "Share on your terms."),
                                    subtitle: l10n(isBasicHostEdition
                                                   ? "Another Mac or iPad can view this Mac’s screen. Share your ID and password with someone you trust."
                                                   : "This Mac is ready. Share your ID and password with someone you trust."),
                                    sketch: .share
                                )
                                if isBasicHostEdition {
                                    storeCompanionCard
                                }
                                hostIdentity
                                accessOptionsCard
                                readyPermissionsCard
                            } else {
                                WorkspaceHeading(
                                    eyebrow: l10n("Share This Mac"),
                                    title: l10n("Finish setup to share this Mac."),
                                    subtitle: l10n(isBasicHostEdition
                                                   ? "Grant Screen Recording below for view-only screen sharing, then share your ID and password."
                                                   : "Grant Screen Recording and control access below, then share your ID and password."),
                                    sketch: .share
                                )
                                if isBasicHostEdition {
                                    storeCompanionCard
                                }
                                HostSetupView(mode: .guided)
                                hostIdentity
                                accessOptionsCard
                            }
                        }
                    }
                    .padding(geometry.size.width < 660 ? 24 : 34)
                    .frame(maxWidth: 900, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .top)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .font(DeskStyle.body)
        .tint(DeskStyle.accent)
        .sheet(item: $editor) { request in
            SavedHostEditor(host: request.host).environmentObject(hosts)
        }
        .confirmationDialog(l10n("Remove saved Mac?"), isPresented: $confirmsRemoval, presenting: removingHost) { host in
            Button(l10n("Remove %@", host.displayName), role: .destructive) {
                do {
                    if !core.isPreview { try ConnectionCredential.remove(for: host.id) }
                    hosts.remove(host)
                } catch {
                    credentialRemovalError = error.localizedDescription
                }
            }
            Button(l10n("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(l10n("This removes the saved Mac and its connection password from your keychain."))
        }
        .alert(l10n("Remove saved Mac?"), isPresented: Binding(get: { credentialRemovalError != nil }, set: { if !$0 { credentialRemovalError = nil } })) {
            Button(l10n("OK")) { credentialRemovalError = nil }
        } message: {
            Text(credentialRemovalError ?? "")
        }
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = nil }
        }
        .onChange(of: page, initial: true) { _, page in
            showsPassword = false
            showsConnectPassword = false
            copied = nil
            showsPasswordEditor = false
            newPermanentPassword = ""
            permanentPasswordSaved = false
            focusedField = page == .connect && peerID.isEmpty ? .peerID : nil
            if page == .host, core.connected {
                core.refreshDirectAccessState()
            }
        }
        .onChange(of: core.passwordRequested) { _, needsPassword in
            if needsPassword { password = ""; focusedField = .password }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                BrandMark()
                    .frame(width: 38, height: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n("ScreenSwoop")).font(.system(size: 17, weight: .semibold, design: .rounded))
                    Text(l10n("Your Macs, connected"))
                        .font(DeskStyle.detail).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 18).padding(.top, 22).padding(.bottom, 30)
            navigation(l10n("Connect"), icon: "rectangle.connected.to.line.below", page: .connect)
            navigation(l10n("Share This Mac"), icon: "desktopcomputer", page: .host)
            Spacer()
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: page == .connect && hostingPaused ? "pause.circle" : "hand.raised")
                    .font(.system(size: 16)).foregroundStyle(.secondary)
                Text(l10n(page == .connect
                          ? (hostingPaused ? "Incoming connections are paused." : "Made for your next connection.")
                          : "Your Mac. Your permissions."))
                    .fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                Text(l10n(page == .connect
                          ? (hostingPaused
                             ? "Open Share This Mac anytime if you want another device to connect here."
                             : "This Mac doesn’t need screen or control permissions to connect to another one.")
                          : "You can grant, skip or revoke each permission independently."))
                    .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 14).padding(.bottom, 18)
            Divider().padding(.horizontal, 18)
            HStack(spacing: 7) {
                Circle().fill(core.connected ? Color.green : Color.orange).frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(l10n(core.connected ? "Service connected" : "Service offline"))
                    .font(DeskStyle.detail).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button { openSettings() } label: { Image(systemName: "gearshape").font(.system(size: 13)) }
                    .buttonStyle(.plain).help(l10n("Open ScreenSwoop Settings")).accessibilityLabel(l10n("Settings"))
            }
            .padding(18)
        }
        .frame(width: 222).background(.ultraThinMaterial)
    }

    private func navigation(_ title: String, icon: String, page target: HomePage) -> some View {
        let selected = page == target
        return Button { page = target } label: {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 14)).frame(width: 20)
                Text(title).fontWeight(selected ? .semibold : .medium).lineLimit(1)
                Spacer(minLength: 4)
                if target == .connect, !hosts.hosts.isEmpty {
                    Text("\(hosts.hosts.count)").font(DeskStyle.detail.weight(.medium)).monospacedDigit()
                        .foregroundStyle(selected ? DeskStyle.accent : .secondary)
                }
                if target == .host, core.connected {
                    if isBasicHostEdition, let peer = core.activeExternalFullHost {
                        let sharing = ExternalHostSharing(peer.status)
                        switch sharing {
                        case .full:
                            Circle().fill(Color.green).frame(width: 6, height: 6)
                                .accessibilityLabel(l10n("Ready for remote control"))
                        case .needsControl, .inputDisabled:
                            Image(systemName: "eye").font(.system(size: 11)).foregroundStyle(DeskStyle.accent)
                                .accessibilityLabel(l10n(sharing.title))
                        case .unknown, .needsScreen, .needsAppControl:
                            Image(systemName: "exclamationmark.circle.fill").font(.system(size: 11)).foregroundStyle(.orange)
                                .accessibilityLabel(l10n(sharing.title))
                        }
                    } else if !hostingPaused, access.snapshot != nil {
                        if !access.isReadyForEmbeddedHost {
                            Image(systemName: "exclamationmark.circle.fill").font(.system(size: 11)).foregroundStyle(.orange)
                                .accessibilityLabel(l10n("Setup needed to share this Mac"))
                        } else if hostRunning {
                            Circle().fill(Color.green).frame(width: 6, height: 6)
                                .accessibilityLabel(l10n(isBasicHostEdition ? "Ready for view-only sharing" : "Ready for remote control"))
                        }
                    }
                }
            }
            .foregroundStyle(selected ? DeskStyle.accent : .primary)
            .padding(.horizontal, 12).padding(.vertical, 11)
            .background(selected ? DeskStyle.accent.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 9))
            .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain).padding(.horizontal, 12).padding(.bottom, 4)
        .disabled(waitingForSession || core.sessionID != nil)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var connectionCard: some View {
        DeskCard {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.up.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(DeskStyle.accent)
                    Text(l10n("Quick connect")).font(DeskStyle.sectionTitle)
                    Spacer()
                    if let host = hosts.host(for: peerID), !host.name.isEmpty {
                        Text(host.displayName).font(DeskStyle.detail).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        addressField.frame(minWidth: 190)
                        passwordField.frame(minWidth: 180)
                    }
                    VStack(alignment: .leading, spacing: 14) { addressField; passwordField }
                }
                .textFieldStyle(.roundedBorder).controlSize(.large)
                Text(l10n("For direct connections, enable Direct IP Access under Share This Mac on the remote Mac. Use an IP address (UDP %@ by default), IP:port or domain:port.",
                          String(NetworkSettings.defaultDirectAccessPort)))
                    .font(DeskStyle.detail).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if waitingForSession {
                    VStack(alignment: .leading, spacing: 9) {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text(core.sessionReady ? l10n("Waiting for the remote screen…") : l10n("Connecting to %@…", peerID))
                                .lineLimit(1)
                            Spacer()
                            Button(l10n("Cancel")) { core.closeSession() }.keyboardShortcut(.cancelAction)
                        }
                        if core.sessionReady {
                            Text(l10n("If no picture appears, check Screen Recording permission on the remote Mac under Share This Mac."))
                                .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else {
                    HStack(spacing: 14) {
                        Toggle(l10n("Remember this Mac"), isOn: $rememberHost).toggleStyle(.checkbox)
                            .help(l10n("After connecting, save this Mac and store its connection password in your keychain."))
                        Spacer(minLength: 0)
                        if core.sessionID != nil {
                            Button(l10n("Cancel")) { core.closeSession() }.keyboardShortcut(.cancelAction)
                        }
                        Button(action: connect) {
                            HStack(spacing: 8) {
                                Text(l10n(core.passwordRequested ? "Try Again" : "Connect"))
                                Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .semibold))
                            }.frame(minWidth: 90)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
                        .disabled(!canSubmitQuickConnect)
                    }
                }
                if let message = core.lastError, !message.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.circle")
                        Text(l10n.message(message)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        Spacer(minLength: 0)
                        if !core.connected { Button(l10n("Reconnect")) { core.connect() } }
                    }
                    .font(DeskStyle.detail).foregroundStyle(core.passwordRequested ? Color.secondary : Color.orange)
                } else if !core.connected {
                    HStack {
                        Text(l10n("Starting ScreenSwoop…"))
                            .font(DeskStyle.detail).foregroundStyle(.secondary)
                        Spacer()
                        Button(l10n("Reconnect")) { core.connect() }
                    }
                }
                Divider()
                connectionOptions
            }
        }
    }

    private var connectionOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    showsConnectionOptions.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: showsConnectionOptions ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                        .accessibilityHidden(true)
                    Text(l10n(forceRelay ? "Connection options · ID relay" : "Connection options"))
                        .fontWeight(.medium)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(l10n(showsConnectionOptions ? "Expanded" : "Collapsed"))

            if showsConnectionOptions {
                Toggle(l10n("Always use a relay for device IDs"), isOn: $forceRelay).toggleStyle(.checkbox)
                Text(l10n("Remembered for saved Macs."))
                    .font(DeskStyle.detail).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(waitingForSession)
    }

    private var addressField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(l10n("Device ID / IP address")).fontWeight(.medium)
            TextField(l10n("Device ID / IP address"), text: $peerID, prompt: Text(l10n("Enter an ID or address")))
                .font(DeskStyle.body.monospacedDigit()).focused($focusedField, equals: .peerID)
                .disabled(waitingForSession || core.sessionID != nil)
        }
    }

    private var canSubmitQuickConnect: Bool {
        core.connected && !SavedHosts.normalize(peerID).isEmpty && (!core.passwordRequested || !password.isEmpty)
    }

    private var passwordField: some View {
        let canTrySavedPassword = !core.passwordRequested && (rememberHost || hosts.host(for: peerID) != nil)
        return VStack(alignment: .leading, spacing: 6) {
            Text(l10n("Connection password")).fontWeight(.medium)
            HStack(spacing: 6) {
                ConnectionPasswordField(
                    prompt: l10n("Password, if needed"),
                    text: $password,
                    revealed: showsConnectPassword,
                    isFocused: Binding(
                        get: { focusedField == .password },
                        set: { isFocused in
                            if isFocused {
                                focusedField = .password
                            } else if focusedField == .password {
                                focusedField = nil
                            }
                        }
                    ),
                    onSubmit: {
                        if canSubmitQuickConnect { connect() }
                    }
                )
                .disabled(waitingForSession)
                Button {
                    showsConnectPassword.toggle()
                } label: {
                    Image(systemName: showsConnectPassword ? "eye.slash" : "eye")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .disabled(waitingForSession)
                .help(l10n(showsConnectPassword ? "Hide password" : "Show password"))
                .accessibilityLabel(l10n(showsConnectPassword ? "Hide password" : "Show password"))
            }
            Text(l10n(canTrySavedPassword ? "Leave blank to try a saved password." : "Enter the current password from the remote Mac."))
                .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var savedMacs: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text(l10n("Saved Macs")).font(DeskStyle.sectionTitle)
                Text("\(hosts.hosts.count)").font(DeskStyle.detail).foregroundStyle(.secondary)
                Spacer()
                Button { editor = EditorRequest() } label: { Label(l10n("Add Mac"), systemImage: "plus") }
                    .disabled(waitingForSession || core.sessionID != nil)
            }
            if !hosts.hosts.isEmpty {
                HStack(spacing: 12) {
                    HStack(spacing: 7) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
                        TextField(l10n("Search by name, ID or address"), text: $search).textFieldStyle(.plain)
                        if !search.isEmpty {
                            Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).foregroundStyle(.tertiary).accessibilityLabel(l10n("Clear search"))
                        }
                    }
                    .padding(9).background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
                    Picker(l10n("Saved Mac filter"), selection: $favoritesOnly) {
                        Text(l10n("All")).tag(false)
                        Text(l10n("Favorites")).tag(true)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize(horizontal: true, vertical: false)
                }
            }
            if matchingHosts.isEmpty {
                emptyHosts
                if hosts.hosts.isEmpty {
                    shareThisMacPrompt
                }
            } else {
                DeskCard(padding: 0) {
                    LazyVStack(spacing: 0) {
                        ForEach(matchingHosts) { host in
                            savedHostRow(host)
                            if host.id != matchingHosts.last?.id { Divider().padding(.leading, 66) }
                        }
                    }
                }
                Text(l10n("Saved IDs and addresses stay on this Mac."))
                    .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var emptyHosts: some View {
        VStack(spacing: 9) {
            Image(systemName: hosts.hosts.isEmpty ? "desktopcomputer" : "magnifyingglass")
                .font(.system(size: 28, weight: .ultraLight)).foregroundStyle(DeskStyle.accent.opacity(0.7)).padding(.bottom, 3)
            Text(l10n(hosts.hosts.isEmpty ? "Your Macs will feel right at home." : "No matching Macs")).fontWeight(.medium)
            Text(l10n(hosts.hosts.isEmpty ? "Add a Mac now, or remember one after your first connection."
                 : favoritesOnly && search.isEmpty ? "Star a saved Mac to keep it close." : "Try a different name, ID or address."))
                .font(DeskStyle.detail).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if hosts.hosts.isEmpty {
                Button(l10n("Add Your First Mac")) { editor = EditorRequest() }.padding(.top, 5)
            } else {
                Button(l10n("Show All Macs")) { search = ""; favoritesOnly = false }.buttonStyle(.link).padding(.top, 5)
            }
        }
        .padding(.vertical, 28).frame(maxWidth: .infinity)
        .background(.primary.opacity(0.018), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(DeskStyle.border, style: StrokeStyle(lineWidth: 1, dash: [4, 4])))
    }

    private func savedHostRow(_ host: SavedHost) -> some View {
        HStack(spacing: 13) {
            Image(systemName: "desktopcomputer").font(.system(size: 20, weight: .light)).foregroundStyle(DeskStyle.accent)
                .frame(width: 36, height: 40).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(host.displayName).fontWeight(.medium).lineLimit(1)
                    if host.favorite {
                        Image(systemName: "star.fill").font(.system(size: 9)).foregroundStyle(.orange).accessibilityLabel(l10n("Favorite"))
                    }
                }
                HStack(spacing: 6) { Text(host.id).monospacedDigit(); if host.forceRelay { Text(l10n("· ID relay")) } }
                    .font(DeskStyle.detail).foregroundStyle(.secondary)
                Text(host.lastConnected.map {
                    l10n("Last connected %@", $0.formatted(.relative(presentation: .named).locale(l10n.locale)))
                } ?? l10n("Not connected yet"))
                    .font(DeskStyle.detail).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button(l10n("Connect")) { peerID = host.id; password = ""; forceRelay = host.forceRelay; connect() }
                .disabled(!core.connected || waitingForSession || core.sessionID != nil)
                .accessibilityLabel(l10n("Connect to %@", host.displayName))
            Menu {
                Button(l10n("Use in Quick Connect")) { peerID = host.id; password = ""; forceRelay = host.forceRelay; focusedField = .password }
                Button(l10n(host.favorite ? "Remove from Favorites" : "Add to Favorites")) { hosts.toggleFavorite(host) }
                Button(l10n("Edit Mac…")) { editor = EditorRequest(host: host) }
                Button(l10n("Copy ID or Address")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(host.id, forType: .string) }
                Divider()
                Button(l10n("Remove…"), role: .destructive) { removingHost = host; confirmsRemoval = true }
            } label: { Image(systemName: "ellipsis").frame(width: 16, height: 24) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .disabled(waitingForSession || core.sessionID != nil).accessibilityLabel(l10n("Options for %@", host.displayName))
        }
        .padding(.horizontal, 17).padding(.vertical, 15)
    }

    private var shareThisMacPrompt: some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(DeskStyle.accent)
                .accessibilityHidden(true)
            Text(l10n("Want to control this Mac from another Mac or iPad?"))
                .font(DeskStyle.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(l10n("Set Up Share This Mac")) { page = .host }
                .buttonStyle(.link)
                .font(DeskStyle.detail.weight(.medium))
                .disabled(waitingForSession || core.sessionID != nil)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 12))
    }

    private var pausedHostingCard: some View {
        DeskCard {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    Image(systemName: "pause.circle")
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(l10n("Allow incoming connections")).font(DeskStyle.sectionTitle)
                        Text(l10n("While paused, this Mac does not accept remote or Direct IP connections. You can still connect to other Macs."))
                            .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                    StatusBadge(title: l10n("Hosting paused"), color: .secondary)
                }
                if let error = core.hostPreferenceError {
                    Label(l10n.message(error), systemImage: "exclamationmark.circle")
                        .font(DeskStyle.detail).foregroundStyle(.orange)
                }
                HStack {
                    Button(l10n("Enable Sharing")) {
                        core.setIncomingEnabled(true)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!core.connected || core.status?.hostPreferences == nil || core.savingHostPreference)
                    .accessibilityIdentifier("host.incoming-connections")
                    Spacer()
                }
                .padding(.leading, 34)
            }
        }
    }

    private var pausedPermissionsDisclosure: some View {
        DisclosureGroup(isExpanded: $showsPausedPermissions) {
            HostSetupView(mode: .full)
                .padding(.top, 14)
        } label: {
            Text(l10n("View permissions for this Mac"))
                .fontWeight(.medium)
                .foregroundStyle(.secondary)
        }
    }

    private var readyPermissionsCard: some View {
        DeskCard {
            VStack(alignment: .leading, spacing: 14) {
                hostReadiness
                Divider()
                DisclosureGroup(isExpanded: $showsReadyPermissions) {
                    HostSetupView(mode: .full)
                        .padding(.top, 14)
                } label: {
                    Text(l10n("Permissions"))
                        .fontWeight(.medium)
                }
            }
        }
    }

    private var hostReadiness: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: access.snapshot?.readyForControl == true && hostRunning ? "checkmark.shield" : "shield.lefthalf.filled")
                    .font(.system(size: 23, weight: .light))
                    .foregroundStyle(access.snapshot?.readyForControl == true && hostRunning ? Color.green : DeskStyle.accent).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(l10n(!hostRunning ? "Host service is unavailable" : access.snapshot?.summary ?? "Checking this Mac’s access…"))
                        .fontWeight(.semibold)
                    Text(l10n(!hostRunning ? "Reconnect the service to receive connections."
                         : access.snapshot?.readyForControl == true ? "Ready for remote control"
                         : access.snapshot?.screenRecording == true ? "Others can see your screen. Enable Accessibility & input to let them control it."
                         : "Start with Screen Recording below. You can enable remote control separately."))
                        .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { capabilityBadges }
                VStack(alignment: .leading, spacing: 6) { capabilityBadges }
            }
        }
    }

    @ViewBuilder
    private var capabilityBadges: some View {
        ForEach(access.supportedPermissions) { permission in
            let allowed = core.connected && access.snapshot?.granted(permission) == true
            let unknown = !core.connected || access.snapshot == nil
            let title = permission == .screenRecording ? "Screen" : "Control"
            let state = unknown ? "Unknown" : allowed ? "Allowed" : "Off"
            StatusBadge(title: l10n("%@: %@", l10n(title), l10n(state)), color: allowed ? .green : .secondary,
                        icon: allowed ? "checkmark.circle.fill" : "circle.fill")
        }
        if isBasicHostEdition {
            StatusBadge(title: l10n("Mode: View-only"), color: DeskStyle.accent, icon: "eye")
        }
    }

    private func externalHostStatusCard(_ peer: PeerHostOverview, appName: String) -> some View {
        DeskCard {
            VStack(alignment: .leading, spacing: 14) {
                Text(l10n("Managed by %@", appName)).font(DeskStyle.sectionTitle)
                externalHostPermissions(peer.status?.permissionState)
                if let status = peer.status {
                    Divider()
                    HStack(spacing: 18) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(l10n("Device ID")).font(DeskStyle.detail).foregroundStyle(.secondary)
                            Text(status.deviceID).font(.system(size: 15, weight: .medium, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        if let port = status.listeningPort {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(l10n("UDP port")).font(DeskStyle.detail).foregroundStyle(.secondary)
                                Text(String(port)).font(.system(size: 15, weight: .medium, design: .monospaced))
                            }
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(l10n("Active sessions")).font(DeskStyle.detail).foregroundStyle(.secondary)
                            Text(String(status.activeSessionCount)).font(.system(size: 15, weight: .medium).monospacedDigit())
                        }
                        Spacer()
                    }
                }
                HStack(spacing: 10) {
                    Button(l10n("Open %@", appName)) {
                        core.openPeerHostApp(peer)
                    }
                    .buttonStyle(.borderedProminent)
                    Button(l10n("Check again")) {
                        Task { await core.refreshPeerLocalHosts() }
                    }
                    Spacer()
                }
            }
        }
    }

    private func externalHostPermissions(_ grants: HostPermissionState?) -> some View {
        let snapshot = grants.map(HostPermissionSnapshot.init)
        return ForEach(HostPermission.allCases) { permission in
            HStack {
                Text(l10n(permission.title)).fontWeight(.medium)
                Spacer()
                if let snapshot {
                    let allowed = snapshot.granted(permission)
                    StatusBadge(title: l10n(allowed ? "Allowed" : "Needs access"),
                                color: allowed ? .green : .orange,
                                icon: allowed ? "checkmark.circle.fill" : "circle.fill")
                } else {
                    StatusBadge(title: l10n("Unknown"))
                }
            }
        }
    }

    private var storeCompanionCard: some View {
        DeskCard {
            VStack(alignment: .leading, spacing: 12) {
                if let standalone = core.trustedStandaloneHost {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "menubar.rectangle")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(DeskStyle.accent)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(l10n("ScreenSwoop Host is installed")).fontWeight(.semibold)
                            Text(l10n(standalone.app.isRunning
                                      ? "Enable incoming connections in ScreenSwoop Host. Sharing switches automatically after the last viewer disconnects."
                                      : "Start ScreenSwoop Host in the background to manage remote control here."))
                                .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 10)
                        if let host = core.managedHost {
                            Button(l10n("Use ScreenSwoop Host")) {
                                Task { await core.controlHost(.setIncoming(true), pid: host.id) }
                            }.disabled(core.managingHost)
                        } else if !standalone.app.isRunning {
                            Button(l10n("Start ScreenSwoop Host")) {
                                core.startBackgroundHost(standalone)
                            }.disabled(core.managingHost)
                        } else {
                            Button(l10n("Check again")) {
                                Task { await core.refreshPeerLocalHosts() }
                            }
                        }
                    }
                    if let error = core.managementError {
                        Label(l10n.message(error), systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    }
                    if let grants = standalone.status?.permissionState, !grants.readyForRemoteControl {
                        externalHostPermissions(grants)
                    }
                } else {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(DeskStyle.accent)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(l10n("Built-in basic screen sharing (View-only)")).fontWeight(.semibold)
                            Text(l10n("Mac App Store builds include view-only screen sharing with optional audio and clipboard sync. You can still control any full-featured remote Mac with adaptive Retina displays from Connect. For full incoming remote control on this Mac, use the standalone ScreenSwoop Host app."))
                                .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 10)
                        Button(l10n("Learn More…")) {
                            NSWorkspace.shared.open(core.profile.hostHelpURL)
                        }
                        .buttonStyle(.link)
                        .font(DeskStyle.detail)
                    }
                }
            }
        }
    }

    private var hostIdentity: some View {
        DeskCard {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text(l10n("Connect to this Mac")).font(DeskStyle.sectionTitle)
                    Spacer()
                    if hostReady {
                        StatusBadge(
                            title: l10n(isBasicHostEdition ? "Ready for view-only sharing" : "Ready for remote control"),
                            color: .green,
                            icon: "checkmark.circle.fill"
                        )
                    } else {
                        StatusBadge(title: l10n(core.status?.hostStatusTitle ?? "Host stopped"),
                                    color: hostRunning && !hostingPaused ? .green : .secondary)
                    }
                }
                HStack {
                    Text(l10n("Allow incoming connections")).accessibilityHidden(true)
                    Spacer(minLength: 16)
                    Toggle(l10n("Allow incoming connections"), isOn: Binding(
                        get: { core.connected && core.status?.hostPreferences?.incomingEnabled == true },
                        set: { core.setIncomingEnabled($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("host.incoming-connections")
                }
                .disabled(!core.connected || core.status?.hostPreferences == nil || core.savingHostPreference)
                if let error = core.hostPreferenceError {
                    Label(l10n.message(error), systemImage: "exclamationmark.circle")
                        .font(DeskStyle.detail).foregroundStyle(.orange)
                }
                if core.connected, let snapshot = access.snapshot, !snapshot.screenRecording {
                    Label(l10n("Allow Screen Recording above so remote devices can see your screen."), systemImage: "info.circle")
                        .font(DeskStyle.detail).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                HStack(alignment: .top, spacing: 18) {
                    credential(l10n("Device ID"), value: core.status?.id ?? "", kind: .deviceID)
                    if core.status?.hostPreferences?.passwordMode != .permanent {
                        Rectangle().fill(DeskStyle.border).frame(width: 1, height: 60)
                        credential(l10n("Temporary password"), value: core.status?.temporaryPassword ?? "", kind: .password)
                    }
                }
                Text(l10n("Share these only with someone you trust. They’ll enter them in Connect on their device."))
                    .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if core.status?.approveMode == "click" {
                    Label(l10n("This Mac uses manual approval, which isn’t available yet. Enable password access in Security Settings."), systemImage: "exclamationmark.circle")
                        .font(DeskStyle.detail).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func credential(_ title: String, value: String, kind: Credential) -> some View {
        let isPassword = kind == .password
        let hidden = isPassword && (!showsPassword || !core.connected)
        let displayed = !core.connected || value.isEmpty ? "—" : hidden ? "••••••" : value
        let copyTitle = l10n(copied == kind ? "Copied" : isPassword ? "Copy Temporary Password" : "Copy Device ID")
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if isPassword {
                    let revealTitle = l10n(showsPassword ? "Hide password" : "Show password")
                    Button { showsPassword.toggle() } label: { Image(systemName: showsPassword ? "eye.slash" : "eye") }
                        .help(revealTitle).accessibilityLabel(revealTitle)
                        .disabled(value.isEmpty || !core.connected)
                }
                Button {
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string); copied = kind
                } label: { Image(systemName: copied == kind ? "checkmark" : "doc.on.doc") }
                .help(copyTitle).accessibilityLabel(copyTitle)
                .disabled(value.isEmpty || !core.connected)
            }.buttonStyle(.borderless)
            Text(displayed).font(.system(size: 23, weight: .medium, design: .monospaced))
                .textSelection(.enabled).lineLimit(1).minimumScaleFactor(0.6)
                .accessibilityLabel(hidden && !value.isEmpty ? l10n("Hidden password") : displayed)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var accessOptionsCard: some View {
        DeskCard {
            VStack(alignment: .leading, spacing: 16) {
                Text(l10n("Access options")).font(DeskStyle.sectionTitle)

                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .center, spacing: 12) {
                        Image(systemName: "key.horizontal").font(.system(size: 17)).foregroundStyle(.secondary)
                            .frame(width: 24)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(l10n("Unattended access")).fontWeight(.medium)
                            Text(l10n(core.status?.permanentPasswordSet == true
                                      ? "A permanent connection password is set."
                                      : "Set a permanent password to connect to your own Macs anytime."))
                                .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Button(l10n(showsPasswordEditor
                                    ? "Cancel"
                                    : core.status?.permanentPasswordSet == true ? "Change" : "Set Password")) {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                showsPasswordEditor.toggle()
                                if !showsPasswordEditor {
                                    newPermanentPassword = ""
                                } else {
                                    permanentPasswordSaved = false
                                }
                            }
                        }
                        .disabled(!core.connected)
                    }

                    if showsPasswordEditor {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                ConnectionPasswordField(
                                    prompt: l10n("New permanent password"),
                                    text: $newPermanentPassword,
                                    contentType: .newPassword,
                                    onSubmit: savePermanentPassword
                                )
                                .disabled(savingPermanentPassword)
                                Button(l10n("Save"), action: savePermanentPassword)
                                    .buttonStyle(.borderedProminent)
                                    .disabled(newPermanentPassword.isEmpty || !core.connected || savingPermanentPassword)
                                if savingPermanentPassword { ProgressView().controlSize(.small) }
                            }
                            HStack {
                                Text(l10n("Separate from your macOS login password."))
                                    .font(DeskStyle.detail).foregroundStyle(.secondary)
                                Spacer()
                                Button(l10n("Security Settings…")) {
                                    settingsTab = .security
                                    openSettings()
                                }
                                .buttonStyle(.link)
                                .font(DeskStyle.detail)
                            }
                        }
                        .padding(.leading, 36)
                    } else if permanentPasswordSaved {
                        Label(l10n("Permanent password saved"), systemImage: "checkmark.circle.fill")
                            .font(DeskStyle.detail).foregroundStyle(.green)
                            .padding(.leading, 36)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 12) {
                        Image(systemName: "network").font(.system(size: 17)).foregroundStyle(.secondary)
                            .frame(width: 24)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(l10n("Direct IP Access")).fontWeight(.medium)
                            Text(core.directAccessEnabled == true
                                 ? l10n("Accepts direct connections over your local network or VPN (UDP %@).", effectiveDirectAccessPort)
                                 : l10n("Allow connections by IP address over your local network or VPN."))
                                .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 12)
                        Toggle(l10n("Direct IP Access"), isOn: Binding(
                            get: { core.directAccessEnabled == true },
                            set: { core.setDirectAccessEnabled($0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .disabled(!core.connected || core.directAccessEnabled == nil || core.savingDirectAccess)
                    }
                    if let error = core.directAccessError {
                        Label(l10n.message(error), systemImage: "exclamationmark.circle")
                            .font(DeskStyle.detail).foregroundStyle(.orange)
                            .padding(.leading, 36)
                    }
                    HStack {
                        Spacer()
                        Button(l10n("Network Settings…")) {
                            settingsTab = .network
                            openSettings()
                        }
                        .buttonStyle(.link)
                        .font(DeskStyle.detail)
                    }
                }
            }
        }
    }

    private func savePermanentPassword() {
        guard !newPermanentPassword.isEmpty, core.connected, !savingPermanentPassword else { return }
        savingPermanentPassword = true
        permanentPasswordSaved = false
        core.setPermanentPassword(newPermanentPassword) { success in
            savingPermanentPassword = false
            guard success else { return }
            newPermanentPassword = ""
            permanentPasswordSaved = true
            withAnimation(.easeInOut(duration: 0.16)) {
                showsPasswordEditor = false
            }
        }
    }
}

private struct SavedHostEditor: View {
    let host: SavedHost?
    @EnvironmentObject private var hosts: SavedHosts
    @Environment(\.dismiss) private var dismiss
    @Environment(\.l10n) private var l10n
    @State private var name = ""
    @State private var peerID = ""
    @State private var relay = false
    @State private var favorite = false
    @FocusState private var focused: Bool
    private var duplicate: Bool { host == nil && hosts.host(for: peerID) != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 12) {
                Image(systemName: "desktopcomputer").font(.system(size: 26, weight: .light)).foregroundStyle(DeskStyle.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n(host == nil ? "Keep a Mac close." : "Edit saved Mac")).font(.title2.weight(.semibold))
                    Text(l10n("Give the Mac a name you’ll recognize.")).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(l10n("Name")).fontWeight(.medium)
                    TextField(l10n("e.g. Studio Mac mini"), text: $name).focused($focused)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(l10n("Device ID / IP address")).fontWeight(.medium)
                    TextField(l10n("Device ID / IP address"), text: $peerID, prompt: Text(l10n("Enter an ID or address")))
                        .disabled(host != nil).monospacedDigit()
                    if duplicate {
                        Text(l10n("This ID or address is already saved. Edit the existing Mac from its options menu."))
                            .font(DeskStyle.detail).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Toggle(l10n("Add to Favorites"), isOn: $favorite)
                Toggle(l10n("Always use a relay for device IDs"), isOn: $relay)
            }
            .textFieldStyle(.roundedBorder).controlSize(.large).toggleStyle(.checkbox)
            Text(l10n("Select “Remember this Mac” when connecting to save its password in your keychain."))
                .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Button(l10n("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(l10n(host == nil ? "Add Mac" : "Save Changes")) {
                    hosts.save(id: peerID, name: name, forceRelay: relay, favorite: favorite); dismiss()
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(SavedHosts.normalize(peerID).isEmpty || duplicate)
            }
        }
        .padding(28).frame(width: 410).font(DeskStyle.body).tint(DeskStyle.accent)
        .onAppear {
            name = host?.name ?? ""; peerID = host?.id ?? ""; relay = host?.forceRelay ?? false; favorite = host?.favorite ?? false; focused = true
        }
    }
}

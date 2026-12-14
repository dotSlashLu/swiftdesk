import SwiftUI

@main
struct SwiftDeskMobileApp: App {
    var body: some Scene {
        WindowGroup { MobileRootView() }
    }
}

private struct MobileRootView: View {
    @StateObject private var session = MobileSession()
    @StateObject private var prefs = MobilePreferences()
    @AppStorage("mobile.lastAddress") private var savedAddress = ""
    @AppStorage("mobile.clientID") private var clientID = ""
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focus: Field?
    @State private var address = ""
    @State private var password = ""
    @State private var code = ""
    @State private var showPassword = false
    @State private var forceRelay = false
    @State private var activeAddress = ""
    @State private var activeForceRelay = false
    @State private var showSettings = false
    @State private var searchQuery = ""
    @State private var favoritesOnly = false
    @State private var renamingHost: MobileSavedHost?
    @State private var renameDraft = ""

    private enum Field { case address, password, verification }

    private var targetKind: MobileTargetKind {
        MobileTargetKind.classify(address)
    }

    private var filteredHosts: [MobileSavedHost] {
        prefs.matchingHosts(query: searchQuery, favoritesOnly: favoritesOnly)
    }

    var body: some View {
        Group {
            if session.showsDesktop {
                RemoteDesktopSurface(session: session, prefs: prefs)
                    .ignoresSafeArea()
                    .statusBarHidden(true)
            } else {
                connectScreen
            }
        }
        .sheet(isPresented: $showSettings) {
            MobileSettingsView(prefs: prefs)
        }
        .alert("Rename Mac", isPresented: Binding(
            get: { renamingHost != nil },
            set: { if !$0 { renamingHost = nil } }
        )) {
            TextField("Display name", text: $renameDraft)
            Button("Save") {
                if let host = renamingHost {
                    prefs.rename(host, to: renameDraft)
                }
                renamingHost = nil
            }
            Button("Cancel", role: .cancel) { renamingHost = nil }
        } message: {
            if let host = renamingHost {
                Text("Give \(host.subtitleAddress) a memorable label.")
            }
        }
        .onAppear {
            if address.isEmpty {
                address = !savedAddress.isEmpty ? savedAddress : (prefs.hosts.first?.id ?? "")
            }
            if let existing = prefs.host(for: address) {
                forceRelay = existing.forceRelay
            }
            if clientID.isEmpty { clientID = UUID().uuidString }
        }
        .onChange(of: prefs.lanDiscoveryEnabled, initial: true) { _, enabled in
            session.setLANDiscovery(enabled)
        }
        .onChange(of: session.phase) { _, phase in
            if phase == .awaitingFrame {
                let target = activeAddress.isEmpty ? address : activeAddress
                savedAddress = MobileTargetKind.normalize(target)
                prefs.recordConnection(address: target, hostname: session.name, forceRelay: activeForceRelay)
                password = ""
                code = ""
                focus = nil
            } else if phase == .verification {
                code = ""
                focus = .verification
            }
        }
        .onChange(of: session.name) { _, newName in
            if session.showsDesktop, !newName.isEmpty, !activeAddress.isEmpty {
                prefs.recordConnection(address: activeAddress, hostname: newName, forceRelay: activeForceRelay)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                session.handleDidEnterBackground()
            case .active:
                session.handleDidBecomeActive()
            case .inactive:
                break
            @unknown default:
                break
            }
        }
        .preferredColorScheme(.dark)
        .tint(MobileTheme.accent)
    }

    private var connectScreen: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width > 820
            ZStack {
                ambientBackground
                ScrollView {
                    VStack(alignment: .leading, spacing: wide ? 28 : 22) {
                        topHeader
                        if wide {
                            HStack(alignment: .top, spacing: 26) {
                                connectCard
                                    .frame(width: min(430, geometry.size.width * 0.44))
                                savedHostsPanel
                                    .frame(maxWidth: .infinity)
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 22) {
                                connectCard
                                savedHostsPanel
                            }
                            .frame(maxWidth: 560)
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .padding(.horizontal, wide ? 40 : 20)
                    .padding(.top, wide ? 28 : 16)
                    .padding(.bottom, 36)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .preferredColorScheme(.dark)
        .tint(MobileTheme.accent)
    }

    private var ambientBackground: some View {
        ZStack {
            LinearGradient(colors: [MobileTheme.bgTop, MobileTheme.bgBottom],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(
                colors: [MobileTheme.accentStrong.opacity(0.22), .clear],
                center: .topLeading,
                startRadius: 20,
                endRadius: 520
            )
            RadialGradient(
                colors: [Color(red: 0.14, green: 0.52, blue: 0.72).opacity(0.14), .clear],
                center: .bottomTrailing,
                startRadius: 30,
                endRadius: 460
            )
        }
        .ignoresSafeArea()
    }

    private var topHeader: some View {
        HStack(spacing: 14) {
            HStack(spacing: 12) {
                Image("BrandMark")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 38, height: 38)
                    .shadow(color: MobileTheme.accentStrong.opacity(0.32), radius: 10, y: 4)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("SwiftDesk")
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Text("Your Macs, connected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 8)

            Button {
                showSettings = true
            } label: {
                HStack(spacing: 7) {
                    Circle()
                        .fill(prefs.server.isSelfHostedActive ? Color.green : MobileTheme.accent)
                        .frame(width: 7, height: 7)
                    Text(prefs.server.badgeSummary)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Image(systemName: "gearshape.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(MobileTheme.cardElevated, in: Capsule())
                .overlay(Capsule().strokeBorder(MobileTheme.cardBorder))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("connection.settings")
        }
    }

    private var connectCard: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Connect to a Mac")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .accessibilityAddTraits(.isHeader)
                Text("Enter your Mac’s IP address, hostname, Tailscale name, or SwiftDesk Device ID.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if session.phase == .verification || session.phase == .authenticating {
                verificationForm
            } else {
                addressForm
            }

            if case let .failed(message) = session.phase {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.subheadline)
                            .padding(.top, 1)
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if shouldSuggestForceRelay(for: message) {
                        Divider().overlay(Color.orange.opacity(0.22))
                        VStack(alignment: .leading, spacing: 8) {
                            Text("If a direct connection fails, try your configured relay.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Button {
                                forceRelay = true
                                connect()
                            } label: {
                                Label("Retry with Force Relay", systemImage: "arrow.triangle.2.circlepath")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(MobileTheme.accent)
                            .controlSize(.small)
                            .disabled(!canConnect)
                            .accessibilityIdentifier("connection.retryForceRelay")
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.orange.opacity(0.28)))
                .accessibilityIdentifier("connection.error")
            }
        }
        .padding(24)
        .background(MobileTheme.cardFill, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(MobileTheme.cardBorder)
        }
    }

    private var addressForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Mac ID or Address")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    targetBadge
                }
                HStack(spacing: 8) {
                    Image(systemName: targetKind == .peerID ? "number" : "network")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    TextField("123 456 789 or mac-mini.local", text: $address)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())
                        .focused($focus, equals: .address)
                        .submitLabel(.next)
                        .onSubmit { focus = .password }
                        .accessibilityIdentifier("connection.address")
                        .disabled(session.phase == .connecting)
                    if !address.isEmpty && session.phase != .connecting {
                        Button {
                            address = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 50)
                .background(MobileTheme.fieldFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(focus == .address ? MobileTheme.accent.opacity(0.75) : MobileTheme.cardBorder)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Connection Password")
                    .font(.subheadline.weight(.semibold))
                HStack(spacing: 8) {
                    Image(systemName: "key.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Group {
                        if showPassword {
                            TextField("Password shown on your Mac", text: $password)
                        } else {
                            SecureField("Password shown on your Mac", text: $password)
                        }
                    }
                    .textContentType(.password)
                    .keyboardType(.asciiCapable)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .password)
                    .submitLabel(.go)
                    .onSubmit(connect)
                    .accessibilityIdentifier("connection.password")
                    .disabled(session.phase == .connecting)
                    Button {
                        showPassword.toggle()
                    } label: {
                        Image(systemName: showPassword ? "eye.slash" : "eye")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 50)
                .background(MobileTheme.fieldFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(focus == .password ? MobileTheme.accent.opacity(0.75) : MobileTheme.cardBorder)
                }
            }

            if targetKind == .peerID {
                Toggle(isOn: $forceRelay) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Force Relay")
                            .font(.subheadline.weight(.medium))
                        Text("Use your relay even when the Mac is on the local network.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(session.phase == .connecting)
            }

            if session.phase == .connecting {
                HStack(spacing: 12) {
                    ProgressView()
                        .tint(.white)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(targetKind == .peerID ? "Connecting via \(prefs.server.badgeSummary)…" : "Connecting directly…")
                            .font(.subheadline.weight(.medium))
                        Text(MobileTargetKind.formattedDisplayID(address))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Cancel") { session.close() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                .padding(14)
                .background(MobileTheme.cardElevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else {
                Button(action: connect) {
                    HStack(spacing: 8) {
                        Image(systemName: "bolt.horizontal.fill")
                            .font(.subheadline.weight(.semibold))
                        Text("Connect")
                            .font(.body.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(
                        LinearGradient(
                            colors: canConnect
                                ? [MobileTheme.accent, MobileTheme.accentStrong]
                                : [Color.white.opacity(0.14), Color.white.opacity(0.10)],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                    .shadow(color: canConnect ? MobileTheme.accentStrong.opacity(0.35) : .clear, radius: 12, y: 5)
                }
                .buttonStyle(.plain)
                .disabled(!canConnect)
                .accessibilityIdentifier("connection.connect")
            }

            Button {
                showSettings = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption)
                        .foregroundStyle(MobileTheme.accent)
                    Text(prefs.streamSummary)
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("Configure")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(MobileTheme.accent)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var targetBadge: some View {
        switch targetKind {
        case .empty:
            EmptyView()
        case .directIP:
            Label("Direct IP", systemImage: "wifi")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.cyan)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.cyan.opacity(0.14), in: Capsule())
        case .peerID:
            Label(prefs.server.isSelfHostedActive ? "Self-Hosted Relay" : "Device ID",
                  systemImage: "lock.shield.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(MobileTheme.accent)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(MobileTheme.accent.opacity(0.16), in: Capsule())
        }
    }

    private var verificationForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Two-Factor Verification Code")
                    .font(.subheadline.weight(.semibold))
                TextField("6-digit code", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .font(.title3.monospaced())
                    .focused($focus, equals: .verification)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 50)
                    .background(MobileTheme.fieldFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(MobileTheme.cardBorder))
            }
            if let message = session.verificationError {
                Text(message).font(.footnote).foregroundStyle(.orange)
            }
            if session.phase == .authenticating {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Verifying…").font(.subheadline)
                }
            } else {
                Button {
                    session.verify(code)
                } label: {
                    Text("Verify")
                        .fontWeight(.semibold)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(MobileTheme.accentStrong, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(code.utf8.count != 6)
            }
            Button("Cancel") { session.close() }
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var savedHostsPanel: some View {
        VStack(alignment: .leading, spacing: 16) {
            if prefs.lanDiscoveryEnabled && !session.discoveredHosts.isEmpty {
                Text("Local Network").font(.headline)
                ForEach(session.discoveredHosts) { host in
                    Button {
                        if address != host.deviceID { password = "" }
                        address = host.deviceID
                        forceRelay = false
                        if password.isEmpty { focus = .password } else { connect() }
                    } label: {
                        HStack {
                            Image(systemName: "desktopcomputer")
                            VStack(alignment: .leading) {
                                Text(host.name).lineLimit(1)
                                Text(host.deviceID).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "arrow.up.right")
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(session.phase == .connecting)
                }
                Divider()
            }
            HStack(spacing: 10) {
                Text("Saved Macs")
                    .font(.headline.weight(.semibold))
                if !prefs.hosts.isEmpty {
                    Text("\(prefs.hosts.count)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.08), in: Capsule())
                }
                Spacer()
                if prefs.hosts.contains(where: \.favorite) {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) { favoritesOnly.toggle() }
                    } label: {
                        Label("Favorites", systemImage: favoritesOnly ? "star.fill" : "star")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(favoritesOnly ? .yellow : .secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(favoritesOnly ? Color.yellow.opacity(0.16) : Color.white.opacity(0.06), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            if prefs.hosts.count >= 4 {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Search Macs…", text: $searchQuery)
                        .font(.subheadline)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                .padding(.horizontal, 12)
                .frame(height: 38)
                .background(MobileTheme.fieldFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(MobileTheme.cardBorder))
            }

            if filteredHosts.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: "desktopcomputer")
                            .font(.title3)
                            .foregroundStyle(MobileTheme.accent)
                        Text(prefs.hosts.isEmpty ? "Your recent Macs appear here" : "No matching Macs")
                            .font(.subheadline.weight(.semibold))
                    }
                    Text("Connect over LAN, Tailscale, or Direct IP using native QUIC and hardware HEVC — end-to-end encrypted with Ed25519 device identities.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        guidePill(icon: "bolt.horizontal.fill", text: "Native QUIC + HEVC")
                        guidePill(icon: "arrow.up.left.and.arrow.down.right", text: "Fit to iPad")
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(MobileTheme.cardFill, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(MobileTheme.cardBorder))
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(filteredHosts) { host in
                        savedHostRow(host)
                    }
                }
            }
        }
    }

    private func guidePill(icon: String, text: String) -> some View {
        Label(text, systemImage: icon)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.05), in: Capsule())
    }

    private func savedHostRow(_ host: MobileSavedHost) -> some View {
        let isSelected = MobileTargetKind.normalize(address).caseInsensitiveCompare(host.id) == .orderedSame
        return Button {
            address = host.id
            forceRelay = host.forceRelay
            focus = .password
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(isSelected ? MobileTheme.accentStrong.opacity(0.28) : Color.white.opacity(0.07))
                        .frame(width: 44, height: 44)
                    Image(systemName: host.kind == .peerID ? "laptopcomputer" : "macmini")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(isSelected ? MobileTheme.accent : .white.opacity(0.85))
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(host.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if host.favorite {
                            Image(systemName: "star.fill")
                                .font(.caption2)
                                .foregroundStyle(.yellow)
                        }
                    }
                    HStack(spacing: 8) {
                        Text(host.subtitleAddress)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text(host.kind == .peerID ? (host.forceRelay ? "Relay" : "ID") : "Direct IP")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(host.kind == .peerID ? MobileTheme.accent : .cyan)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background((host.kind == .peerID ? MobileTheme.accent : Color.cyan).opacity(0.14), in: Capsule())
                    }
                }

                Spacer(minLength: 8)

                if let last = host.lastConnected {
                    Text(last, style: .relative)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background(isSelected ? MobileTheme.cardElevated : MobileTheme.cardFill,
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(isSelected ? MobileTheme.accent.opacity(0.55) : MobileTheme.cardBorder)
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                prefs.toggleFavorite(host)
            } label: {
                Label(host.favorite ? "Remove Favorite" : "Favorite", systemImage: host.favorite ? "star.slash" : "star")
            }
            Button {
                renameDraft = host.name
                renamingHost = host
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            if host.kind == .peerID {
                Button {
                    prefs.toggleForceRelay(host)
                } label: {
                    Label(host.forceRelay ? "Allow Direct QUIC" : "Always Use Relay", systemImage: "arrow.triangle.branch")
                }
            }
            Divider()
            Button(role: .destructive) {
                prefs.remove(host)
            } label: {
                Label("Remove", systemImage: "trash")
            }
        }
    }

    private var canConnect: Bool {
        !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !password.isEmpty
            && session.phase != .connecting
    }

    private func shouldSuggestForceRelay(for message: String) -> Bool {
        guard targetKind == .peerID, !forceRelay else { return false }
        let lower = message.lowercased()
        let nonTransportMarkers = [
            "password", "offline", "does not exist", "key mismatch", "license",
            "screen recording", "verification", "denied", "rejected",
        ]
        if nonTransportMarkers.contains(where: { lower.contains($0) }) {
            return false
        }
        return lower.contains("closed the connection")
            || lower.contains("timed out")
            || lower.contains("stopped responding")
            || lower.contains("handshake")
            || lower.contains("couldn’t reach")
            || lower.contains("couldn't reach")
    }

    private func connect() {
        guard canConnect else { return }
        focus = nil
        activeAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        activeForceRelay = targetKind == .peerID ? forceRelay : false
        session.connect(
            address: activeAddress,
            password: password,
            clientID: clientID,
            server: prefs.server,
            forceRelay: activeForceRelay,
            fps: prefs.effectiveFPS,
            quality: prefs.imageQuality,
            audioEnabled: prefs.defaultAudioEnabled
        )
    }
}

import AppKit
import SwiftUI

/// Deterministic rendering of our own views. Never requests privacy access or starts a core.
@MainActor
enum SettingsSnapshot {
    static func save(to path: String) {
        let arguments = CommandLine.arguments
        let core = CoreClient.shared
        core.isPreview = true
        let ready = arguments.contains("--snapshot-ready")
        let viewOnly = arguments.contains("--snapshot-view-only")
        let paused = arguments.contains("--snapshot-paused")
        core.usePreviewStatus(
            incomingEnabled: !paused,
            permanentPasswordSet: ready,
            directAccessEnabled: ready
        )
        let access = HostAccess(core: core, defaults: nil)
        access.usePreview(HostPermissionSnapshot(
            screenRecording: ready || viewOnly, accessibility: ready, inputControl: ready,
            helperInstalled: ready,
            keyboard: LoginHelperPermission(helperAvailable: ready, ready: false, canRequest: ready, message: nil)
        ))
        if ready { access.expanded = .loginHelper }
        else if viewOnly { access.expanded = .accessibility }
        let hosts = SavedHosts(preview: arguments.contains("--snapshot-empty") ? [] : [
            SavedHost(id: "160634991", name: "Studio Mac mini", hostname: "Studio", favorite: true,
                      lastConnected: Date().addingTimeInterval(-600)),
            SavedHost(id: "286759104", name: "Office MacBook Pro", favorite: true, forceRelay: true,
                      lastConnected: Date().addingTimeInterval(-86400)),
            SavedHost(id: "510922873", name: "Living room iMac", lastConnected: Date().addingTimeInterval(-259200)),
        ])
        core.usePreviewLog([
            "15:40:12.104  → session.start peer=160634991 relay=false",
            "15:40:13.287  ← event session.connected",
            "15:40:13.301  ← event session.displays",
            "15:40:13.486  video frame 6016x3384",
            "15:40:14.220  → session.viewport 3008x1692",
            "15:40:15.908  video frame 3008x1692",
        ])
        let isWelcome = arguments.contains("--screenshot-welcome")
        let workspace = arguments.contains("--screenshot-home") || arguments.contains("--screenshot-host") || isWelcome
        let width: CGFloat = workspace ? (arguments.contains("--snapshot-compact") ? 800 : 1040) : 860
        let height: CGFloat = workspace ? (arguments.contains("--snapshot-compact") ? 560 : 900) : 640
        let content = Group {
            if isWelcome {
                WelcomeView { _ in }
            } else if workspace {
                SnapshotWorkspace(isHost: arguments.contains("--screenshot-host"))
            } else {
                SettingsView(
                    previewTab: arguments.contains("--screenshot-general") ? .general
                        : arguments.contains("--screenshot-log") ? .log
                        : arguments.contains("--screenshot-permissions") ? .permissions : .network,
                    previewNetwork: NetworkSettings(rendezvous: "hbbs.example.com", relay: "hbbr.example.com")
                )
            }
        }
        .environmentObject(core).environmentObject(access).environmentObject(hosts)
        .tint(DeskStyle.accent)
        .environment(\.colorScheme, arguments.contains("--snapshot-dark") ? .dark : .light)
        .appLocalized()
        let hosting = NSHostingView(rootView: content)
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "SwiftDesk Preview"
        window.appearance = NSAppearance(named: arguments.contains("--snapshot-dark") ? .darkAqua : .aqua)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        hosting.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil) }
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            do { try data.write(to: URL(fileURLWithPath: path)) }
            catch { fputs("Could not write preview: \(error)\n", stderr) }
        }
    }
}

private struct SnapshotWorkspace: View {
    @State var page: HomePage
    @State private var peerID = ""
    @State private var password = ""
    @State private var relay = false
    @State private var remember = true

    init(isHost: Bool) { _page = State(initialValue: isHost ? .host : .connect) }

    var body: some View {
        HomeView(page: $page, waitingForSession: false, peerID: $peerID, password: $password,
                 forceRelay: $relay, rememberHost: $remember, connect: {})
    }
}

import AppKit
import SwiftUI

@main
struct SwiftDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var core = CoreClient.shared
    @StateObject private var hosts = CommandLine.arguments.contains(where: { $0.hasPrefix("--screenshot-") })
        ? SavedHosts(preview: []) : SavedHosts()
    @StateObject private var access = HostAccess(core: .shared,
        defaults: CommandLine.arguments.contains(where: { $0.hasPrefix("--screenshot-") }) ? nil : .standard)

    init() {
        if CommandLine.arguments.contains(where: { $0.hasPrefix("--screenshot-") }) {
            CoreClient.shared.isPreview = true
            CoreClient.shared.usePreviewStatus()
        }
    }

    var body: some Scene {
        Window("SwiftDesk", id: "main") {
            ContentView()
                .environmentObject(core)
                .environmentObject(hosts)
                .environmentObject(access)
                .tint(DeskStyle.accent)
                .background(MainWindowBridge(appDelegate: appDelegate))
                .appLocalized()
        }
        .defaultSize(width: 1040, height: 760)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))

        MenuBarExtra {
            MenuBarContent(core: core, access: access, appDelegate: appDelegate)
                .appLocalized()
        } label: {
            AppIcons.menuBarIcon.accessibilityLabel("SwiftDesk")
        }

        Settings {
            SettingsView()
                .environmentObject(core)
                .environmentObject(access)
                .tint(DeskStyle.accent)
                .appLocalized()
        }
    }
}

enum AppIcons {
    private static let resources = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module

    static let brandMark = resources.image(forResource: "BrandMark")
    static let applicationIcon = resources.image(forResource: "AppIcon")
    static let menuBarIcon: Image = {
        guard let icon = resources.image(forResource: "MenuBarIcon") else {
            return Image(systemName: "display")
        }
        icon.isTemplate = true
        return Image(nsImage: icon)
    }()
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    fileprivate let mainWindowDelegate = MainWindowDelegate()
    fileprivate var openMainWindow: OpenWindowAction?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if Bundle.main.bundleURL.pathExtension != "app",
           let icon = AppIcons.applicationIcon {
            NSApp.applicationIconImage = icon
        }
        guard CommandLine.arguments.contains(where: { $0.hasPrefix("--screenshot-") }) else {
            WindowMover.shared.start()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            let arguments = CommandLine.arguments
            let outputIndex = arguments.firstIndex(of: "--snapshot-output")
            let path = outputIndex.flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
                ?? FileManager.default.currentDirectoryPath + "/build/settings-window.png"
            SettingsSnapshot.save(to: path)
            NSApplication.shared.terminate(nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // AppKit counts miniaturized windows as visible in this callback.
        guard !flag || mainWindowDelegate.window?.isMiniaturized == true,
              let openMainWindow else { return true }
        showMainWindow(using: openMainWindow)
        return false
    }

    func showMainWindow(using openWindow: OpenWindowAction) {
        if let window = mainWindowDelegate.window, window.isMiniaturized {
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: "main")
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        CoreClient.shared.shutdownCore()
    }
}

private struct MenuBarContent: View {
    @ObservedObject var core: CoreClient
    @ObservedObject var access: HostAccess
    let appDelegate: AppDelegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.l10n) private var l10n
    @AppStorage("homePage") private var homePage = HomePage.connect

    var body: some View {
        if core.hasRemoteSession {
            Button(l10n("Show Remote Session")) { showMainWindow() }
        } else {
            Button(l10n("Connect to a Mac…")) {
                homePage = .connect
                showMainWindow()
            }
            Button(l10n("This Mac…")) {
                homePage = .host
                showMainWindow()
            }
        }
        Divider()
        if let status = core.status {
            Text(l10n("ID %@", status.id))
            Text(l10n(status.hostRunning ? "Host running" : "Host stopped"))
            if let snapshot = access.snapshot {
                Text(l10n(snapshot.summary))
            }
        } else {
            Text(l10n(core.connected ? "Core connected" : "Core offline"))
        }
        if core.hasRemoteSession {
            Button(l10n("Disconnect")) { core.closeSession() }
        }
        Divider()
        Button(l10n("Quit SwiftDesk")) {
            core.shutdownCore()
            NSApplication.shared.terminate(nil)
        }
    }

    private func showMainWindow() {
        appDelegate.showMainWindow(using: openWindow)
    }
}

private struct MainWindowBridge: NSViewRepresentable {
    let appDelegate: AppDelegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.l10n) private var l10n

    func makeNSView(context: Context) -> WindowObserver {
        let view = WindowObserver()
        view.appDelegate = appDelegate
        return view
    }

    func updateNSView(_ view: WindowObserver, context: Context) {
        appDelegate.openMainWindow = openWindow
        appDelegate.mainWindowDelegate.l10n = l10n
    }

    final class WindowObserver: NSView {
        weak var appDelegate: AppDelegate?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Wait for SwiftUI to finish installing its window delegate.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window else { return }
                appDelegate?.mainWindowDelegate.attach(to: window)
            }
        }
    }
}

private final class MainWindowDelegate: NSObject {
    var l10n = Localization(.system)
    private(set) weak var window: NSWindow?
    private weak var swiftUIDelegate: NSWindowDelegate?

    @MainActor
    func attach(to window: NSWindow) {
        guard window.delegate !== self else { return }
        if self.window?.delegate === self {
            self.window?.delegate = swiftUIDelegate
        }
        self.window = window
        swiftUIDelegate = window.delegate
        window.delegate = self
    }

    // Preserve SwiftUI's handling of window events outside the close flow.
    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || swiftUIDelegate?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        if swiftUIDelegate?.responds(to: selector) == true { return swiftUIDelegate }
        return super.forwardingTarget(for: selector)
    }
}

extension MainWindowDelegate: NSWindowDelegate {
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let core = CoreClient.shared
        guard core.hasRemoteSession else {
            return swiftUIDelegate?.windowShouldClose?(sender) ?? true
        }
        guard sender.attachedSheet == nil else { return false }

        let alert = NSAlert()
        alert.messageText = l10n("Close the remote session window?")
        alert.informativeText = l10n("Minimize to keep the session open. You can restore the window from the Dock or menu bar.")
        alert.addButton(withTitle: l10n("Minimize"))
        alert.addButton(withTitle: l10n("Disconnect & Close")).hasDestructiveAction = true
        alert.addButton(withTitle: l10n("Cancel")).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: sender) { [weak sender] response in
            guard let sender else { return }
            switch response {
            case .alertFirstButtonReturn:
                sender.miniaturize(nil)
            case .alertSecondButtonReturn:
                // The dismissing sheet can still block performClose.
                sender.close()
            default:
                break
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        let core = CoreClient.shared
        if core.hasRemoteSession { core.closeSession() }
        swiftUIDelegate?.windowWillClose?(notification)
    }
}

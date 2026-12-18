import AppKit
import ScreenSwoopCommon
import SwiftDeskHostIntegration
import SwiftUI

@MainActor
public final class WindowChromeState: ObservableObject {
    @Published private(set) var isFullScreen = false
    @Published var isImmersive = false {
        didSet {
            guard oldValue != isImmersive else { return }
            applyChrome()
        }
    }

    weak var window: NSWindow? {
        didSet {
            titlebarVisibilityObserver = nil
            syncFullScreenState()
            applyChrome()
        }
    }

    private var titlebarVisibilityObserver: NSKeyValueObservation?
    private var isUpdatingTitlebar = false

    func syncFullScreenState() {
        let fullScreen = window?.styleMask.contains(.fullScreen) == true
        if isFullScreen != fullScreen {
            isFullScreen = fullScreen
        }
    }

    func willEnterFullScreen() {
        isFullScreen = true
        // Let AppKit manage its own auto-hidden full-screen titlebar container.
        if let window {
            setTitlebarContainerHidden(false, on: window)
        }
    }

    func didEnterFullScreen() {
        isFullScreen = true
        applyChrome()
    }

    func willExitFullScreen() {
        isFullScreen = false
    }

    func didExitFullScreen() {
        isFullScreen = false
        applyChrome()
    }

    func toggleFullScreen() {
        window?.toggleFullScreen(nil)
    }

    func closeWindow() {
        window?.performClose(nil)
    }

    func minimize() {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        window.miniaturize(nil)
    }

    func applyChrome() {
        applyChromeNow()
        // SwiftUI's toolbar bridge can apply its own window updates on subsequent ticks.
        DispatchQueue.main.async { [weak self] in
            self?.applyChromeNow()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.applyChromeNow()
        }
    }

    private func applyChromeNow() {
        guard let window else { return }
        let fullScreen = window.styleMask.contains(.fullScreen)
        if isImmersive {
            if !fullScreen {
                window.styleMask.insert(.fullSizeContentView)
            }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.backgroundColor = .black
            window.toolbar?.isVisible = false
        } else {
            window.titlebarAppearsTransparent = false
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .automatic
            window.backgroundColor = .windowBackgroundColor
            window.toolbar?.isVisible = true
        }
        // In windowed immersive mode, hide the titlebar container so clicks on the
        // remote Mac's top-left Apple/app menu never hit local traffic lights or drag.
        // In full screen, macOS moves the titlebar off-screen into its auto-hide strip.
        let hideWindowedTitlebar = isImmersive && !fullScreen
        setTitlebarContainerHidden(hideWindowedTitlebar, on: window)
        if fullScreen {
            NSApp.presentationOptions = isImmersive
                ? [.fullScreen, .autoHideMenuBar, .autoHideToolbar]
                : [.fullScreen, .autoHideMenuBar]
        }
    }

    private func setTitlebarContainerHidden(_ hidden: Bool, on window: NSWindow) {
        titlebarVisibilityObserver = nil
        isUpdatingTitlebar = true
        defer { isUpdatingTitlebar = false }
        if let containerView = titlebarContainerView(for: window) {
            containerView.isHidden = hidden
            if hidden {
                titlebarVisibilityObserver = containerView.observe(\.isHidden, options: [.new]) { [weak self, weak window] view, change in
                    guard change.newValue == false else { return }
                    Task { @MainActor [weak self, weak window, weak view] in
                        guard let self, let window, let view,
                              !self.isUpdatingTitlebar,
                              self.isImmersive,
                              !window.styleMask.contains(.fullScreen) else { return }
                        self.isUpdatingTitlebar = true
                        view.isHidden = true
                        self.isUpdatingTitlebar = false
                    }
                }
            }
        }
        for type: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(type)?.isHidden = hidden
        }
    }

    private func titlebarContainerView(for window: NSWindow) -> NSView? {
        var current = window.standardWindowButton(.closeButton)?.superview
        while let view = current {
            if view === window.contentView?.superview || view === window.contentView {
                break
            }
            if String(describing: type(of: view)).contains("TitlebarContainer") {
                return view
            }
            current = view.superview
        }
        if let candidate = window.standardWindowButton(.closeButton)?.superview?.superview,
           candidate !== window.contentView?.superview,
           candidate !== window.contentView,
           String(describing: type(of: candidate)).contains("Titlebar") {
            return candidate
        }
        return nil
    }
}

public struct ScreenSwoopMainScenes: Scene {
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system
    @ObservedObject private var core: CoreClient
    @ObservedObject private var windowChrome: WindowChromeState
    @ObservedObject private var hosts: SavedHosts
    @ObservedObject private var access: HostAccess
    private let appDelegate: ScreenSwoopAppDelegate

    public init(
        appDelegate: ScreenSwoopAppDelegate,
        core: CoreClient,
        windowChrome: WindowChromeState,
        hosts: SavedHosts,
        access: HostAccess
    ) {
        self.appDelegate = appDelegate
        self.core = core
        self.windowChrome = windowChrome
        self.hosts = hosts
        self.access = access
    }

    public var body: some Scene {
        let name = Localization(language)("ScreenSwoop")
        Window(name, id: "main") {
            ContentView()
                .environmentObject(core)
                .environmentObject(hosts)
                .environmentObject(access)
                .environmentObject(windowChrome)
                .tint(DeskStyle.accent)
                .background(MainWindowBridge(appDelegate: appDelegate, windowChrome: windowChrome))
                .appLocalized()
        }
        .defaultSize(width: 1040, height: 760)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))

        MenuBarExtra {
            MenuBarContent(core: core, access: access, appDelegate: appDelegate)
                .appLocalized()
        } label: {
            AppIcons.menuBarIcon.accessibilityLabel(name)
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

@MainActor
public final class ScreenSwoopAppState: ObservableObject {
    public let core: CoreClient
    public let windowChrome: WindowChromeState
    public let hosts: SavedHosts
    public let access: HostAccess

    public init() {
        let isScreenshot = CommandLine.arguments.contains(where: { $0.hasPrefix("--screenshot-") })
        if isScreenshot {
            CoreClient.shared.isPreview = true
            CoreClient.shared.usePreviewStatus()
        }
        self.core = CoreClient.shared
        self.windowChrome = WindowChromeState()
        self.hosts = isScreenshot ? SavedHosts(preview: []) : SavedHosts()
        self.access = HostAccess(core: .shared, defaults: isScreenshot ? nil : .standard)
    }
}

public final class ScreenSwoopAppDelegate: NSObject, NSApplicationDelegate {
    public static var onLaunchHook: (@MainActor () -> Void)?

    fileprivate let mainWindowDelegate = MainWindowDelegate()
    fileprivate var openMainWindow: OpenWindowAction?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        if Bundle.main.bundleURL.pathExtension != "app",
           let icon = AppIcons.applicationIcon {
            NSApp.applicationIconImage = icon
        }
        guard CommandLine.arguments.contains(where: { $0.hasPrefix("--screenshot-") }) else {
            Task { @MainActor in
                Self.onLaunchHook?()
            }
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

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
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

    private var terminating = false

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if !terminating {
            terminating = true
            Task { @MainActor in
                await CoreClient.shared.shutdownCore()
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }
}

private struct MenuBarContent: View {
    @ObservedObject var core: CoreClient
    @ObservedObject var access: HostAccess
    let appDelegate: ScreenSwoopAppDelegate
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
            Button(l10n("Share This Mac…")) {
                homePage = .host
                showMainWindow()
            }
        }
        Divider()
        if core.profile.product.isSandboxed, let companion = core.trustedStandaloneHost, !companion.app.isRunning {
            Button(l10n("Start ScreenSwoop Host")) { core.startBackgroundHost(companion) }
                .disabled(core.managingHost)
        }
        if core.profile.product.isSandboxed, let peer = core.activeExternalFullHost, let status = peer.status {
            Text(l10n("ID %@", status.deviceID))
            Text(l10n(ExternalHostSharing(status).title))
        } else if let host = core.managedHost, !core.basicHostingActive {
            Text(l10n("ID %@", host.status.deviceID))
            Text(l10n(host.statusTitle))
        } else if core.isTransferringHosting {
            Text(l10n("Switching to ScreenSwoop Host…"))
        } else if let status = core.status {
            Text(l10n("ID %@", status.id))
            Text(l10n(status.hostStatusTitle))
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
        Button(l10n("Quit ScreenSwoop")) {
            NSApplication.shared.terminate(nil)
        }
    }

    private func showMainWindow() {
        appDelegate.showMainWindow(using: openWindow)
    }
}

private struct MainWindowBridge: NSViewRepresentable {
    let appDelegate: ScreenSwoopAppDelegate
    let windowChrome: WindowChromeState
    @Environment(\.openWindow) private var openWindow
    @Environment(\.l10n) private var l10n

    func makeNSView(context: Context) -> WindowObserver {
        let view = WindowObserver()
        view.appDelegate = appDelegate
        view.windowChrome = windowChrome
        return view
    }

    func updateNSView(_ view: WindowObserver, context: Context) {
        appDelegate.openMainWindow = openWindow
        appDelegate.mainWindowDelegate.l10n = l10n
        appDelegate.mainWindowDelegate.windowChrome = windowChrome
        view.windowChrome = windowChrome
    }

    final class WindowObserver: NSView {
        weak var appDelegate: ScreenSwoopAppDelegate?
        weak var windowChrome: WindowChromeState?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Wait for SwiftUI to finish installing its window delegate.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window else { return }
                appDelegate?.mainWindowDelegate.windowChrome = windowChrome
                appDelegate?.mainWindowDelegate.attach(to: window)
                windowChrome?.window = window
            }
        }
    }
}

private final class MainWindowDelegate: NSObject {
    var l10n = Localization(.system)
    weak var windowChrome: WindowChromeState?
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
        windowChrome?.window = window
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
    func window(
        _ window: NSWindow,
        willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions {
        if windowChrome?.isImmersive == true || CoreClient.shared.hasRemoteSession {
            return [.fullScreen, .autoHideMenuBar, .autoHideToolbar]
        }
        return swiftUIDelegate?.window?(window, willUseFullScreenPresentationOptions: proposedOptions) ?? proposedOptions
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        MainActor.assumeIsolated { windowChrome?.willEnterFullScreen() }
        swiftUIDelegate?.windowWillEnterFullScreen?(notification)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        MainActor.assumeIsolated { windowChrome?.didEnterFullScreen() }
        swiftUIDelegate?.windowDidEnterFullScreen?(notification)
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        MainActor.assumeIsolated { windowChrome?.willExitFullScreen() }
        swiftUIDelegate?.windowWillExitFullScreen?(notification)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        MainActor.assumeIsolated { windowChrome?.didExitFullScreen() }
        swiftUIDelegate?.windowDidExitFullScreen?(notification)
    }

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

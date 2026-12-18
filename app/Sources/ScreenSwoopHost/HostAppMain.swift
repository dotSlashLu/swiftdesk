// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import AppKit
import Combine
import Foundation
import ScreenSwoopCommon
import ServiceManagement
import SwiftDeskCore
import SwiftDeskHostCore
import SwiftDeskHostFull
import SwiftDeskHostIntegration
import SwiftUI

/// Standalone macOS Full Host menu bar application (Developer ID + Notarization).
/// Runs independently of ScreenSwoop Store/Direct with its own process, permissions, identity,
/// and settings, sharing the exact same `SwiftDeskHostFull` implementation as Direct.
@main
struct ScreenSwoopHostApp: App {
    @NSApplicationDelegateAdaptor(HostAppDelegate.self) private var appDelegate
    @StateObject private var hostController: HostServiceController
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system

    init() {
        let profile = AppDistributionProfile(
            product: .standaloneHost,
            appDisplayName: "ScreenSwoop Host",
            identityRelativePath: "ScreenSwoopHost/device-identity.key",
            logRelativePath: "ScreenSwoopHost/screenswoop-host.log",
            keychainService: "xyz.pan1c.remote.host.connection",
            makeHostRuntime: { FullHostRuntime() },
            relaunchApp: Self.relaunchBundle
        )
        AppDistribution.configure(profile)

        let controller = HostServiceController(
            profile: profile,
            fileHandlersBuilder: { allowFiles, allowKeyboard in
                FileTransferHandlers(
                    allowed: { allowFiles() },
                    receive: { urls in
                        guard !urls.isEmpty else { return false }
                        let items = urls.map { url -> NSPasteboardItem in
                            let item = NSPasteboardItem()
                            item.setString(url.absoluteString, forType: .fileURL)
                            return item
                        }
                        NSPasteboard.general.clearContents()
                        return NSPasteboard.general.writeObjects(items)
                    },
                    copiedFiles: {
                        guard allowKeyboard() else { return Task { [] } }
                        let before = NSPasteboard.general.changeCount
                        return Task { @MainActor in
                            for _ in 0..<15 {
                                try? await Task.sleep(for: .milliseconds(50))
                                guard !Task.isCancelled else { return [] }
                                if NSPasteboard.general.changeCount != before {
                                    let opts: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
                                    if let urls = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: opts) as? [URL] {
                                        return urls.filter(\.isFileURL)
                                    }
                                    break
                                }
                            }
                            return []
                        }
                    }
                )
            },
            standaloneLoginItemEnabled: { SMAppService.mainApp.status == .enabled },
            setStandaloneLoginItemEnabled: Self.setLoginItemEnabled,
            quitStandaloneHost: HostAppDelegate.quitFromControl
        )
        _hostController = StateObject(wrappedValue: controller)
        HostAppDelegate.sharedController = controller
    }

    var body: some Scene {
        let title = Localization(language)("ScreenSwoop Host")

        MenuBarExtra(isInserted: .constant(hostController.showsHostMenu)) {
            HostMenuBarPopoverView(controller: hostController, appDelegate: appDelegate)
                .appLocalized()
                .tint(DeskStyle.accent)
        } label: {
            AppIcons.menuBarIcon.accessibilityLabel(title)
        }
        .menuBarExtraStyle(.window)
        .onChange(of: title) { _, title in appDelegate.updateSettingsTitle(title) }
    }

    @MainActor
    private static func setLoginItemEnabled(_ enabled: Bool) -> Bool {
        let service = SMAppService.mainApp
        if enabled && service.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            return true
        }
        let registered = service.status == .enabled || service.status == .requiresApproval
        guard enabled != registered else { return true }
        do {
            if enabled { try service.register() } else { try service.unregister() }
            return true
        } catch {
            return false
        }
    }

    @MainActor
    private static func relaunchBundle() -> Bool {
        let appURL = Bundle.main.bundleURL
        guard appURL.pathExtension == "app" else { return false }
        let background = HostAppDelegate.sharedController?.managingStore != nil ||
            CommandLine.arguments.contains("--background")
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.standardInput = FileHandle.nullDevice
        relaunch.standardOutput = FileHandle.nullDevice
        relaunch.standardError = FileHandle.nullDevice
        relaunch.arguments = ["-c", """
            for attempt in 1 2 3 4 5 6 7 8 9 10; do
                if ! kill -0 "$1" 2>/dev/null; then
                    if [ "$3" = background ]; then
                        exec /usr/bin/open -gn "$2" --args --background
                    fi
                    exec /usr/bin/open -n "$2"
                fi
                sleep 0.5
            done
            """, "screenswoop-host-reopen", String(ProcessInfo.processInfo.processIdentifier),
            appURL.path, background ? "background" : "normal"]
        do {
            try relaunch.run()
            HostAppDelegate.quitFromControl()
            return true
        } catch {
            return false
        }
    }
}

@MainActor
final class HostAppDelegate: NSObject, NSApplicationDelegate {
    static weak var sharedController: HostServiceController?
    private var settingsWindow: NSWindowController?
    private var managementObservation: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if Bundle.main.bundleURL.pathExtension != "app",
           let icon = AppIcons.applicationIcon {
            NSApp.applicationIconImage = icon
        }
        guard let controller = Self.sharedController else { return }
        managementObservation = controller.$managingStore.sink { [weak self] store in
            guard store != nil else { return }
            Task { @MainActor [weak self] in
                guard Self.sharedController?.managingStore != nil else { return }
                self?.settingsWindow?.close()
                self?.settingsWindow = nil
            }
        }
        controller.startLifecycle()
        if !CommandLine.arguments.contains("--background") {
            Task { @MainActor [weak self] in
                await controller.waitForTransition()
                guard controller.managingStore == nil else { return }
                self?.openConfigurationWindow()
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard Self.sharedController?.showsHostMenu != false || Self.sharedController?.managingStore != nil else {
            return false
        }
        if let store = Self.sharedController?.managingStore,
           let pid = store.runningPID,
           let app = NSRunningApplication(processIdentifier: pid),
           !app.isTerminated, app.bundleIdentifier == store.bundleIdentifier {
            HostAppDiscovery.openTrustedApp(store) { [weak self] opened in
                guard !opened else { return }
                Task { @MainActor [weak self] in self?.openConfigurationWindow() }
            }
            return false
        }
        openConfigurationWindow()
        return false
    }

    func openConfigurationWindow() {
        guard !terminating, let controller = Self.sharedController else { return }
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 680),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: HostSettingsWindowView(controller: controller)
                .appLocalized()
                .tint(DeskStyle.accent))
            window.contentMinSize = NSSize(width: 560, height: 440)
            window.setContentSize(NSSize(width: 640, height: 680))
            let language = UserDefaults.standard.string(forKey: AppLanguage.storageKey).flatMap(AppLanguage.init(rawValue:)) ?? .system
            window.title = Localization(language)("ScreenSwoop Host")
            window.center()
            settingsWindow = NSWindowController(window: window)
        }
        settingsWindow?.showWindow(nil)
        NSApp.activate()
    }

    func updateSettingsTitle(_ title: String) {
        settingsWindow?.window?.title = title
    }

    private var terminating = false
    private static var stoppingFromControl = false
    private static var shutdownComplete = false

    // Calling terminate() from a main-queue callback enters AppKit's nested
    // termination loop, which cannot run the main-actor task needed to reply.
    // Drain first and give AppKit a synchronous answer when we are done.
    static func quitFromControl() {
        guard !stoppingFromControl else { return }
        stoppingFromControl = true
        Task { @MainActor in
            // Allow the IPC reply to leave the socket before closing the server.
            try? await Task.sleep(for: .milliseconds(150))
            await sharedController?.stopLifecycle()
            shutdownComplete = true
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Self.shutdownComplete { return .terminateNow }
        if Self.stoppingFromControl { return .terminateCancel }
        if !terminating {
            terminating = true
            Task { @MainActor in
                await Self.sharedController?.stopLifecycle()
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }
}

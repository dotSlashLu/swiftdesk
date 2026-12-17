// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import AppKit
import Foundation
import ScreenSwoopCommon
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
    @Environment(\.openWindow) private var openWindow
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
            }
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

        Window(title, id: "host-settings") {
            HostSettingsWindowView(controller: hostController)
                .appLocalized()
                .tint(DeskStyle.accent)
        }
        .defaultSize(width: 640, height: 680)
        .windowResizability(.contentMinSize)
        // Capture the scene action before any popover or settings view exists.
        // With Store owning the menu, neither view may have appeared yet.
        .onChange(of: hostController.showsHostMenu, initial: true) { _, _ in
            appDelegate.openSettingsWindow = openWindow
        }
    }

    @MainActor
    private static func relaunchBundle() -> Bool {
        let appURL = Bundle.main.bundleURL
        guard appURL.pathExtension == "app" else { return false }
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.standardInput = FileHandle.nullDevice
        relaunch.standardOutput = FileHandle.nullDevice
        relaunch.standardError = FileHandle.nullDevice
        relaunch.arguments = ["-c", """
            for attempt in 1 2 3 4 5 6 7 8 9 10; do
                if ! kill -0 "$1" 2>/dev/null; then
                    exec /usr/bin/open -n "$2"
                fi
                sleep 0.5
            done
            """, "screenswoop-host-reopen", String(ProcessInfo.processInfo.processIdentifier), appURL.path]
        do {
            try relaunch.run()
            NSApp.terminate(nil)
            return true
        } catch {
            return false
        }
    }
}

@MainActor
final class HostAppDelegate: NSObject, NSApplicationDelegate {
    static weak var sharedController: HostServiceController?
    var openSettingsWindow: OpenWindowAction?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if Bundle.main.bundleURL.pathExtension != "app",
           let icon = AppIcons.applicationIcon {
            NSApp.applicationIconImage = icon
        }
        Self.sharedController?.startLifecycle()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openConfigurationWindow()
        return false
    }

    func openConfigurationWindow() {
        openSettingsWindow?(id: "host-settings")
        NSApp.activate(ignoringOtherApps: true)
    }

    private var terminating = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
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

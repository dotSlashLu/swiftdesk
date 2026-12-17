// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import AppKit
import Foundation
import ScreenSwoopCommon
import SwiftDesk
import SwiftDeskCore
import SwiftDeskHostFull
import SwiftUI

/// Direct distribution entry point (website / GitHub Releases, Developer ID + Notarization).
/// Includes full Client + Full Host (`SwiftDeskHostFull`).
@main
struct ScreenSwoopDirectApp: App {
    @NSApplicationDelegateAdaptor(ScreenSwoopAppDelegate.self) private var appDelegate
    @StateObject private var appState: ScreenSwoopAppState

    init() {
        AppDistribution.configure(AppDistributionProfile(
            product: .direct,
            appDisplayName: "ScreenSwoop",
            identityRelativePath: "ScreenSwoop/device-identity.key",
            logRelativePath: "ScreenSwoop/screenswoop.log",
            keychainService: "xyz.pan1c.remote.connection",
            makeHostRuntime: { FullHostRuntime() },
            relaunchApp: Self.relaunchBundle
        ))
        ScreenSwoopAppDelegate.onLaunchHook = {
            WindowMover.shared.start()
        }
        _appState = StateObject(wrappedValue: ScreenSwoopAppState())
    }

    var body: some Scene {
        ScreenSwoopMainScenes(
            appDelegate: appDelegate,
            core: appState.core,
            windowChrome: appState.windowChrome,
            hosts: appState.hosts,
            access: appState.access
        )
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
            """, "screenswoop-reopen", String(ProcessInfo.processInfo.processIdentifier), appURL.path]
        do {
            try relaunch.run()
            NSApp.terminate(nil)
            return true
        } catch {
            return false
        }
    }
}

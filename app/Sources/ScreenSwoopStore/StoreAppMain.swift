// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import AppKit
import Foundation
import ScreenSwoopCommon
import SwiftDesk
import SwiftDeskCore
import SwiftDeskHostBasic
import SwiftUI

/// Mac App Store distribution entry point (App Sandbox, 100% Apple Public APIs).
/// Links ONLY `SwiftDeskClient` + `SwiftDeskHostBasic` + `SwiftDeskHostIntegration`.
/// Compile-time isolated from `SwiftDeskHostFull`.
@main
struct ScreenSwoopStoreApp: App {
    @NSApplicationDelegateAdaptor(ScreenSwoopAppDelegate.self) private var appDelegate
    @StateObject private var appState: ScreenSwoopAppState

    init() {
        AppDistribution.configure(AppDistributionProfile(
            product: .appStore,
            appDisplayName: "ScreenSwoop",
            identityRelativePath: "ScreenSwoop/device-identity.key",
            logRelativePath: "ScreenSwoop/screenswoop.log",
            keychainService: "xyz.pan1c.remote.store.connection",
            makeHostRuntime: { BasicHostRuntime() },
            relaunchApp: nil
        ))
        ScreenSwoopAppDelegate.onLaunchHook = nil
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
}

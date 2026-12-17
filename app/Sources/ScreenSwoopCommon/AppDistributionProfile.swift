// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import AppKit
import Foundation
import SwiftDeskCore
import SwiftDeskHostCore
import SwiftDeskHostIntegration

/// Dependency-injection container describing the active ScreenSwoop distribution build
/// (Direct, Store, or Standalone Host) without scattering `#if STORE` conditionals across UI code.
public final class AppDistributionProfile: @unchecked Sendable {
    public let product: ProductCapabilities
    public let appDisplayName: String
    public let identityRelativePath: String
    public let logRelativePath: String
    public let keychainService: String
    public let appGroupIdentifier: String?
    public let bundleIdentifiers: ScreenSwoopBundleIdentifiers
    public let entitlements: any PurchaseEntitlements
    public let hostHelpURL: URL
    public let makeHostRuntime: @Sendable () -> any HostRuntime
    /// Optional non-sandboxed relaunch action (nil in App Store Sandbox builds so `/bin/sh` is never spawned).
    public let relaunchApp: (@MainActor () -> Bool)?

    public init(
        product: ProductCapabilities,
        appDisplayName: String,
        identityRelativePath: String,
        logRelativePath: String,
        keychainService: String,
        appGroupIdentifier: String? = ScreenSwoopAppGroup.identifier(),
        bundleIdentifiers: ScreenSwoopBundleIdentifiers = .default,
        entitlements: any PurchaseEntitlements = DefaultPurchaseEntitlements.freeAndSelfHosted,
        hostHelpURL: URL = URL(string: "https://github.com/pan1c/swiftdesk#screenswoop-host")!,
        makeHostRuntime: @escaping @Sendable () -> any HostRuntime,
        relaunchApp: (@MainActor () -> Bool)? = nil
    ) {
        self.product = product
        self.appDisplayName = appDisplayName
        self.identityRelativePath = identityRelativePath
        self.logRelativePath = logRelativePath
        self.keychainService = keychainService
        self.appGroupIdentifier = appGroupIdentifier
        self.bundleIdentifiers = bundleIdentifiers
        self.entitlements = entitlements
        self.hostHelpURL = hostHelpURL
        self.makeHostRuntime = makeHostRuntime
        self.relaunchApp = relaunchApp
    }

    /// Team-scoped App Group container URL (`<TeamID>.screenswoop`) shared by Store, Direct, and Standalone Host.
    /// `nil` for ad-hoc builds without the App Group entitlement.
    public var sharedIdentityDirectoryURL: URL? {
        guard let appGroupIdentifier, !appGroupIdentifier.isEmpty else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)
    }

    /// Shared defaults domain for host credentials and network settings. `incomingEnabled` stays per-app.
    public var sharedDefaults: UserDefaults? {
        guard let appGroupIdentifier, !appGroupIdentifier.isEmpty else { return nil }
        return UserDefaults(suiteName: appGroupIdentifier)
    }

    /// Fallback identity location for ad-hoc builds without the App Group entitlement.
    public var fallbackIdentityFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent(identityRelativePath)
    }

    public var logFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs")
            .appendingPathComponent(logRelativePath)
    }

    public var effectiveBundleIdentifier: String {
        Bundle.main.bundleIdentifier
            ?? bundleIdentifiers.bundleID(for: product.channel)
            ?? bundleIdentifiers.direct
    }

    /// Fallback profile used in unit tests and previews when no executable entry point has configured a runtime.
    public static func syntheticFallback(
        channel: DistributionChannel = .direct
    ) -> AppDistributionProfile {
        let product: ProductCapabilities
        switch channel {
        case .direct: product = .direct
        case .appStore: product = .appStore
        case .standaloneHost: product = .standaloneHost
        case .iosAppStore: product = .iosAppStore
        }
        return AppDistributionProfile(
            product: product,
            appDisplayName: channel == .standaloneHost ? "ScreenSwoop Host" : "ScreenSwoop",
            identityRelativePath: channel == .standaloneHost ? "ScreenSwoopHost/device-identity.key" : "ScreenSwoop/device-identity.key",
            logRelativePath: channel == .standaloneHost ? "ScreenSwoopHost/screenswoop-host.log" : "ScreenSwoop/screenswoop.log",
            keychainService: channel == .appStore ? "xyz.pan1c.remote.store.connection" : "xyz.pan1c.remote.connection",
            appGroupIdentifier: nil,
            makeHostRuntime: {
                FrameSourceHostRuntime(
                    frameSource: SyntheticFrameSource(width: 1280, height: 720, scaleFactor: 2.0),
                    edition: product.embeddedHostEdition ?? .synthetic,
                    capabilities: product.embeddedHostEdition == .basic ? .basicDefault : .fullDefault
                )
            }
        )
    }
}

/// Process-wide active distribution profile, configured once by each executable's `@main` entry point.
public enum AppDistribution {
    private static let lock = NSLock()
    private static var _current: AppDistributionProfile = .syntheticFallback(channel: .direct)

    public static var current: AppDistributionProfile {
        lock.withLock { _current }
    }

    public static func configure(_ profile: AppDistributionProfile) {
        lock.withLock { _current = profile }
    }
}

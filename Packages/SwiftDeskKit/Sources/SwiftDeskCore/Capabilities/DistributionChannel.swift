// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import Foundation

/// Identifies the build/distribution channel of the running ScreenSwoop binary.
/// Kept strictly separate from OS permissions, host capabilities, and commercial entitlements.
public enum DistributionChannel: String, Codable, Sendable, Equatable, CaseIterable {
    /// Full macOS client + full host distributed outside the Mac App Store (Developer ID + Notarization).
    case direct
    /// Sandboxed macOS client + public-API basic host distributed via the Mac App Store.
    case appStore
    /// Standalone Developer ID + Notarized macOS full host menu bar application.
    case standaloneHost
    /// iOS / iPadOS client distributed via the App Store.
    case iosAppStore
}

/// Static compile-time / packaging capabilities of a specific ScreenSwoop product build.
public struct ProductCapabilities: Sendable, Equatable {
    public let channel: DistributionChannel
    public let hasClient: Bool
    public let hasEmbeddedHost: Bool
    public let embeddedHostEdition: HostEdition?
    public let isSandboxed: Bool
    /// Whether local system-wide `CGEventTap` shortcut interception may be attempted by the client.
    public let supportsSystemShortcutEventTap: Bool
    /// Whether this app can discover and coordinate with an external Standalone Host app.
    public let supportsStandaloneHostIntegration: Bool
    /// Whether this app can relaunch itself outside the sandbox after privacy grant changes.
    public let supportsProcessRelaunch: Bool

    public init(
        channel: DistributionChannel,
        hasClient: Bool,
        hasEmbeddedHost: Bool,
        embeddedHostEdition: HostEdition?,
        isSandboxed: Bool,
        supportsSystemShortcutEventTap: Bool,
        supportsStandaloneHostIntegration: Bool,
        supportsProcessRelaunch: Bool
    ) {
        self.channel = channel
        self.hasClient = hasClient
        self.hasEmbeddedHost = hasEmbeddedHost
        self.embeddedHostEdition = embeddedHostEdition
        self.isSandboxed = isSandboxed
        self.supportsSystemShortcutEventTap = supportsSystemShortcutEventTap
        self.supportsStandaloneHostIntegration = supportsStandaloneHostIntegration
        self.supportsProcessRelaunch = supportsProcessRelaunch
    }

    public static let direct = ProductCapabilities(
        channel: .direct,
        hasClient: true,
        hasEmbeddedHost: true,
        embeddedHostEdition: .full,
        isSandboxed: false,
        supportsSystemShortcutEventTap: true,
        supportsStandaloneHostIntegration: true,
        supportsProcessRelaunch: true
    )

    public static let appStore = ProductCapabilities(
        channel: .appStore,
        hasClient: true,
        hasEmbeddedHost: true,
        embeddedHostEdition: .basic,
        isSandboxed: true,
        supportsSystemShortcutEventTap: false,
        supportsStandaloneHostIntegration: true,
        supportsProcessRelaunch: false
    )

    public static let standaloneHost = ProductCapabilities(
        channel: .standaloneHost,
        hasClient: false,
        hasEmbeddedHost: true,
        embeddedHostEdition: .full,
        isSandboxed: false,
        supportsSystemShortcutEventTap: false,
        supportsStandaloneHostIntegration: true,
        supportsProcessRelaunch: true
    )

    public static let iosAppStore = ProductCapabilities(
        channel: .iosAppStore,
        hasClient: true,
        hasEmbeddedHost: false,
        embeddedHostEdition: nil,
        isSandboxed: true,
        supportsSystemShortcutEventTap: false,
        supportsStandaloneHostIntegration: false,
        supportsProcessRelaunch: false
    )
}

/// Extension boundary for future commercial entitlements (mobile unlock, optional managed relay).
/// Local direct connections and self-hosted relays never require commercial entitlements.
public protocol PurchaseEntitlements: Sendable {
    var hasMobileClientAccess: Bool { get }
    var hasManagedRelayAccess: Bool { get }
}

/// Default entitlements for open-source / self-hosted builds where all local and self-hosted features are free.
public struct DefaultPurchaseEntitlements: PurchaseEntitlements, Sendable, Equatable {
    public let hasMobileClientAccess: Bool
    public let hasManagedRelayAccess: Bool

    public init(hasMobileClientAccess: Bool = true, hasManagedRelayAccess: Bool = false) {
        self.hasMobileClientAccess = hasMobileClientAccess
        self.hasManagedRelayAccess = hasManagedRelayAccess
    }

    public static let freeAndSelfHosted = DefaultPurchaseEntitlements()
}

/// Extension boundary for resolving relay configurations (self-hosted today, optional managed relay in future).
public protocol RelayServiceProvider: Sendable {
    var isManagedService: Bool { get }
    func resolveRelayConfiguration() -> RelayServerConfiguration?
}

/// Self-hosted relay provider backed directly by user-configured server URL and optional access token.
public struct SelfHostedRelayProvider: RelayServiceProvider, Sendable, Equatable {
    public let serverInput: String
    public let authToken: String

    public var isManagedService: Bool { false }

    public init(serverInput: String, authToken: String = "") {
        self.serverInput = serverInput
        self.authToken = authToken
    }

    public func resolveRelayConfiguration() -> RelayServerConfiguration? {
        RelayServerConfiguration(userInput: serverInput, authToken: authToken)
    }
}

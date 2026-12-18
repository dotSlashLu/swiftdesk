// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

#if os(macOS)
import AppKit
import Foundation
import Security
import SwiftDeskCore

/// Configurable bundle identifiers for coexisting ScreenSwoop macOS applications.
public struct ScreenSwoopBundleIdentifiers: Sendable, Equatable {
    public let direct: String
    public let store: String
    public let standaloneHost: String

    public init(
        direct: String = "xyz.pan1c.remote",
        store: String = "xyz.pan1c.remote.store",
        standaloneHost: String = "xyz.pan1c.remote.host"
    ) {
        self.direct = direct
        self.store = store
        self.standaloneHost = standaloneHost
    }

    public static let `default` = ScreenSwoopBundleIdentifiers()

    public func bundleID(for channel: DistributionChannel) -> String? {
        switch channel {
        case .direct: return direct
        case .appStore: return store
        case .standaloneHost: return standaloneHost
        case .iosAppStore: return nil
        }
    }

    public func channel(for bundleID: String) -> DistributionChannel? {
        if bundleID == standaloneHost { return .standaloneHost }
        if bundleID == direct { return .direct }
        if bundleID == store { return .appStore }
        return nil
    }
}

/// Result of inspecting an application bundle's code signature via public `Security.framework` APIs.
public enum AppSignatureTrust: Sendable, Equatable {
    /// Signature is valid, Bundle ID matches, and Team ID matches the current process's Team ID.
    case verified(teamID: String)
    /// Bundle signature failed verification, Bundle ID mismatched, or Team ID did not match.
    case untrusted(reason: String)

    public var isTrusted: Bool {
        switch self {
        case .verified: return true
        case .untrusted: return false
        }
    }
}

/// Discovered ScreenSwoop companion/peer app on this Mac.
public struct DiscoveredScreenSwoopApp: Sendable, Equatable {
    public let channel: DistributionChannel
    public let bundleIdentifier: String
    public let bundleURL: URL
    public let isRunning: Bool
    public let runningPID: pid_t?
    public let trust: AppSignatureTrust

    public init(
        channel: DistributionChannel,
        bundleIdentifier: String,
        bundleURL: URL,
        isRunning: Bool,
        runningPID: pid_t?,
        trust: AppSignatureTrust
    ) {
        self.channel = channel
        self.bundleIdentifier = bundleIdentifier
        self.bundleURL = bundleURL
        self.isRunning = isRunning
        self.runningPID = runningPID
        self.trust = trust
    }
}

/// Public, App Sandbox-compatible discovery and code-signature verification for ScreenSwoop apps.
public enum HostAppDiscovery {
    /// Returns the Team ID of the currently running app bundle, if signed with a Developer/Distribution Team ID.
    public static func currentProcessTeamID() -> String? {
        signingInfo(for: Bundle.main.bundleURL)?.teamID
    }

    /// Inspects a specific ScreenSwoop channel app (e.g., `.standaloneHost` or `.direct`).
    public static func discover(
        channel: DistributionChannel,
        bundleIDs: ScreenSwoopBundleIdentifiers = .default,
        expectedTeamID: String? = currentProcessTeamID()
    ) -> DiscoveredScreenSwoopApp? {
        guard let targetBundleID = bundleIDs.bundleID(for: channel) else { return nil }
        let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: targetBundleID)
            .filter { !$0.isTerminated }
        let running = runningApps.first
        guard let url = running?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: targetBundleID) else {
            return nil
        }

        let trust = verifyBundle(at: url, expectedBundleID: targetBundleID, expectedTeamID: expectedTeamID)
        return DiscoveredScreenSwoopApp(
            channel: channel,
            bundleIdentifier: targetBundleID,
            bundleURL: url,
            isRunning: running != nil,
            runningPID: running?.processIdentifier,
            trust: trust
        )
    }

    /// Verifies a running process by PID against an expected Bundle ID and Team ID.
    public static func verifyRunningProcess(
        pid: pid_t,
        expectedBundleID: String,
        expectedTeamID: String? = currentProcessTeamID()
    ) -> AppSignatureTrust {
        guard pid > 0,
              let app = NSRunningApplication(processIdentifier: pid),
              !app.isTerminated,
              app.bundleIdentifier == expectedBundleID,
              let bundleURL = app.bundleURL else {
            return .untrusted(reason: "Process does not match expected ScreenSwoop application.")
        }
        return verifyBundle(at: bundleURL, expectedBundleID: expectedBundleID, expectedTeamID: expectedTeamID)
    }

    /// Verifies an app bundle's code signature, Bundle ID, and Team ID using public `SecStaticCode` APIs.
    public static func verifyBundle(
        at bundleURL: URL,
        expectedBundleID: String,
        expectedTeamID: String? = currentProcessTeamID()
    ) -> AppSignatureTrust {
        guard let bundle = Bundle(url: bundleURL), bundle.bundleIdentifier == expectedBundleID else {
            return .untrusted(reason: "Bundle identifier mismatch.")
        }
        guard let info = signingInfo(for: bundleURL), info.isValid else {
            return .untrusted(reason: "Unable to validate code signature.")
        }

        if let signedID = info.identifier, signedID != expectedBundleID {
            return .untrusted(reason: "Signed identifier '\(signedID)' does not match '\(expectedBundleID)'.")
        }

        guard let expectedTeamID, !expectedTeamID.isEmpty, info.teamID == expectedTeamID else {
            return .untrusted(reason: "Missing or mismatched signing team.")
        }
        return .verified(teamID: expectedTeamID)
    }

    /// Opens a verified ScreenSwoop app (e.g., Standalone Host) strictly in response to user action.
    @MainActor
    public static func openTrustedApp(
        _ app: DiscoveredScreenSwoopApp,
        inBackground: Bool = false,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        guard app.trust.isTrusted,
              verifyBundle(at: app.bundleURL, expectedBundleID: app.bundleIdentifier) == app.trust else {
            completion?(false)
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = !inBackground
        if inBackground { config.arguments = ["--background"] }
        NSWorkspace.shared.openApplication(at: app.bundleURL, configuration: config) { runningApp, error in
            completion?(runningApp != nil && error == nil)
        }
    }

    private struct SigningInfo {
        let isValid: Bool
        let identifier: String?
        let teamID: String?
    }

    private static func signingInfo(for url: URL) -> SigningInfo? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
              let code = staticCode else {
            return nil
        }

        let validStatus = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), nil)
        var infoRef: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoRef) == errSecSuccess,
              let dict = infoRef as? [String: Any] else {
            return nil
        }

        let identifier = dict[kSecCodeInfoIdentifier as String] as? String
        let teamID = dict[kSecCodeInfoTeamIdentifier as String] as? String
        return SigningInfo(
            isValid: validStatus == errSecSuccess,
            identifier: identifier,
            teamID: teamID
        )
    }
}
#endif

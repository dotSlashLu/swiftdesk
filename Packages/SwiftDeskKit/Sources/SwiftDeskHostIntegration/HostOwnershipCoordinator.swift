// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

#if os(macOS)
import Darwin
import Foundation
import SwiftDeskCore

/// Held by Direct or Standalone for the lifetime of its full host, including
/// desktop restoration. Never unlink the file: all contenders must lock the same inode.
public final class FullHostLease {
    private let descriptor: Int32

    public init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ScreenSwoop", isDirectory: true)) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("full-host.lock").path
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK, 0o600)
        guard fd >= 0 else {
            if errno == EWOULDBLOCK { throw LeaseError.busy }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        descriptor = fd
    }

    private enum LeaseError: LocalizedError {
        case busy
        var errorDescription: String? { "Another ScreenSwoop host is using this Mac. Stop sharing there first." }
    }

    deinit { close(descriptor) }
}

/// Aggregated view of an installed/running companion ScreenSwoop host on this Mac.
public struct PeerHostOverview: Sendable, Equatable {
    public let app: DiscoveredScreenSwoopApp
    public let status: LocalHostStatusSnapshot?

    public init(app: DiscoveredScreenSwoopApp, status: LocalHostStatusSnapshot?) {
        self.app = app
        self.status = status
    }

    public var isActivelySharing: Bool {
        status?.isSharing == true
    }

    public var listeningPort: UInt16? {
        status?.listeningPort
    }

    public var activeSessionCount: Int {
        status?.activeSessionCount ?? 0
    }
}

/// Ownership decision computed before starting a local host server to prevent UDP port conflicts,
/// duplicate Bonjour broadcasts, duplicate Relay registrations, and display-management collisions.
public enum HostOwnershipDecision: Sendable, Equatable {
    /// Safe to start hosting locally on the requested port.
    case allowLocalHosting
    /// Another trusted ScreenSwoop app is actively hosting on a conflicting resource (same port or active full host).
    case conflict(peer: PeerHostOverview, reason: ConflictReason)

    public enum ConflictReason: Sendable, Equatable {
        /// Another trusted ScreenSwoop app is actively sharing on the same UDP port.
        case portInUse(UInt16)
        /// Another trusted ScreenSwoop host (Full or Store Basic) is actively sharing this Mac's
        /// desktop, even on a different port, so a second host would collide on Bonjour and Relay.
        case fullHostAlreadyActive
    }
}

public enum HostHandoff: Equatable, Sendable {
    case none, waitForAccess, waitForViewer, waitForRelease, releaseBasic, resumeBasic, fullActive
}

/// Coordinates host ownership across ScreenSwoop Direct, Store, and Standalone Host without
/// ever terminating peer processes or silently hijacking active sessions.
public enum HostOwnershipCoordinator {
    /// Discovers installed & running peer ScreenSwoop apps (excluding `currentChannel`) and queries their verified status.
    public static func inspectPeers(
        excluding currentChannel: DistributionChannel,
        bundleIDs: ScreenSwoopBundleIdentifiers = .default,
        expectedTeamID: String? = HostAppDiscovery.currentProcessTeamID()
    ) async -> [PeerHostOverview] {
        guard let expectedTeamID, !expectedTeamID.isEmpty else { return [] }
        let candidates: [DistributionChannel] = [.standaloneHost, .direct, .appStore]
            .filter { $0 != currentChannel }

        var results: [PeerHostOverview] = []
        for channel in candidates {
            guard var app = HostAppDiscovery.discover(
                channel: channel,
                bundleIDs: bundleIDs,
                expectedTeamID: expectedTeamID
            ) else {
                continue
            }

            var status: LocalHostStatusSnapshot?
            if app.isRunning {
                // The sandbox may deny access to the on-disk executable. The
                // socket independently verifies the live peer's audit token,
                // Team ID, code identifier and discovered PID before reading.
                status = await LocalHostStatusClient.queryVerifiedStatus(app: app, team: expectedTeamID)
                if status != nil && !app.trust.isTrusted {
                    app = DiscoveredScreenSwoopApp(
                        channel: channel, bundleIdentifier: app.bundleIdentifier, bundleURL: app.bundleURL,
                        isRunning: true, runningPID: app.runningPID, trust: .verified(teamID: expectedTeamID)
                    )
                }
            }
            results.append(PeerHostOverview(app: app, status: status))
        }
        return results
    }

    /// A Store listener yields to the standalone app only after an explicit
    /// full-host opt-in. Paused, missing and unverified peers cannot request it.
    public static func handoff(
        channel: DistributionChannel, peers: [PeerHostOverview],
        readyForControl: Bool, basicSuspended: Bool
    ) -> HostHandoff {
        let verified = peers.filter { $0.app.trust.isTrusted && $0.app.isRunning }
        switch channel {
        case .appStore:
            guard let full = verified.first(where: { $0.app.channel == .standaloneHost }) else {
                return basicSuspended ? .resumeBasic : .none
            }
            guard let status = full.status, status.edition == .full else {
                return basicSuspended ? .waitForRelease : .none
            }
            if status.isSharing { return .fullActive }
            if status.awaitingStoreRelease == true {
                return basicSuspended ? .waitForRelease : .releaseBasic
            }
            return basicSuspended ? .resumeBasic : .none
        case .standaloneHost:
            guard !verified.contains(where: { $0.app.channel == .direct && $0.isActivelySharing }),
                  let store = verified.first(where: { $0.app.channel == .appStore }),
                  let status = store.status, status.edition == .basic, status.isSharing else { return .none }
            guard readyForControl else { return .waitForAccess }
            return status.activeSessionCount > 0 ? .waitForViewer : .waitForRelease
        default:
            return .none
        }
    }

    /// Evaluates whether `currentChannel` may safely start hosting on `desiredPort` given the observed peer apps.
    /// All signed apps on one Mac share a single Device ID, so any other trusted app that is already
    /// actively sharing is a conflict regardless of port: two hosts would fight over the Relay registration.
    public static func evaluateOwnership(
        for currentChannel: DistributionChannel,
        desiredPort: UInt16,
        peers: [PeerHostOverview]
    ) -> HostOwnershipDecision {
        for peer in peers where peer.app.trust.isTrusted && peer.isActivelySharing {
            if let peerPort = peer.listeningPort, desiredPort != 0, peerPort == desiredPort {
                return .conflict(peer: peer, reason: .portInUse(peerPort))
            }
            return .conflict(peer: peer, reason: .fullHostAlreadyActive)
        }
        return .allowLocalHosting
    }
}
#endif

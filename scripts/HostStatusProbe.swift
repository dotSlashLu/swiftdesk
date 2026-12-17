// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import Foundation
import SwiftDeskCore
@testable import SwiftDeskHostIntegration

/// Signed IPC smoke test. Neither process starts a host or requests capture permissions.
@main
struct StatusProbe {
    static func main() async throws {
        let ids = ScreenSwoopBundleIdentifiers(
            store: "xyz.pan1c.screenswoopchecks.store",
            standaloneHost: "xyz.pan1c.screenswoopchecks.host"
        )
        guard let team = HostAppDiscovery.currentProcessTeamID() else { exit(2) }
        if CommandLine.arguments.count == 1 {
            guard let server = LocalHostStatusServer(bundleIDs: ids, statusProvider: {
                LocalHostStatusSnapshot(
                    bundleIdentifier: ids.standaloneHost, channel: .standaloneHost, edition: .full,
                    isSharing: false, listeningPort: nil, activeSessionCount: 0,
                    bonjourAdvertising: false, relayConfigured: false, deviceID: "status-probe",
                    capabilities: .fullDefault
                )
            }) else { exit(3) }
            try await Task.sleep(for: .seconds(4))
            server.stop()
            return
        }

        guard let pid = Int32(CommandLine.arguments[1]) else { exit(4) }
        let peer = DiscoveredScreenSwoopApp(
            channel: .standaloneHost, bundleIdentifier: ids.standaloneHost,
            bundleURL: Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Host.app"),
            isRunning: true, runningPID: pid, trust: .verified(teamID: team)
        )
        for _ in 0..<20 {
            if let result = await LocalHostStatusClient.queryVerifiedStatus(app: peer, team: team),
               result.pid == pid, result.deviceID == "status-probe" {
                print("Sandboxed client verified signed peer and received status")
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        print("Status verification failed")
        exit(5)
    }
}

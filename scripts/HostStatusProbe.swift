// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import Foundation
import SwiftDeskCore
@testable import SwiftDeskHostIntegration

/// Signed IPC smoke test. Neither process starts a host or requests capture permissions.
@main
struct StatusProbe {
    @MainActor
    static func main() async throws {
        let ids = ScreenSwoopBundleIdentifiers(
            store: "xyz.pan1c.screenswoopchecks.store",
            standaloneHost: "xyz.pan1c.screenswoopchecks.host"
        )
        guard let team = HostAppDiscovery.currentProcessTeamID() else { exit(2) }
        let grants = HostPermissionState(screenRecording: false, accessibility: false, postEvents: false)
        if CommandLine.arguments.count == 1 {
            let session = LocalHostSession(id: UUID(), clientName: "Probe Client", clientDeviceID: "probe-client")
            var commands = [HostControlCommand]()
            guard let control = LocalHostControlServer(bundleIDs: ids, handler: { command in
                commands.append(command)
                return command == .setIncoming(false)
            }) else { exit(6) }
            let hostPID = ProcessInfo.processInfo.processIdentifier
            guard let controlPath = StatusSocket.path(team: team, pid: hostPID, prefix: "c") else { exit(7) }
            let acceptedHostPeer = await Task.detached {
                LocalHostControlClient.exchange(.quit, path: controlPath, pid: hostPID) {
                    StatusSocket.authenticates($0, team: team, bundleIDs: [ids.standaloneHost])
                }
            }.value
            guard !acceptedHostPeer, commands.isEmpty else { exit(8) }
            guard let server = LocalHostStatusServer(bundleIDs: ids, statusProvider: {
                LocalHostStatusSnapshot(
                    bundleIdentifier: ids.standaloneHost, channel: .standaloneHost, edition: .full,
                    isSharing: true, listeningPort: 24800, activeSessionCount: 1,
                    bonjourAdvertising: false, relayConfigured: false, deviceID: "status-probe",
                    capabilities: .fullDefault, permissionState: grants, allowsInput: true,
                    incomingEnabled: true, controlAvailable: true, sessions: [session],
                    launchAtLogin: false, relayConnected: false, hasServiceError: false,
                    isUsingTemporaryPassword: true
                )
            }) else { exit(3) }
            try await Task.sleep(for: .seconds(4))
            control.stop()
            server.stop()
            guard commands == [.setIncoming(false), .disconnectAll] else { exit(9) }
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
               result.pid == pid, result.deviceID == "status-probe", result.isSharing,
               result.permissionState == grants, result.allowsInput == true,
               result.incomingEnabled == true, result.controlAvailable == true,
               result.sessions?.first?.clientDeviceID == "probe-client", result.isUsingTemporaryPassword == true {
                guard await LocalHostControlClient.send(.setIncoming(false), to: peer, bundleIDs: ids),
                      await !LocalHostControlClient.send(.disconnectAll, to: peer, bundleIDs: ids) else { exit(10) }
                print("Sandboxed Store verified signed Host status and exchanged authenticated control commands")
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        print("Status verification failed")
        exit(5)
    }
}

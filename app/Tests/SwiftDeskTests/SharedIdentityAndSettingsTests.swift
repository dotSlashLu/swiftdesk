// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import XCTest
import Darwin
@testable import ScreenSwoopCommon
import SwiftDeskCore
import SwiftDeskClient
@testable import SwiftDesk

@MainActor
final class SharedIdentityAndSettingsTests: XCTestCase {
    private var tempDirectories: [URL] = []
    private var defaultSuites: [String] = []

    override func setUpWithError() throws {
        tempDirectories = []
        defaultSuites = []
    }

    override func tearDownWithError() throws {
        let fm = FileManager.default
        for url in tempDirectories {
            try? fm.removeItem(at: url)
        }
        for suite in defaultSuites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        tempDirectories = []
        defaultSuites = []
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenSwoopSharedTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        tempDirectories.append(url)
        return url
    }

    private func makeDefaults(_ label: String) throws -> UserDefaults {
        let name = "ScreenSwoopTests.\(label).\(UUID().uuidString)"
        defaultSuites.append(name)
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    private func waitUntil(timeout: TimeInterval = 4, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return condition()
    }

    // MARK: - Shared Device Identity

    func testSharedIdentityIsPersistedAndSharedAcrossApps() throws {
        let sharedDirectory = try makeTempDirectory()
        let first = SharedDeviceIdentityStore.loadOrCreate(in: sharedDirectory)
        let second = SharedDeviceIdentityStore.loadOrCreate(in: sharedDirectory)
        XCTAssertEqual(first.deviceID, second.deviceID)

        let identityURL = sharedDirectory.appendingPathComponent(SharedDeviceIdentityStore.identityFileName)
        let attributes = try FileManager.default.attributesOfItem(atPath: identityURL.path)
        XCTAssertEqual(attributes[.size] as? Int, 32)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    func testSharedIdentityRegeneratesAfterCorruptFile() throws {
        let sharedDirectory = try makeTempDirectory()
        let identityURL = sharedDirectory.appendingPathComponent(SharedDeviceIdentityStore.identityFileName)
        try Data("corrupt".utf8).write(to: identityURL)

        let identity = SharedDeviceIdentityStore.loadOrCreate(in: sharedDirectory)
        let reloaded = SharedDeviceIdentityStore.loadOrCreate(in: sharedDirectory)
        XCTAssertEqual(identity.deviceID, reloaded.deviceID)
        XCTAssertEqual(reloaded.deviceID.count, 19) // XXXX-XXXX-XXXX-XXXX
        let attributes = try FileManager.default.attributesOfItem(atPath: identityURL.path)
        XCTAssertEqual(attributes[.size] as? Int, 32)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    func testConcurrentFirstLaunchUsesDirectoryLockWhenFormerLockPathChanges() throws {
        let sharedDirectory = try makeTempDirectory()
        let lockURL = sharedDirectory.appendingPathComponent("device-identity.lock")
        try FileManager.default.createDirectory(at: lockURL, withIntermediateDirectories: true)
        let identityURL = sharedDirectory.appendingPathComponent(SharedDeviceIdentityStore.identityFileName)

        let dirFD = open(sharedDirectory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dirFD >= 0 else { return XCTFail("Opening the shared directory failed") }
        defer { close(dirFD) }
        guard flock(dirFD, LOCK_EX) == 0 else { return XCTFail("Locking the shared directory failed") }

        final class Results: @unchecked Sendable {
            private let lock = NSLock()
            private var ids: [String] = []

            func append(_ id: String) {
                lock.withLock { ids.append(id) }
            }

            var deviceIDs: [String] { lock.withLock { ids } }
        }
        let results = Results()
        let queue = DispatchQueue(label: "screenswoop.identity.race", attributes: .concurrent)
        let countPerGroup = 8
        func startWorkers() -> DispatchGroup {
            let group = DispatchGroup()
            for _ in 0..<countPerGroup {
                queue.async(group: group) {
                    let identity = SharedDeviceIdentityStore.loadOrCreate(in: sharedDirectory)
                    results.append(identity.deviceID)
                }
            }
            return group
        }

        let firstGroup = startWorkers()
        XCTAssertEqual(firstGroup.wait(timeout: .now() + 0.25), .timedOut)
        try FileManager.default.removeItem(at: lockURL)
        let secondGroup = startWorkers()
        XCTAssertEqual(secondGroup.wait(timeout: .now() + 0.25), .timedOut)
        XCTAssertTrue(results.deviceIDs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: identityURL.path))

        XCTAssertEqual(flock(dirFD, LOCK_UN), 0)
        XCTAssertEqual(firstGroup.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(secondGroup.wait(timeout: .now() + 5), .success)
        let ids = results.deviceIDs
        XCTAssertEqual(ids.count, countPerGroup * 2)
        XCTAssertEqual(Set(ids).count, 1)
        let persisted = try DeviceIdentity(rawPrivateKey: Data(contentsOf: identityURL))
        XCTAssertEqual(persisted.deviceID, ids.first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockURL.path))
    }

    func testAppGroupHelpersAndSyntheticProfile() {
        XCTAssertEqual(ScreenSwoopAppGroup.identifier(teamID: "4UWR8W46FC"), "4UWR8W46FC.screenswoop")
        XCTAssertNil(ScreenSwoopAppGroup.identifier(teamID: nil))
        XCTAssertNil(ScreenSwoopAppGroup.identifier(teamID: ""))

        let profile = AppDistributionProfile.syntheticFallback(channel: .appStore)
        XCTAssertNil(profile.appGroupIdentifier)
        XCTAssertNil(profile.sharedIdentityDirectoryURL)
        XCTAssertNil(profile.sharedDefaults)
        XCTAssertTrue(profile.fallbackIdentityFileURL.path.hasSuffix("ScreenSwoop/device-identity.key"))
    }

    // MARK: - Shared Host Settings

    func testSharedHostCredentialsSyncAcrossStoreAndHostWhileIncomingStaysPerApp() async throws {
        let storeDefaults = try makeDefaults("store")
        let hostDefaults = try makeDefaults("host")
        let sharedDefaults = try makeDefaults("shared")
        let storeProfile = AppDistributionProfile.syntheticFallback(channel: .appStore)
        let hostProfile = AppDistributionProfile.syntheticFallback(channel: .standaloneHost)

        let store = HostServiceController(profile: storeProfile, defaults: storeDefaults, sharedDefaults: sharedDefaults)
        store.setPermanentPassword("abcdef")
        store.setPasswordMode(.permanent)
        store.setPermission(.clipboard, enabled: false)
        store.saveNetworkSettings(NetworkSettings(
            relay: "relay.example.com",
            relayToken: "secret-token",
            directAccessEnabled: true,
            directAccessPort: "24801",
            lanDiscoveryEnabled: true
        ), changingFrom: NetworkSettings())
        await store.waitForTransition()

        let host = HostServiceController(profile: hostProfile, defaults: hostDefaults, sharedDefaults: sharedDefaults)
        XCTAssertTrue(host.permanentPasswordSet)
        XCTAssertEqual(host.preferences.passwordMode, .permanent)
        XCTAssertEqual(host.preferences.permissions[IncomingPermission.clipboard.rawValue], false)
        XCTAssertEqual(host.networkSettings.relay, "relay.example.com")
        XCTAssertEqual(host.networkSettings.relayToken, "secret-token")
        XCTAssertEqual(host.networkSettings.directAccessPort, "24801")
        XCTAssertTrue(host.networkSettings.lanDiscoveryEnabled)
        XCTAssertTrue(host.isHostingPaused)

        // Changes made in Host are visible to a newly launched Store controller, and vice versa.
        host.setPermission(.clipboard, enabled: true)
        host.setPermanentPassword("ghijkl")
        await host.waitForTransition()
        let relaunchedStore = HostServiceController(profile: storeProfile, defaults: storeDefaults, sharedDefaults: sharedDefaults)
        XCTAssertTrue(relaunchedStore.permanentPasswordSet)
        XCTAssertEqual(relaunchedStore.preferences.permissions[IncomingPermission.clipboard.rawValue], true)

        // Incoming opt-in stays local to each app so Store ↔ Host handoff never flips another app's toggle.
        store.setIncomingEnabled(true)
        await store.waitForTransition()
        let hostAfterStoreOptIn = HostServiceController(profile: hostProfile, defaults: hostDefaults, sharedDefaults: sharedDefaults)
        XCTAssertTrue(hostAfterStoreOptIn.isHostingPaused)
        XCTAssertEqual(storeDefaults.object(forKey: "native.host.incomingEnabled") as? Bool, true)
        XCTAssertNil(hostDefaults.object(forKey: "native.host.incomingEnabled"))
        let restoredStore = HostServiceController(profile: storeProfile, defaults: storeDefaults, sharedDefaults: sharedDefaults)
        XCTAssertTrue(restoredStore.preferences.incomingEnabled)
    }

    // MARK: - Cross-Process Shared State Application

    func testRunningHostAppliesPermanentPasswordChangedByAnotherApp() async throws {
        let hostDefaults = try makeDefaults("running-host")
        let otherDefaults = try makeDefaults("other-app")
        let shared = try makeDefaults("shared-password")
        let profile = AppDistributionProfile.syntheticFallback(channel: .appStore)

        let host = HostServiceController(profile: profile, defaults: hostDefaults, sharedDefaults: shared)
        host.saveNetworkSettings(NetworkSettings(directAccessPort: "0"), changingFrom: NetworkSettings())
        await host.waitForTransition()
        host.startLifecycle()
        host.setIncomingEnabled(true)
        await host.waitForTransition()
        XCTAssertTrue(host.isRunning)
        let initialPort = try XCTUnwrap(host.boundPort)
        let temporaryPassword = host.temporaryPassword

        let initialClient = SwiftDeskClient(configuration: SwiftDeskClientConfiguration(
            identity: DeviceIdentity(), clientName: "Viewer", password: temporaryPassword
        ))
        _ = try await initialClient.connect(host: "127.0.0.1", port: initialPort)
        await initialClient.disconnect()

        // Another ScreenSwoop app on the same Mac sets a permanent password.
        let other = HostServiceController(profile: profile, defaults: otherDefaults, sharedDefaults: shared)
        other.setPermanentPassword("changed-secret")

        // The running host automatically reloads the shared settings and restarts with the new password.
        for _ in 0..<100 {
            if host.permanentPasswordSet { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(host.permanentPasswordSet)
        await host.waitForTransition()
        for _ in 0..<100 {
            if host.isRunning, host.boundPort != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(host.isRunning)
        let newPort = try XCTUnwrap(host.boundPort)

        // The superseded temporary password is rejected, the new permanent password works.
        let staleClient = SwiftDeskClient(configuration: SwiftDeskClientConfiguration(
            identity: DeviceIdentity(), clientName: "Stale", password: temporaryPassword
        ))
        do {
            _ = try await staleClient.connect(host: "127.0.0.1", port: newPort)
            XCTFail("Running host must reject the superseded password")
            await staleClient.disconnect()
        } catch {
            // Expected authentication rejection.
        }

        let newClient = SwiftDeskClient(configuration: SwiftDeskClientConfiguration(
            identity: DeviceIdentity(), clientName: "Viewer", password: "changed-secret"
        ))
        _ = try await newClient.connect(host: "127.0.0.1", port: newPort)
        await newClient.disconnect()

        await host.stopLifecycle()
    }

    func testNetworkSettingsFormWritesOnlyFieldsChangedFromBaseline() async throws {
        let defaultsA = try makeDefaults("form-a")
        let defaultsB = try makeDefaults("form-b")
        let shared = try makeDefaults("shared-form")
        let profile = AppDistributionProfile.syntheticFallback(channel: .appStore)
        let appA = HostServiceController(profile: profile, defaults: defaultsA, sharedDefaults: shared)
        let appB = HostServiceController(profile: profile, defaults: defaultsB, sharedDefaults: shared)

        let baselineA = appA.networkSettings
        // App B saves Relay, token, and Direct access.
        let baselineB = appB.networkSettings
        var draftB = baselineB
        draftB.relay = "relay.example.com"
        draftB.relayToken = "token-b"
        draftB.directAccessEnabled = false
        appB.saveNetworkSettings(draftB, changingFrom: baselineB)
        await appB.waitForTransition()

        // App A still holds its older baseline and only turns on LAN discovery.
        var draftA = baselineA
        draftA.lanDiscoveryEnabled = true
        appA.saveNetworkSettings(draftA, changingFrom: baselineA)
        await appA.waitForTransition()

        let after = appA.networkSettings
        XCTAssertTrue(after.lanDiscoveryEnabled)
        XCTAssertEqual(after.relay, "relay.example.com")
        XCTAssertEqual(after.relayToken, "token-b")
        XCTAssertFalse(after.directAccessEnabled)
        XCTAssertEqual(shared.dictionary(forKey: "native.network.relayCredentials") as? [String: String],
                       ["server": "relay.example.com", "token": "token-b"])
        XCTAssertEqual(shared.object(forKey: "native.network.directAccessEnabled") as? Bool, false)
        XCTAssertEqual(shared.object(forKey: "native.network.lanDiscovery") as? Bool, true)
    }

    func testDirectAccessToggleWritesOnlyItsOwnField() async throws {
        let defaultsA = try makeDefaults("toggle-a")
        let defaultsB = try makeDefaults("toggle-b")
        let shared = try makeDefaults("shared-toggle")
        let profile = AppDistributionProfile.syntheticFallback(channel: .appStore)
        let appA = HostServiceController(profile: profile, defaults: defaultsA, sharedDefaults: shared)
        let appB = HostServiceController(profile: profile, defaults: defaultsB, sharedDefaults: shared)

        let baselineB = appB.networkSettings
        var draftB = baselineB
        draftB.relay = "relay.example.com"
        draftB.relayToken = "token-b"
        appB.saveNetworkSettings(draftB, changingFrom: baselineB)
        await appB.waitForTransition()

        // App A changes only the Direct toggle without a form round-trip.
        appA.setDirectAccessEnabled(false)
        await appA.waitForTransition()

        XCTAssertFalse(appA.networkSettings.directAccessEnabled)
        XCTAssertEqual(appA.networkSettings.relay, "relay.example.com")
        XCTAssertEqual(appA.networkSettings.relayToken, "token-b")
        XCTAssertEqual(shared.dictionary(forKey: "native.network.relayCredentials") as? [String: String],
                       ["server": "relay.example.com", "token": "token-b"])
    }

    // MARK: - Regressions

    func testRunningHostAppliesRotatedPermanentPassword() async throws {
        let hostDefaults = try makeDefaults("rotate-host")
        let otherDefaults = try makeDefaults("rotate-other")
        let shared = try makeDefaults("shared-rotate-password")
        let profile = AppDistributionProfile.syntheticFallback(channel: .appStore)
        let host = HostServiceController(profile: profile, defaults: hostDefaults, sharedDefaults: shared)
        host.saveNetworkSettings(NetworkSettings(directAccessPort: "0"), changingFrom: NetworkSettings())
        await host.waitForTransition()
        host.startLifecycle()
        host.setIncomingEnabled(true)
        await host.waitForTransition()
        XCTAssertTrue(host.isRunning)

        let other = HostServiceController(profile: profile, defaults: otherDefaults, sharedDefaults: shared)
        other.setPermanentPassword("first-secret")
        let firstReady = await waitUntil { host.permanentPasswordSet && host.isRunning && host.boundPort != nil }
        XCTAssertTrue(firstReady)
        await host.waitForTransition()
        let firstPort = try XCTUnwrap(host.boundPort)

        let firstClient = SwiftDeskClient(configuration: SwiftDeskClientConfiguration(
            identity: DeviceIdentity(), clientName: "Viewer", password: "first-secret"
        ))
        _ = try await firstClient.connect(host: "127.0.0.1", port: firstPort)
        await firstClient.disconnect()
        let firstSessionEnded = await waitUntil { host.activeSessions.isEmpty }
        XCTAssertTrue(firstSessionEnded)

        // Rotate an existing permanent password (both values non-empty).
        other.setPermanentPassword("second-secret")

        var accepted = false
        for _ in 0..<120 {
            guard host.isRunning, let port = host.boundPort else {
                try await Task.sleep(for: .milliseconds(25))
                continue
            }
            let client = SwiftDeskClient(configuration: SwiftDeskClientConfiguration(
                identity: DeviceIdentity(), clientName: "Viewer", password: "second-secret"
            ))
            do {
                _ = try await client.connect(host: "127.0.0.1", port: port)
                accepted = true
                await client.disconnect()
                break
            } catch {
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        XCTAssertTrue(accepted, "Running host must accept the rotated permanent password")
        await host.waitForTransition()

        let oldClient = SwiftDeskClient(configuration: SwiftDeskClientConfiguration(
            identity: DeviceIdentity(), clientName: "Old", password: "first-secret"
        ))
        do {
            _ = try await oldClient.connect(host: "127.0.0.1", port: try XCTUnwrap(host.boundPort))
            XCTFail("Superseded permanent password must be rejected after rotation")
            await oldClient.disconnect()
        } catch {
            // Expected authentication rejection.
        }

        await host.stopLifecycle()
    }

    func testRelayAddressAndTokenSaveAsPairAndDetectConflict() async throws {
        let defaultsA = try makeDefaults("relay-a")
        let defaultsB = try makeDefaults("relay-b")
        let shared = try makeDefaults("shared-relay-pair")
        let profile = AppDistributionProfile.syntheticFallback(channel: .appStore)
        let appA = HostServiceController(profile: profile, defaults: defaultsA, sharedDefaults: shared)

        let initial = appA.networkSettings
        var seed = initial
        seed.relay = "relay0.example.com"
        seed.relayToken = "token0"
        XCTAssertEqual(appA.saveNetworkSettings(seed, changingFrom: initial), .applied)
        await appA.waitForTransition()

        let appB = HostServiceController(profile: profile, defaults: defaultsB, sharedDefaults: shared)
        let baselineA = appA.networkSettings
        let baselineB = appB.networkSettings
        XCTAssertEqual(baselineA.relayToken, "token0")

        // B saves its own Relay server and token pair.
        var draftB = baselineB
        draftB.relay = "relayB.example.com"
        draftB.relayToken = "tokenB"
        XCTAssertEqual(appB.saveNetworkSettings(draftB, changingFrom: baselineB), .applied)
        await appB.waitForTransition()
        XCTAssertEqual(shared.dictionary(forKey: "native.network.relayCredentials") as? [String: String],
                       ["server": "relayB.example.com", "token": "tokenB"])

        // A edits only the server address from its stale baseline: must conflict, not mix A + tokenB.
        var draftA = baselineA
        draftA.relay = "relayA.example.com"
        XCTAssertEqual(appA.saveNetworkSettings(draftA, changingFrom: baselineA), .conflict)
        await appA.waitForTransition()
        XCTAssertEqual(shared.dictionary(forKey: "native.network.relayCredentials") as? [String: String],
                       ["server": "relayB.example.com", "token": "tokenB"])
        XCTAssertEqual(appA.networkSettings.relay, "relayB.example.com")
        XCTAssertEqual(appA.networkSettings.relayToken, "tokenB")

        // After reloading the latest baseline, saving the edited server keeps a consistent pair.
        let freshBaseline = appA.networkSettings
        var retry = freshBaseline
        retry.relay = "relayA.example.com"
        XCTAssertEqual(appA.saveNetworkSettings(retry, changingFrom: freshBaseline), .applied)
        await appA.waitForTransition()
        XCTAssertEqual(shared.dictionary(forKey: "native.network.relayCredentials") as? [String: String],
                       ["server": "relayA.example.com", "token": "tokenB"])
    }

    func testConcurrentRelayEditorsCommitExactlyOnePair() async throws {
        let directory = try makeTempDirectory()
        let suite = "ScreenSwoopTests.concurrent-relay.\(UUID().uuidString)"
        defaultSuites.append(suite)
        let baseline = NetworkSettings()
        let drafts = (0..<8).map { NetworkSettings(relay: "relay-\($0).example.com", relayToken: "token-\($0)") }

        let outcomes = await withTaskGroup(of: (Int, NetworkSettingsSaveOutcome).self) { group in
            for (index, draft) in drafts.enumerated() {
                group.addTask {
                    let store = NetworkSettingsStore(defaults: UserDefaults(suiteName: suite)!, directory: directory)
                    return (index, store.save(draft, changingFrom: baseline))
                }
            }
            var results: [(Int, NetworkSettingsSaveOutcome)] = []
            for await result in group { results.append(result) }
            return results
        }

        let winners = outcomes.filter { $0.1 == .applied }
        XCTAssertEqual(winners.count, 1)
        XCTAssertEqual(outcomes.filter { $0.1 == .conflict }.count, drafts.count - 1)
        let winner = try XCTUnwrap(winners.first)
        let reader = NetworkSettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), directory: directory)
        XCTAssertEqual(reader.read(), drafts[winner.0])
    }

    func testRelayLockFailureDoesNotPartiallySaveForm() throws {
        let defaults = try makeDefaults("unavailable-relay")
        let missing = try makeTempDirectory().appendingPathComponent("missing")
        let store = NetworkSettingsStore(defaults: defaults, directory: missing)
        let draft = NetworkSettings(relay: "relay.example.com", relayToken: "token", directAccessEnabled: false)
        XCTAssertEqual(store.save(draft, changingFrom: NetworkSettings()), .unavailable)
        XCTAssertEqual(store.read(), NetworkSettings())
    }

    func testRelayConflictAppliesRemoteDirectAccessShutdownBeforeNotification() async throws {
        let shared = try makeDefaults("relay-shutdown")
        let profile = AppDistributionProfile.syntheticFallback(channel: .appStore)
        let host = HostServiceController(profile: profile, defaults: try makeDefaults("listener"), sharedDefaults: shared)
        host.saveNetworkSettings(NetworkSettings(directAccessPort: "0"), changingFrom: NetworkSettings())
        host.setIncomingEnabled(true)
        host.startLifecycle()
        await host.waitForTransition()
        XCTAssertTrue(host.isRunning)
        XCTAssertNotNil(host.boundPort)

        let editor = HostServiceController(profile: profile, defaults: try makeDefaults("editor"), sharedDefaults: shared)
        let baseline = host.networkSettings
        var remote = baseline
        remote.relayToken = "remote"
        remote.directAccessEnabled = false
        var stale = baseline
        stale.relayToken = "stale"
        stale.lanDiscoveryEnabled = true

        // Keep both saves in one MainActor turn so the conflict sees the change first.
        XCTAssertEqual(editor.saveNetworkSettings(remote, changingFrom: baseline), .applied)
        XCTAssertEqual(host.saveNetworkSettings(stale, changingFrom: baseline), .conflict)
        XCTAssertEqual(host.networkSettings, remote)
        await host.waitForTransition()
        XCTAssertFalse(host.isRunning)
        XCTAssertNil(host.boundPort)
        await host.stopLifecycle()
    }

    func testSharedHostLeaseExcludesConcurrentHosts() throws {
        let directory = try makeTempDirectory()
        var first: SharedHostLease? = try SharedHostLease(directory: directory)
        XCTAssertNotNil(first)
        XCTAssertThrowsError(try SharedHostLease(directory: directory)) { error in
            let leaseError = error as? SharedHostLease.LeaseError
            XCTAssertEqual(leaseError?.errorDescription,
                           "Another ScreenSwoop host is using this Mac. Stop sharing there first.")
        }
        first = nil
        let second = try SharedHostLease(directory: directory)
        XCTAssertNotNil(second)
    }

    func testSecondHostControllerIsBlockedBySharedLease() async throws {
        let profile = AppDistributionProfile.syntheticFallback(channel: .appStore)
        let defaultsA = try makeDefaults("lease-a")
        let defaultsB = try makeDefaults("lease-b")
        let shared = try makeDefaults("lease-shared")
        let first = HostServiceController(profile: profile, defaults: defaultsA, sharedDefaults: shared)
        let second = HostServiceController(profile: profile, defaults: defaultsB, sharedDefaults: shared)

        first.saveNetworkSettings(NetworkSettings(directAccessPort: "0"), changingFrom: NetworkSettings())
        await first.waitForTransition()
        second.saveNetworkSettings(NetworkSettings(directAccessPort: "0"), changingFrom: NetworkSettings())
        await second.waitForTransition()

        first.startLifecycle()
        first.setIncomingEnabled(true)
        await first.waitForTransition()
        XCTAssertTrue(first.isRunning)

        second.startLifecycle()
        second.setIncomingEnabled(true)
        await second.waitForTransition()
        XCTAssertFalse(second.isRunning)
        XCTAssertNotNil(second.serviceError)

        await second.stopLifecycle()
        await first.stopLifecycle()
    }

    func testCoreClientSyncsNetworkSettingsChangedByAnotherApp() async throws {
        let localDefaults = try makeDefaults("core-local")
        let otherDefaults = try makeDefaults("core-other")
        let profile = AppDistributionProfile.syntheticFallback(channel: .appStore)
        let core = CoreClient(profile: profile, defaults: localDefaults)
        core.connect()

        let saved = expectation(description: "initial network settings saved")
        core.saveNetworkSettings(
            NetworkSettings(directAccessPort: "25000", lanDiscoveryEnabled: true),
            changingFrom: NetworkSettings()
        ) { result in
            if case .failure = result { XCTFail("initial save failed") }
            saved.fulfill()
        }
        await fulfillment(of: [saved], timeout: 5)
        XCTAssertTrue(core.isDiscoveringLocalHosts)
        XCTAssertEqual(core.directAccessPort, "25000")

        // Another app turns off LAN discovery and Direct access and changes the port.
        let other = HostServiceController(profile: profile, defaults: otherDefaults, sharedDefaults: localDefaults)
        let baseline = other.networkSettings
        var draft = baseline
        draft.directAccessEnabled = false
        draft.directAccessPort = "25001"
        draft.lanDiscoveryEnabled = false
        XCTAssertEqual(other.saveNetworkSettings(draft, changingFrom: baseline), .applied)
        await other.waitForTransition()

        let synced = await waitUntil {
            core.directAccessEnabled == false
                && core.directAccessPort == "25001"
                && !core.isDiscoveringLocalHosts
        }
        XCTAssertTrue(synced, "Client must adopt network settings saved by another app")

        await core.shutdownCore()
    }
}

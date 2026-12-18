// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CoreMedia
import CoreVideo
import Foundation
import Network
import XCTest
@testable import SwiftDeskCore
@testable import SwiftDeskClient
@testable import SwiftDeskHostCore
@testable import SwiftDeskHostBasic
@testable import SwiftDeskHostFull
@testable import SwiftDeskHostIntegration
@testable import SwiftDeskKit

final class HostCapabilitiesAndIntegrationTests: XCTestCase {
    func testBasicHostRejectsAdaptiveResizeAndInputOnServer() async throws {
        final class Box<T>: @unchecked Sendable {
            private let lock = NSLock()
            private var value: T
            init(_ value: T) { self.value = value }
            func mutate(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
            func get() -> T { lock.withLock { value } }
        }
        let receivedInputs = Box<[RemoteInputEvent]>([])
        let receivedClipboard = Box<[ClipboardPayload]>([])

        let runtime = FakeRuntime(
            edition: .basic,
            frameSource: SyntheticFrameSource(width: 640, height: 360),
            capabilities: HostCapabilities(
                edition: .basic,
                screenCapture: true,
                systemAudio: true,
                remoteInput: false,
                adaptiveDisplay: false,
                hiDPI: false,
                displaySwitching: true,
                clipboard: false,
                fileTransfer: false,
                lockScreenOnDisconnect: false,
                physicalDisplayManagement: false,
                cursorShapeSync: false
            ),
            onInput: { ev in receivedInputs.mutate { $0.append(ev) } },
            onClipboard: { cb in receivedClipboard.mutate { $0.append(cb) } }
        )

        let host = SwiftDeskHost(configuration: SwiftDeskHostConfiguration(
            identity: DeviceIdentity(),
            hostName: "Store Basic Host",
            port: 0,
            runtime: runtime,
            policy: HostPolicy(
                allowAudio: true,
                allowInput: true, // Policy asks for true, but Basic runtime MUST still enforce false
                allowAdaptiveDisplay: true,
                allowDisplaySwitching: true,
                allowClipboard: true,
                allowFileTransfer: true,
                lockScreenOnDisconnect: false
            )
        ))

        let port = try await host.start()
        defer { Task { await host.stop() } }

        let client = SwiftDeskClient(configuration: SwiftDeskClientConfiguration(
            identity: DeviceIdentity(),
            clientName: "Viewer",
            preferences: SessionPreferences(
                preferredCodec: .hevc,
                targetFPS: 30,
                initialBitrateBps: 4_000_000,
                audioEnabled: true,
                clipboardEnabled: true,
                adaptiveDisplay: true
            )
        ))
        client.setCallbacks(onVideoFrame: { _ in })

        let info = try await client.connect(host: "127.0.0.1", port: port)
        XCTAssertEqual(info.hostCapabilities.edition, .basic)
        XCTAssertFalse(info.hostCapabilities.adaptiveDisplay)
        XCTAssertFalse(info.hostCapabilities.hiDPI)
        XCTAssertFalse(info.hostCapabilities.remoteInput)
        XCTAssertFalse(info.hostCapabilities.clipboard)
        XCTAssertFalse(info.hostCapabilities.fileTransfer)
        XCTAssertEqual(info.negotiated.adaptiveDisplay, false)
        XCTAssertEqual(info.negotiated.inputAllowed, false)
        XCTAssertEqual(info.negotiated.clipboardEnabled, false)
        XCTAssertEqual(info.negotiated.fileTransferAccepted, false)

        // Even if a client forcibly sends viewportResize, input, or clipboard, server must reject/drop them.
        let ack = try await client.requestViewportResize(widthPoints: 1200, heightPoints: 800, scaleFactor: 2.0)
        XCTAssertFalse(ack.accepted)
        XCTAssertNotNil(ack.errorMessage)

        try await client.sendInput(.mouseDown(button: .left, x: 0.5, y: 0.5, clickCount: 1))
        try await client.sendInput(.textInput(text: "blocked"))
        try await client.sendClipboard(ClipboardPayload(kind: .plainText, data: Data("nope".utf8), sequence: 1))
        _ = try await client.ping()

        XCTAssertTrue(receivedInputs.get().isEmpty, "Basic read-only host must reject all remote input events")
        XCTAssertTrue(receivedClipboard.get().isEmpty, "Host must reject clipboard payloads when capability is disabled")

        await client.disconnect()
        await host.stop()
    }

    func testFullHostCapabilitiesNegotiatedAndSessionTrackedAndDisconnectedByHost() async throws {
        let runtime = FakeRuntime(
            edition: .full,
            frameSource: SyntheticFrameSource(width: 640, height: 360),
            capabilities: .fullDefault
        )
        let sessionsLock = NSLock()
        let connectedExp = expectation(description: "Host tracked active session")
        let fulfilled = LockedBool()
        let host = SwiftDeskHost(configuration: SwiftDeskHostConfiguration(
            identity: DeviceIdentity(),
            hostName: "Full Host Mac",
            port: 0,
            runtime: runtime,
            policy: HostPolicy(
                allowAudio: true,
                allowInput: true,
                allowAdaptiveDisplay: true,
                allowDisplaySwitching: true,
                allowClipboard: true,
                allowFileTransfer: false,
                lockScreenOnDisconnect: false
            ),
            onActiveSessionsChanged: { list in
                if list.count == 1, sessionsLock.withLock({ fulfilled.markOnce() }) {
                    connectedExp.fulfill()
                }
            }
        ))

        let port = try await host.start()
        defer { Task { await host.stop() } }

        let disconnectedExp = expectation(description: "Client disconnected by host")
        let client = SwiftDeskClient(configuration: SwiftDeskClientConfiguration(
            identity: DeviceIdentity(),
            clientName: "Store Viewer"
        ))
        client.setCallbacks(onVideoFrame: { _ in }, onDisconnect: { _ in
            disconnectedExp.fulfill()
        })

        let info = try await client.connect(host: "127.0.0.1", port: port)
        XCTAssertEqual(info.hostCapabilities.edition, .full)
        XCTAssertTrue(info.hostCapabilities.adaptiveDisplay)
        XCTAssertTrue(info.hostCapabilities.hiDPI)
        XCTAssertTrue(info.hostCapabilities.remoteInput)
        XCTAssertTrue(info.hostCapabilities.displaySwitching)
        XCTAssertFalse(info.hostCapabilities.fileTransfer)

        await fulfillment(of: [connectedExp], timeout: 5)
        XCTAssertEqual(host.activeSessionCount, 1)
        XCTAssertEqual(host.currentSessions().first?.clientName, "Store Viewer")
        XCTAssertFalse(host.reserveIdleShutdownForHandoff(), "A viewer must prevent automatic listener shutdown")
        _ = try await client.ping()

        await host.disconnectAllSessions(reason: "Host stopped sharing")
        await fulfillment(of: [disconnectedExp], timeout: 5)
        XCTAssertEqual(host.activeSessionCount, 0)
        await host.stop()
    }

    func testLastViewerLocksAfterMissedRequestDespitePendingHandshake() async throws {
        let runtime = FakeRuntime(edition: .full,
                                  frameSource: SyntheticFrameSource(width: 640, height: 360),
                                  capabilities: .fullDefault, lockOnAttempt: 2)
        let host = SwiftDeskHost(configuration: .init(
            identity: DeviceIdentity(), hostName: "Lock Test", port: 0,
            lockScreenOnDisconnect: true, runtime: runtime
        ))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Viewer"))
        let info = try await client.connect(host: "127.0.0.1", port: port)
        XCTAssertTrue(info.hostCapabilities.lockScreenOnDisconnect)

        // A second tunnel has reached the challenge but is not a viewer.
        let pending = try await QUICPeerTunnel.connect(to: .hostPort(
            host: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: port))))
        defer { pending.close() }
        let peer = DeviceIdentity()
        let hello = ClientHello(clientDeviceID: peer.deviceID, clientPublicKey: peer.publicKeyData,
                                clientName: "Pending", clientNonce: Data(repeating: 1, count: 32),
                                preferences: SessionPreferences())
        try await pending.send(kind: .control, payload: WireCodec.encodeControl(.clientHello(hello)))
        let (_, challenge) = try await pending.receive()
        guard case .serverChallenge = try WireCodec.decodeControl(challenge) else {
            return XCTFail("Expected a pending challenge")
        }
        XCTAssertEqual(host.activeSessionCount, 1)
        await client.disconnect()
        for _ in 0..<80 where !runtime.isScreenLocked() {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(host.activeSessionCount, 0)
        XCTAssertTrue(runtime.isScreenLocked())
        XCTAssertEqual(runtime.lockAttempts, 2)
        await host.stop()
    }

    func testReconnectCancelsDisconnectLockRetriesAndHostShutdownDoesNotLock() async throws {
        let runtime = FakeRuntime(edition: .full,
                                  frameSource: SyntheticFrameSource(width: 640, height: 360),
                                  capabilities: .fullDefault, lockOnAttempt: 2)
        let host = SwiftDeskHost(configuration: .init(
            identity: DeviceIdentity(), hostName: "Reconnect Test", port: 0,
            lockScreenOnDisconnect: true, runtime: runtime
        ))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "First"))
        _ = try await client.connect(host: "127.0.0.1", port: port)
        await client.disconnect()
        for _ in 0..<80 where runtime.lockAttempts == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(runtime.lockAttempts, 1)
        let next = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Second"))
        _ = try await next.connect(host: "127.0.0.1", port: port)
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(host.activeSessionCount, 1)
        await host.stop()
        XCTAssertEqual(runtime.lockAttempts, 1)
        XCTAssertFalse(runtime.isScreenLocked())
    }

    func testLegacyHostCapabilitiesInference() {
        var prefs = SessionPreferences(audioEnabled: true, clipboardEnabled: false, adaptiveDisplay: false)
        prefs.inputAllowed = false
        prefs.fileTransferAccepted = false
        let inferred = HostCapabilities.inferredFromLegacy(prefs)
        XCTAssertFalse(inferred.adaptiveDisplay)
        XCTAssertFalse(inferred.hiDPI)
        XCTAssertFalse(inferred.remoteInput)
        XCTAssertFalse(inferred.clipboard)
        XCTAssertFalse(inferred.fileTransfer)
        XCTAssertTrue(inferred.systemAudio)
    }

    #if os(macOS)
    func testBasicHostRuntimeNeverAdvertisesPrivateFeatures() {
        let runtime = BasicHostRuntime()
        let caps = runtime.currentCapabilities()
        XCTAssertEqual(caps.edition, .basic)
        XCTAssertTrue(caps.screenCapture)
        XCTAssertFalse(caps.adaptiveDisplay)
        XCTAssertFalse(caps.hiDPI)
        XCTAssertFalse(caps.remoteInput)
        XCTAssertFalse(caps.lockScreenOnDisconnect)
        XCTAssertFalse(caps.physicalDisplayManagement)
        XCTAssertFalse(runtime.permissionState().supportsInputPermissions)
    }

    func testLocalHostStatusServerAndClientRoundTripAndValidation() async throws {
        let expected = LocalHostStatusSnapshot(
            bundleIdentifier: "xyz.pan1c.remote.host",
            channel: .standaloneHost,
            edition: .full,
            pid: ProcessInfo.processInfo.processIdentifier,
            isSharing: true,
            listeningPort: 24800,
            activeSessionCount: 2,
            bonjourAdvertising: true,
            relayConfigured: false,
            deviceID: "1111-2222-3333-4444",
            capabilities: .fullDefault,
            permissionState: HostPermissionState(screenRecording: false, accessibility: true, postEvents: false),
            allowsInput: true
        )
        let path = "/tmp/sw-\(UUID().uuidString)"
        func check(_ value: LocalHostStatusSnapshot, pid: Int32 = getpid(),
                   bundleID: String = "xyz.pan1c.remote.host", trusted: Bool = true,
                   timeout: Duration = .milliseconds(350)) async throws -> LocalHostStatusSnapshot? {
            let server = try XCTUnwrap(LocalHostStatusServer(path: path, authorize: { _ in true }) { value })
            defer { server.stop() }
            return await LocalHostStatusClient.query(path: path, pid: pid, bundleID: bundleID,
                channel: .standaloneHost, timeout: timeout, authorize: { _ in trusted })
        }

        let fetched = try await check(expected)
        XCTAssertEqual(fetched?.bundleIdentifier, expected.bundleIdentifier)
        XCTAssertEqual(fetched?.isSharing, true)
        XCTAssertEqual(fetched?.listeningPort, 24800)
        XCTAssertEqual(fetched?.activeSessionCount, 2)
        XCTAssertEqual(fetched?.permissionState, expected.permissionState)
        XCTAssertEqual(fetched?.allowsInput, true)
        let wrongBundle = try await check(expected, bundleID: "other")
        XCTAssertNil(wrongBundle)
        let untrusted = try await check(expected, trusted: false)
        XCTAssertNil(untrusted)
        let expired = try await check(expected, timeout: .zero)
        XCTAssertNil(expired)
        for (version, pid, timestamp) in [(99, getpid(), Date()), (1, getpid() + 1, Date()),
                                           (1, getpid(), Date.distantPast)] {
            let invalid = LocalHostStatusSnapshot(
                protocolVersion: version, bundleIdentifier: expected.bundleIdentifier,
                channel: .standaloneHost, edition: .full, pid: pid, isSharing: true,
                listeningPort: 24800, activeSessionCount: 0, bonjourAdvertising: false,
                relayConfigured: false, deviceID: expected.deviceID, capabilities: .fullDefault, timestamp: timestamp)
            let rejected = try await check(invalid, pid: pid)
            XCTAssertNil(rejected)
        }
    }

    func testRollbackRestoresDesktopBeforeRebindingAndFallsBackOnUnplug() async {
        var order: [String] = []
        let resumed = await ScreenCaptureEngine.recoverCapture(
            stopStream: { order.append("stop") },
            restoreDesktop: { order.append("restore") },
            candidates: { [7, 7, 0, 42] },
            bind: { id in
                order.append("bind \(id)")
                if id == 7 { throw ScreenCaptureError.noDisplayAvailable }
            })
        XCTAssertTrue(resumed)
        XCTAssertEqual(order, ["stop", "restore", "bind 7", "bind 42"])
    }

    func testExclusiveFullHostLeaseReleasesAfterShutdown() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try withExtendedLifetime(FullHostLease(directory: directory)) {
            XCTAssertThrowsError(try FullHostLease(directory: directory))
        }
        XCTAssertNoThrow(try FullHostLease(directory: directory))
    }

    func testStoreHandoffRequiresVerifiedRequestAndRestoresOnFailure() {
        func peer(_ channel: DistributionChannel, sharing: Bool, requested: Bool = false,
                  sessions: Int = 0, trusted: Bool = true, available: Bool = true) -> PeerHostOverview {
            let id = ScreenSwoopBundleIdentifiers.default.bundleID(for: channel)!
            let app = DiscoveredScreenSwoopApp(
                channel: channel, bundleIdentifier: id, bundleURL: URL(fileURLWithPath: "/Test.app"),
                isRunning: true, runningPID: 42,
                trust: trusted ? .verified(teamID: "TEAM") : .untrusted(reason: "Invalid")
            )
            return PeerHostOverview(app: app, status: available ? LocalHostStatusSnapshot(
                bundleIdentifier: id, channel: channel, edition: channel == .appStore ? .basic : .full,
                pid: 42, isSharing: sharing, listeningPort: sharing ? 24800 : nil,
                activeSessionCount: sessions, bonjourAdvertising: false, relayConfigured: false,
                deviceID: "Test", capabilities: channel == .appStore ? .basicDefault : .fullDefault,
                awaitingStoreRelease: requested
            ) : nil)
        }
        func store(_ host: PeerHostOverview, yielded: Bool = false) -> HostHandoff {
            HostOwnershipCoordinator.handoff(channel: .appStore, peers: [host],
                                             readyForControl: false, basicSuspended: yielded)
        }
        let paused = peer(.standaloneHost, sharing: false)
        let request = peer(.standaloneHost, sharing: false, requested: true)
        XCTAssertEqual(store(paused), .none)
        XCTAssertEqual(store(peer(.standaloneHost, sharing: false, requested: true, trusted: false)), .none)
        XCTAssertEqual(store(peer(.direct, sharing: true)), .none)
        XCTAssertEqual(store(request), .releaseBasic)
        XCTAssertEqual(store(request, yielded: true), .waitForRelease)
        XCTAssertEqual(store(peer(.standaloneHost, sharing: false, available: false), yielded: true), .waitForRelease)
        XCTAssertEqual(store(paused, yielded: true), .resumeBasic)
        XCTAssertEqual(store(peer(.standaloneHost, sharing: true), yielded: true), .fullActive)
        let viewer = peer(.appStore, sharing: true, sessions: 1)
        let full = HostOwnershipCoordinator.handoff
        XCTAssertEqual(full(.standaloneHost, [viewer], false, false), .waitForAccess)
        XCTAssertEqual(full(.standaloneHost, [viewer], true, false), .waitForViewer)
        XCTAssertEqual(full(.standaloneHost, [peer(.appStore, sharing: true)], true, false), .waitForRelease)
        XCTAssertEqual(full(.standaloneHost, [peer(.appStore, sharing: false)], true, false), .none)
    }

    func testHostOwnershipCoordinatorPreventsPortAndFullHostConflicts() {
        let hostApp = DiscoveredScreenSwoopApp(
            channel: .standaloneHost,
            bundleIdentifier: "xyz.pan1c.remote.host",
            bundleURL: URL(fileURLWithPath: "/Applications/ScreenSwoop Host.app"),
            isRunning: true,
            runningPID: 4242,
            trust: .verified(teamID: "TEAM123456")
        )
        let activeHostStatus = LocalHostStatusSnapshot(
            bundleIdentifier: "xyz.pan1c.remote.host",
            channel: .standaloneHost,
            edition: .full,
            pid: 4242,
            isSharing: true,
            listeningPort: 24800,
            activeSessionCount: 1,
            bonjourAdvertising: true,
            relayConfigured: false,
            deviceID: "AAAA-BBBB-CCCC-DDDD",
            capabilities: .fullDefault
        )
        let activePeer = PeerHostOverview(app: hostApp, status: activeHostStatus)

        // 1. Direct trying to bind same UDP 24800 while Standalone Host is active -> port conflict
        let directSamePort = HostOwnershipCoordinator.evaluateOwnership(
            for: .direct,
            desiredPort: 24800,
            peers: [activePeer]
        )
        XCTAssertEqual(directSamePort, .conflict(peer: activePeer, reason: .portInUse(24800)))

        // 2. Direct using a different port still manages the same desktop
        let directDiffPort = HostOwnershipCoordinator.evaluateOwnership(
            for: .direct,
            desiredPort: 24850,
            peers: [activePeer]
        )
        XCTAssertEqual(directDiffPort, .conflict(peer: activePeer, reason: .fullHostAlreadyActive))

        // 3. Store trying to host while Standalone Host is actively sharing (even on another port) -> defers to full host
        let storeConflict = HostOwnershipCoordinator.evaluateOwnership(
            for: .appStore,
            desiredPort: 24850,
            peers: [activePeer]
        )
        XCTAssertEqual(storeConflict, .conflict(peer: activePeer, reason: .fullHostAlreadyActive))

        // 3b. Direct must not start on another port while Store Basic is already sharing:
        // both apps share one Device ID, so two active hosts would fight over the Relay registration.
        let activeStoreApp = DiscoveredScreenSwoopApp(
            channel: .appStore,
            bundleIdentifier: "xyz.pan1c.remote.store",
            bundleURL: URL(fileURLWithPath: "/Applications/ScreenSwoop.app"),
            isRunning: true,
            runningPID: 4343,
            trust: .verified(teamID: "TEAM123456")
        )
        let activeStoreStatus = LocalHostStatusSnapshot(
            bundleIdentifier: "xyz.pan1c.remote.store",
            channel: .appStore,
            edition: .basic,
            pid: 4343,
            isSharing: true,
            listeningPort: 24800,
            activeSessionCount: 0,
            bonjourAdvertising: false,
            relayConfigured: false,
            deviceID: "AAAA-BBBB-CCCC-DDDD",
            capabilities: .basicDefault
        )
        let activeStorePeer = PeerHostOverview(app: activeStoreApp, status: activeStoreStatus)
        let directVsStoreDifferentPort = HostOwnershipCoordinator.evaluateOwnership(
            for: .direct,
            desiredPort: 24850,
            peers: [activeStorePeer]
        )
        XCTAssertEqual(directVsStoreDifferentPort, .conflict(peer: activeStorePeer, reason: .fullHostAlreadyActive))
        let directVsStoreSamePort = HostOwnershipCoordinator.evaluateOwnership(
            for: .direct,
            desiredPort: 24800,
            peers: [activeStorePeer]
        )
        XCTAssertEqual(directVsStoreSamePort, .conflict(peer: activeStorePeer, reason: .portInUse(24800)))
        let directVsIdleStore = HostOwnershipCoordinator.evaluateOwnership(
            for: .direct,
            desiredPort: 24850,
            peers: [PeerHostOverview(app: activeStoreApp,
                                     status: LocalHostStatusSnapshot(
                                        bundleIdentifier: "xyz.pan1c.remote.store",
                                        channel: .appStore,
                                        edition: .basic,
                                        pid: 4343,
                                        isSharing: false,
                                        listeningPort: nil,
                                        activeSessionCount: 0,
                                        bonjourAdvertising: false,
                                        relayConfigured: false,
                                        deviceID: "AAAA-BBBB-CCCC-DDDD",
                                        capabilities: .basicDefault
                                     ))]
        )
        XCTAssertEqual(directVsIdleStore, .allowLocalHosting)

        // 4. Untrusted peer must be ignored
        let untrustedApp = DiscoveredScreenSwoopApp(
            channel: .standaloneHost,
            bundleIdentifier: "xyz.pan1c.remote.host",
            bundleURL: URL(fileURLWithPath: "/tmp/Fake.app"),
            isRunning: true,
            runningPID: 9999,
            trust: .untrusted(reason: "Team ID mismatch")
        )
        let untrustedPeer = PeerHostOverview(app: untrustedApp, status: activeHostStatus)
        let ignoreUntrusted = HostOwnershipCoordinator.evaluateOwnership(
            for: .appStore,
            desiredPort: 24800,
            peers: [untrustedPeer]
        )
        XCTAssertEqual(ignoreUntrusted, .allowLocalHosting)
    }
    #endif
}

private final class LockedBool: @unchecked Sendable {
    private var done = false
    func markOnce() -> Bool {
        if done { return false }
        done = true
        return true
    }
}

private final class FakeRuntime: HostRuntime, @unchecked Sendable {
    let edition: HostEdition
    let frameSource: any HostFrameSource
    private let caps: HostCapabilities
    private let lockOnAttempt: Int?
    private let stateLock = NSLock()
    private var attempts = 0
    var lockAttempts: Int { stateLock.withLock { attempts } }

    func lockScreenOnDisconnect() {
        stateLock.withLock { attempts += 1 }
    }

    func isScreenLocked() -> Bool {
        guard let lockOnAttempt else { return false }
        return lockAttempts >= lockOnAttempt
    }
    private let onInput: (@Sendable (RemoteInputEvent) -> Void)?
    private let onClipboard: (@Sendable (ClipboardPayload) -> Void)?

    init(
        edition: HostEdition,
        frameSource: any HostFrameSource,
        capabilities: HostCapabilities,
        lockOnAttempt: Int? = nil,
        onInput: (@Sendable (RemoteInputEvent) -> Void)? = nil,
        onClipboard: (@Sendable (ClipboardPayload) -> Void)? = nil
    ) {
        self.edition = edition
        self.frameSource = frameSource
        self.caps = capabilities
        self.lockOnAttempt = lockOnAttempt
        self.onInput = onInput
        self.onClipboard = onClipboard
    }

    func currentCapabilities() -> HostCapabilities { caps }

    func permissionState() -> HostPermissionState {
        HostPermissionState(
            screenRecording: true,
            accessibility: caps.remoteInput,
            postEvents: caps.remoteInput,
            supportsInputPermissions: edition == .full
        )
    }

    func requestPermission(_ kind: HostPermissionKind) -> HostPermissionState {
        permissionState()
    }

    func injectInput(_ event: RemoteInputEvent) {
        onInput?(event)
    }

    func applyRemoteClipboard(_ payload: ClipboardPayload) {
        onClipboard?(payload)
    }
}

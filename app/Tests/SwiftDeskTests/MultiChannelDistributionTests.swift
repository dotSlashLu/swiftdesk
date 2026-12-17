// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import XCTest
import ScreenSwoopCommon
import SwiftDeskCore
import SwiftDeskClient
import SwiftDeskHostBasic
import SwiftDeskHostCore
@testable import SwiftDesk

@MainActor
final class MultiChannelDistributionTests: XCTestCase {
    func testFirstLaunchNetworkChangesNeverOptIntoSharing() async throws {
        for channel in [DistributionChannel.appStore, .standaloneHost] {
            let name = "ScreenSwoopTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let controller = HostServiceController(profile: .syntheticFallback(channel: channel), defaults: defaults)
            controller.startLifecycle()
            await controller.waitForTransition()
            XCTAssertTrue(controller.isHostingPaused)
            XCTAssertFalse(controller.isRunning)
            controller.saveNetworkSettings(NetworkSettings(directAccessEnabled: false), changingFrom: controller.networkSettings)
            controller.saveNetworkSettings(NetworkSettings(directAccessEnabled: true), changingFrom: controller.networkSettings)
            await controller.waitForTransition()
            XCTAssertNil(controller.boundPort)
            XCTAssertFalse(controller.isRunning)
            XCTAssertTrue(controller.isHostingPaused)
            controller.setIncomingEnabled(true)
            controller.setIncomingEnabled(false)
            await controller.waitForTransition()
            XCTAssertNil(controller.boundPort)
            await controller.stopLifecycle()
        }
    }

    func testExplicitStoreOptInPersistsAndStopDrainsPendingRestarts() async throws {
        let name = "ScreenSwoopTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let profile = AppDistributionProfile.syntheticFallback(channel: .appStore)
        let controller = HostServiceController(profile: profile, defaults: defaults)
        controller.saveNetworkSettings(NetworkSettings(directAccessPort: "0"), changingFrom: controller.networkSettings)
        controller.startLifecycle()
        controller.setIncomingEnabled(true)
        await controller.waitForTransition()
        XCTAssertTrue(controller.isRunning)
        XCTAssertNotNil(controller.boundPort)
        controller.setPermission(.audio, enabled: false)
        await controller.stopLifecycle()
        XCTAssertFalse(controller.isRunning)
        XCTAssertNil(controller.boundPort)
        let restored = HostServiceController(profile: profile, defaults: defaults)
        XCTAssertTrue(restored.preferences.incomingEnabled)
        XCTAssertEqual(restored.preferences.permissions[IncomingPermission.audio.rawValue], false)
    }

    func testStoreProfileUsesBasicHostAndDisablesUnsafeSandboxFeatures() {
        let storeProfile = AppDistributionProfile.syntheticFallback(channel: .appStore)
        XCTAssertEqual(storeProfile.product.channel, .appStore)
        XCTAssertTrue(storeProfile.product.isSandboxed)
        XCTAssertEqual(storeProfile.product.embeddedHostEdition, .basic)
        XCTAssertFalse(storeProfile.product.supportsSystemShortcutEventTap)
        XCTAssertFalse(storeProfile.product.supportsProcessRelaunch)
        XCTAssertNil(storeProfile.relaunchApp)

        let core = CoreClient(profile: storeProfile)
        core.isPreview = true
        let access = HostAccess(core: core, defaults: nil)
        XCTAssertFalse(access.supportsInputPermissions)
        XCTAssertEqual(access.supportedPermissions, [.screenRecording])
        XCTAssertFalse(access.canRelaunchAutomatically)

        // Screen Recording alone makes Store's Basic Host ready (view-only).
        access.applySnapshot(HostPermissionSnapshot(screenRecording: true, accessibility: false, inputControl: false))
        XCTAssertTrue(access.isReadyForEmbeddedHost)
        XCTAssertFalse(access.offersPermissionRequest(.accessibility))
    }

    func testDirectProfileUsesFullHostAndRequiresBothPermissions() {
        let directProfile = AppDistributionProfile.syntheticFallback(channel: .direct)
        XCTAssertEqual(directProfile.product.channel, .direct)
        XCTAssertFalse(directProfile.product.isSandboxed)
        XCTAssertEqual(directProfile.product.embeddedHostEdition, .full)
        XCTAssertTrue(directProfile.product.supportsSystemShortcutEventTap)
        XCTAssertTrue(directProfile.product.supportsProcessRelaunch)

        let core = CoreClient(profile: directProfile)
        core.isPreview = true
        let access = HostAccess(core: core, defaults: nil)
        XCTAssertTrue(access.supportsInputPermissions)
        XCTAssertEqual(access.supportedPermissions, [.screenRecording, .accessibility])

        access.applySnapshot(HostPermissionSnapshot(screenRecording: true, accessibility: false, inputControl: false))
        XCTAssertFalse(access.isReadyForEmbeddedHost)

        access.applySnapshot(HostPermissionSnapshot(screenRecording: true, accessibility: true, inputControl: true))
        XCTAssertTrue(access.isReadyForEmbeddedHost)
    }

    func testStoreClientConnectingToFullHostEnablesRemoteAdaptiveDisplay() async throws {
        // Store client connecting to a Full Host MUST still receive full remote adaptive Retina capabilities.
        let fullHostRuntime = FrameSourceHostRuntime(
            frameSource: SyntheticFrameSource(width: 640, height: 360),
            edition: .full,
            capabilities: .fullDefault,
            onInputEvent: { _ in }
        )
        let host = SwiftDeskHost(configuration: SwiftDeskHostConfiguration(
            identity: DeviceIdentity(),
            hostName: "Full Remote Mac",
            port: 0,
            runtime: fullHostRuntime
        ))
        let port = try await host.start()
        defer { Task { await host.stop() } }

        let storeCore = CoreClient(profile: .syntheticFallback(channel: .appStore))
        storeCore.connect()
        try await Task.sleep(for: .milliseconds(150))

        let connected = expectation(description: "Store client connected to Full Host")
        storeCore.onConnected = { connected.fulfill() }
        storeCore.startSession(peer: "127.0.0.1:\(port)", password: "", forceRelay: false)
        await fulfillment(of: [connected], timeout: 5)

        XCTAssertTrue(storeCore.peerSupportsAdaptiveDisplay)
        XCTAssertTrue(storeCore.peerSupportsHiDPI)
        XCTAssertTrue(storeCore.remoteInputAllowed)
        XCTAssertEqual(storeCore.peerHostEdition, .full)

        storeCore.closeSession()
        await storeCore.shutdownCore()
        await host.stop()
    }

    func testClientConnectingToBasicHostDisablesAdaptiveDisplayAndInputInUIState() async throws {
        let basicHostRuntime = FrameSourceHostRuntime(
            frameSource: SyntheticFrameSource(width: 640, height: 360),
            edition: .basic,
            capabilities: .basicDefault
        )
        let host = SwiftDeskHost(configuration: SwiftDeskHostConfiguration(
            identity: DeviceIdentity(),
            hostName: "Store Basic Mac",
            port: 0,
            runtime: basicHostRuntime
        ))
        let port = try await host.start()
        defer { Task { await host.stop() } }

        let clientCore = CoreClient(profile: .syntheticFallback(channel: .direct))
        clientCore.connect()
        try await Task.sleep(for: .milliseconds(150))

        let connected = expectation(description: "Client connected to Basic Host")
        clientCore.onConnected = { connected.fulfill() }
        clientCore.startSession(peer: "127.0.0.1:\(port)", password: "", forceRelay: false)
        await fulfillment(of: [connected], timeout: 5)

        XCTAssertFalse(clientCore.peerSupportsAdaptiveDisplay)
        XCTAssertFalse(clientCore.peerSupportsHiDPI)
        XCTAssertFalse(clientCore.remoteInputAllowed)
        XCTAssertFalse(clientCore.remoteFileTransferAllowed)
        XCTAssertEqual(clientCore.peerHostEdition, .basic)

        clientCore.closeSession()
        await clientCore.shutdownCore()
        await host.stop()
    }
}

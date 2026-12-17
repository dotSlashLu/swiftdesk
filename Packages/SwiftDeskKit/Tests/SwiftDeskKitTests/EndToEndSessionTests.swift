// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CoreMedia
import CoreVideo
import Foundation
import XCTest
@testable import SwiftDeskCore
@testable import SwiftDeskClient
@testable import SwiftDeskHostCore
@testable import SwiftDeskHostFull
@testable import SwiftDeskKit

final class EndToEndSessionTests: XCTestCase {
    func testReconnectAfterRapidVideoChangesDeliversFirstFrame() async throws {
        let host = SwiftDeskHost(configuration: .init(
            identity: DeviceIdentity(), hostName: "Reconnect", port: 0,
            frameSource: SyntheticFrameSource(width: 640, height: 360)
        ))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        for round in 0..<4 {
            let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Viewer"))
            let width = round.isMultiple(of: 2) ? 960 : 640
            let first = expectation(description: "Fresh frame on connection \(round)")
            let resized = expectation(description: "Resized video on connection \(round)")
            client.setCallbacks(onVideoFrame: { frame in
                if frame.width == width { resized.fulfill() } else { first.fulfill() }
            })
            first.assertForOverFulfill = false
            resized.assertForOverFulfill = false
            _ = try await client.connect(host: "127.0.0.1", port: port)
            await fulfillment(of: [first], timeout: 5)
            for i in 0..<12 {
                try await client.updateBitrate(i.isMultiple(of: 2) ? 4_000_000 : 16_000_000)
                try await client.updateFPS(i.isMultiple(of: 2) ? 30 : 60)
                try await client.requestKeyframe()
            }
            let ack = try await client.requestViewportResize(widthPoints: width / 2,
                                                             heightPoints: 270, scaleFactor: 2)
            XCTAssertTrue(ack.accepted)
            await fulfillment(of: [resized], timeout: 5)
            try await client.requestKeyframe()
            await client.disconnect()
        }
    }

    func testStalledEncoderWatchdogNotifiesClientAndStopsHost() async throws {
        final class Box<T>: @unchecked Sendable {
            private let lock = NSLock()
            private var value: T
            init(_ value: T) { self.value = value }
            func set(_ v: T) { lock.withLock { value = v } }
            func get() -> T { lock.withLock { value } }
        }

        let source = TeardownCheckingFrameSource(delayStart: false)
        let capturedEncoder = Box<HardwareVideoEncoder?>(nil)
        var config = SwiftDeskHostConfiguration(
            identity: DeviceIdentity(), hostName: "StallWatchdog", port: 0,
            frameSource: source
        )
        config.onVideoEncoderCreated = { encoder in
            capturedEncoder.set(encoder)
        }
        let host = SwiftDeskHost(configuration: config)
        let port = try await host.start()
        defer { Task { await host.stop() } }

        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Viewer"))
        let disconnectReason = Box<String?>(nil)
        let disconnected = expectation(description: "Client receives stall disconnect")
        client.setCallbacks(onVideoFrame: { _ in }, onDisconnect: { err in
            disconnectReason.set(err?.localizedDescription)
            disconnected.fulfill()
        })

        _ = try await client.connect(host: "127.0.0.1", port: port)
        await source.waitForStart()

        let encoder = try XCTUnwrap(capturedEncoder.get())
        encoder.forceStalledForTesting()
        XCTAssertTrue(encoder.isStalled)

        // AdaptiveVideoRate.monitor ticks every 1s, sees encoder.isStalled, sends disconnect, and calls stop().
        await fulfillment(of: [disconnected], timeout: 5)
        await source.waitForStop()
        XCTAssertFalse(source.isRunning)
        XCTAssertFalse(source.stopSawCancellation)
        XCTAssertTrue(disconnectReason.get()?.contains("Timed out waiting for the video encoder.") == true,
                      "Unexpected disconnect reason: \(String(describing: disconnectReason.get()))")
        await client.disconnect()
    }

    func testStopRunsUncancelledAndStopsLateFrameSourceStart() async throws {
        // 1. Verify frameSource.stop() runs without task cancellation when peer disconnects.
        let cancelCheck = TeardownCheckingFrameSource(delayStart: false)
        let host1 = SwiftDeskHost(configuration: .init(
            identity: DeviceIdentity(), hostName: "TeardownCheck", port: 0,
            frameSource: cancelCheck
        ))
        let port1 = try await host1.start()
        defer { Task { await host1.stop() } }
        let client1 = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Viewer"))
        _ = try await client1.connect(host: "127.0.0.1", port: port1)
        await cancelCheck.waitForStart()
        await client1.disconnect()
        await cancelCheck.waitForStop()
        XCTAssertFalse(cancelCheck.stopSawCancellation)
        XCTAssertFalse(cancelCheck.isRunning)

        // 2. Verify host.stop() racing frameSource.start() still stops the late-started capture.
        let slowStart = TeardownCheckingFrameSource(delayStart: true)
        let host2 = SwiftDeskHost(configuration: .init(
            identity: DeviceIdentity(), hostName: "SlowStart", port: 0,
            frameSource: slowStart
        ))
        let port2 = try await host2.start()
        let client2 = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Viewer"))
        _ = try await client2.connect(host: "127.0.0.1", port: port2)
        await slowStart.waitForStart()
        let hostStopTask = Task { await host2.stop() }
        // Wait for host.stop() (session.stop + host frameSource.stop) while start() is still suspended.
        await hostStopTask.value
        let stopsBeforeRelease = slowStart.currentStopCount
        slowStart.releaseStart()
        await slowStart.waitForStop(count: stopsBeforeRelease + 1)
        XCTAssertFalse(slowStart.isRunning)
        XCTAssertFalse(slowStart.stopSawCancellation)
        await client2.disconnect()
    }

    func testBonjourRequiresExplicitOptIn() {
        let config = SwiftDeskHostConfiguration(identity: DeviceIdentity(), hostName: "Mac",
                                                frameSource: SyntheticFrameSource(width: 640, height: 360))
        XCTAssertFalse(config.advertiseBonjour)
    }

    func testFullQUICLoopbackSessionHEVCInputAndAdaptiveResize() async throws {
        let hostID = DeviceIdentity()
        let clientID = DeviceIdentity()
        let password = "swiftdesk-e2e-secret"

        let receivedInputsLock = NSLock()
        var receivedInputs: [RemoteInputEvent] = []
        let inputExpectation = expectation(description: "Host received input events")

        let source = SyntheticFrameSource(width: 640, height: 360, scaleFactor: 2.0)
        let host = SwiftDeskHost(
            configuration: SwiftDeskHostConfiguration(
                files: testFileHandlers(),
                identity: hostID,
                hostName: "Loopback Mac",
                port: 0,
                password: password,
                advertiseBonjour: false,
                frameSource: source,
                onInputEvent: { event in
                    receivedInputsLock.lock()
                    receivedInputs.append(event)
                    let count = receivedInputs.count
                    receivedInputsLock.unlock()
                    if count == 2 {
                        inputExpectation.fulfill()
                    }
                }
            )
        )

        let port = try await host.start()
        defer {
            Task { await host.stop() }
        }
        XCTAssertGreaterThan(port, 0)

        let frameLock = NSLock()
        var initialFrames = 0
        var resizedFrames = 0
        var audioCallbacks = 0

        let initialFrameExp = expectation(description: "Received initial 640x360 HEVC frames")
        let resizedFrameExp = expectation(description: "Received resized 960x540 HEVC frames")
        let layoutExp = expectation(description: "Updated display list")
        let audioExp = expectation(description: "Received decoded AAC-ELD audio")

        let client = SwiftDeskClient(
            configuration: SwiftDeskClientConfiguration(
                files: testFileHandlers(),
                identity: clientID,
                clientName: "Loopback Viewer",
                password: password,
                expectedHostDeviceID: hostID.deviceID,
                preferences: SessionPreferences(
                    preferredCodec: .hevc,
                    targetFPS: 30,
                    initialBitrateBps: 4_000_000,
                    audioEnabled: true
                )
            )
        )

        client.setCallbacks(
            onVideoFrame: { frame in
                frameLock.lock()
                if frame.width == 640 && frame.height == 360 {
                    initialFrames += 1
                    if initialFrames == 3 {
                        initialFrameExp.fulfill()
                    }
                } else if frame.width == 960 && frame.height == 540 {
                    resizedFrames += 1
                    if resizedFrames == 2 {
                        resizedFrameExp.fulfill()
                    }
                }
                frameLock.unlock()
            },
            onAudioPCM: { samples in
                guard !samples.isEmpty else { return }
                frameLock.lock()
                audioCallbacks += 1
                let count = audioCallbacks
                frameLock.unlock()
                if count == 2 {
                    audioExp.fulfill()
                }
            },
            onDisplayList: { list in
                if list.first?.width == 960 { layoutExp.fulfill() }
            }
        )

        let sessionInfo = try await client.connect(host: "127.0.0.1", port: port)
        XCTAssertEqual(sessionInfo.hostDeviceID, hostID.deviceID)
        XCTAssertEqual(sessionInfo.hostName, "Loopback Mac")
        XCTAssertEqual(sessionInfo.displays.count, 1)
        try await checkFileUpload(client)

        // 1. Measure QUIC control-stream RTT
        let rttMs = try await client.ping()
        XCTAssertGreaterThanOrEqual(rttMs, 0.0)
        XCTAssertLessThan(rttMs, 500.0)

        // 2. Wait for initial HEVC video + AAC-ELD audio over separate QUIC streams
        await fulfillment(of: [initialFrameExp, audioExp], timeout: 10.0)

        // 3. Send remote pointer + keyboard input
        try await client.sendInput(.mouseMove(x: 0.5, y: 0.5))
        try await client.sendInput(.keyDown(keyCode: 0x00, modifiers: [.command], characters: "a"))
        await fulfillment(of: [inputExpectation], timeout: 5.0)

        // 4. Request adaptive viewport resize (480x270 @2x = 960x540 pixels) and verify new HEVC frames arrive
        let ack = try await client.requestViewportResize(widthPoints: 480, heightPoints: 270, scaleFactor: 2.0)
        XCTAssertTrue(ack.accepted)
        XCTAssertEqual(ack.actualWidth, 960)
        XCTAssertEqual(ack.actualHeight, 540)
        await fulfillment(of: [resizedFrameExp, layoutExp], timeout: 10.0)

        await client.disconnect()
        await host.stop()
    }

    func testLoginKeyboardIsScopedBeforeTransmissionAndRestoresAfterUnlock() async throws {
        let events = AsyncStream.makeStream(of: RemoteInputEvent.self)
        let host = SwiftDeskHost(configuration: .init(
            identity: DeviceIdentity(), hostName: "Locked", port: 0,
            frameSource: TwoScreens(mainLocked: true),
            onInputEvent: { events.continuation.yield($0) }
        ))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Viewer"))
        let unlocked = expectation(description: "Unlocked desktop announced")
        client.setCallbacks(onVideoFrame: { _ in }, onDisplayList: { list in
            if !list.contains(where: { $0.showsLockScreen == true }) { unlocked.fulfill() }
        })
        let info = try await client.connect(host: "127.0.0.1", port: port)
        XCTAssertEqual(info.negotiated.inputAllowed, true)
        let expected: [RemoteInputEvent] = [
            .focusLoginField, .lockScreenText(text: "sample"),
            .lockScreenFlagsChanged(modifiers: .shift),
            .lockScreenKey(keyCode: 0, down: true, modifiers: .shift),
            .lockScreenKey(keyCode: 0, down: false, modifiers: []),
            .lockScreenText(text: "late"), .textInput(text: "desktop"),
        ]
        let received = expectation(description: "Ordered input")
        let reader = Task {
            var iterator = events.stream.makeAsyncIterator()
            for event in expected {
                let actual = await iterator.next()
                XCTAssertEqual(actual, event)
            }
            received.fulfill()
        }
        defer { reader.cancel() }
        try await client.sendInput(.focusLoginField)
        try await client.sendInput(.textInput(text: "sample"))
        client.enqueueInput(.flagsChanged(modifiers: .shift))
        client.enqueueInput(.keyDown(keyCode: 0, modifiers: .shift, characters: "A"))
        client.enqueueInput(.keyUp(keyCode: 0, modifiers: []))
        try await client.selectDisplay(UInt32.max)
        await fulfillment(of: [unlocked], timeout: 5)
        client.enqueueInput(.textInput(text: "late"), lockScreenOnly: true)
        client.enqueueInput(.textInput(text: "desktop"))
        await fulfillment(of: [received], timeout: 5)
        await client.disconnect()
    }

    func testPhysicalSelectionUsesRealIDsAndMainSentinel() async throws {
        let source = TwoScreens()
        let host = SwiftDeskHost(configuration: .init(identity: DeviceIdentity(), hostName: "Two", port: 0, frameSource: source))
        let port = try await host.start()
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Viewer"))
        let secondary = expectation(description: "Secondary selected")
        let main = expectation(description: "Physical main restored")
        client.setCallbacks(onVideoFrame: { _ in }, onDisplayList: { list in
            let active = list.first { $0.isActive == true }
            if active?.id == UInt32.max { secondary.fulfill() }
            if active?.id == 2 && active?.isPrimary == true { main.fulfill() }
        })
        let info = try await client.connect(host: "127.0.0.1", port: port)
        XCTAssertEqual(info.negotiated.inputAllowed, false)
        try await client.selectDisplay(UInt32.max)
        try await client.selectDisplay(0)
        await fulfillment(of: [secondary, main], timeout: 5, enforceOrder: true)
        await client.disconnect()
        await host.stop()
    }

    func testWrongPasswordIsRejectedOverQUIC() async throws {
        let hostID = DeviceIdentity()
        let clientID = DeviceIdentity()

        let host = SwiftDeskHost(
            configuration: SwiftDeskHostConfiguration(
                identity: hostID,
                hostName: "Guarded Mac",
                port: 0,
                password: "super-secret-password",
                advertiseBonjour: false,
                frameSource: SyntheticFrameSource(width: 320, height: 240)
            )
        )

        let port = try await host.start()
        defer { Task { await host.stop() } }

        let client = SwiftDeskClient(
            configuration: SwiftDeskClientConfiguration(
                identity: clientID,
                clientName: "Unauthorized Viewer",
                password: "wrong-password",
                expectedHostDeviceID: hostID.deviceID
            )
        )

        do {
            _ = try await client.connect(host: "127.0.0.1", port: port)
            XCTFail("Expected authentication failure for wrong password.")
        } catch let error as AuthHandshakeError {
            if case .authenticationRejected = error {
                // Expected
            } else {
                XCTFail("Unexpected AuthHandshakeError: \(error)")
            }
        }
        await host.stop()
    }

    func testMouseMoveCoalescingPreservesStrictOrderAroundClicksAndKeys() {
        var queue: [RemoteInputEvent] = []
        SwiftDeskClient.appendCoalescedInput(.mouseMove(x: 0.1, y: 0.1), to: &queue)
        SwiftDeskClient.appendCoalescedInput(.mouseMove(x: 0.2, y: 0.2), to: &queue)
        SwiftDeskClient.appendCoalescedInput(.mouseMove(x: 0.3, y: 0.3), to: &queue)
        SwiftDeskClient.appendCoalescedInput(.mouseDown(button: .left, x: 0.3, y: 0.3, clickCount: 2), to: &queue)
        SwiftDeskClient.appendCoalescedInput(.mouseMove(x: 0.4, y: 0.4), to: &queue)
        SwiftDeskClient.appendCoalescedInput(.mouseMove(x: 0.5, y: 0.5), to: &queue)
        SwiftDeskClient.appendCoalescedInput(.mouseUp(button: .left, x: 0.5, y: 0.5), to: &queue)

        XCTAssertEqual(queue, [
            .mouseMove(x: 0.3, y: 0.3),
            .mouseDown(button: .left, x: 0.3, y: 0.3, clickCount: 2),
            .mouseMove(x: 0.5, y: 0.5),
            .mouseUp(button: .left, x: 0.5, y: 0.5),
        ])
    }

    #if os(macOS)
    func testInputInjectorMapsVirtualDisplayNegativeBoundsWithoutSpillover() {
        let virtualBounds = CGRect(x: -1920, y: 0, width: 1920, height: 1168)
        let center = InputInjector.mapNormalizedPoint(nx: 0.5, ny: 0.5, in: virtualBounds)
        XCTAssertEqual(center.x, -960, accuracy: 0.01)
        XCTAssertEqual(center.y, 584, accuracy: 0.01)

        // Right/bottom edge (1.0, 1.0) must stay strictly inside virtualBounds so it never spills onto display at x=0.
        let edge = InputInjector.mapNormalizedPoint(nx: 1.0, ny: 1.0, in: virtualBounds)
        XCTAssertEqual(edge.x, -1, accuracy: 0.01)
        XCTAssertEqual(edge.y, 1167, accuracy: 0.01)
    }

    func testWindowRelocatorClampsOversized4KWindowIntoVirtualViewport() {
        let source4K = CGRect(x: 0, y: 0, width: 3008, height: 1692)
        let chrome4K = CGRect(x: 609, y: 93, width: 1862, height: 1519)
        let usableVirtual = CGRect(x: 8, y: 34, width: 1904, height: 1070)

        let relocated = WindowRelocator.computeRelocatedFrame(
            windowFrame: chrome4K,
            sourceDisplayBounds: source4K,
            targetUsableBounds: usableVirtual
        )
        XCTAssertGreaterThanOrEqual(relocated.minX, usableVirtual.minX)
        XCTAssertGreaterThanOrEqual(relocated.minY, usableVirtual.minY)
        XCTAssertLessThanOrEqual(relocated.maxX, usableVirtual.maxX)
        XCTAssertLessThanOrEqual(relocated.maxY, usableVirtual.maxY)
        XCTAssertEqual(relocated.height, usableVirtual.height, accuracy: 1.0)
        XCTAssertEqual(relocated.width, 1862, accuracy: 1.0)
    }

    func testCursorShapeControlMessageRoundTrip() throws {
        let rgba = Data(repeating: 0xFF, count: 4 * 4 * 4)
        let full = CursorShape(id: "deadbeef01020304", width: 4, height: 4, hotX: 1, hotY: 2, scale: 2.0, rgba: rgba)
        let encodedFull = try WireCodec.encodeControl(.cursorShape(full))
        XCTAssertEqual(try WireCodec.decodeControl(encodedFull), .cursorShape(full))

        let cached = CursorShape(id: "deadbeef01020304", width: 4, height: 4, hotX: 1, hotY: 2, scale: 2.0, rgba: nil)
        let encodedCached = try WireCodec.encodeControl(.cursorShape(cached))
        XCTAssertEqual(try WireCodec.decodeControl(encodedCached), .cursorShape(cached))

        let fpsMsg = try WireCodec.encodeControl(.updateFPS(fps: 30))
        XCTAssertEqual(try WireCodec.decodeControl(fpsMsg), .updateFPS(fps: 30))
    }
    #endif
}

private final class TwoScreens: HostFrameSource, @unchecked Sendable {
    private let lock = NSLock()
    private var current: UInt32 = 2
    private let mainLocked: Bool

    init(mainLocked: Bool = false) { self.mainLocked = mainLocked }

    func availableDisplays() async -> [DisplayDescriptor] {
        let active = lock.withLock { current }
        return [UInt32.max, 2].map {
            DisplayDescriptor(id: $0, name: "Monitor", width: 640, height: 360, scaleFactor: 1,
                              isVirtual: false, isPrimary: $0 == 2, isActive: $0 == active,
                              showsLockScreen: mainLocked && active == 2 && $0 == active)
        }
    }

    func start(displayID: UInt32?, targetFPS: Int, audioEnabled: Bool,
               onVideoFrame: @escaping @Sendable (CVPixelBuffer, CMTime, UInt16) -> Void,
               onAudioPCM: @escaping @Sendable ([Float], UInt64) -> Void) async throws {
        XCTAssertEqual(displayID, 2)
    }

    func selectPhysicalDisplay(_ id: UInt32) async throws {
        lock.withLock { current = id == 0 ? 2 : id }
    }

    func resizeViewport(_ request: ViewportResizeRequest) async -> ViewportResizeAck {
        await SyntheticFrameSource().resizeViewport(request)
    }
    func updateTargetFPS(_ fps: Int) async {}
    func stop() async {}
}

private final class TeardownCheckingFrameSource: HostFrameSource, @unchecked Sendable {
    private let lock = NSLock()
    private let delayStart: Bool
    private var running = false
    private var sawCancellation = false
    private var started = false
    private var stopCount = 0
    private var startGateReleased = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var stopWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    init(delayStart: Bool) { self.delayStart = delayStart }

    var isRunning: Bool { lock.withLock { running } }
    var stopSawCancellation: Bool { lock.withLock { sawCancellation } }
    var currentStopCount: Int { lock.withLock { stopCount } }

    func availableDisplays() async -> [DisplayDescriptor] {
        [DisplayDescriptor(id: 1, name: "Test", width: 640, height: 360, scaleFactor: 1, isVirtual: false, isPrimary: true, isActive: true)]
    }

    func start(displayID: UInt32?, targetFPS: Int, audioEnabled: Bool,
               onVideoFrame: @escaping @Sendable (CVPixelBuffer, CMTime, UInt16) -> Void,
               onAudioPCM: @escaping @Sendable ([Float], UInt64) -> Void) async throws {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            started = true
            defer { startWaiters.removeAll() }
            return startWaiters
        }
        waiters.forEach { $0.resume() }
        if delayStart {
            await withCheckedContinuation { cont in
                let ready = lock.withLock { () -> Bool in
                    if startGateReleased { return true }
                    releaseWaiters.append(cont)
                    return false
                }
                if ready { cont.resume() }
            }
        }
        lock.withLock { running = true }
    }

    func selectPhysicalDisplay(_ id: UInt32) async throws {}
    func resizeViewport(_ request: ViewportResizeRequest) async -> ViewportResizeAck {
        ViewportResizeAck(requestID: request.requestID, accepted: true, actualWidth: 640, actualHeight: 360, actualScaleFactor: 1)
    }
    func updateTargetFPS(_ fps: Int) async {}

    func stop() async {
        // Sleep briefly to verify teardown isn't running inside a cancelled task.
        let cancelledBefore = Task.isCancelled
        var sleepCancelled = false
        do { try await Task.sleep(for: .milliseconds(20)) } catch { sleepCancelled = true }
        let toResume = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            running = false
            if cancelledBefore || sleepCancelled { sawCancellation = true }
            stopCount += 1
            var ready: [CheckedContinuation<Void, Never>] = []
            stopWaiters.removeAll { target, cont in
                if stopCount >= target { ready.append(cont); return true }
                return false
            }
            return ready
        }
        toResume.forEach { $0.resume() }
    }

    func waitForStart() async {
        await withCheckedContinuation { cont in
            let ready = lock.withLock { () -> Bool in
                if started { return true }
                startWaiters.append(cont)
                return false
            }
            if ready { cont.resume() }
        }
    }

    func releaseStart() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            startGateReleased = true
            defer { releaseWaiters.removeAll() }
            return releaseWaiters
        }
        waiters.forEach { $0.resume() }
    }

    func waitForStop(count: Int = 1) async {
        await withCheckedContinuation { cont in
            let ready = lock.withLock { () -> Bool in
                if stopCount >= count { return true }
                stopWaiters.append((count, cont))
                return false
            }
            if ready { cont.resume() }
        }
    }
}

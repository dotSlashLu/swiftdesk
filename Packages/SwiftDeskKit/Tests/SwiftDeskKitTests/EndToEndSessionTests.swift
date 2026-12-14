// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import Foundation
import XCTest
@testable import SwiftDeskKit

final class EndToEndSessionTests: XCTestCase {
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
        let audioExp = expectation(description: "Received decoded AAC-ELD audio")

        let client = SwiftDeskClient(
            configuration: SwiftDeskClientConfiguration(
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
            }
        )

        let sessionInfo = try await client.connect(host: "127.0.0.1", port: port)
        XCTAssertEqual(sessionInfo.hostDeviceID, hostID.deviceID)
        XCTAssertEqual(sessionInfo.hostName, "Loopback Mac")
        XCTAssertEqual(sessionInfo.displays.count, 1)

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
        await fulfillment(of: [resizedFrameExp], timeout: 10.0)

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

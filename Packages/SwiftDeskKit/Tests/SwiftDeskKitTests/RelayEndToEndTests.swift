// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import Foundation
import XCTest
@testable import SwiftDeskCore
@testable import SwiftDeskClient
@testable import SwiftDeskHostCore
@testable import SwiftDeskKit

final class RelayEndToEndTests: XCTestCase {
    func testRelayURLParsingAndDeviceIDNormalization() {
        let cfg1 = RelayServerConfiguration(userInput: "relay.example.com", authToken: "tok")
        XCTAssertEqual(cfg1?.baseURL.absoluteString, "wss://relay.example.com")

        // Accidental multi-line paste in Settings must sanitize to the first valid line.
        let pasted = RelayServerConfiguration(
            userInput: "\nrelay.example.com/swiftdesk-relay\n\nrelay.example.com/swiftdesk-relay\n",
            authToken: "secret\nsecret"
        )
        XCTAssertEqual(pasted?.baseURL.absoluteString, "wss://relay.example.com/swiftdesk-relay")
        XCTAssertEqual(pasted?.authToken, "secret")
        XCTAssertEqual(cfg1?.authToken, "tok")

        let cfg2 = RelayServerConfiguration(userInput: "http://127.0.0.1:8443/")
        XCTAssertEqual(cfg2?.baseURL.absoluteString, "ws://127.0.0.1:8443")

        XCTAssertTrue(looksLikeDeviceID("A4F9-2B1C-8E3D-7F01"))
        XCTAssertTrue(looksLikeDeviceID("a4f92b1c8e3d7f01"))
        XCTAssertFalse(looksLikeDeviceID("192.168.1.10"))
        XCTAssertFalse(looksLikeDeviceID("mac.local"))
        XCTAssertEqual(normalizeDeviceID("a4f92b1c8e3d7f01"), "A4F9-2B1C-8E3D-7F01")
    }

    func testSwiftHostAndClientEndToEndThroughRealGoRelay() async throws {
        // Locate repo root relative to this test file and compile the real Go relay binary.
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile
            .deletingLastPathComponent() // SwiftDeskKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // SwiftDeskKit
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repo root
        let relayDir = repoRoot.appendingPathComponent("relay")
        guard FileManager.default.fileExists(atPath: relayDir.appendingPathComponent("go.mod").path) else {
            throw XCTSkip("relay/ directory not present")
        }

        let relayBin = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftdesk-relay-e2e-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: relayBin) }

        let buildProc = Process()
        buildProc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        buildProc.arguments = ["go", "build", "-o", relayBin.path, "./cmd/swiftdesk-relay"]
        buildProc.currentDirectoryURL = relayDir
        try buildProc.run()
        buildProc.waitUntilExit()
        guard buildProc.terminationStatus == 0 else {
            throw XCTSkip("go toolchain unavailable to build relay binary")
        }

        // Pick a high ephemeral port and launch the real Go relay server with auth token enabled.
        let relayPort = Int.random(in: 28000...38000)
        let relayToken = "e2e-pan1c-secret-token"
        let relayProc = Process()
        relayProc.executableURL = relayBin
        relayProc.arguments = ["-listen", "127.0.0.1:\(relayPort)", "-auth-token", relayToken, "-max-mbps", "8"]
        try relayProc.run()
        defer {
            relayProc.terminate()
            relayProc.waitUntilExit()
        }

        // Wait until /healthz responds 200 OK.
        let healthURL = URL(string: "http://127.0.0.1:\(relayPort)/healthz")!
        var ready = false
        for _ in 0..<40 {
            if let (_, resp) = try? await URLSession.shared.data(from: healthURL),
               (resp as? HTTPURLResponse)?.statusCode == 200 {
                ready = true
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(ready, "Go relay did not become healthy in time")

        let relayConfig = try XCTUnwrap(
            RelayServerConfiguration(userInput: "ws://127.0.0.1:\(relayPort)", authToken: relayToken)
        )

        // Start a real SwiftDeskHost registered onto the Go relay.
        let hostID = DeviceIdentity()
        let clientID = DeviceIdentity()
        let hostPassword = "relay-e2e-host-password"

        let registeredExp = expectation(description: "Host registered on Go relay")
        let regFlag = LockedTestFlag()
        let inputExp = expectation(description: "Host received input through Go relay")
        let inputFlag = LockedTestFlag()

        let host = SwiftDeskHost(
            configuration: SwiftDeskHostConfiguration(
                files: testFileHandlers(),
                identity: hostID,
                hostName: "Relay Test Mac",
                port: 0,
                password: hostPassword,
                advertiseBonjour: false,
                relay: relayConfig,
                onRelayStatusChange: { online, _ in
                    if online && regFlag.trySet() {
                        registeredExp.fulfill()
                    }
                },
                frameSource: SyntheticFrameSource(width: 640, height: 360, scaleFactor: 2.0),
                onInputEvent: { _ in
                    if inputFlag.trySet() {
                        inputExp.fulfill()
                    }
                }
            )
        )
        _ = try await host.start()
        defer { Task { await host.stop() } }

        await fulfillment(of: [registeredExp], timeout: 8.0)

        // 1. Wrong relay access token must fail cleanly.
        let badTokenRelay = try XCTUnwrap(
            RelayServerConfiguration(userInput: "ws://127.0.0.1:\(relayPort)", authToken: "wrong-token")
        )
        let badClient = SwiftDeskClient(
            configuration: SwiftDeskClientConfiguration(
                identity: clientID,
                clientName: "Bad Token Viewer",
                password: hostPassword
            )
        )
        do {
            _ = try await badClient.connectViaRelay(badTokenRelay, targetDeviceID: hostID.deviceID)
            XCTFail("Expected unauthorized relay rejection")
        } catch {
            // Expected failure
        }

        // 2. Authorized client connects through Go relay -> E2EE X25519 + Ed25519 + HEVC + AAC-ELD + Resize!
        let frameLock = NSLock()
        var initialFrames = 0
        var resizedFrames = 0
        var audioCount = 0
        let initialExp = expectation(description: "Received initial HEVC frames over Go relay")
        let resizedExp = expectation(description: "Received resized HEVC frames over Go relay")
        let audioExp = expectation(description: "Received AAC-ELD audio over Go relay")

        let client = SwiftDeskClient(
            configuration: SwiftDeskClientConfiguration(
                files: testFileHandlers(),
                identity: clientID,
                clientName: "External iPad Viewer",
                password: hostPassword,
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
                    if initialFrames == 3 { initialExp.fulfill() }
                } else if frame.width == 960 && frame.height == 540 {
                    resizedFrames += 1
                    if resizedFrames == 2 { resizedExp.fulfill() }
                }
                frameLock.unlock()
            },
            onAudioPCM: { pcm in
                guard !pcm.isEmpty else { return }
                frameLock.lock()
                audioCount += 1
                let c = audioCount
                frameLock.unlock()
                if c == 2 { audioExp.fulfill() }
            }
        )

        let info = try await client.connectViaRelay(relayConfig, targetDeviceID: hostID.deviceID)
        XCTAssertEqual(info.hostDeviceID, hostID.deviceID)
        XCTAssertEqual(info.hostName, "Relay Test Mac")
        try await checkFileUpload(client)

        let rtt = try await client.ping()
        XCTAssertGreaterThanOrEqual(rtt, 0.0)
        XCTAssertLessThan(rtt, 500.0)

        await fulfillment(of: [initialExp, audioExp], timeout: 10.0)

        try await client.sendInput(.mouseMove(x: 0.4, y: 0.6))
        await fulfillment(of: [inputExp], timeout: 5.0)

        let ack = try await client.requestViewportResize(widthPoints: 480, heightPoints: 270, scaleFactor: 2.0)
        XCTAssertTrue(ack.accepted)
        XCTAssertEqual(ack.actualWidth, 960)
        XCTAssertEqual(ack.actualHeight, 540)
        await fulfillment(of: [resizedExp], timeout: 10.0)

        await client.disconnect()
        await host.stop()
    }

    func testLiveExternalRelayWhenConfigured() async throws {
        guard let liveURL = ProcessInfo.processInfo.environment["SWIFTDESK_LIVE_RELAY_URL"],
              !liveURL.isEmpty else {
            throw XCTSkip("Set SWIFTDESK_LIVE_RELAY_URL to run against a deployed relay.")
        }
        let liveToken = ProcessInfo.processInfo.environment["SWIFTDESK_LIVE_RELAY_TOKEN"] ?? ""
        let relayConfig = try XCTUnwrap(RelayServerConfiguration(userInput: liveURL, authToken: liveToken))

        let hostID = DeviceIdentity()
        let clientID = DeviceIdentity()
        let hostPassword = "live-smoke-password"

        let regExp = expectation(description: "Registered on live relay")
        let regFlag = LockedTestFlag()
        let host = SwiftDeskHost(
            configuration: SwiftDeskHostConfiguration(
                identity: hostID,
                hostName: "Live Smoke Mac",
                port: 0,
                password: hostPassword,
                advertiseBonjour: false,
                relay: relayConfig,
                onRelayStatusChange: { online, _ in
                    if online && regFlag.trySet() { regExp.fulfill() }
                },
                frameSource: SyntheticFrameSource(width: 640, height: 360, scaleFactor: 2.0)
            )
        )
        _ = try await host.start()
        defer { Task { await host.stop() } }
        await fulfillment(of: [regExp], timeout: 10.0)

        let frameExp = expectation(description: "Received HEVC frame via live WSS relay")
        let frameFlag = LockedTestFlag()
        let client = SwiftDeskClient(
            configuration: SwiftDeskClientConfiguration(
                identity: clientID,
                clientName: "Live Smoke Viewer",
                password: hostPassword
            )
        )
        client.setCallbacks(onVideoFrame: { frame in
            if frame.width == 640 && frame.height == 360 && frameFlag.trySet() {
                frameExp.fulfill()
            }
        })

        let info = try await client.connectViaRelay(relayConfig, targetDeviceID: hostID.deviceID)
        XCTAssertEqual(info.hostDeviceID, hostID.deviceID)
        let rtt = try await client.ping()
        print("LIVE RELAY RTT via \(liveURL): \(String(format: "%.1f", rtt)) ms")
        await fulfillment(of: [frameExp], timeout: 15.0)
        await client.disconnect()
        await host.stop()
    }
}

private final class LockedTestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func trySet() -> Bool {
        lock.withLock {
            if flag { return false }
            flag = true
            return true
        }
    }
}

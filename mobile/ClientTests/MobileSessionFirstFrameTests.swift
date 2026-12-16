// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import XCTest
@testable import ScreenSwoop

@MainActor
final class MobileSessionFirstFrameTests: XCTestCase {
    func testFirstFrameTimeoutTerminatesWithoutAutoReconnectAndIgnoresStaleGeneration() async throws {
        let session = MobileSession()

        // A stale timer from an earlier session generation must not affect the active session.
        let firstGen = UUID()
        session.simulateAwaitingFrameForTesting(generation: firstGen)
        session.watchFirstFrame(generation: firstGen, client: nil,
                                retryAfter: .milliseconds(5), timeout: .milliseconds(25))

        let secondGen = UUID()
        session.simulateAwaitingFrameForTesting(generation: secondGen)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(session.phase, .awaitingFrame)
        XCTAssertTrue(session.showsDesktop)
        XCTAssertTrue(session.canReconnect)

        // When the active awaitingFrame session times out, it must enter .failed instead of
        // reconnecting in place (even though showsDesktop && canReconnect were both true).
        session.watchFirstFrame(generation: secondGen, client: nil,
                                retryAfter: .milliseconds(5), timeout: .milliseconds(25))
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(session.phase, .failed("Timed out waiting for the remote screen. Please reconnect."))
        XCTAssertFalse(session.showsDesktop)
        XCTAssertFalse(session.canReconnect)
    }
}

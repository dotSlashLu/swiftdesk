import XCTest
@testable import SwiftDesk

@MainActor
final class AdaptiveDisplayFeedbackTests: XCTestCase {
    func testFirstFrameTimeoutOnlyClosesTheWaitingSession() async throws {
        let core = CoreClient()
        core.isPreview = true
        let first = UUID()
        core.simulatePreviewSessionConnected(session: first)
        core.watchFirstFrame(for: first, retryAfter: .milliseconds(1), timeout: .milliseconds(10))
        let second = UUID()
        core.simulatePreviewSessionConnected(session: second)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(core.sessionID, second)

        core.watchFirstFrame(for: second, retryAfter: .milliseconds(1), timeout: .milliseconds(10))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(core.sessionID)
        XCTAssertFalse(core.sessionReady)
        XCTAssertEqual(core.connectionState, "failed")
        XCTAssertEqual(core.lastError, "Timed out waiting for the remote screen. Please reconnect.")
    }

    func testResizeFailureSurvivesVideoProgressAndStaleRepliesCannotReplaceRetryResult() async throws {
        let core = CoreClient()
        core.isPreview = true
        core.usePreviewStatus()
        let session = UUID()
        core.simulatePreviewSessionConnected(session: session)

        core.sendViewport(session: session, width: 1400, height: 800)
        core.applyResizeOutcome(session: session, requestID: 1, error: "The virtual display could not resize")
        XCTAssertEqual(core.displayError, "The virtual display could not resize")

        core.sendViewport(session: session, width: 800, height: 1200)
        core.applyResizeOutcome(session: session, requestID: 2, error: nil)
        XCTAssertNil(core.displayError)

        // Late failure from request 1 must not overwrite successful request 2.
        core.applyResizeOutcome(session: session, requestID: 1, error: "Older resize failed")
        XCTAssertNil(core.displayError, "A late error must not replace the newer successful resize")

        core.closeSession()
        XCTAssertNil(core.displayError)
    }
}

import XCTest
@testable import SwiftDesk

@MainActor
final class AdaptiveDisplayFeedbackTests: XCTestCase {
    func testResizeFailureSurvivesVideoProgressAndStaleRepliesCannotReplaceRetryResult() async throws {
        let core = CoreClient()
        core.isPreview = true
        core.usePreviewStatus()
        let session = UUID()
        func receive(_ value: [String: Any]) throws {
            core.handle(try JSONSerialization.data(withJSONObject: value))
        }
        func event(_ name: String, _ data: [String: Any] = [:]) throws {
            var payload = data
            payload["session_id"] = session.uuidString
            try receive(["event": name, "data": payload])
        }
        core.startSession(peer: "mock", password: "", forceRelay: false)
        try receive(["id": 1, "result": ["session_id": session.uuidString]])
        try event("session.connected")

        core.sendViewport(session: session, width: 1400, height: 800)
        try receive(["id": 2, "result": [:]])
        try event("session.display_state", ["request_id": 1, "error": "The virtual display could not resize"])
        XCTAssertNotNil(core.displayError)
        try event("session.first_frame")
        XCTAssertEqual(core.displayError, "The virtual display could not resize",
                       "A frame from the old display does not mean auto-fit succeeded")

        core.sendViewport(session: session, width: 800, height: 1200)
        try receive(["id": 3, "result": [:]])
        try event("session.display_state", ["request_id": 2, "error": ""])
        XCTAssertNil(core.displayError)
        try event("session.display_state", ["request_id": 1, "error": "Older resize failed"])
        XCTAssertNil(core.displayError, "A late error must not replace the newer successful resize")
        core.closeSession()
        try receive(["id": 4, "result": [:]])
        XCTAssertNil(core.displayError)
    }
}

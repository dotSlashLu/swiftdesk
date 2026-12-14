import AppKit
import XCTest
@testable import SwiftDesk

@MainActor
final class RemoteViewLayoutTests: XCTestCase {
    func testImageLayerFollowsRepeatedPortraitAndLandscapeResizes() async throws {
        let view = RemoteViewNSView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        let imageLayer = try XCTUnwrap(view.layer?.sublayers?.first)
        for size in [NSSize(width: 500, height: 1000), NSSize(width: 1400, height: 600),
                     NSSize(width: 900, height: 700), NSSize(width: 800, height: 500)] {
            view.setFrameSize(size)
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(imageLayer.frame, view.bounds, "The image must be centered in the current content area, including after a tall resize")
        }
    }

    func testLeavingKeyboardInputReleasesShortcutInOrder() async throws {
        let view = RemoteViewNSView()
        var forwarded: [[String: Any]] = []
        view.onInput = { payload in
            forwarded.append(payload)
            return true
        }
        view.acceptsKeyboardInput = true
        let commandDown = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 55, keyDown: true))
        let spaceDown = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true))
        spaceDown.flags = .maskCommand
        view.flagsChanged(with: try XCTUnwrap(NSEvent(cgEvent: commandDown)))
        let space = try XCTUnwrap(NSEvent(cgEvent: spaceDown))
        view.keyDown(with: space)

        view.acceptsKeyboardInput = false
        view.keyDown(with: space)
        XCTAssertEqual(forwarded.compactMap { $0["chr"] as? Int }, [55, 49, 49, 55])
        XCTAssertEqual(forwarded.compactMap { $0["down"] as? Bool }, [true, true, false, false])
        XCTAssertEqual(forwarded.compactMap { $0["command"] as? Bool }, [true, true, true, false])
    }
}

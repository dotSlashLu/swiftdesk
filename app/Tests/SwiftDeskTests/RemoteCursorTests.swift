import AppKit
import XCTest
@testable import SwiftDesk

@MainActor
final class RemoteCursorTests: XCTestCase {
    private func makeCursorData(
        id: String,
        width: Int = 4,
        height: Int = 4,
        hotX: Int = 1,
        hotY: Int = 2,
        scale: Double = 1.0
    ) -> RemoteCursorData {
        var rgba = Data(repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: rgba.count, by: 4) {
            rgba[i] = 255
            rgba[i + 1] = 255
            rgba[i + 2] = 255
            rgba[i + 3] = 255
        }
        return RemoteCursorData(
            id: id,
            width: width,
            height: height,
            hotX: hotX,
            hotY: hotY,
            scale: scale,
            rgba: rgba
        )
    }

    func testParseAndBuildRetinaCursorPreservesPointSizeAndHotspot() throws {
        let width = 56
        let height = 80
        let rgba = Data(repeating: 0xFF, count: width * height * 4)
        let payload: [String: Any] = [
            "id": "9001",
            "width": width,
            "height": height,
            "hotx": 10,
            "hoty": 12,
            "scale": 2.0,
            "rgba_base64": rgba.base64EncodedString(),
        ]

        let parsed = try XCTUnwrap(RemoteCursorData.parse(payload))
        XCTAssertEqual(parsed.id, "9001")
        XCTAssertEqual(parsed.scale, 2.0)

        let cursor = try XCTUnwrap(parsed.makeCursor())
        XCTAssertEqual(cursor.image.size, NSSize(width: 28, height: 40))
        XCTAssertEqual(cursor.hotSpot, NSPoint(x: 5, y: 6))
    }

    func testParseDefaultsMissingOrInvalidScaleAndRejectsMalformedPayloads() {
        let rgba = Data(repeating: 0x80, count: 16).base64EncodedString()
        let parsed = RemoteCursorData.parse([
            "id": "1",
            "width": 2,
            "height": 2,
            "hotx": 0,
            "hoty": 0,
            "scale": 0.0,
            "rgba_base64": rgba,
        ])
        XCTAssertEqual(parsed?.scale, 1.0)

        // Wrong byte length
        XCTAssertNil(RemoteCursorData.parse([
            "id": "2",
            "width": 2,
            "height": 2,
            "hotx": 0,
            "hoty": 0,
            "rgba_base64": Data(repeating: 0, count: 4).base64EncodedString(),
        ]))

        // Out-of-range dimensions
        XCTAssertNil(RemoteCursorData.parse([
            "id": "3",
            "width": 0,
            "height": 2,
            "hotx": 0,
            "hoty": 0,
            "rgba_base64": "",
        ]))
        XCTAssertNil(RemoteCursorData.parse([
            "id": "4",
            "width": 513,
            "height": 1,
            "hotx": 0,
            "hoty": 0,
            "rgba_base64": Data(repeating: 0, count: 513 * 4).base64EncodedString(),
        ]))
    }

    func testCacheEvictsSingleUseDynamicCursorsBeforeReusedSystemCursors() throws {
        var cache = RemoteCursorCache(maxEntries: 4)

        let arrow = try XCTUnwrap(cache.storeAndSelect(makeCursorData(id: "arrow")))
        let ibeam = try XCTUnwrap(cache.storeAndSelect(makeCursorData(id: "ibeam")))
        // Touch both once more so they are recognized as reusable system cursors.
        XCTAssertTrue(cache.select(id: "arrow") === arrow)
        XCTAssertTrue(cache.select(id: "ibeam") === ibeam)

        // Flood with 20 transient Cmd+Shift+4 coordinate crosshairs (each seen only once).
        for step in 0..<20 {
            XCTAssertNotNil(cache.storeAndSelect(makeCursorData(id: "crosshair-\(step)")))
        }

        XCTAssertEqual(cache.count, 4)
        // Reusable arrow and I-beam cursors survive the transient burst.
        XCTAssertTrue(cache.select(id: "arrow") === arrow)
        XCTAssertTrue(cache.select(id: "ibeam") === ibeam)
    }

    func testCacheSelectUnknownIDFallsBackToNil() {
        var cache = RemoteCursorCache(maxEntries: 8)
        XCTAssertNotNil(cache.storeAndSelect(makeCursorData(id: "crosshair")))
        XCTAssertNotNil(cache.activeCursor)

        XCTAssertNil(cache.select(id: "evicted-or-unknown"))
        XCTAssertNil(cache.activeCursor)
        XCTAssertNil(cache.activeID)
    }

    func testCoreClientCursorCallbacksParseAndDispatch() throws {
        let client = CoreClient()
        var receivedData: [RemoteCursorData] = []
        var receivedIDs: [String] = []
        client.onCursorData = { receivedData.append($0) }
        client.onCursorID = { receivedIDs.append($0) }

        let parsed = try XCTUnwrap(RemoteCursorData.parse([
            "id": "c-1",
            "width": 2,
            "height": 2,
            "hotx": 1,
            "hoty": 1,
            "scale": 2.0,
            "rgba_base64": Data(repeating: 0xFF, count: 16).base64EncodedString(),
        ]))
        client.onCursorData?(parsed)
        client.onCursorID?("c-1")

        XCTAssertEqual(receivedData.count, 1)
        XCTAssertEqual(receivedData.first?.id, "c-1")
        XCTAssertEqual(receivedData.first?.scale, 2.0)
        XCTAssertEqual(receivedIDs, ["c-1"])
    }
}

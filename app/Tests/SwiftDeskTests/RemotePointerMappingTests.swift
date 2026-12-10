import CoreGraphics
import XCTest
@testable import SwiftDesk

final class RemotePointerMappingTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 0, width: 800, height: 800)
    private let frame = CGSize(width: 1600, height: 900)

    func testClickUsesLetterboxedImageAndNegativeDesktopOrigin() throws {
        let point = try XCTUnwrap(RemotePointerMapping.point(
            CGPoint(x: 400, y: 600), in: bounds,
            frameSize: frame, origin: CGPoint(x: -1600, y: -200)
        ))
        XCTAssertEqual(point.0, -800)
        XCTAssertEqual(point.1, -150)
    }

    func testBlackBarIgnoresClicksAndClampsAnOngoingDrag() throws {
        let pointInBlackBar = CGPoint(x: 400, y: 700)
        XCTAssertNil(RemotePointerMapping.point(pointInBlackBar, in: bounds, frameSize: frame, origin: .zero))
        let point = try XCTUnwrap(RemotePointerMapping.point(
            pointInBlackBar, in: bounds, frameSize: frame, origin: CGPoint(x: 1920, y: 40), clamp: true
        ))
        XCTAssertEqual(point.0, 2720)
        XCTAssertEqual(point.1, 40)
    }
}

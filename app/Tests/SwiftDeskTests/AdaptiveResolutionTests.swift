import XCTest
@testable import SwiftDesk

final class AdaptiveResolutionTests: XCTestCase {
    func testFivePresetsIncreaseResolutionOnTheSameWindow() throws {
        let viewport = CGSize(width: 960, height: 600)
        let sizes = try AdaptiveResolution.allCases.map { option in
            try XCTUnwrap(option.viewportSize(for: viewport, displayScale: 1))
        }

        XCTAssertEqual(sizes, [
            CGSize(width: 1024, height: 640),
            CGSize(width: 1280, height: 800),
            CGSize(width: 1440, height: 900),
            CGSize(width: 1920, height: 1200),
            CGSize(width: 2560, height: 1600),
        ])
    }

    func testPresetFollowsPortraitWindowAspectRatio() {
        let viewport = CGSize(width: 720, height: 960)

        XCTAssertEqual(AdaptiveResolution.smallText.viewportSize(for: viewport, displayScale: 2),
                       CGSize(width: 1440, height: 1920))
    }

    func testMoreSpaceUsesNativePixelsOnLargeRetinaWindows() {
        let viewport = CGSize(width: 2304, height: 1440)

        XCTAssertEqual(AdaptiveResolution.moreSpace.viewportSize(for: viewport, displayScale: 2),
                       CGSize(width: 4608, height: 2880))
    }

    func testExistingBandwidthOptionsLoadAsResolutionPresets() {
        XCTAssertEqual(AdaptiveResolution(rawValue: "low"), .largerText)
        XCTAssertEqual(AdaptiveResolution(rawValue: "balanced"), .standard)
        XCTAssertEqual(AdaptiveResolution(rawValue: "high"), .moreSpace)
    }

    func testRetinaSharpnessAndImageQualityRPCValues() {
        XCTAssertEqual(RetinaSharpness.allCases.map(\.rpcValue), ["auto", "on", "off"])
        XCTAssertEqual(StreamImageQuality.allCases.map(\.rpcValue), ["best", "balanced", "low"])
    }
}

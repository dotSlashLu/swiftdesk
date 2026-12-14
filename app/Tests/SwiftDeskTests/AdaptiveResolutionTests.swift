import XCTest
@testable import SwiftDesk

final class AdaptiveResolutionTests: XCTestCase {
    func testFivePresetsFollowTheMacOS4KReferenceSpacing() throws {
        let viewport = CGSize(width: 960, height: 600)
        let sizes = try AdaptiveResolution.allCases.map { option in
            try XCTUnwrap(option.viewportSize(for: viewport))
        }

        XCTAssertEqual(sizes, [
            CGSize(width: 1204, height: 753),
            CGSize(width: 1536, height: 960),
            CGSize(width: 1844, height: 1153),
            CGSize(width: 2048, height: 1280),
            CGSize(width: 2406, height: 1504),
        ])
    }

    func testPresetFollowsPortraitWindowAspectRatio() {
        let viewport = CGSize(width: 720, height: 960)

        XCTAssertEqual(AdaptiveResolution.smallText.viewportSize(for: viewport),
                       CGSize(width: 1536, height: 2048))
    }

    func testRightmostPresetsKeepTheirSpacingInALargeWindow() {
        let viewport = CGSize(width: 3072, height: 1920)

        XCTAssertEqual(AdaptiveResolution.smallText.viewportSize(for: viewport),
                       CGSize(width: 2048, height: 1280))
        XCTAssertEqual(AdaptiveResolution.moreSpace.viewportSize(for: viewport),
                       CGSize(width: 2406, height: 1504))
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

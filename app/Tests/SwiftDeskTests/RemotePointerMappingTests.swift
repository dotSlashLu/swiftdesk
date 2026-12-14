import AppKit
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

    func testTrackpadPhaseMapsAppKitPhasesToCoreGraphicsValues() {
        XCTAssertEqual(TrackpadScrollPhase.cgScrollPhase(.mayBegin), 128)
        XCTAssertEqual(TrackpadScrollPhase.cgScrollPhase(.began), 1)
        XCTAssertEqual(TrackpadScrollPhase.cgScrollPhase(.changed), 2)
        XCTAssertEqual(TrackpadScrollPhase.cgScrollPhase(.ended), 4)
        XCTAssertEqual(TrackpadScrollPhase.cgScrollPhase(.cancelled), 8)
        XCTAssertEqual(TrackpadScrollPhase.cgScrollPhase([]), 0)

        XCTAssertEqual(TrackpadScrollPhase.cgMomentumPhase(.began), 1)
        XCTAssertEqual(TrackpadScrollPhase.cgMomentumPhase(.changed), 2)
        XCTAssertEqual(TrackpadScrollPhase.cgMomentumPhase(.ended), 3)
        XCTAssertEqual(TrackpadScrollPhase.cgMomentumPhase(.cancelled), 3)
        XCTAssertEqual(TrackpadScrollPhase.cgMomentumPhase([]), 0)
    }

    func testScrollAccumulatorEmitsZeroDeltaGestureBoundariesAndAccumulatesChanged() throws {
        var acc = ScrollAccumulator()

        // Zero-delta began/ended boundaries must never be dropped or Chrome swipe breaks.
        let began = try XCTUnwrap(acc.consume(dx: 0, dy: 0, precise: true, scrollPhase: TrackpadScrollPhase.began))
        XCTAssertEqual(began.0, 0)
        XCTAssertEqual(began.1, 0)

        // Sub-pixel changed deltas accumulate until at least 1px.
        XCTAssertNil(acc.consume(dx: 0.4, dy: 0, precise: true, scrollPhase: TrackpadScrollPhase.changed))
        let moved = try XCTUnwrap(acc.consume(dx: 0.7, dy: 0, precise: true, scrollPhase: TrackpadScrollPhase.changed))
        XCTAssertEqual(moved.0, 1)
        XCTAssertEqual(moved.1, 0)

        // Zero-delta ended boundary is still emitted and clears residual sub-pixel fraction.
        let ended = try XCTUnwrap(acc.consume(dx: 0, dy: 0, precise: true, scrollPhase: TrackpadScrollPhase.ended))
        XCTAssertEqual(ended.0, 0)
        XCTAssertEqual(ended.1, 0)

        // Momentum end also passes through with zero delta.
        let momentumEnd = try XCTUnwrap(acc.consume(dx: 0, dy: 0, precise: true, momentumPhase: TrackpadScrollPhase.momentumEnd))
        XCTAssertEqual(momentumEnd.0, 0)
        XCTAssertEqual(momentumEnd.1, 0)
    }

    func testDesktopOriginFallsBackToZeroWhenDisplaysListIsEmpty() {
        let frame = VideoFrame(
            session: UUID(),
            display: 0,
            displayName: "",
            width: 3840,
            height: 2160,
            stride: 3840 * 4,
            seq: 1,
            data: Data()
        )
        XCTAssertEqual(FrameSink.desktopOrigin(for: frame, displays: [], selectedDisplay: 0), .zero)
    }

    @MainActor
    func testFormatSpeedUsesCleanByteKBMBSuffixes() {
        XCTAssertEqual(CoreClient.formatSpeed(bytesPerSecond: 512), "512 B/s")
        XCTAssertEqual(CoreClient.formatSpeed(bytesPerSecond: 420 * 1024), "420 KB/s")
        XCTAssertEqual(CoreClient.formatSpeed(bytesPerSecond: 1.25 * 1024 * 1024), "1.2 MB/s")
    }
}

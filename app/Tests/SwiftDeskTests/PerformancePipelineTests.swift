import AppKit
import CoreVideo
import Metal
import SwiftDeskCore
import SwiftDeskClient
import SwiftDeskHostCore
import XCTest
@testable import SwiftDesk

final class PerformancePipelineTests: XCTestCase {
    func testScrollAccumulatorPreservesSubPixelTrackpadDeltas() {
        var acc = ScrollAccumulator()
        // Three gentle 0.4px trackpad events accumulate to 1px instead of dropping to 0.
        XCTAssertNil(acc.consume(dx: 0, dy: 0.4, precise: true))
        XCTAssertNil(acc.consume(dx: 0, dy: 0.4, precise: true))
        let third = acc.consume(dx: 0, dy: 0.4, precise: true)
        XCTAssertEqual(third?.0, 0)
        XCTAssertEqual(third?.1, 1)
        // Residual 0.2 + 0.8 = 1.0
        let fourth = acc.consume(dx: -0.5, dy: 0.8, precise: true)
        XCTAssertEqual(fourth?.0, 0)
        XCTAssertEqual(fourth?.1, 1)
        // Negative accumulation: -0.5 + -0.6 = -1.1 -> -1
        let fifth = acc.consume(dx: -0.6, dy: 0, precise: true)
        XCTAssertEqual(fifth?.0, -1)
        XCTAssertEqual(fifth?.1, 0)

        // Coarse mouse wheel resets residual and preserves direction without dropping fractional ticks.
        let wheel = acc.consume(dx: 0, dy: -0.2, precise: false)
        XCTAssertEqual(wheel?.0, 0)
        XCTAssertEqual(wheel?.1, -1)
    }

    func testFrameSinkPushesDirectlyWithoutSwiftUIObservableOverhead() {
        let sink = FrameSink()
        var received: [UInt32] = []
        sink.onDirectFrame = { frame in
            if let frame {
                received.append(frame.seq)
            }
        }
        for seq in UInt32(1)...UInt32(120) {
            sink.push(VideoFrame(
                session: nil, display: 0, displayName: "D",
                width: 2, height: 2, stride: 8, seq: seq,
                data: Data(repeating: 255, count: 16)
            ))
        }
        XCTAssertEqual(received.count, 120)
        XCTAssertEqual(sink.seq, 120)
        sink.clear()
        XCTAssertNil(sink.latest)
        XCTAssertEqual(sink.seq, 0)
    }

    func testZeroCopyPixelBufferVideoFrameAndMetalTextureBinding() throws {
        let pixelBuffer = try XCTUnwrap(
            SyntheticFrameSource.makeTestPatternBuffer(width: 64, height: 36, frameIndex: 1)
        )
        let frame = VideoFrame(
            session: nil,
            display: 0,
            displayName: "HEVC",
            width: 64,
            height: 36,
            stride: CVPixelBufferGetBytesPerRow(pixelBuffer),
            seq: 42,
            data: Data(),
            pixelBuffer: pixelBuffer
        )

        let image = try XCTUnwrap(frame.makeImage())
        XCTAssertEqual(image.width, 64)
        XCTAssertEqual(image.height, 36)

        if let device = MTLCreateSystemDefaultDevice(),
           let pool = MetalPixelBufferTexturePool(device: device)
        {
            let tex = pool.makeTexture(from: pixelBuffer)
            XCTAssertNotNil(tex, "IOSurface-backed CVPixelBuffer must bind zero-copy MTLTexture")
            XCTAssertEqual(tex?.width, 64)
            XCTAssertEqual(tex?.height, 36)
        }
    }
}

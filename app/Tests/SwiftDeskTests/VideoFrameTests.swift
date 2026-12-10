import CoreGraphics
import XCTest
@testable import SwiftDesk

final class VideoFrameTests: XCTestCase {
    func testRendersBGRAWithPaddedRows() throws {
        let frame = VideoFrame(
            session: nil, display: 0, displayName: "Test", width: 2, height: 2, stride: 12, seq: 0,
            data: Data([
                0, 0, 255, 0,       0, 255, 255, 255,   17, 32, 80, 81,
                0, 255, 0, 255,     255, 0, 0, 255,     19, 31, 55, 99,
            ])
        )
        let image = try XCTUnwrap(frame.makeImage())
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 2, height: 2))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        let pixels = Array(UnsafeBufferPointer(start: bytes, count: 16))
        XCTAssertEqual(pixels, [
            255, 0, 0, 255, 255, 255, 0, 255,
            0, 255, 0, 255, 0, 0, 255, 255,
        ])
    }
}

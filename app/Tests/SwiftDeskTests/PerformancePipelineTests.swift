import AppKit
import Metal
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

    func testShmVideoRingZeroCopyMappingAndMetalBufferBinding() throws {
        let pageSize = Int(getpagesize())
        let slotSize = max(pageSize * 4, 65536)
        let slots = 3
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftdesk-shm-test-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: url) }

        var backing = Data(repeating: 0, count: slots * slotSize)
        // Write a 2x2 BGRA frame (stride 256) into slot 1.
        let slot1 = slotSize
        backing[slot1 + 0] = 0x10 // B
        backing[slot1 + 1] = 0x20 // G
        backing[slot1 + 2] = 0x30 // R
        backing[slot1 + 3] = 0xFF // A
        try backing.write(to: url)

        let ring = try ShmVideoRing(path: url.path, slots: slots, slotSize: slotSize, generation: 7)
        let frame = VideoFrame(
            session: nil, display: 0, displayName: "SHM",
            width: 2, height: 2, stride: 256, seq: 42,
            data: Data(),
            shm: ShmFrameRef(ring: ring, slot: 1, generation: 7)
        )

        let image = try XCTUnwrap(frame.makeImage())
        XCTAssertEqual(image.width, 2)
        XCTAssertEqual(image.height, 2)

        if let device = MTLCreateSystemDefaultDevice() {
            let buffer = ring.metalBuffer(for: device)
            XCTAssertNotNil(buffer, "Page-aligned SHM ring must bind zero-copy MTLBuffer")
            if let buffer {
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm, width: 2, height: 2, mipmapped: false
                )
                desc.storageMode = .shared
                desc.usage = .shaderRead
                let align = max(16, device.minimumLinearTextureAlignment(for: .bgra8Unorm))
                let stride = ((2 * 4) + align - 1) & ~(align - 1)
                let tex = buffer.makeTexture(descriptor: desc, offset: slotSize, bytesPerRow: stride)
                XCTAssertNotNil(tex, "SHM slot must bind zero-copy linear MTLTexture")
            }
        }
    }
}

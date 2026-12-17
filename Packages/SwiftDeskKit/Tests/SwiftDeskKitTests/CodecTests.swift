// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CoreMedia
import CoreVideo
import Foundation
import Metal
import XCTest
@testable import SwiftDeskCore
@testable import SwiftDeskKit

final class CodecTests: XCTestCase {
    func testReconfigureFailureInvalidatesEncoderConsistently() throws {
        let encoder = try HardwareVideoEncoder(configuration: .init(width: 640, height: 360)) { _ in }
        let frame = try XCTUnwrap(SyntheticFrameSource.makeTestPatternBuffer(width: 640, height: 360, frameIndex: 0))
        try encoder.encode(pixelBuffer: frame, presentationTime: .zero)

        // Trigger a session-creation failure via invalid 0x0 dimensions; encoder must invalidate cleanly.
        XCTAssertThrowsError(try encoder.reconfigure(.init(width: 0, height: 0)))
        XCTAssertFalse(encoder.isStalled)
        XCTAssertThrowsError(try encoder.encode(pixelBuffer: frame, presentationTime: CMTime(value: 1, timescale: 60)))
        XCTAssertThrowsError(try encoder.reconfigure(.init(width: 640, height: 360)))
    }

    func testPipelined4KSubmitPreservesOrderAndSustainsThroughput() throws {
        // Lazy init + invalidate before any frame should succeed cleanly without touching VT.
        let unused = try HardwareVideoEncoder(configuration: .init(width: 3840, height: 2160)) { _ in }
        XCTAssertFalse(unused.isStalled)
        unused.invalidate()

        let frame = try XCTUnwrap(SyntheticFrameSource.makeTestPatternBuffer(width: 3840, height: 2160, frameIndex: 0))
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            private var indices: [UInt64] = []
            private var pts: [UInt64] = []
            func append(_ packet: VideoPacket) -> Int {
                lock.withLock {
                    indices.append(packet.frameIndex)
                    pts.append(packet.presentationTimeMicros)
                    return indices.count
                }
            }
            func snapshot() -> ([UInt64], [UInt64]) {
                lock.withLock { (indices, pts) }
            }
        }
        let recorder = Recorder()
        let targetFrames = 60
        let warmupDone = DispatchSemaphore(value: 0)
        let allDone = expectation(description: "Pipelined 4K frames complete in strict order")

        let encoder = try HardwareVideoEncoder(configuration: .init(width: 3840, height: 2160, fps: 60)) { packet in
            let count = recorder.append(packet)
            if count == 1 { warmupDone.signal() }
            if count == targetFrames + 1 { allDone.fulfill() }
        }

        // First frame creates the VT session lazily and completes synchronously.
        encoder.submit(pixelBuffer: frame, presentationTime: CMTime(value: 0, timescale: 60)) {
            XCTFail(String(describing: $0))
        }
        XCTAssertEqual(warmupDone.wait(timeout: .now() + 5), .success)

        // Pace steady-state 4K frames at 60fps; with 2-in-flight pipelining, all frames should complete
        // smoothly in strict FIFO order without stalling.
        let clock = ContinuousClock()
        let start = clock.now
        for i in 1...targetFrames {
            encoder.submit(pixelBuffer: frame, presentationTime: CMTime(value: Int64(i), timescale: 60)) {
                XCTFail(String(describing: $0))
            }
            Thread.sleep(forTimeInterval: 0.0155)
        }
        wait(for: [allDone], timeout: 5)
        let elapsed = clock.now - start
        let elapsedSec = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        encoder.flush()
        XCTAssertFalse(encoder.isStalled)
        encoder.invalidate()

        let (indices, pts) = recorder.snapshot()
        XCTAssertEqual(indices.count, targetFrames + 1)
        XCTAssertEqual(indices, Array(0..<UInt64(indices.count)))
        for idx in 1..<pts.count {
            XCTAssertGreaterThan(pts[idx], pts[idx - 1])
        }
        // 60 paced 4K frames should finish well under 2.0s (expect ~1.0s at 60fps).
        XCTAssertLessThan(elapsedSec, 2.0, "4K pipelined submit took \(elapsedSec)s for \(targetFrames) frames")
    }

    func testHEVCRapidRetinaResizeAndKeyframeReplay() throws {
        let physical = try XCTUnwrap(SyntheticFrameSource.makeTestPatternBuffer(width: 3840, height: 2160, frameIndex: 0))
        let virtual = try XCTUnwrap(SyntheticFrameSource.makeTestPatternBuffer(width: 3840, height: 3180, frameIndex: 1))
        let last = expectation(description: "Last forced keyframe after repeated Retina changes")
        let encoder = try HardwareVideoEncoder(configuration: .init(width: 3840, height: 2160)) { packet in
            XCTAssertTrue(packet.isKeyframe)
            XCTAssertFalse(packet.parameterSets.isEmpty)
            if packet.frameIndex == 23 { last.fulfill() }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            for i in 0..<24 {
                encoder.setQualityReduction(Double(i % 6) * 0.065)
                encoder.updateFPS(i.isMultiple(of: 2) ? 60 : 30)
                encoder.requestKeyframe()
                do {
                    try encoder.encode(pixelBuffer: (i / 3).isMultiple(of: 2) ? physical : virtual,
                                       presentationTime: CMTime(value: Int64(i), timescale: 1000))
                } catch {
                    XCTFail(String(describing: error))
                    return
                }
            }
        }
        wait(for: [last], timeout: 15)
        encoder.invalidate()
    }

    func testBusyEncoderKeepsOnlyNewestFrameAndAppliesResizeAsKeyframe() throws {
        let first = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let resized = expectation(description: "Newest frame after a burst")
        let encoder = try HardwareVideoEncoder(configuration: .init(width: 640, height: 360)) { packet in
            if packet.frameIndex == 0 {
                first.signal()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            } else {
                XCTAssertEqual(packet.frameIndex, 1)
                XCTAssertEqual(packet.width, 960)
                XCTAssertEqual(packet.height, 540)
                XCTAssertTrue(packet.isKeyframe)
                XCTAssertFalse(packet.parameterSets.isEmpty)
                resized.fulfill()
            }
        }
        let small = try XCTUnwrap(SyntheticFrameSource.makeTestPatternBuffer(width: 640, height: 360, frameIndex: 0))
        let large = try XCTUnwrap(SyntheticFrameSource.makeTestPatternBuffer(width: 960, height: 540, frameIndex: 1))
        encoder.submit(pixelBuffer: small, presentationTime: .zero) { XCTFail(String(describing: $0)) }
        XCTAssertEqual(first.wait(timeout: .now() + 5), .success)
        for i in 1...100 {
            encoder.updateFPS(i)
            encoder.setQualityReduction(Double(i % 8) * 0.065)
            encoder.updateBitrate(i * 200_000)
            encoder.submit(pixelBuffer: i == 100 ? large : small, presentationTime: CMTime(value: Int64(i), timescale: 60)) {
                XCTFail(String(describing: $0))
            }
        }
        release.signal()
        wait(for: [resized], timeout: 5)
        encoder.flush()
    }

    func testInvalidateDoesNotWaitForBusyEncoderOrRestartFromLateFrames() throws {
        let first = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let encoder = try HardwareVideoEncoder(configuration: .init(width: 320, height: 180)) { packet in
            XCTAssertEqual(packet.frameIndex, 0)
            first.signal()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
        }
        let buffer = try XCTUnwrap(SyntheticFrameSource.makeTestPatternBuffer(width: 320, height: 180, frameIndex: 0))
        encoder.submit(pixelBuffer: buffer, presentationTime: .zero) { XCTFail(String(describing: $0)) }
        XCTAssertEqual(first.wait(timeout: .now() + 5), .success)
        encoder.submit(pixelBuffer: buffer, presentationTime: .zero) { XCTFail(String(describing: $0)) }
        encoder.invalidate()
        encoder.invalidate()
        release.signal()
        encoder.flush()
        XCTAssertThrowsError(try encoder.encode(pixelBuffer: buffer, presentationTime: .zero))
    }

    func testHEVCHardwareEncodeDecodeAndMetalZeroCopy() throws {
        let lock = NSLock()
        var encodedPackets: [VideoPacket] = []
        var decodedFrames: [DecodedVideoFrame] = []

        let decoder = HardwareVideoDecoder { frame in
            lock.lock()
            decodedFrames.append(frame)
            lock.unlock()
        }

        let encoder = try HardwareVideoEncoder(
            configuration: HardwareVideoEncoder.Configuration(
                codec: .hevc,
                width: 640,
                height: 360,
                scaleFactorPercent: 200,
                fps: 60,
                bitrateBps: 4_000_000
            )
        ) { packet in
            lock.lock()
            encodedPackets.append(packet)
            lock.unlock()
            try? decoder.decode(packet)
        }

        for idx in 0..<10 {
            let pb = try XCTUnwrap(SyntheticFrameSource.makeTestPatternBuffer(width: 640, height: 360, frameIndex: UInt64(idx)))
            let pts = CMTime(value: CMTimeValue(idx * 16_666), timescale: 1_000_000)
            try encoder.encode(pixelBuffer: pb, presentationTime: pts)
        }

        encoder.flush()
        decoder.waitForAsynchronousFrames()

        lock.lock()
        let packetCount = encodedPackets.count
        let firstPacket = encodedPackets.first
        let frames = decodedFrames
        lock.unlock()

        XCTAssertEqual(packetCount, 10)
        XCTAssertEqual(firstPacket?.isKeyframe, true)
        XCTAssertFalse(firstPacket?.parameterSets.isEmpty ?? true)
        XCTAssertEqual(frames.count, 10)
        XCTAssertEqual(frames.first?.width, 640)
        XCTAssertEqual(frames.first?.height, 360)

        // Verify zero-copy Metal texture creation from decoded CVPixelBuffer
        if let metalDevice = MTLCreateSystemDefaultDevice(),
           let pool = MetalPixelBufferTexturePool(device: metalDevice),
           let sampleFrame = frames.last {
            let texture = pool.makeTexture(from: sampleFrame.pixelBuffer)
            XCTAssertNotNil(texture)
            XCTAssertEqual(texture?.width, 640)
            XCTAssertEqual(texture?.height, 360)
        }
    }

    func testAudioToolboxAACELDRoundTrip() throws {
        let encoder = try AudioToolboxEncoder(bitrateBps: 128_000)
        let decoder = try AudioToolboxDecoder()

        let frames = AudioToolboxEncoder.framesPerPacket
        var pcm = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            let v = Float(sin(2.0 * .pi * 440.0 * Double(i) / AudioToolboxEncoder.sampleRate) * 0.5)
            pcm[i * 2] = v
            pcm[i * 2 + 1] = v
        }

        var decodedSampleCount = 0
        for seq in 0..<5 {
            let packet = try encoder.encode(pcmFloatInterleaved: pcm, presentationTimeMicros: UInt64(seq * 10_666))
            XCTAssertEqual(packet.codec, .aacELD)
            XCTAssertGreaterThan(packet.payload.count, 0)
            let out = try decoder.decode(packet)
            decodedSampleCount += out.count
        }
        XCTAssertGreaterThan(decodedSampleCount, 0)
    }
}

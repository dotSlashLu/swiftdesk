// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CoreMedia
import CoreVideo
import Foundation
import Metal
import XCTest
@testable import SwiftDeskKit

final class CodecTests: XCTestCase {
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

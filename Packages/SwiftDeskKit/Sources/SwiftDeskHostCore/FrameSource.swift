// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CoreMedia
import CoreVideo
import Foundation
import SwiftDeskCore

/// Abstraction over a video + audio capture source for `SwiftDeskHost`.
/// Real hosts use `ScreenCaptureEngine` (macOS ScreenCaptureKit); automated tests and UI preview
/// mode use `SyntheticFrameSource` with zero screen-recording permission required.
public protocol HostFrameSource: AnyObject, Sendable {
    func selectPhysicalDisplay(_ id: UInt32) async throws
    func availableDisplays() async -> [DisplayDescriptor]
    func start(
        displayID: UInt32?,
        targetFPS: Int,
        audioEnabled: Bool,
        onVideoFrame: @escaping @Sendable (CVPixelBuffer, CMTime, UInt16) -> Void,
        onAudioPCM: @escaping @Sendable ([Float], UInt64) -> Void
    ) async throws
    func resizeViewport(_ request: ViewportResizeRequest) async -> ViewportResizeAck
    func updateTargetFPS(_ fps: Int) async
    func reemitLastFrame()
    func stop() async
}

public extension HostFrameSource {
    func reemitLastFrame() {}
    func selectPhysicalDisplay(_ id: UInt32) async throws {}
}

/// Deterministic animated BGRA test pattern + optional 440Hz sine audio generator.
/// Runs headless without macOS Screen Recording permissions so CI and unit tests can validate
/// the full VideoToolbox HEVC + AudioToolbox AAC-ELD + QUIC + Metal pipeline.
public final class SyntheticFrameSource: HostFrameSource, @unchecked Sendable {
    private let lock = NSLock()
    private var width: Int
    private var height: Int
    private var scaleFactor: Double
    private var targetFPS: Int = 60
    private var timerTask: Task<Void, Never>?
    private var frameCount: UInt64 = 0
    private var audioSampleOffset: UInt64 = 0

    public init(width: Int = 1280, height: Int = 720, scaleFactor: Double = 2.0) {
        self.width = max(64, width & ~1)
        self.height = max(64, height & ~1)
        self.scaleFactor = scaleFactor
    }

    public func availableDisplays() async -> [DisplayDescriptor] {
        let (w, h, scale) = lock.withLock { (width, height, scaleFactor) }
        return [
            DisplayDescriptor(
                id: 1,
                name: "ScreenSwoop Synthetic Display",
                width: w,
                height: h,
                scaleFactor: scale,
                isVirtual: true,
                isPrimary: true
            )
        ]
    }

    public func start(
        displayID: UInt32?,
        targetFPS: Int,
        audioEnabled: Bool,
        onVideoFrame: @escaping @Sendable (CVPixelBuffer, CMTime, UInt16) -> Void,
        onAudioPCM: @escaping @Sendable ([Float], UInt64) -> Void
    ) async throws {
        await stop()
        let fps = max(1, min(targetFPS, 120))
        lock.withLock { self.targetFPS = fps }

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let startTime = DispatchTime.now().uptimeNanoseconds
            while !Task.isCancelled {
                guard let self else { break }
                let (w, h, scalePct, idx, currentFPS) = self.lock.withLock { () -> (Int, Int, UInt16, UInt64, Int) in
                    let i = self.frameCount
                    self.frameCount += 1
                    return (self.width, self.height, UInt16((self.scaleFactor * 100.0).rounded()), i, self.targetFPS)
                }

                let elapsedNanos = DispatchTime.now().uptimeNanoseconds - startTime
                let pts = CMTime(value: CMTimeValue(elapsedNanos / 1_000), timescale: 1_000_000)

                if let pb = Self.makeTestPatternBuffer(width: w, height: h, frameIndex: idx) {
                    onVideoFrame(pb, pts, scalePct)
                }

                if audioEnabled {
                    let pcm = self.makeAudioChunk(frames: AudioToolboxEncoder.framesPerPacket)
                    onAudioPCM(pcm, elapsedNanos / 1_000)
                }

                let intervalNanos = UInt64(1_000_000_000 / max(1, currentFPS))
                try? await Task.sleep(nanoseconds: intervalNanos)
            }
        }
        lock.withLock {
            timerTask = task
        }
    }

    public func resizeViewport(_ request: ViewportResizeRequest) async -> ViewportResizeAck {
        let clampedScale = max(1.0, min(request.scaleFactor, 3.0))
        let pxW = max(320, min(Int((Double(request.widthPoints) * clampedScale).rounded()) & ~1, 5120))
        let pxH = max(240, min(Int((Double(request.heightPoints) * clampedScale).rounded()) & ~1, 2880))

        lock.withLock {
            width = pxW
            height = pxH
            scaleFactor = clampedScale
        }

        return ViewportResizeAck(
            requestID: request.requestID,
            accepted: true,
            actualWidth: pxW,
            actualHeight: pxH,
            actualScaleFactor: clampedScale
        )
    }

    public func updateTargetFPS(_ fps: Int) async {
        lock.withLock {
            targetFPS = max(1, min(fps, 120))
        }
    }

    public func stop() async {
        let task = lock.withLock { () -> Task<Void, Never>? in
            let t = timerTask
            timerTask = nil
            return t
        }
        task?.cancel()
    }

    private func makeAudioChunk(frames: Int) -> [Float] {
        lock.lock()
        let baseOffset = audioSampleOffset
        audioSampleOffset += UInt64(frames)
        lock.unlock()

        var samples = [Float](repeating: 0, count: frames * 2)
        let freq = 440.0
        let sampleRate = AudioToolboxEncoder.sampleRate
        for i in 0..<frames {
            let t = Double(baseOffset + UInt64(i)) / sampleRate
            let value = Float(sin(2.0 * .pi * freq * t) * 0.25)
            samples[i * 2] = value
            samples[i * 2 + 1] = value
        }
        return samples
    }

    public static func makeTestPatternBuffer(width: Int, height: Int, frameIndex: UInt64) -> CVPixelBuffer? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: kCFBooleanTrue!,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pb = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let shift = Int((frameIndex * 4) % 255)

        for y in 0..<height {
            let row = ptr.advanced(by: y * bytesPerRow)
            let green = UInt8((y * 255) / max(1, height))
            for x in 0..<width {
                let offset = x * 4
                let blue = UInt8(((x * 255) / max(1, width) + shift) & 0xFF)
                let red = UInt8(((x + y + shift) >> 2) & 0xFF)
                row[offset] = blue
                row[offset + 1] = green
                row[offset + 2] = red
                row[offset + 3] = 255
            }
        }
        return pb
    }
}

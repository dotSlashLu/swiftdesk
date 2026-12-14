// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public enum VideoCodecError: Error, LocalizedError {
    case sessionCreationFailed(OSStatus)
    case encodingFailed(OSStatus)
    case decodingFailed(OSStatus)
    case formatDescriptionFailed(OSStatus)
    case missingParameterSets
    case invalidParameterSets

    public var errorDescription: String? {
        switch self {
        case .sessionCreationFailed(let status):
            return "VideoToolbox session creation failed (OSStatus \(status))."
        case .encodingFailed(let status):
            return "VideoToolbox encoding failed (OSStatus \(status))."
        case .decodingFailed(let status):
            return "VideoToolbox decoding failed (OSStatus \(status))."
        case .formatDescriptionFailed(let status):
            return "Failed to create CMVideoFormatDescription (OSStatus \(status))."
        case .missingParameterSets:
            return "Cannot decode video frame before receiving keyframe parameter sets."
        case .invalidParameterSets:
            return "Malformed video parameter set blob."
        }
    }
}

/// Hardware-accelerated low-latency HEVC / H.264 video encoder powered by Apple `VideoToolbox`.
public final class HardwareVideoEncoder: @unchecked Sendable {
    public struct Configuration: Sendable, Equatable {
        public var codec: VideoCodecKind
        public var width: Int
        public var height: Int
        public var scaleFactorPercent: UInt16
        public var fps: Int
        public var bitrateBps: Int

        public init(
            codec: VideoCodecKind = .hevc,
            width: Int,
            height: Int,
            scaleFactorPercent: UInt16 = 200,
            fps: Int = 60,
            bitrateBps: Int = 12_000_000
        ) {
            self.codec = codec
            self.width = width
            self.height = height
            self.scaleFactorPercent = scaleFactorPercent
            self.fps = fps
            self.bitrateBps = bitrateBps
        }
    }

    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var config: Configuration
    private var qualityReduction = 0.0
    private var frameCounter: UInt64 = 0
    private var forceNextKeyframe = true
    private let onPacket: @Sendable (VideoPacket) -> Void

    public init(
        configuration: Configuration,
        onPacket: @escaping @Sendable (VideoPacket) -> Void
    ) throws {
        self.config = configuration
        self.onPacket = onPacket
        try recreateSessionLocked()
    }

    deinit {
        invalidate()
    }

    public func invalidate() {
        lock.lock()
        let current = session
        session = nil
        lock.unlock()
        if let current {
            VTCompressionSessionInvalidate(current)
        }
    }

    public func requestKeyframe() {
        lock.lock()
        forceNextKeyframe = true
        lock.unlock()
    }

    public func updateBitrate(_ bps: Int) {
        let clamped = max(500_000, min(bps, 80_000_000))
        lock.lock()
        config.bitrateBps = clamped
        forceNextKeyframe = true
        if let session { applyRateControl(to: session) }
        lock.unlock()
    }

    func setQualityReduction(_ reduction: Double) {
        lock.withLock {
            qualityReduction = reduction
            if let session { applyRateControl(to: session) }
        }
    }

    public func updateFPS(_ fps: Int) {
        let clamped = max(15, min(fps, 120))
        lock.lock()
        config.fps = clamped
        let current = session
        lock.unlock()
        if let current {
            VTSessionSetProperty(current, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: clamped as CFNumber)
            VTSessionSetProperty(current, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (clamped * 60) as CFNumber)
        }
    }

    public func reconfigure(_ newConfig: Configuration) throws {
        lock.lock()
        defer { lock.unlock() }
        if config == newConfig, session != nil { return }
        if let old = session {
            VTCompressionSessionInvalidate(old)
            session = nil
        }
        config = newConfig
        forceNextKeyframe = true
        try recreateSessionLocked()
    }

    public func encode(pixelBuffer: CVPixelBuffer, presentationTime: CMTime) throws {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        lock.lock()
        if width != config.width || height != config.height || session == nil {
            if let old = session {
                VTCompressionSessionInvalidate(old)
                session = nil
            }
            config.width = width
            config.height = height
            forceNextKeyframe = true
            do { try recreateSessionLocked() } catch { lock.unlock(); throw error }
        }
        guard let currentSession = session else {
            lock.unlock()
            throw VideoCodecError.sessionCreationFailed(-1)
        }
        let shouldForceKey = forceNextKeyframe
        forceNextKeyframe = false
        let currentConfig = config
        let frameIndex = frameCounter
        frameCounter += 1
        lock.unlock()

        var frameProperties: CFDictionary?
        if shouldForceKey {
            frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary
        }

        let callback = onPacket
        let status = VTCompressionSessionEncodeFrame(
            currentSession,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTime,
            duration: CMTime(value: 1, timescale: CMTimeScale(max(1, currentConfig.fps))),
            frameProperties: frameProperties,
            infoFlagsOut: nil
        ) { encodeStatus, _, sampleBuffer in
            guard encodeStatus == noErr, let sampleBuffer else { return }
            guard let packet = Self.extractPacket(
                from: sampleBuffer,
                config: currentConfig,
                frameIndex: frameIndex
            ) else { return }
            callback(packet)
        }
        guard status == noErr else {
            throw VideoCodecError.encodingFailed(status)
        }
    }

    public func flush() {
        lock.lock()
        let current = session
        lock.unlock()
        if let current {
            VTCompressionSessionCompleteFrames(current, untilPresentationTimeStamp: .invalid)
        }
    }

    // MARK: - Private

    private func recreateSessionLocked() throws {
        let codecType: CMVideoCodecType = (config.codec == .hevc)
            ? kCMVideoCodecType_HEVC
            : kCMVideoCodecType_H264

        // Use Apple Silicon hardware constant-quality VBR (without EnableLowLatencyRateControl /
        // DataRateLimits, which force strict CBR per-frame budgets that crush static desktop text
        // to ~25 dB and drop frames on keyframes). Low latency is guaranteed via RealTime=true,
        // AllowFrameReordering=false, and MaxFrameDelayCount=0.
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(config.width),
            height: Int32(config.height),
            codecType: codecType,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        guard status == noErr, let newSession = created else {
            throw VideoCodecError.sessionCreationFailed(status)
        }

        VTSessionSetProperty(newSession, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(newSession, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(newSession, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        VTSessionSetProperty(newSession, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: config.fps as CFNumber)
        applyRateControl(to: newSession)
        // Reliable QUIC / WSS transports never drop packets, so avoid redundant 4s periodic
        // keyframes that waste WAN bandwidth and cause periodic spikes.
        VTSessionSetProperty(newSession, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (config.fps * 60) as CFNumber)
        VTSessionSetProperty(newSession, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 60.0 as CFNumber)

        if config.codec == .hevc {
            VTSessionSetProperty(newSession, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            VTSessionSetProperty(newSession, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        }

        VTCompressionSessionPrepareToEncodeFrames(newSession)
        session = newSession
    }

    /// Maps target quality tier (`bitrateBps`) to VideoToolbox constant-quality VBR (`0.0...1.0`),
    /// producing razor-sharp 36–46 dB desktop text while using minimal bandwidth on idle/scrolled frames.
    static func qualityFactor(forBitrateBps bps: Int) -> Double {
        switch bps {
        case ...4_000_000:
            return 0.58 // Low / WAN saver (~37 dB text, tiny scrolled P-frames)
        case ..<14_000_000:
            return 0.72 // Balanced (~43 dB razor-sharp text)
        default:
            return 0.85 // Best (~46+ dB near-lossless Retina text)
        }
    }

    private func applyRateControl(to session: VTCompressionSession) {
        let quality = max(0.22, Self.qualityFactor(forBitrateBps: config.bitrateBps) - qualityReduction)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: quality as CFNumber)
    }

    private static func extractPacket(
        from sampleBuffer: CMSampleBuffer,
        config: Configuration,
        frameIndex: UInt64
    ) -> VideoPacket? {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard status == kCMBlockBufferNoErr, let dataPointer, totalLength > 0 else { return nil }
        let payload = Data(bytes: dataPointer, count: totalLength)

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        let isKeyframe = !notSync

        var parameterSets = Data()
        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            parameterSets = packParameterSets(from: formatDesc, codec: config.codec)
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsMicros: UInt64 = pts.isValid && pts.seconds.isFinite && pts.seconds >= 0
            ? UInt64(pts.seconds * 1_000_000)
            : 0

        return VideoPacket(
            codec: config.codec,
            isKeyframe: isKeyframe,
            width: UInt16(clamping: config.width),
            height: UInt16(clamping: config.height),
            scaleFactorPercent: config.scaleFactorPercent,
            frameIndex: frameIndex,
            presentationTimeMicros: ptsMicros,
            parameterSets: parameterSets,
            payload: payload
        )
    }

    /// Serializes VPS/SPS/PPS (HEVC) or SPS/PPS (H.264) into `[count: UInt8]([len: UInt16 BE][bytes])*`.
    static func packParameterSets(from formatDescription: CMFormatDescription, codec: VideoCodecKind) -> Data {
        var count = 0
        if codec == .hevc {
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDescription,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            ) == noErr, count > 0 else { return Data() }
        } else {
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDescription,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            ) == noErr, count > 0 else { return Data() }
        }

        var result = Data()
        result.append(UInt8(min(count, 255)))
        for idx in 0..<min(count, 255) {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            let status: OSStatus
            if codec == .hevc {
                status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    formatDescription,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
            } else {
                status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDescription,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
            }
            guard status == noErr, let ptr, size > 0, size <= Int(UInt16.max) else { continue }
            var lenBE = UInt16(size).bigEndian
            withUnsafeBytes(of: &lenBE) { result.append(contentsOf: $0) }
            result.append(ptr, count: size)
        }
        return result
    }
}

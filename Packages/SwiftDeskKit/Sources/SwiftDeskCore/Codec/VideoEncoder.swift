// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public enum VideoCodecError: Error, LocalizedError {
    case sessionCreationFailed(OSStatus)
    case encodingFailed(OSStatus)
    case encodingTimedOut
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
        case .encodingTimedOut:
            return "Timed out waiting for the video encoder."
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

    // Never enter VideoToolbox from the capture, control or adaptive rate queues.
    // The lock only protects pending work. Even a stuck XPC call must not hold it.
    private static let maxInFlight = 2
    private let lock = NSLock()
    private var requested: Configuration
    private var requestedReduction = 0.0
    private var forceNextKeyframe = true
    private var invalidated = false
    private var pendingFrame: (CVPixelBuffer, CMTime, @Sendable (Error) -> Void)?
    private var pumpScheduled = false
    private var encodingSince: ContinuousClock.Instant?

    // Only the encoder queue touches the live compression session and in-flight FIFO.
    private let queue = DispatchQueue(label: "com.swiftdesk.video.encoder", qos: .userInteractive)
    private var session: VTCompressionSession?
    private var config: Configuration
    private var qualityReduction = 0.0
    private var frameCounter: UInt64 = 0
    private var inFlight: [FrameReply] = []
    private var lastFailureHandler: (@Sendable (Error) -> Void)?
    private let onPacket: @Sendable (VideoPacket) -> Void

    public init(
        configuration: Configuration,
        onPacket: @escaping @Sendable (VideoPacket) -> Void
    ) throws {
        self.requested = configuration
        self.config = configuration
        self.onPacket = onPacket
        // Defer VTCompressionSessionCreate to the encoder queue on first frame so
        // an XPC hang during initial session creation is covered by `isStalled`.
    }

    deinit {
        if let session { VTCompressionSessionInvalidate(session) }
    }

    public func invalidate() {
        let shouldStop = lock.withLock {
            guard !invalidated else { return false }
            invalidated = true
            pendingFrame = nil
            pumpScheduled = false
            encodingSince = nil
            return true
        }
        guard shouldStop else { return }
        // Trade-off: if VT is permanently wedged inside a synchronous XPC call on `queue`,
        // this cleanup waits behind it (retaining that queue thread until process exit) rather
        // than blocking session teardown and virtual-display recovery.
        queue.async { [weak self] in
            guard let self else { return }
            self.inFlight.removeAll()
            self.lastFailureHandler = nil
            if let session = self.session { VTCompressionSessionInvalidate(session) }
            self.session = nil
        }
    }

    public func requestKeyframe() {
        lock.withLock { forceNextKeyframe = true }
    }

    public func updateBitrate(_ bps: Int) {
        lock.withLock {
            requested.bitrateBps = max(500_000, min(bps, 80_000_000))
            forceNextKeyframe = true
        }
    }

    public func setQualityReduction(_ reduction: Double) {
        lock.withLock { requestedReduction = reduction }
    }

    public func updateFPS(_ fps: Int) {
        lock.withLock { requested.fps = max(15, min(fps, 120)) }
    }

    public func reconfigure(_ newConfig: Configuration) throws {
        try queue.sync {
            let reduction = try lock.withLock {
                guard !invalidated else { throw VideoCodecError.encodingFailed(kVTInvalidSessionErr) }
                requested = newConfig
                return requestedReduction
            }
            do {
                try drainInFlight(untilCount: 0)
                if try apply(newConfig, reduction: reduction) { requestKeyframe() }
            } catch {
                invalidateOnQueue()
                throw error
            }
        }
    }

    private func apply(_ next: Configuration, reduction: Double) throws -> Bool {
        let previous = config
        let previousReduction = qualityReduction
        config = next
        qualityReduction = reduction
        guard let session, previous.codec == next.codec,
              previous.width == next.width, previous.height == next.height else {
            if let old = self.session { VTCompressionSessionInvalidate(old) }
            self.session = nil
            try createSession()
            return true
        }
        if previous.bitrateBps != next.bitrateBps || previousReduction != reduction {
            applyRateControl(to: session)
        }
        if previous.fps != next.fps {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: next.fps as CFNumber)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (next.fps * 60) as CFNumber)
        }
        return false
    }

    // Covers both synchronous VT XPC hangs (including initial session creation and resizes)
    // and missing output callbacks while frames are in flight.
    public var isStalled: Bool {
        lock.withLock {
            guard !invalidated, let encodingSince else { return false }
            return ContinuousClock.now - encodingSince >= .seconds(6)
        }
    }

    #if DEBUG
    public func forceStalledForTesting() {
        lock.withLock {
            guard !invalidated else { return }
            encodingSince = ContinuousClock.now - .seconds(10)
        }
    }
    #endif

    /// Real-time input may outpace hardware. Coalesce before assigning frame numbers
    /// so discarded raw buffers never look like lost interdependent packets.
    public func submit(pixelBuffer: CVPixelBuffer, presentationTime: CMTime,
                       onFailure: @escaping @Sendable (Error) -> Void) {
        let shouldSchedule = lock.withLock { () -> Bool in
            guard !invalidated else { return false }
            pendingFrame = (pixelBuffer, presentationTime, onFailure)
            if encodingSince == nil { encodingSince = .now }
            guard !pumpScheduled else { return false }
            pumpScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        queue.async { [self] in pump() }
    }

    public func encode(pixelBuffer: CVPixelBuffer, presentationTime: CMTime) throws {
        try queue.sync {
            do { try encodeOnQueue(pixelBuffer, presentationTime, pipelineLimit: 1) }
            catch {
                invalidateOnQueue()
                throw error
            }
        }
    }

    private func pump() {
        guard drainReadyInFlight() else { return }
        while true {
            if inFlight.count >= Self.maxInFlight {
                lock.withLock {
                    pumpScheduled = false
                    if !invalidated, let oldest = inFlight.first {
                        encodingSince = oldest.submittedAt
                    }
                }
                return
            }
            let next = lock.withLock { () -> (CVPixelBuffer, CMTime, @Sendable (Error) -> Void)? in
                if invalidated {
                    pendingFrame = nil
                    pumpScheduled = false
                    encodingSince = nil
                    return nil
                }
                guard let frame = pendingFrame else {
                    pumpScheduled = false
                    encodingSince = inFlight.first?.submittedAt
                    return nil
                }
                pendingFrame = nil
                if encodingSince == nil { encodingSince = .now }
                return frame
            }
            guard let (buffer, pts, onFailure) = next else { return }
            lastFailureHandler = onFailure
            do {
                try encodeOnQueue(buffer, pts, pipelineLimit: Self.maxInFlight)
            } catch {
                failOnQueue(error)
                return
            }
            guard drainReadyInFlight() else { return }
        }
    }

    private func onFrameCompleted() {
        guard !lock.withLock({ invalidated }) else {
            inFlight.removeAll()
            return
        }
        guard drainReadyInFlight() else { return }
        let shouldPump = lock.withLock { () -> Bool in
            guard !invalidated else { return false }
            if pendingFrame != nil {
                guard !pumpScheduled else { return false }
                pumpScheduled = true
                return true
            }
            encodingSince = inFlight.first?.submittedAt
            return false
        }
        if shouldPump { pump() }
    }

    private func invalidateOnQueue() {
        inFlight.removeAll()
        lastFailureHandler = nil
        if let session { VTCompressionSessionInvalidate(session) }
        session = nil
        lock.withLock {
            invalidated = true
            pendingFrame = nil
            pumpScheduled = false
            encodingSince = nil
        }
    }

    private func failOnQueue(_ error: Error) {
        let wasInvalidated = lock.withLock { invalidated }
        let handler = lastFailureHandler
        invalidateOnQueue()
        guard !wasInvalidated else { return }
        handler?(error)
    }

    private func encodeOnQueue(_ pixelBuffer: CVPixelBuffer, _ pts: CMTime, pipelineLimit: Int) throws {
        let (next, reduction, force) = try lock.withLock {
            guard !invalidated else { throw VideoCodecError.encodingFailed(kVTInvalidSessionErr) }
            requested.width = CVPixelBufferGetWidth(pixelBuffer)
            requested.height = CVPixelBufferGetHeight(pixelBuffer)
            defer { forceNextKeyframe = false }
            return (requested, requestedReduction, forceNextKeyframe)
        }
        let needsSessionChange = session == nil || config.codec != next.codec ||
            config.width != next.width || config.height != next.height
        let needsPropertyChange = config.bitrateBps != next.bitrateBps ||
            qualityReduction != reduction || config.fps != next.fps
        if needsSessionChange || needsPropertyChange {
            // Drain all in-flight frames before mutating VT properties or invalidating the session.
            try drainInFlight(untilCount: 0)
        } else if inFlight.count >= pipelineLimit {
            try drainInFlight(untilCount: max(0, pipelineLimit - 1))
        }

        let replacing = try apply(next, reduction: reduction)
        guard let session else { throw VideoCodecError.encodingFailed(kVTInvalidSessionErr) }
        var properties: CFDictionary?
        if force || replacing {
            properties = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary
        }

        let now = ContinuousClock.now
        let reply = FrameReply(config: next, submittedAt: now)
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
            duration: CMTime(value: 1, timescale: CMTimeScale(max(1, next.fps))),
            frameProperties: properties, infoFlagsOut: nil
        ) { [weak self] status, _, sample in
            reply.complete(status: status, sample: sample)
            self?.queue.async { [weak self] in self?.onFrameCompleted() }
        }
        guard status == noErr else { throw VideoCodecError.encodingFailed(status) }
        inFlight.append(reply)
        lock.withLock {
            if !invalidated { encodingSince = inFlight.first?.submittedAt ?? now }
        }
        // Wait for the first frame after session creation so initial pixel-buffer negotiation
        // completes before overlapping steady-state frames (and keep synchronous encode() blocking).
        if replacing || pipelineLimit <= 1 {
            try drainInFlight(untilCount: 0)
        }
    }

    private func drainReadyInFlight() -> Bool {
        var drainedAny = false
        while let head = inFlight.first, head.isCompleted {
            inFlight.removeFirst()
            drainedAny = true
            do {
                try emit(head)
            } catch {
                failOnQueue(error)
                return false
            }
        }
        if drainedAny {
            lock.withLock {
                if !invalidated {
                    encodingSince = inFlight.first?.submittedAt ?? (pendingFrame == nil ? nil : .now)
                }
            }
        }
        return true
    }

    private func drainInFlight(untilCount targetCount: Int) throws {
        while inFlight.count > targetCount {
            let head = inFlight.removeFirst()
            guard head.ready.wait(timeout: .now() + 5) == .success else {
                throw VideoCodecError.encodingTimedOut
            }
            try emit(head)
            lock.withLock {
                if !invalidated { encodingSince = inFlight.first?.submittedAt ?? .now }
            }
        }
    }

    private func emit(_ reply: FrameReply) throws {
        let (status, sample) = reply.takeResult()
        guard status == noErr else { throw VideoCodecError.encodingFailed(status) }
        guard let sample,
              let packet = Self.extractPacket(from: sample, config: reply.config, frameIndex: frameCounter) else {
            requestKeyframe()
            return
        }
        guard !lock.withLock({ invalidated }) else { return }
        frameCounter &+= 1
        onPacket(packet)
    }

    private final class FrameReply: @unchecked Sendable {
        private let lock = NSLock()
        let ready = DispatchSemaphore(value: 0)
        let config: Configuration
        let submittedAt: ContinuousClock.Instant
        private var completed = false
        private var status: OSStatus = noErr
        private var sample: CMSampleBuffer?

        init(config: Configuration, submittedAt: ContinuousClock.Instant) {
            self.config = config
            self.submittedAt = submittedAt
        }

        func complete(status: OSStatus, sample: CMSampleBuffer?) {
            lock.withLock {
                self.status = status
                self.sample = sample
                self.completed = true
            }
            ready.signal()
        }

        var isCompleted: Bool { lock.withLock { completed } }

        func takeResult() -> (OSStatus, CMSampleBuffer?) {
            lock.withLock {
                defer { sample = nil }
                return (status, sample)
            }
        }
    }

    public func flush() {
        queue.sync {
            do { try drainInFlight(untilCount: 0) }
            catch { failOnQueue(error) }
        }
    }

    // MARK: - Private

    private func createSession() throws {
        let codecType: CMVideoCodecType = (config.codec == .hevc)
            ? kCMVideoCodecType_HEVC
            : kCMVideoCodecType_H264

        // Use Apple Silicon hardware constant-quality VBR (without EnableLowLatencyRateControl /
        // DataRateLimits, which force strict CBR per-frame budgets that crush static desktop text
        // to ~25 dB and drop frames on keyframes). RealTime=true with AllowFrameReordering=false
        // keeps output strictly in-order and low-latency (Apple hardware HEVC returns
        // kVTPropertyNotSupportedErr for MaxFrameDelayCount).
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

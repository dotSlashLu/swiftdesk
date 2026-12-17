// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import AudioToolbox
import Foundation

public enum AudioCodecError: Error, LocalizedError {
    case converterCreationFailed(OSStatus)
    case conversionFailed(OSStatus)
    case invalidPCMFrameCount(Int)

    public var errorDescription: String? {
        switch self {
        case .converterCreationFailed(let status):
            return "AudioToolbox converter creation failed (OSStatus \(status))."
        case .conversionFailed(let status):
            return "AudioToolbox conversion failed (OSStatus \(status))."
        case .invalidPCMFrameCount(let count):
            return "Invalid PCM frame count: \(count)."
        }
    }
}

/// Low-latency AAC-ELD hardware/system audio encoder using Apple `AudioToolbox` (zero third-party libraries).
/// Operates on 48kHz stereo Float32 interleaved PCM in 512-frame (~10.6ms) chunks.
public final class AudioToolboxEncoder: @unchecked Sendable {
    public static let sampleRate: Double = 48_000
    public static let channels: UInt32 = 2
    public static let framesPerPacket: Int = 512

    private var converter: AudioConverterRef?
    private var sequence: UInt32 = 0
    private var maxOutputPacketSize: Int = 1024

    public init(bitrateBps: UInt32 = 128_000) throws {
        var inDesc = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4 * Self.channels,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4 * Self.channels,
            mChannelsPerFrame: Self.channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var outDesc = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate,
            mFormatID: kAudioFormatMPEG4AAC_ELD,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(Self.framesPerPacket),
            mBytesPerFrame: 0,
            mChannelsPerFrame: Self.channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var ref: AudioConverterRef?
        let status = AudioConverterNew(&inDesc, &outDesc, &ref)
        guard status == noErr, let ref else {
            throw AudioCodecError.converterCreationFailed(status)
        }
        var br = bitrateBps
        AudioConverterSetProperty(ref, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &br)

        var maxSize: UInt32 = 0
        var propSize = UInt32(MemoryLayout<UInt32>.size)
        if AudioConverterGetProperty(ref, kAudioConverterPropertyMaximumOutputPacketSize, &propSize, &maxSize) == noErr, maxSize > 0 {
            self.maxOutputPacketSize = Int(maxSize)
        }
        self.converter = ref
    }

    deinit {
        if let converter {
            AudioConverterDispose(converter)
        }
    }

    /// Encodes exactly `framesPerPacket` (512) stereo Float32 interleaved frames into an `AudioPacket`.
    public func encode(pcmFloatInterleaved: [Float], presentationTimeMicros: UInt64) throws -> AudioPacket {
        let expectedSamples = Self.framesPerPacket * Int(Self.channels)
        guard pcmFloatInterleaved.count == expectedSamples else {
            throw AudioCodecError.invalidPCMFrameCount(pcmFloatInterleaved.count)
        }
        guard let converter else {
            throw AudioCodecError.converterCreationFailed(-1)
        }

        final class InputState {
            let data: [Float]
            var consumed = false
            init(data: [Float]) { self.data = data }
        }

        let inputState = InputState(data: pcmFloatInterleaved)
        var outData = Data(count: maxOutputPacketSize)
        var outPacketCount: UInt32 = 1
        var outPacketDesc = AudioStreamPacketDescription()

        let status: OSStatus = outData.withUnsafeMutableBytes { outRaw in
            var outBufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: Self.channels,
                    mDataByteSize: UInt32(outRaw.count),
                    mData: outRaw.baseAddress
                )
            )
            return inputState.data.withUnsafeBytes { inRaw in
                struct Context {
                    let baseAddress: UnsafeRawPointer
                    let byteCount: Int
                    var consumed: Bool
                }
                var ctx = Context(
                    baseAddress: inRaw.baseAddress!,
                    byteCount: inRaw.count,
                    consumed: false
                )
                return AudioConverterFillComplexBuffer(
                    converter,
                    { _, ioNumberDataPackets, ioData, _, inUserData in
                        guard let inUserData else { return -50 }
                        let ctxPtr = inUserData.assumingMemoryBound(to: Context.self)
                        if ctxPtr.pointee.consumed {
                            ioNumberDataPackets.pointee = 0
                            return noErr
                        }
                        ctxPtr.pointee.consumed = true
                        ioData.pointee.mNumberBuffers = 1
                        ioData.pointee.mBuffers.mNumberChannels = AudioToolboxEncoder.channels
                        ioData.pointee.mBuffers.mDataByteSize = UInt32(ctxPtr.pointee.byteCount)
                        ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: ctxPtr.pointee.baseAddress)
                        ioNumberDataPackets.pointee = UInt32(AudioToolboxEncoder.framesPerPacket)
                        return noErr
                    },
                    &ctx,
                    &outPacketCount,
                    &outBufferList,
                    &outPacketDesc
                )
            }
        }

        guard status == noErr else {
            throw AudioCodecError.conversionFailed(status)
        }

        let encodedBytes = Int(outPacketDesc.mDataByteSize)
        guard outPacketCount > 0, encodedBytes > 0 else {
            return AudioPacket(
                codec: .aacELD,
                channels: UInt8(Self.channels),
                sampleRate: UInt32(Self.sampleRate),
                frameCount: UInt16(Self.framesPerPacket),
                presentationTimeMicros: presentationTimeMicros,
                sequence: sequence,
                payload: Data()
            )
        }
        let payload = outData.prefix(encodedBytes)
        let seq = sequence
        sequence &+= 1

        return AudioPacket(
            codec: .aacELD,
            channels: UInt8(Self.channels),
            sampleRate: UInt32(Self.sampleRate),
            frameCount: UInt16(Self.framesPerPacket),
            presentationTimeMicros: presentationTimeMicros,
            sequence: seq,
            payload: Data(payload)
        )
    }
}

/// Low-latency AAC-ELD decoder using Apple `AudioToolbox`. Works identically on macOS and iOS.
public final class AudioToolboxDecoder: @unchecked Sendable {
    private var converter: AudioConverterRef?
    private let channels: UInt32
    private let sampleRate: Double
    private let framesPerPacket: Int

    public init(
        sampleRate: Double = AudioToolboxEncoder.sampleRate,
        channels: UInt32 = AudioToolboxEncoder.channels,
        framesPerPacket: Int = AudioToolboxEncoder.framesPerPacket
    ) throws {
        self.sampleRate = sampleRate
        self.channels = channels
        self.framesPerPacket = framesPerPacket

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatMPEG4AAC_ELD,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(framesPerPacket),
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var outDesc = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4 * channels,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4 * channels,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var ref: AudioConverterRef?
        let status = AudioConverterNew(&inDesc, &outDesc, &ref)
        guard status == noErr, let ref else {
            throw AudioCodecError.converterCreationFailed(status)
        }
        self.converter = ref
    }

    deinit {
        if let converter {
            AudioConverterDispose(converter)
        }
    }

    /// Decodes an AAC-ELD `AudioPacket` back into Float32 interleaved PCM samples.
    public func decode(_ packet: AudioPacket) throws -> [Float] {
        guard let converter else {
            throw AudioCodecError.converterCreationFailed(-1)
        }
        guard !packet.payload.isEmpty else { return [] }

        var output = [Float](repeating: 0, count: framesPerPacket * Int(channels))
        var outPackets = UInt32(framesPerPacket)

        let status: OSStatus = output.withUnsafeMutableBytes { outRaw in
            var outBufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: channels,
                    mDataByteSize: UInt32(outRaw.count),
                    mData: outRaw.baseAddress
                )
            )
            return packet.payload.withUnsafeBytes { inRaw in
                struct Context {
                    let baseAddress: UnsafeRawPointer
                    let byteCount: Int
                    let channels: UInt32
                    var packetDesc: AudioStreamPacketDescription
                    var consumed: Bool
                }
                var ctx = Context(
                    baseAddress: inRaw.baseAddress!,
                    byteCount: inRaw.count,
                    channels: channels,
                    packetDesc: AudioStreamPacketDescription(
                        mStartOffset: 0,
                        mVariableFramesInPacket: 0,
                        mDataByteSize: UInt32(inRaw.count)
                    ),
                    consumed: false
                )
                return AudioConverterFillComplexBuffer(
                    converter,
                    { _, ioNumberDataPackets, ioData, outDataPacketDescription, inUserData in
                        guard let inUserData else { return -50 }
                        let ctxPtr = inUserData.assumingMemoryBound(to: Context.self)
                        if ctxPtr.pointee.consumed {
                            ioNumberDataPackets.pointee = 0
                            return noErr
                        }
                        ctxPtr.pointee.consumed = true
                        ioData.pointee.mNumberBuffers = 1
                        ioData.pointee.mBuffers.mNumberChannels = ctxPtr.pointee.channels
                        ioData.pointee.mBuffers.mDataByteSize = UInt32(ctxPtr.pointee.byteCount)
                        ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: ctxPtr.pointee.baseAddress)
                        ioNumberDataPackets.pointee = 1
                        if let outDesc = outDataPacketDescription {
                            outDesc.pointee = withUnsafeMutablePointer(to: &ctxPtr.pointee.packetDesc) { $0 }
                        }
                        return noErr
                    },
                    &ctx,
                    &outPackets,
                    &outBufferList,
                    nil
                )
            }
        }

        guard status == noErr else {
            throw AudioCodecError.conversionFailed(status)
        }
        let sampleCount = Int(outPackets) * Int(channels)
        if sampleCount < output.count {
            output.removeLast(output.count - sampleCount)
        }
        return output
    }
}

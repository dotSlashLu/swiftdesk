// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import Foundation

public enum WireProtocolError: Error, Equatable, LocalizedError {
    case frameTooLarge(Int)
    case truncatedHeader
    case invalidCodec(UInt8)
    case malformedPayload(String)

    public var errorDescription: String? {
        switch self {
        case .frameTooLarge(let size):
            return "Wire frame exceeds maximum permitted size (\(size) bytes)."
        case .truncatedHeader:
            return "Wire packet header is truncated."
        case .invalidCodec(let raw):
            return "Unknown media codec identifier: \(raw)."
        case .malformedPayload(let detail):
            return "Malformed wire payload: \(detail)."
        }
    }
}

/// Encodes and decodes SwiftDesk control messages and compact binary media packets.
public enum WireCodec {
    private static let jsonEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = []
        return encoder
    }()

    private static let jsonDecoder = JSONDecoder()

    // MARK: - Length-Prefixed Framing

    public static func packFrame(_ payload: Data) -> Data {
        var result = Data(capacity: 4 + payload.count)
        var len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &len) { result.append(contentsOf: $0) }
        result.append(payload)
        return result
    }

    public static func decodeLengthHeader(_ header: Data) throws -> Int {
        guard header.count == 4 else { throw WireProtocolError.truncatedHeader }
        let value = header.withUnsafeBytes { raw -> UInt32 in
            var be: UInt32 = 0
            memcpy(&be, raw.baseAddress!, 4)
            return UInt32(bigEndian: be)
        }
        return Int(value)
    }

    // MARK: - Control Messages

    public static func encodeControl(_ message: ControlMessage) throws -> Data {
        try jsonEncoder.encode(message)
    }

    public static func decodeControl(_ data: Data) throws -> ControlMessage {
        do {
            return try jsonDecoder.decode(ControlMessage.self, from: data)
        } catch {
            throw WireProtocolError.malformedPayload(error.localizedDescription)
        }
    }

    // MARK: - Video Packets

    public static func encodeVideo(_ packet: VideoPacket) -> Data {
        var data = Data(capacity: VideoPacket.headerSize + packet.parameterSets.count + packet.payload.count)
        data.append(packet.codec.rawValue)
        var flags: UInt8 = 0
        if packet.isKeyframe { flags |= 1 << 0 }
        if !packet.parameterSets.isEmpty { flags |= 1 << 1 }
        data.append(flags)
        appendBigEndian(packet.width, to: &data)
        appendBigEndian(packet.height, to: &data)
        appendBigEndian(packet.scaleFactorPercent, to: &data)
        appendBigEndian(packet.frameIndex, to: &data)
        appendBigEndian(packet.presentationTimeMicros, to: &data)
        appendBigEndian(UInt32(packet.parameterSets.count), to: &data)
        data.append(packet.parameterSets)
        data.append(packet.payload)
        return data
    }

    public static func decodeVideo(_ data: Data) throws -> VideoPacket {
        guard data.count >= VideoPacket.headerSize else {
            throw WireProtocolError.truncatedHeader
        }
        let codecRaw = data[data.startIndex]
        guard let codec = VideoCodecKind(rawValue: codecRaw) else {
            throw WireProtocolError.invalidCodec(codecRaw)
        }
        let flags = data[data.startIndex + 1]
        let isKeyframe = (flags & (1 << 0)) != 0
        let width: UInt16 = readBigEndian(from: data, offset: 2)
        let height: UInt16 = readBigEndian(from: data, offset: 4)
        let scaleFactorPercent: UInt16 = readBigEndian(from: data, offset: 6)
        let frameIndex: UInt64 = readBigEndian(from: data, offset: 8)
        let pts: UInt64 = readBigEndian(from: data, offset: 16)
        let psLen = Int(readBigEndian(from: data, offset: 24) as UInt32)

        guard VideoPacket.headerSize + psLen <= data.count else {
            throw WireProtocolError.malformedPayload("Parameter set length \(psLen) exceeds packet bounds.")
        }
        let psStart = data.startIndex + VideoPacket.headerSize
        let psEnd = psStart + psLen
        let parameterSets = psLen > 0 ? Data(data[psStart..<psEnd]) : Data()
        let payload = Data(data[psEnd..<data.endIndex])

        return VideoPacket(
            codec: codec,
            isKeyframe: isKeyframe,
            width: width,
            height: height,
            scaleFactorPercent: scaleFactorPercent,
            frameIndex: frameIndex,
            presentationTimeMicros: pts,
            parameterSets: parameterSets,
            payload: payload
        )
    }

    // MARK: - Audio Packets

    public static func encodeAudio(_ packet: AudioPacket) -> Data {
        var data = Data(capacity: AudioPacket.headerSize + packet.payload.count)
        data.append(packet.codec.rawValue)
        data.append(packet.channels)
        appendBigEndian(packet.sampleRate, to: &data)
        appendBigEndian(packet.frameCount, to: &data)
        appendBigEndian(packet.presentationTimeMicros, to: &data)
        appendBigEndian(packet.sequence, to: &data)
        data.append(packet.payload)
        return data
    }

    public static func decodeAudio(_ data: Data) throws -> AudioPacket {
        guard data.count >= AudioPacket.headerSize else {
            throw WireProtocolError.truncatedHeader
        }
        let codecRaw = data[data.startIndex]
        guard let codec = AudioCodecKind(rawValue: codecRaw) else {
            throw WireProtocolError.invalidCodec(codecRaw)
        }
        let channels = data[data.startIndex + 1]
        let sampleRate: UInt32 = readBigEndian(from: data, offset: 2)
        let frameCount: UInt16 = readBigEndian(from: data, offset: 6)
        let pts: UInt64 = readBigEndian(from: data, offset: 8)
        let sequence: UInt32 = readBigEndian(from: data, offset: 16)
        let payload = Data(data[(data.startIndex + AudioPacket.headerSize)..<data.endIndex])

        return AudioPacket(
            codec: codec,
            channels: channels,
            sampleRate: sampleRate,
            frameCount: frameCount,
            presentationTimeMicros: pts,
            sequence: sequence,
            payload: payload
        )
    }

    // MARK: - Helpers

    private static func appendBigEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func readBigEndian<T: FixedWidthInteger>(from data: Data, offset: Int) -> T {
        var be: T = 0
        let start = data.startIndex + offset
        let size = MemoryLayout<T>.size
        _ = withUnsafeMutableBytes(of: &be) { dst in
            data[start..<(start + size)].copyBytes(to: dst)
        }
        return T(bigEndian: be)
    }
}

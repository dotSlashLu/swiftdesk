// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import Foundation
import Network

public enum StreamIOError: Error, LocalizedError {
    case closed
    case networkError(NWError)
    case frameTooLarge(Int, max: Int)
    case invalidStreamKind(UInt8)

    public var errorDescription: String? {
        switch self {
        case .closed:
            return "QUIC stream closed."
        case .networkError(let err):
            return "Network stream error: \(err.localizedDescription)"
        case .frameTooLarge(let size, let max):
            return "Received frame of \(size) bytes exceeds limit of \(max) bytes."
        case .invalidStreamKind(let raw):
            return "Unknown QUIC stream kind tag: \(raw)."
        }
    }
}

/// Async length-prefixed frame reader/writer on top of an Apple `NWConnection` (QUIC stream).
public final class QUICStreamChannel: @unchecked Sendable {
    public let connection: NWConnection
    private let maxFrameBytes: Int

    public init(connection: NWConnection, maxFrameBytes: Int) {
        self.connection = connection
        self.maxFrameBytes = maxFrameBytes
    }

    public func readExact(_ length: Int) async throws -> Data {
        guard length > 0 else { return Data() }
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: StreamIOError.networkError(error))
                    return
                }
                guard let data, data.count == length else {
                    continuation.resume(throwing: StreamIOError.closed)
                    return
                }
                if isComplete && data.isEmpty {
                    continuation.resume(throwing: StreamIOError.closed)
                    return
                }
                continuation.resume(returning: data)
            }
        }
    }

    public func writeRaw(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: StreamIOError.networkError(error))
                } else {
                    continuation.resume(returning: ())
                }
            })
        }
    }

    public func writeStreamKind(_ kind: StreamKind) async throws {
        try await writeRaw(Data([kind.rawValue]))
    }

    public func readStreamKind() async throws -> StreamKind {
        let byte = try await readExact(1)[0]
        guard let kind = StreamKind(rawValue: byte) else {
            throw StreamIOError.invalidStreamKind(byte)
        }
        return kind
    }

    public func sendFrame(_ payload: Data) async throws {
        guard payload.count <= maxFrameBytes else {
            throw StreamIOError.frameTooLarge(payload.count, max: maxFrameBytes)
        }
        let packed = WireCodec.packFrame(payload)
        try await writeRaw(packed)
    }

    public func receiveFrame() async throws -> Data {
        let header = try await readExact(4)
        let length = try WireCodec.decodeLengthHeader(header)
        guard length <= maxFrameBytes else {
            throw StreamIOError.frameTooLarge(length, max: maxFrameBytes)
        }
        if length == 0 { return Data() }
        return try await readExact(length)
    }

    public func sendControl(_ message: ControlMessage) async throws {
        let data = try WireCodec.encodeControl(message)
        try await sendFrame(data)
    }

    public func receiveControl() async throws -> ControlMessage {
        let data = try await receiveFrame()
        return try WireCodec.decodeControl(data)
    }

    public func sendVideo(_ packet: VideoPacket) async throws {
        let data = WireCodec.encodeVideo(packet)
        try await sendFrame(data)
    }

    public func receiveVideo() async throws -> VideoPacket {
        let data = try await receiveFrame()
        return try WireCodec.decodeVideo(data)
    }

    public func sendAudio(_ packet: AudioPacket) async throws {
        let data = WireCodec.encodeAudio(packet)
        try await sendFrame(data)
    }

    public func receiveAudio() async throws -> AudioPacket {
        let data = try await receiveFrame()
        return try WireCodec.decodeAudio(data)
    }

    public func close() {
        connection.cancel()
    }
}

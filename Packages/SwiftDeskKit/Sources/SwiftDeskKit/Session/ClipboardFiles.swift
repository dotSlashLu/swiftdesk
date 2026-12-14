// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CryptoKit
import Foundation

public struct FileTransferProgress: Sendable {
    public let incoming: Bool
    public let name: String
    public let count: Int
    public let completed: Int
    public let totalBytes: Int64
    public let bytes: Int64
    public var error: String?
    public var canceled = false
    public var finished = false
}

public struct FileTransferHandlers: Sendable {
    let receive: @MainActor @Sendable ([URL]) -> Bool
    let progress: @MainActor @Sendable (FileTransferProgress) -> Void
    let allowed: @MainActor @Sendable () -> Bool
    let copiedFiles: (@MainActor @Sendable () -> Task<[URL], Never>)?

    public init(allowed: @escaping @MainActor @Sendable () -> Bool,
                receive: @escaping @MainActor @Sendable ([URL]) -> Bool,
                progress: @escaping @MainActor @Sendable (FileTransferProgress) -> Void = { _ in },
                copiedFiles: (@MainActor @Sendable () -> Task<[URL], Never>)? = nil) {
        self.allowed = allowed
        self.receive = receive
        self.progress = progress
        self.copiedFiles = copiedFiles
    }
}

struct FileEntry: Codable, Sendable {
    let name: String
    let size: Int64

    static func validate(_ entries: [Self]) throws -> Int64 {
        guard (1...256).contains(entries.count) else { throw FileTransferError.invalid }
        var names = Set<String>()
        var total: Int64 = 0
        for entry in entries {
            let name = entry.name
            guard !name.isEmpty, name.utf8.count <= 255, name != ".", name != "..",
                  !name.contains("/"), !name.contains(":"), !name.contains("\\"),
                  name.rangeOfCharacter(from: .controlCharacters) == nil,
                  names.insert(name.lowercased()).inserted,
                  entry.size >= 0, entry.size <= (1 << 34) - total else { throw FileTransferError.invalid }
            total += entry.size
        }
        return total
    }
}

enum FileTransferError: LocalizedError {
    case invalid, checksum, timeout, refused, busy
    var errorDescription: String? {
        switch self {
        case .invalid: "Choose up to 256 regular files with unique names (16 GiB total)."
        case .checksum: "File size or SHA-256 checksum mismatch."
        case .timeout: "Timed out waiting for file confirmation."
        case .refused: "The other Mac declined the file transfer."
        case .busy: "A file transfer is already in progress."
        }
    }
}

enum FileMessage: Codable {
    case offer([FileEntry])
    case chunk(Data)
    case digest(Data)
    case ack(Int)
    case cancel
    case reject
}

struct FileEnvelope: Codable {
    let id: UUID
    let message: FileMessage

    func encode() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }
}

/// Staging never uses a path from the peer. Only a verified batch reaches NSPasteboard.
private final class IncomingFiles {
    let id: UUID
    let entries: [FileEntry]
    let directory: URL
    var urls: [URL] = []
    var file: FileHandle?
    var hash = SHA256()
    var offset: Int64 = 0
    var frames = 0
    var status: FileTransferProgress
    var published = false

    init(id: UUID, entries: [FileEntry]) throws {
        let total = try FileEntry.validate(entries)
        self.id = id
        self.entries = entries
        status = .init(incoming: true, name: entries[0].name, count: entries.count, completed: 0, totalBytes: total, bytes: 0)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("SwiftDesk-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit {
        try? file?.close()
        if !published { try? FileManager.default.removeItem(at: directory) }
    }

    func append(_ data: Data, digest: Data? = nil) throws {
        let index = urls.count
        guard index < entries.count, data.count <= FileTransfer.chunkSize else { throw FileTransferError.invalid }
        let entry = entries[index]
        guard offset + Int64(data.count) <= entry.size else { throw FileTransferError.checksum }
        let url = directory.appendingPathComponent(entry.name)
        if file == nil {
            try Data().write(to: url, options: .withoutOverwriting)
            file = try FileHandle(forWritingTo: url)
        }
        try file?.write(contentsOf: data)
        hash.update(data: data)
        offset += Int64(data.count)
        if let digest {
            guard offset == entry.size, Data(hash.finalize()) == digest else { throw FileTransferError.checksum }
            try file?.close()
            file = nil
            urls.append(url)
            offset = 0
            hash = SHA256()
        }
        frames += 1
        status = .init(incoming: true, name: entry.name, count: entries.count, completed: urls.count,
                       totalBytes: status.totalBytes, bytes: status.bytes + Int64(data.count))
    }
}

/// The enclosing stream supplies encryption (QUIC TLS or relay ChaChaPoly).
/// Acknowledgments bound outstanding data even when WebSocket sends complete immediately.
actor FileTransfer {
    static let chunkSize = 32 * 1024
    static let maxFrame = 128 * 1024
    private let handlers: FileTransferHandlers
    private let write: @Sendable (Data) async throws -> Void
    private var incoming: IncomingFiles?
    private var outgoing: UUID?
    private var acknowledged = -1
    private var rejected = false
    private var closed = false

    init(handlers: FileTransferHandlers, write: @escaping @Sendable (Data) async throws -> Void) {
        self.handlers = handlers
        self.write = write
    }

    private func send(_ id: UUID, _ message: FileMessage) async throws {
        try await write(FileEnvelope(id: id, message: message).encode())
    }

    private func check(_ id: UUID) throws {
        try Task.checkCancellation()
        guard outgoing == id, !closed else { throw CancellationError() }
        if rejected { throw FileTransferError.refused }
    }

    private func confirm(_ id: UUID, _ index: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while acknowledged < index {
            try check(id)
            if ContinuousClock.now >= deadline { throw FileTransferError.timeout }
            try await Task.sleep(for: .milliseconds(5))
        }
        try check(id)
    }

    func upload(_ urls: [URL]) async throws {
        guard !closed, incoming == nil, outgoing == nil else { throw FileTransferError.busy }
        let id = UUID()
        outgoing = id
        acknowledged = -1
        rejected = false
        defer { if outgoing == id { outgoing = nil } }
        var status = FileTransferProgress(incoming: false, name: "", count: urls.count, completed: 0, totalBytes: 0, bytes: 0)
        do {
            guard await handlers.allowed() else { throw FileTransferError.refused }
            let entries = try urls.map { url -> FileEntry in
                guard url.isFileURL else { throw FileTransferError.invalid }
                let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize else {
                    throw FileTransferError.invalid
                }
                return FileEntry(name: url.lastPathComponent, size: Int64(size))
            }
            let total = try FileEntry.validate(entries)
            status = .init(incoming: false, name: entries[0].name, count: urls.count, completed: 0, totalBytes: total, bytes: 0)
            await handlers.progress(status)
            try check(id)
            try await send(id, .offer(entries))
            try await confirm(id, 0)
            var bytes: Int64 = 0
            var frames = 0
            for (index, url) in urls.enumerated() {
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                var hash = SHA256()
                var size: Int64 = 0
                while let data = try file.read(upToCount: Self.chunkSize), !data.isEmpty {
                    try check(id)
                    size += Int64(data.count)
                    guard size <= entries[index].size else { throw FileTransferError.checksum }
                    hash.update(data: data)
                    try await send(id, .chunk(data))
                    bytes += Int64(data.count)
                    frames += 1
                    if frames % 8 == 0 {
                        try await confirm(id, frames)
                        status = .init(incoming: false, name: entries[index].name, count: urls.count, completed: index,
                                       totalBytes: total, bytes: bytes)
                        await handlers.progress(status)
                    }
                }
                try check(id)
                guard size == entries[index].size else { throw FileTransferError.checksum }
                try await send(id, .digest(Data(hash.finalize())))
                frames += 1
                if frames % 8 == 0 && index + 1 < urls.count { try await confirm(id, frames) }
            }
            try await confirm(id, Int.max)
            status = .init(incoming: false, name: entries.last?.name ?? "", count: urls.count, completed: urls.count,
                           totalBytes: total, bytes: bytes)
            status.finished = true
            await handlers.progress(status)
        } catch {
            if outgoing == id { try? await send(id, .cancel) }
            status.canceled = error is CancellationError
            status.error = status.canceled ? nil : error.localizedDescription
            await handlers.progress(status)
            throw error
        }
    }

    func receive(_ data: Data) async {
        guard !closed, data.count <= Self.maxFrame,
              let frame = try? PropertyListDecoder().decode(FileEnvelope.self, from: data) else { return }
        let id = frame.id
        do {
            switch frame.message {
            case .offer(let entries):
                guard await handlers.allowed(), incoming == nil, outgoing == nil, !closed else { throw FileTransferError.refused }
                let batch = try IncomingFiles(id: id, entries: entries)
                incoming = batch
                await handlers.progress(batch.status)
                try await send(id, .ack(0))
            case .chunk(let data):
                guard let batch = incoming, batch.id == id else { return }
                try batch.append(data)
                if batch.frames % 8 == 0 {
                    await handlers.progress(batch.status)
                    try await send(id, .ack(batch.frames))
                }
            case .digest(let digest):
                guard let batch = incoming, batch.id == id else { return }
                try batch.append(Data(), digest: digest)
                if batch.urls.count == batch.entries.count {
                    guard await handlers.allowed(), incoming === batch, await handlers.receive(batch.urls) else {
                        throw FileTransferError.refused
                    }
                    batch.published = true
                    batch.status.finished = true
                    incoming = nil
                    await handlers.progress(batch.status)
                    try await send(id, .ack(Int.max))
                } else if batch.frames % 8 == 0 {
                    try await send(id, .ack(batch.frames))
                }
            case .ack(let index):
                if outgoing == id { acknowledged = index }
            case .reject, .cancel:
                if outgoing == id { rejected = true }
                if let batch = incoming, batch.id == id {
                    incoming = nil
                    batch.status.canceled = true
                    await handlers.progress(batch.status)
                }
            }
        } catch {
            if let batch = incoming, batch.id == id {
                incoming = nil
                batch.status.error = error.localizedDescription
                await handlers.progress(batch.status)
            }
            try? await send(id, .reject)
        }
    }

    func cancel(close: Bool = false) async {
        closed = closed || close
        let id = outgoing ?? incoming?.id
        let batch = incoming
        incoming = nil
        outgoing = nil
        if let batch {
            batch.status.canceled = true
            await handlers.progress(batch.status)
        }
        if !close, let id { try? await send(id, .cancel) }
    }
}

/// Keep disk writes off the relay reader while preserving bulk message ordering.
final class FilePipe: @unchecked Sendable {
    let transfer: FileTransfer
    private let queue = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingOldest(32))
    private let worker: Task<Void, Never>
    private let channel: QUICStreamChannel?

    init(_ handlers: FileTransferHandlers, channel: QUICStreamChannel? = nil,
         write: @escaping @Sendable (Data) async throws -> Void) {
        self.channel = channel
        let transfer = FileTransfer(handlers: handlers, write: write)
        self.transfer = transfer
        let stream = queue.stream
        worker = Task.detached(priority: .utility) {
            for await payload in stream {
                if Task.isCancelled { break }
                await transfer.receive(payload)
            }
            await transfer.cancel(close: true)
        }
    }

    func enqueue(_ data: Data) {
        if data.count > FileTransfer.maxFrame { close(); return }
        if case .dropped = queue.continuation.yield(data) { close() }
    }

    func read() async {
        guard let channel else { return }
        defer { close() }
        while !Task.isCancelled, let payload = try? await channel.receiveFrame() {
            enqueue(payload)
        }
    }

    func close() {
        queue.continuation.finish()
        worker.cancel()
        channel?.close()
    }
}

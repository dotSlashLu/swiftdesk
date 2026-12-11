import Foundation

/// Length-prefixed frame transport over a Unix domain socket.
///
/// Wire format shared with `core/src/rpc/mod.rs`:
///   `u32be length | u8 kind | payload`
/// `kind == 0` is UTF-8 JSON, `kind == 1` is an inline BGRA video frame,
/// `kind == 2` is a 48-byte zero-copy shared-memory video frame notification.
final class SocketClient {
    enum Kind: UInt8 {
        case json = 0
        case video = 1
        case shmVideo = 2
    }

    private let readQueue = DispatchQueue(label: "com.swiftdesk.socket.read", qos: .userInteractive)
    private let writeQueue = DispatchQueue(label: "com.swiftdesk.socket.write", qos: .userInteractive)
    private let stateLock = NSLock()
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?

    /// Reusable read scratchpad (allocated once, never zero-filled per read).
    private let readScratchSize = 1 << 20
    private let readScratch: UnsafeMutableRawPointer
    /// Growable read accumulator with O(1) read cursor (avoids O(N) `removeFirst` shifts).
    private var buffer = Data()
    private var readOffset = 0

    private final class VideoDelivery: @unchecked Sendable {
        var kind: Kind
        var payload: Data
        init(kind: Kind, payload: Data) {
            self.kind = kind
            self.payload = payload
        }
    }

    private let videoLock = NSLock()
    private var pendingVideo: VideoDelivery?

    /// Pending coalesced mouse_move frame waiting to be written on `writeQueue`.
    private let mouseMoveLock = NSLock()
    private var pendingMouseMove: (key: String, payload: Data)?
    private var mouseMoveScheduled = false

    var onJSON: (@MainActor (Data) -> Void)?
    var onVideo: (@MainActor (Data) -> Void)?
    var onShmVideo: (@MainActor (Data) -> Void)?
    var onClose: (@MainActor () -> Void)?

    var isConnected: Bool {
        stateLock.withLock { fd >= 0 }
    }

    init() {
        readScratch = UnsafeMutableRawPointer.allocate(byteCount: readScratchSize, alignment: 64)
        buffer.reserveCapacity(64 * 1024)
    }

    deinit {
        readScratch.deallocate()
    }

    static var defaultPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent("Library/Application Support/SwiftDesk/core.sock")
            .path
    }

    func connect(path: String = SocketClient.defaultPath) throws {
        var failure: Error?
        readQueue.sync {
            writeQueue.sync {
                do {
                    try connectLocked(path: path)
                } catch {
                    failure = error
                }
            }
        }
        if let failure { throw failure }
    }

    private func connectLocked(path: String) throws {
        closeLocked()
        let sock = socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw CoreError.socket(errno)
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLength = MemoryLayout.size(ofValue: addr.sun_path) - 1
        _ = path.withCString { src in
            withUnsafeMutablePointer(to: &addr.sun_path) { dst in
                dst.withMemoryRebound(to: CChar.self, capacity: maxLength) { chars in
                    strncpy(chars, src, maxLength)
                }
            }
        }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                Darwin.connect(sock, sockaddrPtr, size)
            }
        }
        guard result == 0 else {
            let code = errno
            Darwin.close(sock)
            throw CoreError.connect(path: path, code: code)
        }
        _ = fcntl(sock, F_SETFL, O_NONBLOCK)
        var bufSize: Int32 = 4 * 1024 * 1024
        _ = setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        var noSigPipe: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        stateLock.withLock { self.fd = sock }
        startReading(descriptor: sock)
    }

    func close() {
        readQueue.sync {
            writeQueue.sync {
                closeLocked()
            }
        }
    }

    private func closeLocked() {
        let currentFD = stateLock.withLock { () -> Int32 in
            let prev = fd
            fd = -1
            return prev
        }
        if let readSource {
            readSource.cancel()
        } else if currentFD >= 0 {
            Darwin.close(currentFD)
        }
        readSource = nil
        buffer.removeAll(keepingCapacity: true)
        readOffset = 0
        endVideoBatch()
        mouseMoveLock.withLock {
            pendingMouseMove = nil
            mouseMoveScheduled = false
        }
    }

    private func startReading(descriptor: Int32) {
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: readQueue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let active = self.stateLock.withLock { self.fd == descriptor }
            guard active else { return }
            self.drain(descriptor: descriptor)
        }
        source.setCancelHandler {
            Darwin.close(descriptor)
        }
        readSource = source
        source.resume()
    }

    private func drain(descriptor: Int32) {
        while true {
            let n = read(descriptor, readScratch, readScratchSize)
            if n > 0 {
                buffer.append(readScratch.assumingMemoryBound(to: UInt8.self), count: n)
                parse()
            } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                compactBufferIfNeeded()
                return
            } else {
                writeQueue.sync { closeLocked() }
                DispatchQueue.main.async { [weak self] in self?.onClose?() }
                return
            }
        }
    }

    private func parse() {
        while buffer.count - readOffset >= 5 {
            let h = buffer.startIndex + readOffset
            let length = Int(buffer[h]) << 24
                | Int(buffer[h + 1]) << 16
                | Int(buffer[h + 2]) << 8
                | Int(buffer[h + 3])
            guard buffer.count - readOffset >= 5 + length else { return }
            let kindRaw = buffer[h + 4]
            let payloadStart = h + 5
            let payloadEnd = payloadStart + length
            let payload = Data(buffer[payloadStart..<payloadEnd])
            readOffset += 5 + length

            switch Kind(rawValue: kindRaw) {
            case .json:
                // Display and session changes must reach the UI in wire order.
                endVideoBatch()
                DispatchQueue.main.async { [weak self] in self?.onJSON?(payload) }
            case .video:
                enqueueVideo(kind: .video, payload: payload)
            case .shmVideo:
                enqueueVideo(kind: .shmVideo, payload: payload)
            case nil:
                break
            }
        }
    }

    private func compactBufferIfNeeded() {
        if readOffset == 0 { return }
        if readOffset >= buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= 65536 && readOffset * 2 >= buffer.count {
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + readOffset))
            readOffset = 0
        }
    }

    private func endVideoBatch() {
        videoLock.withLock { pendingVideo = nil }
    }

    private func enqueueVideo(kind: Kind, payload: Data) {
        let delivery: VideoDelivery? = videoLock.withLock {
            if let pendingVideo {
                pendingVideo.kind = kind
                pendingVideo.payload = payload
                return nil
            }
            let delivery = VideoDelivery(kind: kind, payload: payload)
            pendingVideo = delivery
            return delivery
        }
        guard let delivery else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let (kind, payload) = self.videoLock.withLock {
                if self.pendingVideo === delivery { self.pendingVideo = nil }
                return (delivery.kind, delivery.payload)
            }
            switch kind {
            case .shmVideo:
                self.onShmVideo?(payload)
            case .video:
                self.onVideo?(payload)
            case .json:
                break
            }
        }
    }

    func sendJSON(_ object: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object)
        else { return }
        // Preserve strict ordering: flush any coalesced mouse_move ahead of clicks/keys/control.
        let flushedMouse: Data? = mouseMoveLock.withLock {
            let pending = pendingMouseMove?.payload
            pendingMouseMove = nil
            return pending
        }
        writeQueue.async { [weak self] in
            guard let self else { return }
            if let flushedMouse {
                self.writeLocked(kind: .json, payload: flushedMouse)
            }
            self.writeLocked(kind: .json, payload: data)
        }
    }

    /// Sends a high-frequency mouse_move JSON frame, coalescing back-to-back moves
    /// with identical button/modifier state so pointer latency stays minimal even on
    /// 500–1000 Hz mice and ProMotion trackpads.
    func sendMouseMoveJSON(_ object: [String: Any], coalesceKey: String) {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object)
        else { return }
        let (flushed, shouldSchedule): (Data?, Bool) = mouseMoveLock.withLock {
            var flushed: Data?
            if let existing = pendingMouseMove, existing.key != coalesceKey {
                flushed = existing.payload
            }
            pendingMouseMove = (coalesceKey, data)
            if mouseMoveScheduled {
                return (flushed, false)
            }
            mouseMoveScheduled = true
            return (flushed, true)
        }
        if let flushed {
            writeQueue.async { [weak self] in
                self?.writeLocked(kind: .json, payload: flushed)
            }
        }
        guard shouldSchedule else { return }
        writeQueue.async { [weak self] in
            guard let self else { return }
            while true {
                let next: Data? = self.mouseMoveLock.withLock {
                    if let pending = self.pendingMouseMove {
                        self.pendingMouseMove = nil
                        return pending.payload
                    }
                    self.mouseMoveScheduled = false
                    return nil
                }
                guard let payload = next else { return }
                self.writeLocked(kind: .json, payload: payload)
            }
        }
    }

    /// Wait for queued control writes before the app's termination callback returns.
    func flush() {
        writeQueue.sync {}
    }

    private func writeLocked(kind: Kind, payload: Data) {
        let sock = stateLock.withLock { fd }
        guard sock >= 0 else { return }
        var frame = Data(capacity: 5 + payload.count)
        var length = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(kind.rawValue)
        frame.append(payload)
        frame.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = write(sock, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                    let ready = poll(&pfd, 1, 50)
                    if ready <= 0 {
                        if ready < 0 && errno == EINTR { continue }
                        return
                    }
                } else if errno == EINTR {
                    continue
                } else {
                    return
                }
            }
        }
    }
}

enum CoreError: LocalizedError {
    case socket(Int32)
    case connect(path: String, code: Int32)
    case notConnected
    case requestFailed(String)

    var errorDescription: String? { message.description }

    var message: LocalizedMessage {
        switch self {
        case .socket(let code):
            return LocalizedMessage("socket() failed: %@", LocalizedMessage(String(cString: strerror(code))))
        case .connect(let path, let code):
            return LocalizedMessage("connect(%@) failed: %@", LocalizedMessage(path), LocalizedMessage(String(cString: strerror(code))))
        case .notConnected:
            return "Not connected to the SwiftDesk core"
        case .requestFailed(let message):
            return LocalizedMessage(message)
        }
    }
}

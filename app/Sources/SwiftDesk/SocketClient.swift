import Foundation

/// Length-prefixed frame transport over a Unix domain socket.
///
/// Wire format shared with `core/src/rpc/mod.rs`:
///   `u32be length | u8 kind | payload`
/// `kind == 0` is UTF-8 JSON, `kind == 1` is a video frame.
final class SocketClient {
    enum Kind: UInt8 {
        case json = 0
        case video = 1
    }

    private let queue = DispatchQueue(label: "com.swiftdesk.socket")
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var buffer = Data()

    private final class VideoDelivery: @unchecked Sendable {
        var payload: Data
        init(_ payload: Data) { self.payload = payload }
    }

    private let videoLock = NSLock()
    private var pendingVideo: VideoDelivery?

    var onJSON: (@MainActor (Data) -> Void)?
    var onVideo: (@MainActor (Data) -> Void)?
    var onClose: (@MainActor () -> Void)?

    var isConnected: Bool { fd >= 0 }

    static var defaultPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent("Library/Application Support/SwiftDesk/core.sock")
            .path
    }

    func connect(path: String = SocketClient.defaultPath) throws {
        var failure: Error?
        queue.sync {
            do {
                try connectLocked(path: path)
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
    }

    private func connectLocked(path: String) throws {
        do {
            closeLocked()
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw CoreError.socket(errno)
            }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let maxLength = MemoryLayout.size(ofValue: addr.sun_path) - 1
            path.withCString { src in
                withUnsafeMutablePointer(to: &addr.sun_path) { dst in
                    dst.withMemoryRebound(to: CChar.self, capacity: maxLength) { chars in
                        strncpy(chars, src, maxLength)
                    }
                }
            }
            let size = socklen_t(MemoryLayout<sockaddr_un>.size)
            let result = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    Darwin.connect(fd, sockaddrPtr, size)
                }
            }
            guard result == 0 else {
                let code = errno
                Darwin.close(fd)
                throw CoreError.connect(path: path, code: code)
            }
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            self.fd = fd
            startReading()
        }
    }

    func close() {
        queue.sync { closeLocked() }
    }

    private func closeLocked() {
        if let readSource {
            readSource.cancel()
        } else if fd >= 0 {
            Darwin.close(fd)
        }
        readSource = nil
        fd = -1
        buffer.removeAll()
        endVideoBatch()
    }

    private func startReading() {
        let descriptor = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self, self.fd == descriptor else { return }
            self.drain()
        }
        source.setCancelHandler {
            Darwin.close(descriptor)
        }
        readSource = source
        source.resume()
    }

    private func drain() {
        var chunk = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n > 0 {
                buffer.append(chunk, count: n)
                parse()
            } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                return
            } else {
                closeLocked()
                DispatchQueue.main.async { [weak self] in self?.onClose?() }
                return
            }
        }
    }

    private func parse() {
        while buffer.count >= 5 {
            let header = buffer.prefix(5)
            let length = Int(header[header.startIndex]) << 24
                | Int(header[header.startIndex + 1]) << 16
                | Int(header[header.startIndex + 2]) << 8
                | Int(header[header.startIndex + 3])
            guard buffer.count >= 5 + length else { return }
            let kind = header[header.startIndex + 4]
            let start = buffer.startIndex + 5
            let payload = buffer[start..<(start + length)]
            buffer.removeFirst(5 + length)
            switch Kind(rawValue: kind) {
            case .json:
                // Display and session changes must reach the UI in wire order.
                endVideoBatch()
                DispatchQueue.main.async { [weak self] in self?.onJSON?(payload) }
            case .video:
                enqueueVideo(payload)
            case nil:
                break
            }
        }
    }

    private func endVideoBatch() {
        videoLock.withLock { pendingVideo = nil }
    }

    private func enqueueVideo(_ payload: Data) {
        let delivery: VideoDelivery? = videoLock.withLock {
            if let pendingVideo {
                pendingVideo.payload = payload
                return nil
            }
            let delivery = VideoDelivery(payload)
            pendingVideo = delivery
            return delivery
        }
        guard let delivery else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let payload = self.videoLock.withLock {
                if self.pendingVideo === delivery { self.pendingVideo = nil }
                return delivery.payload
            }
            self.onVideo?(payload)
        }
    }

    func sendJSON(_ object: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object)
        else { return }
        queue.async { [weak self] in
            self?.writeLocked(kind: .json, payload: data)
        }
    }

    /// Wait for queued control writes before the app's termination callback returns.
    func flush() {
        queue.sync {}
    }

    private func writeLocked(kind: Kind, payload: Data) {
        guard fd >= 0 else { return }
        var frame = Data(capacity: 5 + payload.count)
        var length = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(kind.rawValue)
        frame.append(payload)
        frame.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if errno == EAGAIN {
                    usleep(500)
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

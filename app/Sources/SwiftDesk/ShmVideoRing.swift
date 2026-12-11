import Foundation
import Metal

/// Read-only memory-mapped view of the triple-buffered shared-memory video ring
/// created by `swiftdesk-core` (`core/src/rpc/shm.rs`).
///
/// The backing file is page-aligned (16 KB) and each slot is 64 MiB, allowing
/// Apple Silicon / macOS Metal to bind the entire ring via `makeBuffer(bytesNoCopy:)`
/// and render frames with zero CPU pixel copies and zero GPU uploads.
final class ShmVideoRing: @unchecked Sendable {
    let path: String
    let slots: Int
    let slotSize: Int
    let generation: UInt32
    let totalSize: Int

    private let fd: Int32
    private let base: UnsafeMutableRawPointer
    private let lock = NSLock()
    private var cachedDeviceID: UInt64 = 0
    private var cachedMetalBuffer: MTLBuffer?

    init(path: String, slots: Int, slotSize: Int, generation: UInt32) throws {
        guard slots > 0, slotSize > 0 else {
            throw CoreError.requestFailed("Invalid shared-memory video ring parameters")
        }
        let (total, overflow) = slots.multipliedReportingOverflow(by: slotSize)
        guard !overflow, total > 0 else {
            throw CoreError.requestFailed("Shared-memory video ring size overflow")
        }

        let fd = open(path, O_RDONLY)
        guard fd >= 0 else {
            throw CoreError.requestFailed("Failed to open video shm ring: \(String(cString: strerror(errno)))")
        }

        let mapped = mmap(nil, total, PROT_READ, MAP_SHARED, fd, 0)
        guard mapped != MAP_FAILED, let ptr = mapped else {
            let code = errno
            Darwin.close(fd)
            throw CoreError.requestFailed("Failed to mmap video shm ring: \(String(cString: strerror(code)))")
        }

        self.path = path
        self.slots = slots
        self.slotSize = slotSize
        self.generation = generation
        self.totalSize = total
        self.fd = fd
        self.base = ptr
    }

    deinit {
        cachedMetalBuffer = nil
        munmap(base, totalSize)
        Darwin.close(fd)
    }

    func slotOffset(for slot: Int) -> Int? {
        guard slot >= 0, slot < slots else { return nil }
        return slot * slotSize
    }

    func slotPointer(for slot: Int, byteCount: Int) -> UnsafeRawPointer? {
        guard let offset = slotOffset(for: slot), byteCount >= 0, byteCount <= slotSize else {
            return nil
        }
        return UnsafeRawPointer(base.advanced(by: offset))
    }

    func copySlotData(slot: Int, byteCount: Int) -> Data? {
        guard let ptr = slotPointer(for: slot, byteCount: byteCount) else { return nil }
        return Data(bytes: ptr, count: byteCount)
    }

    /// Returns a shared zero-copy `MTLBuffer` backed directly by the mmap'd ring.
    func metalBuffer(for device: MTLDevice) -> MTLBuffer? {
        lock.withLock {
            if let existing = cachedMetalBuffer, cachedDeviceID == device.registryID {
                return existing
            }
            let pageSize = Int(getpagesize())
            let alignedAddr = Int(bitPattern: base) % pageSize == 0
            let alignedLen = totalSize % pageSize == 0
            guard alignedAddr && alignedLen else { return nil }
            let buffer = device.makeBuffer(
                bytesNoCopy: base,
                length: totalSize,
                options: .storageModeShared,
                deallocator: nil
            )
            cachedMetalBuffer = buffer
            cachedDeviceID = device.registryID
            return buffer
        }
    }
}

struct ShmFrameRef {
    let ring: ShmVideoRing
    let slot: Int
    let generation: UInt32
}

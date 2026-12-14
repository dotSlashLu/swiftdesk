import AppKit
import Foundation

/// Decoded straight-RGBA remote cursor shape received from `swiftdesk-core`.
struct RemoteCursorData: Equatable {
    static let maxDimension = 512

    let id: String
    let width: Int
    let height: Int
    let hotX: Int
    let hotY: Int
    let scale: Double
    let rgba: Data

    static func parse(_ payload: [String: Any]) -> RemoteCursorData? {
        guard let id = payload["id"] as? String, !id.isEmpty,
              let width = payload["width"] as? Int,
              let height = payload["height"] as? Int,
              let hotX = payload["hotx"] as? Int,
              let hotY = payload["hoty"] as? Int,
              let encoded = payload["rgba_base64"] as? String,
              (1...maxDimension).contains(width),
              (1...maxDimension).contains(height),
              let rgba = Data(base64Encoded: encoded)
        else { return nil }

        let (pixelCount, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        let (expectedBytes, byteOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        guard !pixelOverflow, !byteOverflow, rgba.count == expectedBytes else { return nil }

        let rawScale: Double
        if let doubleScale = payload["scale"] as? Double {
            rawScale = doubleScale
        } else if let numberScale = payload["scale"] as? NSNumber {
            rawScale = numberScale.doubleValue
        } else {
            rawScale = 1.0
        }
        let scale = (rawScale.isFinite && rawScale > 0) ? rawScale : 1.0

        return RemoteCursorData(
            id: id,
            width: width,
            height: height,
            hotX: hotX,
            hotY: hotY,
            scale: scale,
            rgba: rgba
        )
    }

    func makeCursor() -> NSCursor? {
        guard (1...Self.maxDimension).contains(width),
              (1...Self.maxDimension).contains(height),
              rgba.count == width * height * 4
        else { return nil }

        guard let provider = CGDataProvider(data: rgba as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }

        let bitmapInfo = CGBitmapInfo.byteOrder32Big.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
        )
        guard let cgImage = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else { return nil }

        let effectiveScale = (scale.isFinite && scale > 0) ? scale : 1.0
        let pointSize = NSSize(
            width: CGFloat(width) / CGFloat(effectiveScale),
            height: CGFloat(height) / CGFloat(effectiveScale)
        )
        let hotSpot = NSPoint(
            x: max(0, min(pointSize.width, CGFloat(hotX) / CGFloat(effectiveScale))),
            y: max(0, min(pointSize.height, CGFloat(hotY) / CGFloat(effectiveScale)))
        )
        let image = NSImage(cgImage: cgImage, size: pointSize)
        return NSCursor(image: image, hotSpot: hotSpot)
    }
}

/// Bounded remote cursor cache that protects frequently reused system cursors
/// (arrow, I-beam, pointing hand, resize) from being evicted by bursts of
/// single-use dynamic cursors such as macOS `Cmd+Shift+4` coordinate crosshairs.
struct RemoteCursorCache {
    private struct Entry {
        let cursor: NSCursor
        var hits: Int
        var lastUsed: UInt64
    }

    let maxEntries: Int
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0
    private(set) var activeID: String?

    init(maxEntries: Int = 512) {
        self.maxEntries = max(1, maxEntries)
    }

    var count: Int { entries.count }

    var activeCursor: NSCursor? {
        activeID.flatMap { entries[$0]?.cursor }
    }

    @discardableResult
    mutating func storeAndSelect(_ data: RemoteCursorData) -> NSCursor? {
        guard let cursor = data.makeCursor() else {
            activeID = nil
            return nil
        }
        clock &+= 1
        if let existing = entries[data.id] {
            entries[data.id] = Entry(cursor: cursor, hits: existing.hits + 1, lastUsed: clock)
        } else {
            entries[data.id] = Entry(cursor: cursor, hits: 1, lastUsed: clock)
            evictIfNeeded(keeping: data.id)
        }
        activeID = data.id
        return cursor
    }

    @discardableResult
    mutating func select(id: String) -> NSCursor? {
        guard var entry = entries[id] else {
            activeID = nil
            return nil
        }
        clock &+= 1
        entry.hits += 1
        entry.lastUsed = clock
        entries[id] = entry
        activeID = id
        return entry.cursor
    }

    mutating func reset() {
        entries.removeAll()
        activeID = nil
        clock = 0
    }

    private mutating func evictIfNeeded(keeping protectedID: String) {
        while entries.count > maxEntries {
            let singleUseVictim = entries
                .filter { $0.key != protectedID && $0.value.hits <= 1 }
                .min { $0.value.lastUsed < $1.value.lastUsed }?
                .key
            let victim = singleUseVictim ?? entries
                .filter { $0.key != protectedID }
                .min { $0.value.lastUsed < $1.value.lastUsed }?
                .key
            guard let victim else { break }
            entries.removeValue(forKey: victim)
        }
    }
}

/// Pushes remote cursor shape changes directly into `RemoteViewNSView` without
/// triggering SwiftUI view-tree diffing on high-frequency cursor updates.
@MainActor
final class CursorSink {
    private var cache = RemoteCursorCache()
    var activeCursor: NSCursor? { cache.activeCursor }
    var onDirectCursor: ((NSCursor?) -> Void)?

    func apply(data: RemoteCursorData) {
        let cursor = cache.storeAndSelect(data)
        onDirectCursor?(cursor)
    }

    func select(id: String) {
        let cursor = cache.select(id: id)
        onDirectCursor?(cursor)
    }

    func reset() {
        cache.reset()
        onDirectCursor?(nil)
    }
}

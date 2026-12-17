// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

#if os(macOS)
import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import SwiftDeskCore

/// Monitors macOS `NSCursor.currentSystem` and emits deduplicated, cache-friendly `CursorShape`
/// updates whenever the host cursor appearance changes (Arrow, I-Beam, Pointing Hand, Resize, etc.).
///
/// Pairing this with `SCStreamConfiguration.showsCursor = false` eliminates laggy double cursors:
/// the client renders a zero-latency local hardware cursor with the exact remote shape.
public final class CursorMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.swiftdesk.cursor.monitor", qos: .userInitiated)
    private var lastSentID: String?
    private var sentIDs: Set<String> = []
    private var onShape: (@Sendable (CursorShape) -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public func start(pollIntervalMs: Int = 40, onShape: @escaping @Sendable (CursorShape) -> Void) {
        stop()
        lock.withLock {
            self.onShape = onShape
            self.lastSentID = nil
            self.sentIDs.removeAll()
        }

        let source = DispatchSource.makeTimerSource(queue: queue)
        let interval = DispatchTimeInterval.milliseconds(max(16, pollIntervalMs))
        source.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(8))
        source.setEventHandler { [weak self] in
            self?.pollOnce()
        }
        lock.withLock {
            self.timer = source
        }
        source.resume()
    }

    public func stop() {
        let existing = lock.withLock { () -> DispatchSourceTimer? in
            let t = timer
            timer = nil
            onShape = nil
            lastSentID = nil
            sentIDs.removeAll()
            return t
        }
        existing?.cancel()
    }

    private func pollOnce() {
        guard let captured = Self.captureCurrentSystemCursor() else { return }

        let (callback, outbound): ((@Sendable (CursorShape) -> Void)?, CursorShape?) = lock.withLock {
            guard let cb = onShape else { return (nil, nil) }
            if captured.id == lastSentID {
                return (nil, nil)
            }
            lastSentID = captured.id
            if sentIDs.contains(captured.id) {
                return (cb, CursorShape(
                    id: captured.id,
                    width: captured.width,
                    height: captured.height,
                    hotX: captured.hotX,
                    hotY: captured.hotY,
                    scale: captured.scale,
                    rgba: nil
                ))
            }
            if sentIDs.count > 256 {
                sentIDs.removeAll()
            }
            sentIDs.insert(captured.id)
            return (cb, captured)
        }

        if let callback, let outbound {
            callback(outbound)
        }
    }

    /// Captures the active system cursor as straight-alpha RGBA8 with Retina pixel dimensions.
    static func captureCurrentSystemCursor() -> CursorShape? {
        guard let cursor = NSCursor.currentSystem else { return nil }
        let image = cursor.image
        let pointSize = image.size
        guard pointSize.width > 0, pointSize.height > 0 else { return nil }

        var rect = NSRect(origin: .zero, size: pointSize)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            return nil
        }

        let pixelW = cgImage.width
        let pixelH = cgImage.height
        guard (1...256).contains(pixelW), (1...256).contains(pixelH) else { return nil }

        let scale = max(1.0, Double(pixelW) / Double(pointSize.width))
        let hotX = max(0, min(pixelW - 1, Int((cursor.hotSpot.x * scale).rounded())))
        let hotY = max(0, min(pixelH - 1, Int((cursor.hotSpot.y * scale).rounded())))

        let byteCount = pixelW * pixelH * 4
        var rgba = Data(count: byteCount)
        let rendered: Bool = rgba.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(
                      data: base,
                      width: pixelW,
                      height: pixelH,
                      bitsPerComponent: 8,
                      bytesPerRow: pixelW * 4,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  ) else { return false }
            ctx.clear(CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: pixelW, height: pixelH))

            // Un-premultiply alpha so RemoteCursorData.makeCursor (CGImageAlphaInfo.last)
            // renders crisp edges with zero dark halos.
            let pixels = base.assumingMemoryBound(to: UInt8.self)
            var idx = 0
            while idx < byteCount {
                let a = Int(pixels[idx + 3])
                if a > 0 && a < 255 {
                    pixels[idx] = UInt8(min(255, (Int(pixels[idx]) * 255 + (a >> 1)) / a))
                    pixels[idx + 1] = UInt8(min(255, (Int(pixels[idx + 1]) * 255 + (a >> 1)) / a))
                    pixels[idx + 2] = UInt8(min(255, (Int(pixels[idx + 2]) * 255 + (a >> 1)) / a))
                }
                idx += 4
            }
            return true
        }
        guard rendered else { return nil }

        var hasher = SHA256()
        withUnsafeBytes(of: Int32(pixelW).bigEndian) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: Int32(pixelH).bigEndian) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: Int32(hotX).bigEndian) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: Int32(hotY).bigEndian) { hasher.update(bufferPointer: $0) }
        hasher.update(data: rgba)
        let digest = hasher.finalize()
        let id = digest.prefix(8).map { String(format: "%02x", $0) }.joined()

        return CursorShape(
            id: id,
            width: pixelW,
            height: pixelH,
            hotX: hotX,
            hotY: hotY,
            scale: scale,
            rgba: rgba
        )
    }
}
#endif

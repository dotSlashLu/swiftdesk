// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

#if os(macOS)
import AppKit
import Foundation
import SwiftDeskCore

/// Clean native `NSPasteboard` bridge with loop-prevention markers for bidirectional clipboard sync.
public final class SystemClipboardBridge: @unchecked Sendable {
    private static let originMarkerType = NSPasteboard.PasteboardType("com.swiftdesk.clipboard.remote-origin")

    private let lock = NSLock()
    private var monitorTask: Task<Void, Never>?
    private var lastChangeCount: Int = NSPasteboard.general.changeCount
    private var sequence: UInt64 = 0

    public init() {}

    public func startMonitoring(onLocalChange: @escaping @Sendable (ClipboardPayload) -> Void) {
        stopMonitoring()
        lastChangeCount = NSPasteboard.general.changeCount
        let task = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard let self else { break }
                if let payload = self.pollPasteboard() {
                    onLocalChange(payload)
                }
            }
        }
        lock.lock()
        monitorTask = task
        lock.unlock()
    }

    public func stopMonitoring() {
        lock.lock()
        let task = monitorTask
        monitorTask = nil
        lock.unlock()
        task?.cancel()
    }

    public func applyRemotePayload(_ payload: ClipboardPayload) {
        let pb = NSPasteboard.general
        pb.clearContents()
        switch payload.kind {
        case .plainText:
            if let text = String(data: payload.data, encoding: .utf8) {
                pb.setString(text, forType: .string)
            }
        case .pngImage:
            pb.setData(payload.data, forType: .png)
        }
        // Tag our own write so the local poller ignores it and prevents echo loops.
        pb.setData(Data([1]), forType: Self.originMarkerType)
        lock.lock()
        lastChangeCount = pb.changeCount
        lock.unlock()
    }

    private func pollPasteboard() -> ClipboardPayload? {
        let pb = NSPasteboard.general
        let current = pb.changeCount
        lock.lock()
        guard current != lastChangeCount else {
            lock.unlock()
            return nil
        }
        lastChangeCount = current
        lock.unlock()

        // Skip entries we just injected from a remote peer.
        if pb.data(forType: Self.originMarkerType) != nil {
            return nil
        }

        if let text = pb.string(forType: .string), !text.isEmpty {
            lock.lock()
            sequence += 1
            let seq = sequence
            lock.unlock()
            return ClipboardPayload(kind: .plainText, data: Data(text.utf8), sequence: seq)
        }
        if let png = pb.data(forType: .png), !png.isEmpty {
            lock.lock()
            sequence += 1
            let seq = sequence
            lock.unlock()
            return ClipboardPayload(kind: .pngImage, data: png, sequence: seq)
        }
        return nil
    }
}
#endif

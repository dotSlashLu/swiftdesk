// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

#if os(macOS)
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Clean-room macOS window relocator using public `ApplicationServices` (`AXUIElement`) APIs.
///
/// When a remote session activates an adaptive virtual display, running application windows on
/// physical monitors are moved and fitted cleanly into the virtual display's usable bounds, while
/// preserving their original frames so they are restored automatically when the session ends.
public final class WindowRelocator: @unchecked Sendable {
    private struct TrackedWindow {
        let element: AXUIElement
        let pid: pid_t
        let originalFrame: CGRect
    }

    private let lock = NSLock()
    private let workQueue = DispatchQueue(label: "com.swiftdesk.window.relocator", qos: .userInitiated)
    private var tracked: [TrackedWindow] = []

    public init() {}

    /// Captures the true physical-display frames of all open regular-app windows BEFORE the virtual
    /// display is promoted to Main Display `(0, 0)`, so disconnect restoration returns every window
    /// to its exact pixel-accurate physical coordinates.
    public func snapshotOriginalFrames(excluding virtualDisplayID: CGDirectDisplayID) async {
        await runWithTimeout(seconds: 2.0) { [weak self] in
            self?.snapshotOriginalFramesSync(excluding: virtualDisplayID)
        }
    }

    /// Relocates visible regular-app windows onto `targetDisplayID`, clamping oversized windows to
    /// fit cleanly inside the display's usable area (below the menu bar).
    public func relocateWindows(to targetDisplayID: CGDirectDisplayID) async {
        await runWithTimeout(seconds: 2.0) { [weak self] in
            self?.relocateWindowsSync(to: targetDisplayID)
        }
    }

    /// Restores all previously relocated windows back to their original physical-display positions
    /// and sizes. Call this after restoring physical display origins and before destroying the
    /// virtual display.
    public func restoreWindows() async {
        await runWithTimeout(seconds: 2.0) { [weak self] in
            self?.restoreWindowsSync()
        }
    }

    /// Runs an AX operation on `workQueue` with a hard deadline so a hung third-party app can
    /// never block session start, disconnect, or physical display restoration.
    private func runWithTimeout(seconds: Double, _ body: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            final class ResumeGate: @unchecked Sendable {
                private let lock = NSLock()
                private var resumed = false
                private let continuation: CheckedContinuation<Void, Never>
                init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
                func complete() {
                    let shouldResume = lock.withLock { () -> Bool in
                        if resumed { return false }
                        resumed = true
                        return true
                    }
                    if shouldResume { continuation.resume() }
                }
            }

            let gate = ResumeGate(continuation)
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
            timer.schedule(deadline: .now() + seconds)
            timer.setEventHandler {
                timer.cancel()
                gate.complete()
            }
            timer.resume()

            workQueue.async {
                body()
                timer.cancel()
                gate.complete()
            }
        }
    }

    /// Computes a clean destination frame inside `targetUsableBounds` that preserves the window's
    /// relative placement within its source display while clamping size and edges inside the viewport.
    public static func computeRelocatedFrame(
        windowFrame: CGRect,
        sourceDisplayBounds: CGRect?,
        targetUsableBounds: CGRect
    ) -> CGRect {
        let targetW = max(120.0, min(windowFrame.width, targetUsableBounds.width))
        let targetH = max(100.0, min(windowFrame.height, targetUsableBounds.height))

        let maxX = max(targetUsableBounds.minX, targetUsableBounds.maxX - targetW)
        let maxY = max(targetUsableBounds.minY, targetUsableBounds.maxY - targetH)

        let rawX: CGFloat
        let rawY: CGFloat
        if let src = sourceDisplayBounds, src.width > 0, src.height > 0 {
            let relX = (windowFrame.minX - src.minX) / src.width
            let relY = (windowFrame.minY - src.minY) / src.height
            rawX = targetUsableBounds.minX + relX * targetUsableBounds.width
            rawY = targetUsableBounds.minY + relY * targetUsableBounds.height
        } else {
            rawX = targetUsableBounds.minX + (targetUsableBounds.width - targetW) / 2.0
            rawY = targetUsableBounds.minY + (targetUsableBounds.height - targetH) / 2.0
        }

        let clampedX = min(maxX, max(targetUsableBounds.minX, rawX))
        let clampedY = min(maxY, max(targetUsableBounds.minY, rawY))
        return CGRect(x: clampedX.rounded(), y: clampedY.rounded(), width: targetW.rounded(), height: targetH.rounded())
    }

    // MARK: - Private

    private func snapshotOriginalFramesSync(excluding virtualDisplayID: CGDirectDisplayID) {
        guard AXIsProcessTrusted() else { return }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let virtualBounds = CGDisplayBounds(virtualDisplayID)
        let apps = NSWorkspace.shared.runningApplications.filter {
            // Never call AXUIElement on our own process from a background queue: AppKit
            // short-circuits in-process AX setters onto NSWindow on the caller thread,
            // deadlocking NSWMWindowCoordinator.
            $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != selfPID
        }
        for app in apps {
            let pid = app.processIdentifier
            let axApp = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(axApp, 0.25)

            var windowsRef: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef)
            guard err == .success, let windows = windowsRef as? [AXUIElement] else { continue }

            for window in windows {
                guard Self.isRelocatableWindow(window),
                      let frame = Self.readFrame(of: window),
                      frame.width >= 80, frame.height >= 60 else { continue }
                let center = CGPoint(x: frame.midX, y: frame.midY)
                if virtualBounds.width > 0 && virtualBounds.height > 0 && virtualBounds.contains(center) {
                    continue
                }
                recordOriginalFrameIfNeeded(element: window, pid: pid, frame: frame)
            }
        }
    }

    private func relocateWindowsSync(to targetDisplayID: CGDirectDisplayID) {
        guard AXIsProcessTrusted() else { return }
        let targetBounds = CGDisplayBounds(targetDisplayID)
        guard targetBounds.width > 200, targetBounds.height > 200 else { return }

        let topInset: CGFloat = 34.0
        let bottomInset: CGFloat = targetBounds.height > 600 ? 64.0 : 12.0
        let sideInset: CGFloat = 8.0
        let usable = CGRect(
            x: targetBounds.minX + sideInset,
            y: targetBounds.minY + topInset,
            width: max(200.0, targetBounds.width - sideInset * 2.0),
            height: max(200.0, targetBounds.height - topInset - bottomInset)
        )

        let selfPID = ProcessInfo.processInfo.processIdentifier
        let allDisplayBounds = Self.activeDisplayBounds()
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != selfPID
        }

        for app in apps {
            let pid = app.processIdentifier
            let axApp = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(axApp, 0.25)

            var windowsRef: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef)
            guard err == .success, let windows = windowsRef as? [AXUIElement] else { continue }

            for window in windows {
                guard Self.isRelocatableWindow(window),
                      let frame = Self.readFrame(of: window),
                      frame.width >= 80, frame.height >= 60 else { continue }

                let center = CGPoint(x: frame.midX, y: frame.midY)
                let alreadyOnTarget = targetBounds.contains(center)

                if alreadyOnTarget {
                    // Window is already on the virtual display; clamp only if viewport shrank.
                    if frame.maxX > targetBounds.maxX || frame.maxY > targetBounds.maxY || frame.minY < usable.minY {
                        let fitted = Self.computeRelocatedFrame(
                            windowFrame: frame,
                            sourceDisplayBounds: targetBounds,
                            targetUsableBounds: usable
                        )
                        Self.applyFrame(fitted, to: window, currentSize: frame.size)
                    }
                    continue
                }

                // Track original physical-display frame once per window for lossless restore on disconnect.
                recordOriginalFrameIfNeeded(element: window, pid: pid, frame: frame)

                let sourceBounds = allDisplayBounds.first(where: { $0.contains(center) })
                let dest = Self.computeRelocatedFrame(
                    windowFrame: frame,
                    sourceDisplayBounds: sourceBounds,
                    targetUsableBounds: usable
                )
                Self.applyFrame(dest, to: window, currentSize: frame.size)
            }
        }
    }

    private func restoreWindowsSync() {
        let items = lock.withLock { () -> [TrackedWindow] in
            let copy = tracked
            tracked.removeAll()
            return copy
        }
        guard !items.isEmpty, AXIsProcessTrusted() else { return }

        let selfPID = ProcessInfo.processInfo.processIdentifier
        for item in items {
            guard item.pid != selfPID else { continue }
            guard let current = Self.readFrame(of: item.element) else { continue }
            Self.applyFrame(item.originalFrame, to: item.element, currentSize: current.size)
        }
    }

    private func recordOriginalFrameIfNeeded(element: AXUIElement, pid: pid_t, frame: CGRect) {
        lock.withLock {
            if tracked.contains(where: { $0.pid == pid && CFEqual($0.element, element) }) {
                return
            }
            tracked.append(TrackedWindow(element: element, pid: pid, originalFrame: frame))
        }
    }

    private static func activeDisplayBounds() -> [CGRect] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }.filter { $0.width > 0 && $0.height > 0 }
    }

    private static func isRelocatableWindow(_ window: AXUIElement) -> Bool {
        var roleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &roleRef) == .success,
              (roleRef as? String) == (kAXWindowRole as String) else {
            return false
        }

        var posSettable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(window, kAXPositionAttribute as CFString, &posSettable) == .success,
              posSettable.boolValue else {
            return false
        }

        var minRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minRef) == .success,
           (minRef as? Bool) == true {
            return false
        }

        var fsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &fsRef) == .success,
           (fsRef as? Bool) == true {
            return false
        }

        return true
    }

    private static func readFrame(of window: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef else {
            return nil
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }

    private static func applyFrame(_ target: CGRect, to window: AXUIElement, currentSize: CGSize) {
        var origin = target.origin
        var size = target.size
        let shrinking = target.width < currentSize.width || target.height < currentSize.height

        var sizeSettable: DarwinBoolean = false
        let canResize = AXUIElementIsAttributeSettable(window, kAXSizeAttribute as CFString, &sizeSettable) == .success
            && sizeSettable.boolValue

        // When shrinking for a smaller virtual display, resize first so macOS doesn't clamp the
        // target position against the old window size; then re-apply size after moving in case
        // crossing displays adjusts backing metrics.
        if shrinking, canResize, let szVal = AXValueCreate(.cgSize, &size) {
            _ = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, szVal)
        }
        if let ptVal = AXValueCreate(.cgPoint, &origin) {
            _ = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, ptVal)
        }
        if canResize, let szVal = AXValueCreate(.cgSize, &size) {
            _ = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, szVal)
        }
        if !shrinking, let ptVal = AXValueCreate(.cgPoint, &origin) {
            _ = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, ptVal)
        }
    }
}
#endif

import AppKit
@preconcurrency import ApplicationServices
import SwiftDesk

/// Moves regular app windows onto the adaptive virtual display when physical
/// displays are intentionally kept active alongside it (for example simulator
/// sessions or `SWIFTDESK_SINGLE_DISPLAY=0`), and restores them afterwards.
///
/// In single-display mode macOS WindowServer relocates windows automatically;
/// touching windows via AX while `apply_viewport` is creating or isolating the
/// virtual display contends directly with WindowServer reconfiguration and
/// `CGDisplayStreamStart`, so we wait until core reports a settled non-isolated
/// virtual display before moving anything.
@MainActor
final class WindowMover {
    static let shared = WindowMover()

    private let axQueue = DispatchQueue(label: "com.swiftdesk.windowmover", qos: .utility)
    private var timer: Timer?
    private var activeDisplay: CGDirectDisplayID?
    private var pendingStatusRefreshFor: CGDirectDisplayID?
    private var saved: [(window: AXUIElement, position: CGPoint, size: CGSize)] = []

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        log("started; accessibility=\(AXIsProcessTrusted())")
    }

    private func tick() {
        guard let display = virtualDisplay() else {
            pendingStatusRefreshFor = nil
            if activeDisplay != nil {
                restore()
                activeDisplay = nil
                log("virtual display gone; restored windows")
            }
            return
        }
        // When physical displays are disabled, WindowServer owns all window placement.
        guard hasActivePhysicalDisplay() else {
            pendingStatusRefreshFor = nil
            return
        }
        if activeDisplay == display { return }

        // Only move windows after core has finished setting up this virtual display
        // and explicitly kept physical displays active.
        let status = CoreClient.shared.virtualDisplayStatusForMover
        let settledNonIsolated = status?.virtualDisplayID == String(display) && status?.singleDisplay == false
        guard settledNonIsolated else {
            if pendingStatusRefreshFor != display {
                pendingStatusRefreshFor = display
                log("deferring move for virtual display \(display) until core reports settled non-isolated state")
            }
            CoreClient.shared.requestStatusRefresh()
            return
        }

        pendingStatusRefreshFor = nil
        restore()
        activeDisplay = display
        let bounds = CGDisplayBounds(display)
        let ownPID = getpid()
        let apps = NSWorkspace.shared.runningApplications.compactMap { app -> (pid_t, String)? in
            guard app.activationPolicy == .regular,
                  app.processIdentifier != ownPID,
                  app.bundleIdentifier != "com.apple.finder",
                  app.bundleIdentifier != Bundle.main.bundleIdentifier
            else { return nil }
            return (app.processIdentifier, app.localizedName ?? "?")
        }
        axQueue.async { [weak self] in
            let moved = Self.moveWindows(apps: apps, to: bounds)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.activeDisplay == display {
                    self.saved = moved
                } else {
                    Self.restoreWindows(moved)
                }
            }
        }
    }

    private func virtualDisplay() -> CGDirectDisplayID? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return nil }
        return displays.first { CGDisplayVendorNumber($0) == 0x5244 }
    }

    private func hasActivePhysicalDisplay() -> Bool {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return false }
        return displays.contains { CGDisplayVendorNumber($0) != 0x5244 }
    }

    private nonisolated static func moveWindows(
        apps: [(pid_t, String)],
        to bounds: CGRect
    ) -> [(window: AXUIElement, position: CGPoint, size: CGSize)] {
        guard AXIsProcessTrusted() else {
            writeLog("accessibility permission missing")
            return []
        }
        guard bounds.width > 2, bounds.height > 2 else { return [] }
        var collected: [(window: AXUIElement, position: CGPoint, size: CGSize)] = []
        var placed = 0
        for (pid, name) in apps {
            let appElement = AXUIElementCreateApplication(pid)
            var value: CFTypeRef?
            let windowsError = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value)
            guard windowsError == .success, let windows = value as? [AXUIElement] else {
                writeLog("AX windows error \(windowsError.rawValue) for \(name)")
                continue
            }
            for window in windows {
                if placed >= 24 { break }
                var minimized: CFTypeRef?
                if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimized) == .success,
                   let flag = minimized as? Bool, flag {
                    continue
                }
                var positionValue: CFTypeRef?
                var sizeValue: CFTypeRef?
                let positionError = AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &positionValue)
                let sizeError = AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeValue)
                guard positionError == .success, sizeError == .success,
                      let positionAX = positionValue as! AXValue?,
                      let sizeAX = sizeValue as! AXValue?
                else {
                    continue
                }
                var position = CGPoint.zero
                var size = CGSize.zero
                guard AXValueGetValue(positionAX, .cgPoint, &position),
                      AXValueGetValue(sizeAX, .cgSize, &size),
                      size.width >= 80, size.height >= 60
                else { continue }

                if position.x >= bounds.minX, position.y >= bounds.minY,
                   position.x < bounds.maxX, position.y < bounds.maxY {
                    continue
                }

                collected.append((window, position, size))
                let margin: CGFloat = 24
                let cascade = CGFloat(placed % 8) * 28
                let maxWidth = max(200, bounds.width - margin * 2 - cascade)
                let maxHeight = max(150, bounds.height - margin * 2 - cascade)
                let scale = min(1, min(maxWidth / size.width, maxHeight / size.height))
                var newSize = CGSize(width: floor(size.width * scale), height: floor(size.height * scale))
                var newPosition = CGPoint(x: bounds.minX + margin + cascade, y: bounds.minY + margin + cascade)

                if let axSize = AXValueCreate(.cgSize, &newSize) {
                    AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, axSize)
                }
                if let axPosition = AXValueCreate(.cgPoint, &newPosition) {
                    AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, axPosition)
                }
                placed += 1
            }
        }
        writeLog("moved \(placed) window(s) to \(bounds)")
        return collected
    }

    private func restore() {
        let items = saved
        saved.removeAll()
        guard !items.isEmpty else { return }
        axQueue.async {
            Self.restoreWindows(items)
        }
    }

    private nonisolated static func restoreWindows(_ items: [(window: AXUIElement, position: CGPoint, size: CGSize)]) {
        for item in items {
            var position = item.position
            var size = item.size
            if let axPosition = AXValueCreate(.cgPoint, &position) {
                AXUIElementSetAttributeValue(item.window, kAXPositionAttribute as CFString, axPosition)
            }
            if let axSize = AXValueCreate(.cgSize, &size) {
                AXUIElementSetAttributeValue(item.window, kAXSizeAttribute as CFString, axSize)
            }
        }
    }

    private func log(_ message: String) {
        Self.writeLog(message)
    }

    private nonisolated static func writeLog(_ message: String) {
        let line = "\(Date()) WindowMover: \(message)\n"
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/ScreenSwoop/windowmover.log")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(line.data(using: .utf8)!)
            try? handle.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

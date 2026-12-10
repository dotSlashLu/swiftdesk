import AppKit
import ApplicationServices

/// Moves regular app windows onto the adaptive virtual display while it exists,
/// and restores them afterwards. Runs in the Swift UI process, which has a GUI
/// run loop and the Accessibility grant; the headless core cannot drive AX.
@MainActor
final class WindowMover {
    static let shared = WindowMover()

    private var timer: Timer?
    private var activeDisplay: CGDirectDisplayID?
    private var saved: [(window: AXUIElement, position: CGPoint, size: CGSize)] = []

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        log("started; accessibility=\(AXIsProcessTrusted())")
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] {
            for info in list where (info[kCGWindowOwnerPID as String] as? pid_t) == getpid() {
                log("CG window \(info[kCGWindowName as String] ?? "?") bounds=\(info[kCGWindowBounds as String] ?? "?") layer=\(info[kCGWindowLayer as String] ?? "?")")
            }
        }
        let system = AXUIElementCreateSystemWide()
        var element: AXUIElement?
        let hit = AXUIElementCopyElementAtPosition(system, 400, 300, &element)
        if let element {
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
            log("hit test error=\(hit.rawValue) role=\(role ?? "nil" as CFTypeRef)")
        } else {
            log("hit test error=\(hit.rawValue) element=nil")
        }
        let own = AXUIElementCreateApplication(getpid())
        var ownValue: CFTypeRef?
        let ownError = AXUIElementCopyAttributeValue(own, kAXWindowsAttribute as CFString, &ownValue)
        if let ownWindows = ownValue as? [AXUIElement] {
            log("own windows error=\(ownError.rawValue) count=\(ownWindows.count)")
            for window in ownWindows {
                var role: CFTypeRef?
                AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &role)
                log("own window role=\(role ?? "nil" as CFTypeRef)")
            }
        } else {
            log("own windows error=\(ownError.rawValue) value=\(String(describing: ownValue))")
        }
        var focusedValue: CFTypeRef?
        let focusedError = AXUIElementCopyAttributeValue(own, kAXFocusedWindowAttribute as CFString, &focusedValue)
        if let focused = focusedValue as! AXUIElement? {
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(focused, kAXRoleAttribute as CFString, &role)
            log("own focused error=\(focusedError.rawValue) role=\(role ?? "nil" as CFTypeRef)")
        } else {
            log("own focused error=\(focusedError.rawValue) value=nil")
        }
    }

    private func tick() {
        guard let display = virtualDisplay() else {
            if activeDisplay != nil {
                restore()
                activeDisplay = nil
                log("virtual display gone; restored windows")
            }
            return
        }
        if activeDisplay == display { return }
        restore()
        activeDisplay = display
        move(to: CGDisplayBounds(display))
    }

    private func virtualDisplay() -> CGDirectDisplayID? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return nil }
        return displays.first { CGDisplayVendorNumber($0) == 0x5244 }
    }

    private func move(to bounds: CGRect) {
        guard AXIsProcessTrusted() else {
            log("accessibility permission missing")
            return
        }
        guard bounds.width > 2, bounds.height > 2 else { return }
        var placed = 0
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                  app.processIdentifier != getpid(),
                  app.bundleIdentifier != "com.apple.finder",
                  !(app.bundleURL?.path.contains("SwiftDesk.app") ?? false)
            else { continue }

            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            var value: CFTypeRef?
            let windowsError = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value)
            guard windowsError == .success, let windows = value as? [AXUIElement] else {
                log("AX windows error \(windowsError.rawValue) for \(app.localizedName ?? "?")")
                continue
            }
            log("\(app.localizedName ?? "?") windows=\(windows.count)")
            for window in windows {
                if placed >= 24 { break }
                var minimized: CFTypeRef?
                if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimized) == .success,
                   let flag = minimized as? Bool, flag {
                    continue
                }
                var role: CFTypeRef?
                AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &role)
                log("\(app.localizedName ?? "?") role=\(role ?? "nil" as CFTypeRef)")
                var positionValue: CFTypeRef?
                var sizeValue: CFTypeRef?
                let positionError = AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &positionValue)
                let sizeError = AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeValue)
                guard positionError == .success, sizeError == .success,
                      let positionAX = positionValue as! AXValue?,
                      let sizeAX = sizeValue as! AXValue?
                else {
                    log("AX pos/size error \(positionError.rawValue)/\(sizeError.rawValue) for \(app.localizedName ?? "?")")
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

                saved.append((window, position, size))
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
        log("moved \(placed) window(s) to \(bounds)")
    }

    private func restore() {
        for item in saved {
            var position = item.position
            var size = item.size
            if let axPosition = AXValueCreate(.cgPoint, &position) {
                AXUIElementSetAttributeValue(item.window, kAXPositionAttribute as CFString, axPosition)
            }
            if let axSize = AXValueCreate(.cgSize, &size) {
                AXUIElementSetAttributeValue(item.window, kAXSizeAttribute as CFString, axSize)
            }
        }
        saved.removeAll()
    }

    private func log(_ message: String) {
        let line = "\(Date()) WindowMover: \(message)\n"
        let url = URL(fileURLWithPath: "/tmp/swiftdesk-windowmover.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(line.data(using: .utf8)!)
            try? handle.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

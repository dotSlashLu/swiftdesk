// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

#if os(macOS)
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import IOKit.pwr_mgt
import SwiftDeskCore

/// Native macOS input injector using `CGEvent` (zero third-party libraries).
public final class InputInjector: @unchecked Sendable {
    private let lock = NSLock()
    private var eventSource: CGEventSource?
    private var activeDisplayID: CGDirectDisplayID
    private var pressedButton: RemoteInputEvent.MouseButton?
    private var lastCursorPoint: CGPoint?
    private var nextEventNumber: Int64 = 1
    private var activeEventNumber: Int64 = 1
    private var activeClickCount: Int = 1
    private var lastWakeTime: UInt64 = 0

    public init(displayID: CGDirectDisplayID = CGMainDisplayID()) {
        self.eventSource = CGEventSource(stateID: .hidSystemState) ?? CGEventSource(stateID: .combinedSessionState)
        self.activeDisplayID = displayID
    }

    public static func hasAccessibilityPermission() -> Bool {
        AXIsProcessTrusted()
    }

    public static func hasPostEventPermission() -> Bool {
        CGPreflightPostEventAccess()
    }

    public func setActiveDisplay(_ displayID: CGDirectDisplayID) {
        lock.lock()
        activeDisplayID = displayID
        lock.unlock()
    }

    public func inject(_ event: RemoteInputEvent) {
        let (displayID, shouldWake) = lock.withLock { () -> (CGDirectDisplayID, Bool) in
            let now = DispatchTime.now().uptimeNanoseconds
            let wake = (now - lastWakeTime) > 2_000_000_000
            if wake { lastWakeTime = now }
            return (activeDisplayID, wake)
        }
        if shouldWake {
            var assertionID: IOPMAssertionID = 0
            IOPMAssertionDeclareUserActivity("ScreenSwoop remote input" as CFString, kIOPMUserActiveLocal, &assertionID)
        }

        var bounds = CGDisplayBounds(displayID)
        if bounds.width <= 0 || bounds.height <= 0 {
            bounds = CGDisplayBounds(CGMainDisplayID())
        }
        guard bounds.width > 0, bounds.height > 0 else { return }

        let source = ensureEventSource()

        switch event {
        case .mouseMove(let nx, let ny):
            let point = mapPoint(nx: nx, ny: ny, in: bounds)
            let (activeBtn, prevPoint, evNum) = lock.withLock { () -> (RemoteInputEvent.MouseButton?, CGPoint?, Int64) in
                let prev = lastCursorPoint
                lastCursorPoint = point
                return (pressedButton, prev, activeEventNumber)
            }
            if let activeBtn {
                let (dragType, cgButton) = mapDrag(activeBtn)
                postMouse(
                    source: source,
                    type: dragType,
                    button: cgButton,
                    at: point,
                    previousPoint: prevPoint,
                    clickCount: 0,
                    eventNumber: evNum
                )
            } else {
                postMouse(
                    source: source,
                    type: .mouseMoved,
                    button: .left,
                    at: point,
                    previousPoint: prevPoint,
                    clickCount: 0,
                    eventNumber: nil
                )
            }

        case .mouseDown(let button, let nx, let ny, let clickCount):
            let point = mapPoint(nx: nx, ny: ny, in: bounds)
            let effectiveClicks = max(1, clickCount)
            let (prevPoint, evNum) = lock.withLock { () -> (CGPoint?, Int64) in
                let prev = lastCursorPoint
                lastCursorPoint = point
                pressedButton = button
                let num = nextEventNumber
                nextEventNumber &+= 1
                activeEventNumber = num
                activeClickCount = effectiveClicks
                return (prev, num)
            }
            let (downType, cgButton) = mapButton(button, isDown: true)
            postMouse(
                source: source,
                type: downType,
                button: cgButton,
                at: point,
                previousPoint: prevPoint,
                clickCount: effectiveClicks,
                eventNumber: evNum
            )

        case .mouseUp(let button, let nx, let ny):
            let point = mapPoint(nx: nx, ny: ny, in: bounds)
            let (prevPoint, evNum, clicks) = lock.withLock { () -> (CGPoint?, Int64, Int) in
                let prev = lastCursorPoint
                lastCursorPoint = point
                if pressedButton == button { pressedButton = nil }
                return (prev, activeEventNumber, activeClickCount)
            }
            let (upType, cgButton) = mapButton(button, isDown: false)
            postMouse(
                source: source,
                type: upType,
                button: cgButton,
                at: point,
                previousPoint: prevPoint,
                clickCount: clicks,
                eventNumber: evNum
            )

        case .scroll(let dx, let dy, let isPrecise):
            let units: CGScrollEventUnit = isPrecise ? .pixel : .line
            if let ev = CGEvent(
                scrollWheelEvent2Source: source,
                units: units,
                wheelCount: 2,
                wheel1: Int32(dy.rounded()),
                wheel2: Int32(dx.rounded()),
                wheel3: 0
            ) {
                ev.setIntegerValueField(.eventSourceUserData, value: 100)
                ev.post(tap: .cghidEventTap)
            }

        case .keyDown(let keyCode, let modifiers, _):
            postKey(keyCode, down: true, modifiers: modifiers, source: source, destination: keyboardDestination())

        case .keyUp(let keyCode, let modifiers):
            postKey(keyCode, down: false, modifiers: modifiers, source: source, destination: keyboardDestination())

        case .focusLoginField:
            guard case .loginWindow(let pid) = keyboardDestination(lockScreenOnly: true) else { return }
            LockScreenKeyboard.focusLoginField(pid: pid)

        case .flagsChanged(let modifiers), .lockScreenFlagsChanged(let modifiers):
            let locked = event == .lockScreenFlagsChanged(modifiers: modifiers)
            guard let destination = keyboardDestination(lockScreenOnly: locked),
                  let event = CGEvent(source: source) else { return }
            event.type = .flagsChanged
            event.flags = mapModifiers(modifiers)
            destination.post(event)

        case .textInput(let text):
            guard !text.isEmpty, let destination = keyboardDestination() else { return }
            postText(text, source: source, destination: destination)

        case .lockScreenText(let text):
            guard !text.isEmpty, let destination = keyboardDestination(lockScreenOnly: true) else { return }
            postText(text, source: source, destination: destination)

        case .lockScreenKey(let keyCode, let down, let modifiers):
            postKey(keyCode, down: down, modifiers: modifiers, source: source,
                    destination: keyboardDestination(lockScreenOnly: true))
        }
    }

    // MARK: - Helpers

    enum KeyboardDestination: Equatable {
        case desktop
        case loginWindow(pid_t)

        init?(session: [String: Any]?, lockScreenOnly: Bool = false, loginWindowPID: @autoclosure () -> pid_t?) {
            guard let session, session[kCGSessionOnConsoleKey as String] as? Bool == true else { return nil }
            if LockScreenController.isScreenLocked(in: session) {
                guard let pid = loginWindowPID(), pid > 0 else { return nil }
                self = .loginWindow(pid)
            } else {
                guard !lockScreenOnly else { return nil }
                self = .desktop
            }
        }

        func post(_ event: CGEvent) {
            event.setIntegerValueField(.eventSourceUserData, value: 100)
            switch self {
            case .desktop: event.post(tap: .cghidEventTap)
            case .loginWindow(let pid): event.postToPid(pid)
            }
        }
    }

    private func keyboardDestination(lockScreenOnly: Bool = false) -> KeyboardDestination? {
        KeyboardDestination(
            session: CGSessionCopyCurrentDictionary() as? [String: Any],
            lockScreenOnly: lockScreenOnly,
            loginWindowPID: Self.loginWindowPID()
        )
    }

    private static func loginWindowPID() -> pid_t? {
        // Pin locked input to Apple's loginwindow even if the desktop app regains focus.
        let applications = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.loginwindow")
            .filter { !$0.isTerminated && $0.bundleURL?.path == "/System/Library/CoreServices/loginwindow.app" }
        guard applications.count == 1, let application = applications.first else { return nil }
        return application.processIdentifier
    }

    private func postKey(_ code: UInt16, down: Bool, modifiers: RemoteInputEvent.Modifiers,
                         source: CGEventSource?, destination: KeyboardDestination?) {
        guard let destination,
              let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        event.flags = mapModifiers(modifiers)
        destination.post(event)
    }

    private func postText(_ text: String, source: CGEventSource?, destination: KeyboardDestination) {
        switch destination {
        case .desktop:
            let utf16 = Array(text.utf16)
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { return }
            down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            destination.post(down)
            destination.post(up)
        case .loginWindow:
            // The lock screen can translate the virtual key code instead of using an event's Unicode payload.
            guard let strokes = LockScreenKeyboard.strokes(for: text),
                  keyboardDestination(lockScreenOnly: true) == destination else { return }
            for stroke in strokes {
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: stroke.keyCode, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: stroke.keyCode, keyDown: false) else { return }
                down.flags = stroke.flags
                up.flags = stroke.flags
                destination.post(down)
                destination.post(up)
            }
        }
    }

    private func ensureEventSource() -> CGEventSource? {
        lock.withLock {
            if let existing = eventSource { return existing }
            let created = CGEventSource(stateID: .hidSystemState) ?? CGEventSource(stateID: .combinedSessionState)
            eventSource = created
            return created
        }
    }

    /// Maps normalized `(0...1, 0...1)` coordinates strictly inside `bounds` so edges never spill
    /// onto an adjacent physical display.
    static func mapNormalizedPoint(nx: Double, ny: Double, in bounds: CGRect) -> CGPoint {
        let clampedX = max(0.0, min(nx, 1.0))
        let clampedY = max(0.0, min(ny, 1.0))
        let maxX = bounds.origin.x + max(0.0, bounds.size.width - 1.0)
        let maxY = bounds.origin.y + max(0.0, bounds.size.height - 1.0)
        return CGPoint(
            x: min(maxX, bounds.origin.x + clampedX * bounds.size.width),
            y: min(maxY, bounds.origin.y + clampedY * bounds.size.height)
        )
    }

    private func mapPoint(nx: Double, ny: Double, in bounds: CGRect) -> CGPoint {
        Self.mapNormalizedPoint(nx: nx, ny: ny, in: bounds)
    }

    private func mapButton(_ button: RemoteInputEvent.MouseButton, isDown: Bool) -> (CGEventType, CGMouseButton) {
        switch button {
        case .left:
            return (isDown ? .leftMouseDown : .leftMouseUp, .left)
        case .right:
            return (isDown ? .rightMouseDown : .rightMouseUp, .right)
        case .middle:
            return (isDown ? .otherMouseDown : .otherMouseUp, .center)
        }
    }

    private func mapDrag(_ button: RemoteInputEvent.MouseButton) -> (CGEventType, CGMouseButton) {
        switch button {
        case .left: return (.leftMouseDragged, .left)
        case .right: return (.rightMouseDragged, .right)
        case .middle: return (.otherMouseDragged, .center)
        }
    }

    private func postMouse(
        source: CGEventSource?,
        type: CGEventType,
        button: CGMouseButton,
        at point: CGPoint,
        previousPoint: CGPoint?,
        clickCount: Int,
        eventNumber: Int64?
    ) {
        if let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) {
            if let prev = previousPoint {
                let dx = Int64((point.x - prev.x).rounded())
                let dy = Int64((point.y - prev.y).rounded())
                if dx != 0 || dy != 0 {
                    ev.setIntegerValueField(.mouseEventDeltaX, value: dx)
                    ev.setIntegerValueField(.mouseEventDeltaY, value: dy)
                }
            }
            if clickCount > 0 {
                ev.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
            }
            if let eventNumber {
                ev.setIntegerValueField(.mouseEventNumber, value: eventNumber)
            }
            ev.setIntegerValueField(.eventSourceUserData, value: 100)
            ev.post(tap: .cghidEventTap)
        }
    }

    private func mapModifiers(_ modifiers: RemoteInputEvent.Modifiers) -> CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.capsLock) { flags.insert(.maskAlphaShift) }
        return flags
    }
}
#endif

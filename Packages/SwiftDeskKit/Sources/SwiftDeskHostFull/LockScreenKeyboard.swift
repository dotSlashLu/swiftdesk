// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

#if os(macOS)
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation
import SwiftDeskCore

enum LockScreenKeyboard {
    struct Stroke: Equatable {
        let keyCode: CGKeyCode
        let flags: CGEventFlags
    }

    /// Only focus a secure field owned by loginwindow. Never click at guessed screen coordinates.
    static func focusLoginField(pid: pid_t) {
        guard AXIsProcessTrusted() else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            AXUIElementSetMessagingTimeout(element, 0.1)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
            return value
        }

        // Bound AX work on the ordered input reader, including unresponsive login windows.
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(250))
        var pending: [AXUIElement] = []
        if let focusedWindow = attribute(app, kAXFocusedWindowAttribute),
           CFGetTypeID(focusedWindow) == AXUIElementGetTypeID() {
            pending.append(unsafeBitCast(focusedWindow, to: AXUIElement.self))
        }
        if let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] {
            pending.append(contentsOf: windows)
        }
        var index = 0
        for _ in 0..<128 {
            guard index < pending.count, ContinuousClock.now < deadline else { return }
            let element = pending[index]
            index += 1
            if attribute(element, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole {
                var owner: pid_t = 0
                guard AXUIElementGetPid(element, &owner) == .success, owner == pid,
                      LockScreenController.isScreenLocked() else { return }
                AXUIElementSetMessagingTimeout(element, 0.1)
                AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                return
            }
            if let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] {
                pending.append(contentsOf: children)
            }
        }
    }

    static func strokes(for text: String) -> [Stroke]? {
        // Carbon requires Text Input Sources calls on the main thread in a GUI process.
        // Keep the input reader ordered relative to Return and Backspace.
        let translate = {
            let current = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
            let hasLayout = current.flatMap { TISGetInputSourceProperty($0, kTISPropertyUnicodeKeyLayoutData) } != nil
            let source = hasLayout ? current : TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
            return strokes(for: text, inputSource: source, keyboardType: UInt32(LMGetKbdType()))
        }
        return Thread.isMainThread ? translate() : DispatchQueue.main.sync(execute: translate)
    }

    static func strokes(
        for text: String,
        inputSource: TISInputSource?,
        keyboardType: UInt32
    ) -> [Stroke]? {
        guard let inputSource,
              let property = TISGetInputSourceProperty(inputSource, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        let modifiers: [(carbon: Int, quartz: CGEventFlags)] = [
            (0, []), (shiftKey, .maskShift), (optionKey, .maskAlternate),
            (shiftKey | optionKey, [.maskShift, .maskAlternate]),
        ]
        var byOutput: [[UniChar]: Stroke] = [:]
        var buffer = [UniChar](repeating: 0, count: 8)

        for modifier in modifiers {
            for code in CGKeyCode(0)..<128 {
                var deadKeyState: UInt32 = 0
                var length = 0
                let status = UCKeyTranslate(
                    layout, code, UInt16(kUCKeyActionDown), UInt32(modifier.carbon >> 8),
                    keyboardType, 0, &deadKeyState, buffer.count, &length, &buffer
                )
                guard status == noErr, deadKeyState == 0, length > 0 else { continue }
                let output = Array(buffer.prefix(length))
                let decoded = String(decoding: output, as: UTF16.self)
                guard decoded.count == 1,
                      !decoded.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { continue }
                if byOutput[output] == nil {
                    byOutput[output] = Stroke(keyCode: code, flags: modifier.quartz)
                }
            }
        }

        // Resolve the whole chunk before posting any keys. A partial password could be submitted by the next Return.
        var strokes: [Stroke] = []
        for character in text {
            guard let stroke = byOutput[Array(character.utf16)] else { return nil }
            strokes.append(stroke)
        }
        return strokes
    }
}
#endif

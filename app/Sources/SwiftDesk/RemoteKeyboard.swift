import AppKit

/// Forward physical keys so the host's layout/IME and secure password fields
/// receive the same down/up sequence. Text composition happens on the host.
struct RemoteKeyboard {
    private var held = Set<UInt16>()

    static func isRemoteInjection(_ event: CGEvent?) -> Bool {
        // The host's Quartz input backend tags its events (including loopback input).
        event?.getIntegerValueField(.eventSourceUserData) == 100
    }

    func shouldCapture(_ event: NSEvent, pointerOverImage: @autoclosure () -> Bool) -> Bool {
        guard event.keyCode <= 127 else { return false }
        let wasHeld = held.contains(event.keyCode)
        switch event.type {
        case .keyDown:
            return event.isARepeat ? wasHeld : pointerOverImage()
        case .keyUp:
            return wasHeld
        case .flagsChanged:
            return wasHeld || pointerOverImage()
        default:
            return false
        }
    }

    mutating func payload(for event: NSEvent) -> [String: Any]? {
        switch event.type {
        case .keyDown: return key(event, down: true)
        case .keyUp: return key(event, down: false)
        case .flagsChanged: return flagsChanged(event)
        default: return nil
        }
    }

    mutating func key(_ event: NSEvent, down: Bool) -> [String: Any] {
        if down { held.insert(event.keyCode) } else { held.remove(event.keyCode) }
        return payload(code: event.keyCode, down: down, flags: event.modifierFlags)
    }

    mutating func flagsChanged(_ event: NSEvent) -> [String: Any]? {
        let code = event.keyCode
        let flag: NSEvent.ModifierFlags
        let deviceMask: UInt
        let bothSidesMask: UInt
        switch code {
        case 54: (flag, deviceMask, bothSidesMask) = (.command, 0x10, 0x18)
        case 55: (flag, deviceMask, bothSidesMask) = (.command, 0x08, 0x18)
        case 56: (flag, deviceMask, bothSidesMask) = (.shift, 0x02, 0x06)
        case 60: (flag, deviceMask, bothSidesMask) = (.shift, 0x04, 0x06)
        case 58: (flag, deviceMask, bothSidesMask) = (.option, 0x20, 0x60)
        case 61: (flag, deviceMask, bothSidesMask) = (.option, 0x40, 0x60)
        case 59: (flag, deviceMask, bothSidesMask) = (.control, 0x01, 0x2001)
        case 62: (flag, deviceMask, bothSidesMask) = (.control, 0x2000, 0x2001)
        case 57: (flag, deviceMask, bothSidesMask) = (.capsLock, 0, 0)
        case 63: (flag, deviceMask, bothSidesMask) = (.function, 0, 0)
        default: return nil
        }
        let down: Bool
        if bothSidesMask != 0, event.modifierFlags.rawValue & bothSidesMask != 0 {
            down = event.modifierFlags.rawValue & deviceMask != 0
        } else if code == 57 || code == 63 {
            down = event.modifierFlags.contains(flag)
        } else {
            // Synthetic AppKit events may omit the device-specific bits.
            down = event.modifierFlags.contains(flag) && !held.contains(code)
        }
        if down { held.insert(code) } else { held.remove(code) }
        return payload(code: code, down: down, flags: event.modifierFlags)
    }

    mutating func reconcileModifiers(with flags: NSEvent.ModifierFlags, ignoring ignoredCode: UInt16? = nil) -> [[String: Any]] {
        let modifierChecks: [(UInt16, NSEvent.ModifierFlags)] = [
            (54, .command), (55, .command),
            (56, .shift), (60, .shift),
            (58, .option), (61, .option),
            (59, .control), (62, .control),
        ]
        var releases: [[String: Any]] = []
        for (code, flag) in modifierChecks where code != ignoredCode && held.contains(code) && !flags.contains(flag) {
            held.remove(code)
            releases.append(payload(code: code, down: false, flags: flags))
        }
        return releases
    }

    mutating func releaseAll() -> [[String: Any]] {
        // Ordinary keys first, then modifiers; never leave Cmd/Shift held if
        // the viewer loses focus before receiving the corresponding keyUp.
        let keys = held.sorted { (isModifier($0) ? 1 : 0, $0) < (isModifier($1) ? 1 : 0, $1) }
        var result: [[String: Any]] = []
        for code in keys {
            held.remove(code)
            var flags: NSEvent.ModifierFlags = []
            for key in held {
                switch key {
                case 54, 55: flags.insert(.command)
                case 56, 60: flags.insert(.shift)
                case 58, 61: flags.insert(.option)
                case 59, 62: flags.insert(.control)
                case 57: flags.insert(.capsLock)
                case 63: flags.insert(.function)
                default: break
                }
            }
            result.append(payload(code: code, down: false, flags: flags))
        }
        return result
    }

    private func isModifier(_ code: UInt16) -> Bool { (54...63).contains(code) }

    private func payload(code: UInt16, down: Bool, flags: NSEvent.ModifierFlags) -> [String: Any] {
        ["type": "key", "chr": Int(code), "down": down,
         "command": flags.contains(.command), "ctrl": flags.contains(.control),
         "alt": flags.contains(.option), "shift": flags.contains(.shift),
         "capslock": flags.contains(.capsLock)]
    }
}

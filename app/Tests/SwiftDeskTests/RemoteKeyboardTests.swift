import AppKit
import XCTest
@testable import SwiftDesk

final class RemoteKeyboardTests: XCTestCase {
    private func event(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [],
                       type: NSEvent.EventType = .keyDown, characters: String = "a", repeatKey: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                        windowNumber: 0, context: nil, characters: characters,
                        charactersIgnoringModifiers: characters, isARepeat: repeatKey, keyCode: code)!
    }
    func testLettersAndReturnPreservePhysicalDownAndUp() {
        var keyboard = RemoteKeyboard()
        for code: UInt16 in [0, 36, 49, 51, 123] {
            let down = keyboard.key(event(code), down: true)
            let up = keyboard.key(event(code, type: .keyUp), down: false)
            XCTAssertEqual(down["type"] as? String, "key")
            XCTAssertEqual(down["chr"] as? Int, Int(code))
            XCTAssertEqual(down["down"] as? Bool, true)
            XCTAssertEqual(up["down"] as? Bool, false)
            XCTAssertNil(down["text"])
        }
        XCTAssertTrue(keyboard.releaseAll().isEmpty)
    }
    func testUnicodeCharactersDoNotReplaceKeycodes() {
        var keyboard = RemoteKeyboard()
        let payload = keyboard.key(event(0, characters: "你"), down: true)
        XCTAssertEqual(payload["chr"] as? Int, 0)
        XCTAssertNil(payload["text"])
    }
    func testShortcutLetterHasAKeyUpAndCompleteFlags() {
        var keyboard = RemoteKeyboard()
        let flags: NSEvent.ModifierFlags = [.command, .control, .option, .shift, .capsLock]
        let down = keyboard.key(event(8, flags), down: true)
        let up = keyboard.key(event(8, flags, type: .keyUp), down: false)
        for key in ["command", "ctrl", "alt", "shift", "capslock"] {
            XCTAssertEqual(down[key] as? Bool, true)
        }
        XCTAssertEqual(up["chr"] as? Int, 8)
        XCTAssertEqual(up["down"] as? Bool, false)
    }
    func testBothShiftsReleaseIndependently() {
        var keyboard = RemoteKeyboard()
        let left = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.shift.rawValue | 0x02)
        let both = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.shift.rawValue | 0x06)
        let right = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.shift.rawValue | 0x04)
        XCTAssertEqual(keyboard.flagsChanged(event(56, left, type: .flagsChanged))?["down"] as? Bool, true)
        XCTAssertEqual(keyboard.flagsChanged(event(60, both, type: .flagsChanged))?["down"] as? Bool, true)
        let release = keyboard.flagsChanged(event(56, right, type: .flagsChanged))!
        XCTAssertEqual(release["down"] as? Bool, false)
        XCTAssertEqual(release["shift"] as? Bool, true)
        XCTAssertEqual(keyboard.flagsChanged(event(60, [], type: .flagsChanged))?["down"] as? Bool, false)
        XCTAssertTrue(keyboard.releaseAll().isEmpty)
    }
    func testRightCommandAndFnAreForwardedAsRawKeys() {
        var keyboard = RemoteKeyboard()
        for (code, flags): (UInt16, NSEvent.ModifierFlags) in [(54, .command), (63, .function)] {
            let payload = keyboard.flagsChanged(event(code, flags, type: .flagsChanged))!
            XCTAssertEqual(payload["chr"] as? Int, Int(code))
            XCTAssertEqual(payload["down"] as? Bool, true)
        }
    }
    func testFocusLossReleasesLettersBeforeModifiersAndClearsFlags() {
        var keyboard = RemoteKeyboard()
        _ = keyboard.flagsChanged(event(55, .command, type: .flagsChanged))
        _ = keyboard.key(event(0, .command), down: true)
        let releases = keyboard.releaseAll()
        XCTAssertEqual(releases.count, 2)
        XCTAssertEqual(releases[0]["chr"] as? Int, 0)
        XCTAssertEqual(releases[0]["command"] as? Bool, true)
        XCTAssertEqual(releases[1]["chr"] as? Int, 55)
        XCTAssertEqual(releases[1]["command"] as? Bool, false)
        XCTAssertTrue(releases.allSatisfy { $0["down"] as? Bool == false })
        XCTAssertTrue(keyboard.releaseAll().isEmpty)
    }
    func testCapsLockToggleIsNotConfusedWithShift() {
        var keyboard = RemoteKeyboard()
        let on = keyboard.flagsChanged(event(57, .capsLock, type: .flagsChanged))!
        let off = keyboard.flagsChanged(event(57, [], type: .flagsChanged))!
        XCTAssertEqual(on["capslock"] as? Bool, true)
        XCTAssertEqual(off["capslock"] as? Bool, false)
        XCTAssertEqual(off["down"] as? Bool, false)
    }

    func testSystemShortcutCompletesAfterPointerLeavesImage() throws {
        for (modifier, flag, field): (UInt16, NSEvent.ModifierFlags, String) in [
            (55, .command, "command"), (59, .control, "ctrl"),
        ] {
            var keyboard = RemoteKeyboard()
            let modifierDown = event(modifier, flag, type: .flagsChanged)
            let spaceDown = event(49, flag, characters: " ")
            let spaceUp = event(49, flag, type: .keyUp, characters: " ")
            let modifierUp = event(modifier, type: .flagsChanged)

            for (event, overImage, down) in [
                (modifierDown, true, true), (spaceDown, true, true),
                (spaceUp, false, false), (modifierUp, false, false),
            ] {
                XCTAssertTrue(keyboard.shouldCapture(event, pointerOverImage: overImage))
                let payload = try XCTUnwrap(keyboard.payload(for: event))
                XCTAssertEqual(payload["chr"] as? Int, Int(event.keyCode))
                XCTAssertEqual(payload["down"] as? Bool, down)
                XCTAssertEqual(payload[field] as? Bool, event.type != .flagsChanged || down)
            }
            XCTAssertTrue(keyboard.releaseAll().isEmpty)
        }
    }

    func testTapLeavesLocalShortcutsAndUnmatchedReleasesAlone() {
        let keyboard = RemoteKeyboard()
        XCTAssertFalse(keyboard.shouldCapture(event(49, .command), pointerOverImage: false))
        XCTAssertFalse(keyboard.shouldCapture(event(49, .control), pointerOverImage: false))
        XCTAssertFalse(keyboard.shouldCapture(event(49, .command, repeatKey: true), pointerOverImage: true))
        XCTAssertFalse(keyboard.shouldCapture(event(49, .control, type: .keyUp), pointerOverImage: true))
    }

    func testRemoteInjectionMarkerIsRecognizedBeforeForwarding() throws {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true))
        XCTAssertFalse(RemoteKeyboard.isRemoteInjection(event))
        event.setIntegerValueField(.eventSourceUserData, value: 100)
        XCTAssertTrue(RemoteKeyboard.isRemoteInjection(event))
        XCTAssertTrue(RemoteKeyboard.isRemoteInjection(NSEvent(cgEvent: event)?.cgEvent))
    }

    func testReconcileModifiersReleasesStaleControlWhenFlagsDrop() {
        var keyboard = RemoteKeyboard()
        _ = keyboard.flagsChanged(event(59, .control, type: .flagsChanged))
        let releases = keyboard.reconcileModifiers(with: [])
        XCTAssertEqual(releases.count, 1)
        XCTAssertEqual(releases[0]["chr"] as? Int, 59)
        XCTAssertEqual(releases[0]["down"] as? Bool, false)
        XCTAssertEqual(releases[0]["ctrl"] as? Bool, false)
        XCTAssertTrue(keyboard.releaseAll().isEmpty)
    }
}

// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

#if os(macOS)
import Carbon
import CoreGraphics
import XCTest
@testable import SwiftDeskCore
@testable import SwiftDeskHostFull
@testable import SwiftDeskKit

final class LockScreenKeyboardTests: XCTestCase {
    func testLockedKeyboardNeverFallsBackToTheDesktop() {
        let session = [kCGSessionOnConsoleKey as String: true, "CGSSessionScreenIsLocked": true]

        XCTAssertEqual(InputInjector.KeyboardDestination(session: session, loginWindowPID: 123), .loginWindow(123))
        XCTAssertNil(InputInjector.KeyboardDestination(session: session, loginWindowPID: nil))
        XCTAssertNil(InputInjector.KeyboardDestination(session: session, loginWindowPID: -1))
        XCTAssertNil(InputInjector.KeyboardDestination(session: session, loginWindowPID: 0))
    }

    func testKeyboardRequiresAnActiveConsoleSession() {
        let consoleKey = kCGSessionOnConsoleKey as String

        XCTAssertEqual(InputInjector.KeyboardDestination(session: [consoleKey: true], loginWindowPID: nil), .desktop)
        XCTAssertNil(InputInjector.KeyboardDestination(session: [consoleKey: false], loginWindowPID: nil))
        XCTAssertNil(InputInjector.KeyboardDestination(session: nil, loginWindowPID: nil))
    }

    func testLockScreenInputArrivingAfterUnlockIsDiscarded() {
        let session = [kCGSessionOnConsoleKey as String: true]

        XCTAssertNil(InputInjector.KeyboardDestination(session: session, lockScreenOnly: true, loginWindowPID: 123))
    }

    func testPasswordCharactersUsePhysicalKeysAndModifiers() throws {
        let inputSource = try keyboardLayout("com.apple.keylayout.US")
        let strokes = LockScreenKeyboard.strokes(for: "aA9!@ ", inputSource: inputSource, keyboardType: 40)

        XCTAssertEqual(strokes, [
            .init(keyCode: UInt16(kVK_ANSI_A), flags: []),
            .init(keyCode: UInt16(kVK_ANSI_A), flags: .maskShift),
            .init(keyCode: UInt16(kVK_ANSI_9), flags: []),
            .init(keyCode: UInt16(kVK_ANSI_1), flags: .maskShift),
            .init(keyCode: UInt16(kVK_ANSI_2), flags: .maskShift),
            .init(keyCode: UInt16(kVK_Space), flags: []),
        ])
    }

    func testDvorakUsesItsOwnKeyPositions() throws {
        let inputSource = try keyboardLayout("com.apple.keylayout.Dvorak")

        XCTAssertEqual(LockScreenKeyboard.strokes(for: "p", inputSource: inputSource, keyboardType: 40), [
            .init(keyCode: UInt16(kVK_ANSI_R), flags: []),
        ])
    }

    func testUnsupportedCharactersAndReturnRejectTheWholeChunk() throws {
        let inputSource = try keyboardLayout("com.apple.keylayout.US")

        XCTAssertNil(LockScreenKeyboard.strokes(for: "A🍎9", inputSource: inputSource, keyboardType: 40))
        XCTAssertNil(LockScreenKeyboard.strokes(for: "A9\n", inputSource: inputSource, keyboardType: 40))
    }

    private func keyboardLayout(_ id: String) throws -> TISInputSource {
        let properties = [kTISPropertyInputSourceID as String: id] as CFDictionary
        let sources = TISCreateInputSourceList(properties, true)?.takeRetainedValue() as? [TISInputSource]
        return try XCTUnwrap(sources?.first)
    }
}
#endif

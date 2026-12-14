import AppKit
import SwiftUI
import XCTest
@testable import SwiftDesk

@MainActor
final class ConnectionPasswordFieldTests: XCTestCase {
    func testNormalizerConvertsFullWidthASCIIAndChineseIMEPunctuation() {
        // Full-width ASCII symbols, digits, letters, and ideographic space
        XCTAssertEqual(
            PasswordInputNormalizer.normalizeFullWidthSymbols("Ａｂ１２！＠＃＄％＾＆＊（）＿＋－＝　～"),
            "Ab12!@#$%^&*()_+-= ~"
        )
        // Chinese IME specific keyboard punctuation
        XCTAssertEqual(
            PasswordInputNormalizer.normalizeFullWidthSymbols("，。、·¥￥……——【】「」『』《》‘’“”：；？"),
            ",.\\`$$^_[]{}{}<>''\"\":;?"
        )
        // Normal ASCII, Hanzi, and emoji remain untouched
        XCTAssertEqual(
            PasswordInputNormalizer.normalizeFullWidthSymbols("Pass!123中文🔑"),
            "Pass!123中文🔑"
        )
    }

    func testNormalizerPreservesCursorOffsetAcrossTwoToOneReplacements() {
        // "ab——cd" with cursor right after "——" (UTF-16 offset 4) -> "ab_cd" with offset 3
        let result = PasswordInputNormalizer.normalizeFullWidthSymbols("ab——cd", cursorUTF16Offset: 4)
        XCTAssertEqual(result.text, "ab_cd")
        XCTAssertEqual(result.cursorUTF16Offset, 3)

        // "a……b！" with cursor right after "……" (offset 3) -> "a^b!" with offset 2
        let ellipsis = PasswordInputNormalizer.normalizeFullWidthSymbols("a……b！", cursorUTF16Offset: 3)
        XCTAssertEqual(ellipsis.text, "a^b!")
        XCTAssertEqual(ellipsis.cursorUTF16Offset, 2)
    }

    func testContainerConfiguresRomanInputSourceAndPreservesFocusAcrossRevealToggle() {
        let container = ConnectionPasswordContainerView(contentType: .password)
        XCTAssertEqual(
            (container.secureField.cell as? NSTextFieldCell)?.allowedInputSourceLocales,
            [NSAllRomanInputSourcesLocaleIdentifier]
        )
        XCTAssertEqual(
            (container.plainField.cell as? NSTextFieldCell)?.allowedInputSourceLocales,
            [NSAllRomanInputSourcesLocaleIdentifier]
        )
        XCTAssertEqual(container.secureField.contentType, .password)
        XCTAssertEqual(container.plainField.contentType, .password)
        XCTAssertFalse(container.secureField.isHidden)
        XCTAssertTrue(container.plainField.isHidden)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = container
        container.frame = NSRect(x: 0, y: 0, width: 280, height: 28)

        container.configure(
            prompt: "Password",
            text: "secret!",
            revealed: false,
            contentType: .password,
            controlSize: .large,
            isEnabled: true
        )
        XCTAssertTrue(window.makeFirstResponder(container.secureField))
        container.secureField.currentEditor()?.selectedRange = NSRange(location: 3, length: 0)

        container.setRevealed(true)
        XCTAssertTrue(container.secureField.isHidden)
        XCTAssertFalse(container.plainField.isHidden)
        XCTAssertEqual(container.plainField.stringValue, "secret!")
        XCTAssertTrue(window.firstResponder === container.plainField.currentEditor())
        XCTAssertEqual(container.plainField.currentEditor()?.selectedRange, NSRange(location: 3, length: 0))

        container.setRevealed(false)
        XCTAssertFalse(container.secureField.isHidden)
        XCTAssertTrue(container.plainField.isHidden)
        XCTAssertEqual(container.secureField.stringValue, "secret!")
        XCTAssertTrue(window.firstResponder === container.secureField.currentEditor())
        XCTAssertEqual(container.secureField.currentEditor()?.selectedRange, NSRange(location: 3, length: 0))
    }

    func testCoordinatorDistinguishesTypedKeysFromPasteAndSubmitsOnNewline() throws {
        var value = ""
        var submitted = false
        let coordinator = ConnectionPasswordField.Coordinator(
            text: Binding(get: { value }, set: { value = $0 }),
            isFocused: nil,
            onSubmit: { submitted = true }
        )

        let field = NSTextField()
        let keyDown = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.shift],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "！",
                charactersIgnoringModifiers: "!",
                isARepeat: false,
                keyCode: 18
            )
        )
        let cmdV = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "v",
                charactersIgnoringModifiers: "v",
                isARepeat: false,
                keyCode: 9
            )
        )
        let mouseUp = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 0
            )
        )

        XCTAssertTrue(coordinator.shouldNormalizeTypedInput(in: field, currentEvent: keyDown))
        XCTAssertFalse(coordinator.shouldNormalizeTypedInput(in: field, currentEvent: cmdV))
        XCTAssertFalse(coordinator.shouldNormalizeTypedInput(in: field, currentEvent: mouseUp))
        XCTAssertFalse(coordinator.shouldNormalizeTypedInput(in: field, currentEvent: nil))

        let editor = NSTextView()
        ConnectionPasswordField.Coordinator.disableSmartSubstitutions(on: editor)
        XCTAssertFalse(editor.isAutomaticQuoteSubstitutionEnabled)
        XCTAssertFalse(editor.isAutomaticDashSubstitutionEnabled)
        XCTAssertFalse(editor.isAutomaticTextReplacementEnabled)
        XCTAssertFalse(editor.isAutomaticSpellingCorrectionEnabled)
        XCTAssertFalse(editor.isContinuousSpellCheckingEnabled)
        XCTAssertFalse(editor.isAutomaticTextCompletionEnabled)
        XCTAssertFalse(editor.smartInsertDeleteEnabled)

        XCTAssertTrue(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertTrue(submitted)
        XCTAssertFalse(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveLeft(_:))))
    }
}

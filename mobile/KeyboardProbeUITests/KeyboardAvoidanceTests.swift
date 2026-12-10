import XCTest

final class KeyboardAvoidanceTests: XCTestCase {
    @MainActor
    func testKeyboardKeepsFocusedRemoteFieldVisible() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launch()

        let notes = app.buttons["remote.field.notes"]
        XCTAssertTrue(notes.waitForExistence(timeout: 10))
        let originalFrame = notes.frame
        saveScreenshot(named: "Before keyboard")
        notes.tap()

        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10))
        let keyboardTop = keyboard.frame.minY
        XCTAssertGreaterThan(originalFrame.maxY, keyboardTop)
        XCTAssertLessThan(notes.frame.maxY, keyboardTop)
        XCTAssertEqual(notes.frame.width, originalFrame.width, accuracy: 2)

        notes.tap()
        keyboard.keys["more"].firstMatch.tap()
        for digit in ["1", "2", "3", "4"] {
            keyboard.keys[digit].tap()
        }
        keyboard.keys["delete"].tap()
        XCTAssertEqual(notes.value as? String, "123")
        saveScreenshot(named: "Remote field above keyboard")

        let title = app.buttons["remote.field.title"]
        app.buttons["remote.tab"].tap()
        XCTAssertTrue(title.isSelected)
        XCTAssertLessThan(title.frame.maxY, keyboardTop)
        app.buttons["remote.tab"].tap()
        XCTAssertTrue(notes.isSelected)
        XCTAssertLessThan(notes.frame.maxY, keyboardTop)

        app.buttons["remote.keyboard"].tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        XCTAssertEqual(notes.frame.minY, originalFrame.minY, accuracy: 2)
        XCTAssertEqual(notes.value as? String, "123")
        saveScreenshot(named: "After dismissing keyboard")
    }

    @MainActor
    func testPinyinIsDeliveredAfterCandidateSelection() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launch()

        let notes = app.buttons["remote.field.notes"]
        XCTAssertTrue(notes.waitForExistence(timeout: 10))
        notes.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10))
        let romanMode = keyboard.keys["Switch from Roman keys"]
        let pinyinMode = keyboard.keys["Switch to Roman keys"]
        let keyboardName = keyboard.buttons["Next keyboard"].value as? String ?? ""
        guard romanMode.exists || pinyinMode.exists || keyboardName.contains("拼音") ||
                keyboardName.localizedCaseInsensitiveContains("Pinyin") else {
            throw XCTSkip("Select Simplified Chinese Pinyin in the simulator to check composition.")
        }
        if romanMode.exists { romanMode.tap() }
        keyboard.keys["n"].tap()
        keyboard.keys["i"].tap()
        let candidate = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "你")).firstMatch
        let hasCandidate = candidate.waitForExistence(timeout: 5)
        if !hasCandidate, romanMode.exists, notes.value as? String == "ni" {
            throw XCTSkip("The system keyboard is still in Roman mode. Select Chinese input and repeat the test.")
        }
        XCTAssertTrue(hasCandidate)
        XCTAssertEqual(notes.value as? String ?? "", "")
        candidate.tap()
        XCTAssertEqual(notes.value as? String, "你")
        XCTAssertLessThan(notes.frame.maxY, keyboard.frame.minY)
        saveScreenshot(named: "Committed Pinyin above keyboard")
    }

    @MainActor
    private func saveScreenshot(named name: String) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}

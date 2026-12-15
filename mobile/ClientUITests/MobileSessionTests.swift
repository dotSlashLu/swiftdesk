import UIKit
import XCTest

final class MobileSessionTests: XCTestCase {
    @MainActor
    func testConnectionFormAndSettings() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-mobile.lastAddress", "mac-mini.local"]
        app.launch()

        let connect = app.buttons["connection.connect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 10))
        XCTAssertFalse(connect.isEnabled)
        app.buttons["connection.settings"].tap()
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        _ = screenshot("Connection settings")
        done.tap()

        let password = app.secureTextFields["connection.password"]
        password.tap()
        password.typeText("preview")
        XCTAssertTrue(connect.isEnabled)
        _ = screenshot("Connection form")
        app.buttons["Clear address"].tap()
        XCTAssertFalse(connect.isEnabled)
    }

    @MainActor
    func testRemoteKeyboardAndFitToWindow() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launch()

        let address = app.textFields["connection.address"]
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        let endpoint = "127.0.0.1:51118"
        if address.value as? String != endpoint {
            address.tap()
            if let current = address.value as? String, current != address.placeholderValue {
                address.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
            }
            address.typeText(endpoint)
        }
        let password = app.secureTextFields["connection.password"]
        password.tap()
        password.typeText("mobile-test")
        app.buttons["connection.connect"].tap()

        let desktop = app.otherElements["session.desktop"]
        let keyboardButton = app.buttons["session.keyboard"]
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                                object: keyboardButton)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 15), .completed)
        let before = screenshot("Desktop before iPad keyboard")
        let restingField = try XCTUnwrap(field(in: before, screen: app.frame))
        let tap = desktop.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: restingField.midX - desktop.frame.minX, dy: restingField.midY - desktop.frame.minY))
        tap.tap()

        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10))
        let moved = screenshot("Remote field above iPad keyboard")
        let editing = try XCTUnwrap(field(in: moved, screen: app.frame))
        XCTAssertGreaterThan(restingField.maxY, keyboard.frame.minY)
        XCTAssertLessThan(editing.maxY, keyboard.frame.minY)
        XCTAssertEqual(restingField.width, editing.width, accuracy: 3)

        keyboard.keys["more"].firstMatch.tap()
        for digit in ["1", "2", "3", "4"] { keyboard.keys[digit].tap() }
        keyboard.keys["delete"].tap()
        app.buttons["session.editingKey.48"].tap()
        _ = screenshot("Remote text entered from iPad")

        keyboardButton.tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        let restored = screenshot("Desktop after dismissing iPad keyboard")
        let result = try XCTUnwrap(field(in: restored, screen: app.frame))
        XCTAssertEqual(result.minY, restingField.minY, accuracy: 3)

        let displays = app.buttons["session.displays"]
        XCTAssertTrue(displays.exists)
        displays.tap()
        app.buttons["Fit to Window"].tap()
        expectFittedFrame(app, desktop: desktop, portrait: false)
        _ = screenshot("Fit to Window in landscape")

        keyboardButton.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        keyboardButton.tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))

        XCUIDevice.shared.orientation = .portrait
        expectFittedFrame(app, desktop: desktop, portrait: true)
        _ = screenshot("Fit to Window in portrait")

        displays.tap()
        app.buttons["Display 2"].tap()
        XCTAssertTrue(app.staticTexts["Direct IP"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["session.displays"].isEnabled)
        app.buttons["session.close"].tap()
        XCTAssertTrue(address.waitForExistence(timeout: 5))
    }

    @MainActor
    private func expectFittedFrame(_ app: XCUIApplication, desktop: XCUIElement, portrait: Bool,
                                   file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(10)
        repeat {
            let screen = app.frame
            let canvas = desktop.frame
            if (canvas.width < canvas.height) == portrait,
               let rect = field(in: XCUIScreen.main.screenshot().image, screen: screen),
               rect.width >= canvas.width - 5, rect.height >= canvas.height - 5 {
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        XCTFail("The fitted remote video did not fill the iPad canvas.", file: file, line: line)
    }

    @MainActor
    private func screenshot(_ name: String) -> UIImage {
        let screen = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screen)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        return screen.image
    }

    // The protocol test peer paints the text field teal in its VP9 video.
    // Measure the actual rendered field so no accessibility overlay is needed.
    private func field(in screenshot: UIImage, screen: CGRect) -> CGRect? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let upright = UIGraphicsImageRenderer(size: screen.size, format: format).image { _ in
            screenshot.draw(in: CGRect(origin: .zero, size: screen.size))
        }
        guard let image = upright.cgImage else { return nil }
        let width = image.width, height = image.height
        guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let pixels = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var left = width, top = height, right = 0, bottom = 0
        for y in stride(from: 0, to: height, by: 2) {
            for x in stride(from: 0, to: width, by: 2) {
                let i = (y * width + x) * 4
                if pixels[i] < 110, pixels[i + 1] > 165, pixels[i + 2] > 130,
                   Int(pixels[i + 1]) - Int(pixels[i + 2]) > 9 {
                    left = min(left, x)
                    top = min(top, y)
                    right = max(right, x)
                    bottom = max(bottom, y)
                }
            }
        }
        guard left < right, top < bottom else { return nil }
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
            .offsetBy(dx: screen.minX, dy: screen.minY)
    }
}

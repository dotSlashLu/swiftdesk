import SwiftUI
import SwiftDeskCore
import XCTest
@testable import ScreenSwoop

@MainActor
final class MobileWindowLayoutTests: XCTestCase {
    func testLockScreenOpensSecureKeyboardOncePerLockAndClosesOnUnlock() async throws {
        let session = MobileSession()
        let prefs = MobilePreferences()
        let controller = RemoteDesktopController(session: session, prefs: prefs)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousWindow?.makeKey()
        }
        let textInput = try XCTUnwrap(descendants(of: controller.view, type: RemoteTextView.self).first)
        let canvas = try XCTUnwrap(descendants(of: controller.view, type: UIView.self).first {
            $0.accessibilityIdentifier == "session.desktop"
        })
        let size = CGSize(width: 32, height: 24)
        let image = try XCTUnwrap(UIGraphicsImageRenderer(size: size).image { context in
            context.fill(CGRect(origin: .zero, size: size))
        }.cgImage)

        func setDisplay(locked: Bool, inputAllowed: Bool = true) {
            session.simulateDisplayListForTesting([
                DisplayDescriptor(id: 2, name: "Main", width: 1920, height: 1080, scaleFactor: 1,
                                  isVirtual: false, isPrimary: true, isActive: true, showsLockScreen: locked),
            ], inputAllowed: inputAllowed)
        }

        setDisplay(locked: true, inputAllowed: false)
        session.simulateFrameForTesting(image)
        XCTAssertFalse(textInput.isFirstResponder)

        setDisplay(locked: true)
        XCTAssertFalse(textInput.isFirstResponder, "Wait for a frame on the lock screen's display")
        let keyboardShown = expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil)
        session.simulateFrameForTesting(image)
        XCTAssertTrue(textInput.isFirstResponder)
        XCTAssertTrue(textInput.isSecureTextEntry)
        await fulfillment(of: [keyboardShown], timeout: 3)
        controller.view.layoutIfNeeded()
        let keyboard = controller.view.convert(controller.view.keyboardLayoutGuide.layoutFrame, to: canvas)
        let desktopLayer = try XCTUnwrap(canvas.layer.sublayers?.first { $0.contents != nil })
        XCTAssertGreaterThan(keyboard.height, controller.view.safeAreaInsets.bottom)
        XCTAssertLessThanOrEqual(desktopLayer.frame.maxY, keyboard.minY + 1)

        let keyboardHidden = expectation(forNotification: UIResponder.keyboardDidHideNotification, object: nil)
        textInput.resignFirstResponder()
        await fulfillment(of: [keyboardHidden], timeout: 3)
        session.simulateFrameForTesting(image)
        XCTAssertFalse(textInput.isFirstResponder, "Respect manual dismissal until the next lock")

        setDisplay(locked: false)
        session.simulateFrameForTesting(image)
        XCTAssertTrue(textInput.becomeFirstResponder())
        textInput.text = "desktop draft"
        setDisplay(locked: true)
        XCTAssertTrue(textInput.isSecureTextEntry, "Protect an existing keyboard even before the first lock frame")
        XCTAssertEqual(textInput.text, "")
        session.simulateFrameForTesting(image)
        XCTAssertTrue(textInput.isFirstResponder)
        textInput.text = "temporary test text"

        setDisplay(locked: false)
        XCTAssertFalse(textInput.isFirstResponder)
        XCTAssertEqual(textInput.text, "")
    }

    func testSessionToolbarKeepsAllActionsWhenResizing() throws {
        let controller = RemoteDesktopController(session: MobileSession(), prefs: MobilePreferences())
        let view = try XCTUnwrap(controller.view)
        let actions = ["close", "displays", "audio", "inputMode", "controls", "keyboard", "collapse"]
        let allButtons = descendants(of: view, type: UIButton.self)
        let buttons = try actions.map { name in
            try XCTUnwrap(allButtons.first {
                $0.accessibilityIdentifier == "session.\(name)"
            })
        }

        for width: CGFloat in [834, 420, 375, 320, 700] {
            view.frame = CGRect(x: 0, y: 0, width: width, height: 500)
            view.setNeedsLayout()
            view.layoutIfNeeded()
            var previousEdge: CGFloat = 0
            for button in buttons {
                let frame = button.convert(button.bounds, to: view)
                XCTAssertGreaterThanOrEqual(frame.width, 36)
                XCTAssertGreaterThanOrEqual(frame.minX, previousEdge)
                XCTAssertTrue(view.bounds.contains(frame))
                previousEdge = frame.maxX
            }
        }
    }

    func testFormReflowsAcrossBreakpoint() async throws {
        let hosting = UIHostingController(rootView: MobileRootView())
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let parent = UIViewController()
        window.rootViewController = parent
        window.isHidden = false
        defer { window.isHidden = true }
        parent.addChild(hosting)
        parent.view.addSubview(hosting.view)
        hosting.didMove(toParent: parent)
        for width: CGFloat in [834, 700, 699, 375, 320, 700] {
            hosting.view.frame = CGRect(x: 0, y: 0, width: width, height: 486)
            hosting.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(180))
            let fields = descendants(of: hosting.view, type: UITextField.self)
            let address = try XCTUnwrap(fields.first { !$0.isSecureTextEntry })
            let password = try XCTUnwrap(fields.first { $0.isSecureTextEntry })
            let addressFrame = address.convert(address.bounds, to: hosting.view)
            let passwordFrame = password.convert(password.bounds, to: hosting.view)
            XCTAssertTrue(hosting.view.bounds.contains(addressFrame), "Address at width \(width)")
            XCTAssertTrue(hosting.view.bounds.contains(passwordFrame), "Password at width \(width)")
            if width >= 700 {
                XCTAssertLessThan(addressFrame.maxX, passwordFrame.minX)
            } else {
                XCTAssertLessThan(addressFrame.maxY, passwordFrame.minY)
            }
        }
    }

    private func descendants<T: UIView>(of view: UIView, type: T.Type) -> [T] {
        view.subviews.compactMap { $0 as? T } + view.subviews.flatMap { descendants(of: $0, type: type) }
    }
}

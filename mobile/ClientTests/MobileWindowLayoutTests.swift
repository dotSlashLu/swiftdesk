import SwiftUI
import XCTest
@testable import SwiftDesk

@MainActor
final class MobileWindowLayoutTests: XCTestCase {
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

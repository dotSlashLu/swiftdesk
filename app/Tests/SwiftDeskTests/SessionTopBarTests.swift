import AppKit
import SwiftUI
import XCTest
@testable import SwiftDesk

@MainActor
final class SessionTopBarTests: XCTestCase {
    func testHiddenTriggerZoneStaysCenteredAwayFromRemoteMenuCorners() {
        let width: CGFloat = 1440
        // Top-center triggers
        XCTAssertTrue(SessionTopBarTrigger.isInTriggerZone(distanceFromTop: 0, x: 720, width: width, isBarVisible: false))
        XCTAssertTrue(SessionTopBarTrigger.isInTriggerZone(distanceFromTop: 8, x: 640, width: width, isBarVisible: false))
        XCTAssertTrue(SessionTopBarTrigger.isInTriggerZone(distanceFromTop: 10, x: 840, width: width, isBarVisible: false))

        // Remote Apple/app menus (left) and Control Center/clock (right) never trigger
        XCTAssertFalse(SessionTopBarTrigger.isInTriggerZone(distanceFromTop: 4, x: 20, width: width, isBarVisible: false))
        XCTAssertFalse(SessionTopBarTrigger.isInTriggerZone(distanceFromTop: 4, x: 240, width: width, isBarVisible: false))
        XCTAssertFalse(SessionTopBarTrigger.isInTriggerZone(distanceFromTop: 4, x: 1200, width: width, isBarVisible: false))
        XCTAssertFalse(SessionTopBarTrigger.isInTriggerZone(distanceFromTop: 4, x: 1420, width: width, isBarVisible: false))

        // Below trigger strip never triggers while hidden
        XCTAssertFalse(SessionTopBarTrigger.isInTriggerZone(distanceFromTop: 14, x: 720, width: width, isBarVisible: false))
    }

    func testVisibleZoneExpandsForHoverStability() {
        let width: CGFloat = 1440
        XCTAssertTrue(SessionTopBarTrigger.isInTriggerZone(distanceFromTop: 44, x: 540, width: width, isBarVisible: true))
        XCTAssertTrue(SessionTopBarTrigger.isInTriggerZone(distanceFromTop: 56, x: 920, width: width, isBarVisible: true))
        XCTAssertFalse(SessionTopBarTrigger.isInTriggerZone(distanceFromTop: 70, x: 720, width: width, isBarVisible: true))
        XCTAssertFalse(SessionTopBarTrigger.isInTriggerZone(distanceFromTop: 20, x: 20, width: width, isBarVisible: true))
    }

    func testPeekShowsAndAutoHides() async throws {
        let controller = SessionTopBarController(
            revealDelay: .milliseconds(20),
            hideDelay: .milliseconds(30),
            peekDuration: .milliseconds(60)
        )
        controller.peek()
        XCTAssertTrue(controller.isVisible)

        try await Task.sleep(for: .milliseconds(160))
        XCTAssertFalse(controller.isVisible)
    }

    func testBriefSweepDoesNotRevealBar() async throws {
        let controller = SessionTopBarController(
            revealDelay: .milliseconds(60),
            hideDelay: .milliseconds(30),
            peekDuration: .milliseconds(60)
        )
        controller.setTriggerZoneHover(true)
        try await Task.sleep(for: .milliseconds(20))
        controller.setTriggerZoneHover(false)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(controller.isVisible)
    }

    func testHoverRevealPopoverLockPinAndImmediateDismiss() async throws {
        let controller = SessionTopBarController(
            revealDelay: .milliseconds(25),
            hideDelay: .milliseconds(35),
            peekDuration: .milliseconds(60)
        )
        controller.setTriggerZoneHover(true)
        try await Task.sleep(for: .milliseconds(55))
        XCTAssertTrue(controller.isVisible)

        // Popover keeps bar visible even when cursor leaves.
        controller.isPopoverOpen = true
        controller.setTriggerZoneHover(false)
        try await Task.sleep(for: .milliseconds(70))
        XCTAssertTrue(controller.isVisible)

        // Closing popover lets it auto-hide.
        controller.isPopoverOpen = false
        try await Task.sleep(for: .milliseconds(75))
        XCTAssertFalse(controller.isVisible)

        // Pinning keeps bar visible even on canvas click.
        controller.isPinned = true
        XCTAssertTrue(controller.isVisible)
        controller.dismissImmediatelyIfUnpinned()
        XCTAssertTrue(controller.isVisible)

        // Unpinning allows immediate dismiss on remote canvas click.
        controller.isPinned = false
        controller.dismissImmediatelyIfUnpinned()
        XCTAssertFalse(controller.isVisible)
    }

    func testRemoteViewDoesNotDragLocalWindow() {
        let view = RemoteViewNSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        XCTAssertFalse(view.mouseDownCanMoveWindow)
    }

    func testContainerLayersTopBarAboveMetalViewAndChromeRemovesGrayTitlebar() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        let toolbar = NSToolbar(identifier: "test")
        toolbar.isVisible = true
        window.toolbar = toolbar

        let container = RemoteCanvasContainerView(frame: window.contentRect(forFrameRect: window.frame))
        let controller = SessionTopBarController()
        controller.revealNow()
        let bar = SessionTopBar(
            controller: controller,
            hostTitle: "Studio Mac",
            connectionHelp: "connected",
            isSessionReady: true,
            isFullScreen: false,
            remoteInputAllowed: true,
            remoteAudioAllowed: true,
            sessionAudioEnabled: true,
            audioTitle: "Mute Audio",
            audioHelp: "Mute remote audio for this session",
            hasAlert: false,
            showsSessionControls: .constant(false),
            onToggleAudio: {},
            onCloseWindow: {},
            onMinimize: {},
            onToggleFullScreen: {},
            onDisconnect: {},
            popoverContent: { EmptyView() }
        )
        container.updateOverlays(topBar: AnyView(bar), leading: AnyView(EmptyView()))
        window.contentView = container

        let chrome = WindowChromeState()
        chrome.window = window
        chrome.isImmersive = true
        window.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        window.layoutIfNeeded()
        defer { window.orderOut(nil) }

        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertFalse(toolbar.isVisible)
        XCTAssertEqual(container.frame.height, window.frame.height, accuracy: 1.0)
        XCTAssertTrue(window.standardWindowButton(.closeButton)?.isHidden == true)

        // Top bar host must be positioned above remoteView in AppKit z-order with non-zero size.
        guard let remoteIndex = container.subviews.firstIndex(of: container.remoteView),
              let topBarHost = container.subviews.last else {
            XCTFail("Missing expected subviews in RemoteCanvasContainerView")
            return
        }
        XCTAssertGreaterThan(container.subviews.count, remoteIndex + 1)
        XCTAssertGreaterThan(topBarHost.frame.width, 150)
        XCTAssertGreaterThan(topBarHost.frame.height, 25)
        XCTAssertLessThan(topBarHost.frame.width, container.frame.width)
        // Top bar must sit flush at the top edge of the full-bleed window (no 28pt gap).
        XCTAssertEqual(topBarHost.frame.maxY, container.bounds.maxY, accuracy: 1.0)

        // Restoring non-immersive chrome brings back toolbar and traffic lights.
        chrome.isImmersive = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        window.layoutIfNeeded()
        XCTAssertTrue(toolbar.isVisible)
        XCTAssertFalse(window.titlebarAppearsTransparent)
        XCTAssertTrue(window.standardWindowButton(.closeButton)?.isHidden == false)
    }

    func testSwiftUIHostingWindowFillsTopEdgeWithZeroGrayTitlebar() {
        let frames = FrameSink()
        let cursors = CursorSink()
        let pixels = Data(repeating: 0x44, count: 64 * 64 * 4)
        frames.push(VideoFrame(display: 0, displayName: "1", width: 64, height: 64, stride: 256, seq: 1, data: pixels))
        let controller = SessionTopBarController()
        controller.revealNow()

        let root = GeometryReader { _ in
            RemoteDesktopView(
                frames: frames,
                cursors: cursors,
                displays: [PeerDisplay(displayID: 0, width: 64, height: 64, x: 0, y: 0, scale: 1, name: "1")],
                selectedDisplay: 0,
                acceptsKeyboardInput: false,
                isTopBarVisible: true,
                onInput: { _ in true },
                topBar: {
                    SessionTopBar(
                        controller: controller,
                        hostTitle: "Studio Mac",
                        connectionHelp: "connected",
                        isSessionReady: true,
                        isFullScreen: false,
                        remoteInputAllowed: true,
                        remoteAudioAllowed: true,
                        sessionAudioEnabled: true,
                        audioTitle: "Mute Audio",
                        audioHelp: "Mute remote audio for this session",
                        hasAlert: false,
                        showsSessionControls: .constant(false),
                        onToggleAudio: {},
                        onCloseWindow: {},
                        onMinimize: {},
                        onToggleFullScreen: {},
                        onDisconnect: {},
                        popoverContent: { EmptyView() }
                    )
                },
                leadingOverlay: { EmptyView() }
            )
        }
        .frame(minWidth: 380, minHeight: 260)
        .ignoresSafeArea(.all, edges: .all)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        let toolbar = NSToolbar(identifier: "swiftui-test")
        toolbar.isVisible = true
        window.toolbar = toolbar
        let hosting = NSHostingView(rootView: root)
        hosting.frame = window.contentRect(forFrameRect: window.frame)
        window.contentView = hosting

        let chrome = WindowChromeState()
        chrome.window = window
        chrome.isImmersive = true
        window.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        window.layoutIfNeeded()
        defer { window.orderOut(nil) }

        func findContainer(in view: NSView) -> RemoteCanvasContainerView? {
            if let match = view as? RemoteCanvasContainerView { return match }
            for sub in view.subviews {
                if let match = findContainer(in: sub) { return match }
            }
            return nil
        }

        guard let container = findContainer(in: hosting) else {
            XCTFail("RemoteCanvasContainerView not found in SwiftUI hosting hierarchy")
            return
        }
        let containerInWindow = container.convert(container.bounds, to: nil)
        XCTAssertEqual(containerInWindow.maxY, window.frame.height, accuracy: 1.0,
                       "Remote canvas must extend all the way to the top edge of the window with zero 28pt gray titlebar")
        XCTAssertEqual(containerInWindow.height, window.frame.height, accuracy: 1.0)
        let topBarInWindow = container.topBarHost.convert(container.topBarHost.bounds, to: nil)
        XCTAssertGreaterThan(topBarInWindow.width, 150)
        XCTAssertEqual(topBarInWindow.maxY, window.frame.height, accuracy: 1.0)

        // Expanded pill must expose a WindowDragHandle over the host area without blocking the right-edge Disconnect button.
        func findDragViews(in view: NSView) -> [NSView] {
            var matches: [NSView] = []
            if String(describing: type(of: view)).contains("DragView") {
                matches.append(view)
            }
            for sub in view.subviews {
                matches.append(contentsOf: findDragViews(in: sub))
            }
            return matches
        }
        let dragViews = findDragViews(in: container.topBarHost)
        XCTAssertEqual(dragViews.count, 1)
        let dragRectInSuperview = dragViews[0].convert(dragViews[0].bounds, to: container)
        XCTAssertGreaterThan(dragRectInSuperview.width, 40)
        XCTAssertTrue(
            container.topBarHost.hitTest(NSPoint(x: dragRectInSuperview.midX, y: dragRectInSuperview.midY)) === dragViews[0],
            "Dragging on the host area must hit WindowDragHandle directly"
        )
        let topBarInSuperview = container.topBarHost.frame
        let rightButtonPoint = NSPoint(x: topBarInSuperview.maxX - 24, y: dragRectInSuperview.midY)
        XCTAssertFalse(
            container.topBarHost.hitTest(rightButtonPoint) === dragViews[0],
            "Drag handle must not cover the action buttons"
        )
    }
}

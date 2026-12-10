import AppKit
import SwiftUI

enum RemotePointerMapping {
    static func point(
        _ local: CGPoint, in bounds: CGRect, frameSize: CGSize, origin: CGPoint, clamp: Bool = false
    ) -> (Int, Int)? {
        guard frameSize.width > 0, frameSize.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(bounds.width / frameSize.width, bounds.height / frameSize.height)
        let width = frameSize.width * scale
        let height = frameSize.height * scale
        let image = CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
        guard clamp || image.contains(local) else { return nil }
        let x = max(0, min(frameSize.width - 1, floor((local.x - image.minX) / scale)))
        let y = max(0, min(frameSize.height - 1, floor((image.maxY - local.y) / scale)))
        return (Int(origin.x + x), Int(origin.y + y))
    }
}

/// Draws the decoded remote frames and turns local input into core events.
final class RemoteViewNSView: NSView {
    var onInput: (([String: Any]) -> Bool)?
    var acceptsKeyboardInput = false {
        didSet {
            guard oldValue != acceptsKeyboardInput else { return }
            if acceptsKeyboardInput { startKeyboardTap() } else { stopKeyboardTap() }
        }
    }
    var remoteSize: CGSize = .zero
    var remoteOrigin: CGPoint?
    var latestFrame: VideoFrame? {
        didSet { needsDisplay = true }
    }

    private var trackingAreaRef: NSTrackingArea?
    private let imageLayer = CALayer()
    private var pressedButtons: [String: (Int, Int)] = [:]
    private var keyboard = RemoteKeyboard()
    private var keyboardTap: CFMachPort?
    private var keyboardObservers: [NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.frame = bounds
        imageLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(imageLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    private func remotePoint(_ event: NSEvent, clamp: Bool = false) -> (Int, Int)? {
        guard let origin = remoteOrigin else { return nil }
        return RemotePointerMapping.point(
            convert(event.locationInWindow, from: nil), in: bounds,
            frameSize: remoteSize, origin: origin, clamp: clamp
        )
    }

    private func modifiers(_ event: NSEvent) -> [String: Any] {
        [
            "command": event.modifierFlags.contains(.command),
            "ctrl": event.modifierFlags.contains(.control),
            "alt": event.modifierFlags.contains(.option),
            "shift": event.modifierFlags.contains(.shift),
        ]
    }

    private func mouseEvent(_ type: String, _ event: NSEvent, at point: (Int, Int), extra: [String: Any] = [:]) -> [String: Any] {
        var payload: [String: Any] = ["type": type, "x": point.0, "y": point.1]
        for (key, value) in modifiers(event) {
            payload[key] = value
        }
        for (key, value) in extra {
            payload[key] = value
        }
        return payload
    }

    @discardableResult
    private func sendInput(_ payload: [String: Any]) -> Bool {
        onInput?(payload) ?? false
    }

    override func mouseMoved(with event: NSEvent) {
        guard let point = remotePoint(event) else { return }
        sendInput(mouseEvent("mouse_move", event, at: point))
    }

    override func mouseDragged(with event: NSEvent) {
        sendDrag("left", event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        sendDrag("right", event)
    }

    private func sendDrag(_ button: String, _ event: NSEvent) {
        guard pressedButtons[button] != nil, let point = remotePoint(event, clamp: true) else { return }
        pressedButtons[button] = point
        sendInput(mouseEvent("mouse_move", event, at: point, extra: ["button": button, "down": true]))
    }

    private func sendMouseDown(_ button: String, _ event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let point = remotePoint(event) else { return }
        pressedButtons[button] = point
        sendInput(mouseEvent("mouse_button", event, at: point, extra: ["button": button, "down": true]))
    }

    private func sendMouseUp(_ button: String, _ event: NSEvent) {
        guard let lastPoint = pressedButtons.removeValue(forKey: button) else { return }
        let point = remotePoint(event, clamp: true) ?? lastPoint
        sendInput(mouseEvent("mouse_button", event, at: point, extra: ["button": button, "down": false]))
    }

    override func mouseDown(with event: NSEvent) {
        sendMouseDown("left", event)
    }

    override func mouseUp(with event: NSEvent) {
        sendMouseUp("left", event)
    }

    override func rightMouseDown(with event: NSEvent) {
        sendMouseDown("right", event)
    }

    override func rightMouseUp(with event: NSEvent) {
        sendMouseUp("right", event)
    }

    override func otherMouseDown(with event: NSEvent) {
        sendMouseDown("middle", event)
    }

    override func otherMouseUp(with event: NSEvent) {
        sendMouseUp("middle", event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard remotePoint(event) != nil else { return }
        var payload = modifiers(event)
        payload["type"] = "mouse_wheel"
        payload["dx"] = Int(event.scrollingDeltaX)
        payload["dy"] = Int(event.scrollingDeltaY)
        sendInput(payload)
    }

    override func keyDown(with event: NSEvent) {
        sendKey(event)
    }

    override func keyUp(with event: NSEvent) {
        sendKey(event)
    }

    override func flagsChanged(with event: NSEvent) {
        sendKey(event)
    }

    @discardableResult
    private func sendKey(_ event: NSEvent) -> Bool {
        guard acceptsKeyboardInput, !RemoteKeyboard.isRemoteInjection(event.cgEvent) else { return false }
        var updated = keyboard
        guard let payload = updated.payload(for: event), sendInput(payload) else { return false }
        keyboard = updated
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.modifierFlags.contains(.command),
           window?.firstResponder === self, sendKey(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func releaseKeys() {
        for payload in keyboard.releaseAll() { sendInput(payload) }
    }

    private func isPointerOverImage(in window: NSWindow) -> Bool {
        let pointer = window.mouseLocationOutsideOfEventStream
        let local = convert(pointer, from: nil)
        guard visibleRect.contains(local),
              RemotePointerMapping.point(local, in: bounds, frameSize: remoteSize, origin: .zero) != nil else { return false }
        let screenPoint = window.convertPoint(toScreen: pointer)
        return NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0) == window.windowNumber
    }

    private func startKeyboardTap() {
        guard keyboardTap == nil, acceptsKeyboardInput, window?.isKeyWindow == true,
              NSApp.isActive, CGPreflightPostEventAccess() else { return }
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let view = Unmanaged<RemoteViewNSView>.fromOpaque(context).takeUnretainedValue()
            // The tap is installed exclusively on the main run loop.
            return MainActor.assumeIsolated {
                view.captureKey(type, event) ? nil : Unmanaged.passUnretained(event)
            }
        }
        // Try the earliest point in the event stream and fall back to the session tap
        // on systems that do not offer the HID tap to a regular app.
        for location: CGEventTapLocation in [.cghidEventTap, .cgSessionEventTap] {
            guard let tap = CGEvent.tapCreate(
                tap: location, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: mask, callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()
            ) else { continue }
            guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
                CFMachPortInvalidate(tap)
                continue
            }
            keyboardTap = tap
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            return
        }
    }

    private func captureKey(_ type: CGEventType, _ event: CGEvent) -> Bool {
        switch type {
        case .tapDisabledByTimeout:
            releaseKeys()
            if let keyboardTap { CGEvent.tapEnable(tap: keyboardTap, enable: true) }
            return false
        case .tapDisabledByUserInput:
            stopKeyboardTap()
            return false
        case .keyDown, .keyUp, .flagsChanged:
            break
        default:
            return false
        }

        guard acceptsKeyboardInput, NSApp.isActive, let window, window.isKeyWindow,
              window.isOnActiveSpace, window.firstResponder === self, window.attachedSheet == nil,
              NSApp.modalWindow == nil, RunLoop.current.currentMode != .eventTracking,
              !isHiddenOrHasHiddenAncestor, !RemoteKeyboard.isRemoteInjection(event),
              let keyEvent = NSEvent(cgEvent: event),
              keyboard.shouldCapture(keyEvent, pointerOverImage: isPointerOverImage(in: window)) else { return false }
        // Send flagsChanged and key down/up through the same path to preserve ordering.
        return sendKey(keyEvent)
    }

    private func stopKeyboardTap() {
        if let keyboardTap {
            CFMachPortInvalidate(keyboardTap)
            self.keyboardTap = nil
        }
        releaseKeys()
    }

    override func resignFirstResponder() -> Bool {
        releaseKeys()
        return super.resignFirstResponder()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopKeyboardInput()
        guard let window else { return }
        let center = NotificationCenter.default
        keyboardObservers = [
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) {
                [weak self] _ in self?.startKeyboardTap()
            },
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) {
                [weak self] _ in self?.stopKeyboardTap()
            },
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: NSApp, queue: .main) {
                [weak self] _ in self?.startKeyboardTap()
            },
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main) {
                [weak self] _ in self?.stopKeyboardTap()
            },
        ]
        window.makeFirstResponder(self)
        startKeyboardTap()
    }

    func stopKeyboardInput() {
        stopKeyboardTap()
        for observer in keyboardObservers { NotificationCenter.default.removeObserver(observer) }
        keyboardObservers.removeAll()
    }

    deinit {
        if let keyboardTap { CFMachPortInvalidate(keyboardTap) }
        for observer in keyboardObservers { NotificationCenter.default.removeObserver(observer) }
    }

    func clearImage() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = nil
        CATransaction.commit()
    }

    func updateImage(_ frame: VideoFrame) {
        guard let image = frame.makeImage() else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        CATransaction.commit()
    }
}

/// Observes frame updates independently of the window controls.
struct RemoteDesktopView: View {
    @ObservedObject var frames: FrameSink
    let displays: [PeerDisplay]
    let selectedDisplay: Int?
    let acceptsKeyboardInput: Bool
    let onInput: ([String: Any]) -> Bool

    var body: some View {
        let frame = frames.latest
        RemoteImageView(
            frame: frame,
            seq: frames.seq,
            // The host converts display pixels to points when injecting input.
            remoteSize: frame.map { CGSize(width: $0.width, height: $0.height) } ?? .zero,
            remoteOrigin: frames.desktopOrigin(displays: displays, selectedDisplay: selectedDisplay),
            acceptsKeyboardInput: acceptsKeyboardInput,
            onInput: onInput
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct RemoteImageView: NSViewRepresentable {
    let frame: VideoFrame?
    /// Published by the frame sink; makes SwiftUI re-run `updateNSView`.
    let seq: UInt32
    let remoteSize: CGSize
    let remoteOrigin: CGPoint?
    let acceptsKeyboardInput: Bool
    let onInput: ([String: Any]) -> Bool

    func makeNSView(context: Context) -> RemoteViewNSView {
        let view = RemoteViewNSView()
        view.onInput = onInput
        return view
    }

    func updateNSView(_ view: RemoteViewNSView, context: Context) {
        view.onInput = onInput
        view.remoteSize = remoteSize
        view.remoteOrigin = remoteOrigin
        view.acceptsKeyboardInput = acceptsKeyboardInput
        guard seq != context.coordinator.lastSeq else { return }
        context.coordinator.lastSeq = seq
        if let frame {
            view.updateImage(frame)
        } else {
            view.clearImage()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func dismantleNSView(_ view: RemoteViewNSView, coordinator: Coordinator) {
        view.stopKeyboardInput()
        view.onInput = nil
    }

    final class Coordinator {
        var lastSeq: UInt32 = .max
    }
}

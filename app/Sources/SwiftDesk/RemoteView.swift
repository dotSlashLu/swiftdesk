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

/// Accumulates sub-pixel macOS trackpad scroll deltas so gentle gestures never drop
/// fractional movement when quantized to integer scroll pixels.
struct ScrollAccumulator {
    private var residualX: CGFloat = 0
    private var residualY: CGFloat = 0

    mutating func reset() {
        residualX = 0
        residualY = 0
    }

    mutating func consume(dx: CGFloat, dy: CGFloat, precise: Bool) -> (Int, Int)? {
        if precise {
            residualX += dx
            residualY += dy
            let outX = Int(residualX.rounded(.towardZero))
            let outY = Int(residualY.rounded(.towardZero))
            residualX -= CGFloat(outX)
            residualY -= CGFloat(outY)
            return (outX == 0 && outY == 0) ? nil : (outX, outY)
        } else {
            reset()
            let outX = dx > 0 ? Int(ceil(dx)) : Int(floor(dx))
            let outY = dy > 0 ? Int(ceil(dy)) : Int(floor(dy))
            return (outX == 0 && outY == 0) ? nil : (outX, outY)
        }
    }
}

/// Draws the decoded remote frames via Metal GPU and turns local input into core events.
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
    var displays: [PeerDisplay] = []
    var selectedDisplay: Int?

    private var trackingAreaRef: NSTrackingArea?
    private let metalRenderer: MetalVideoRenderer?
    private let fallbackImageLayer: CALayer?
    private var pressedButtons: [String: (Int, Int)] = [:]
    private var scrollAccumulator = ScrollAccumulator()
    private var keyboard = RemoteKeyboard()
    private var keyboardTap: CFMachPort?
    private var keyboardObservers: [NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        self.metalRenderer = MetalVideoRenderer()
        self.fallbackImageLayer = self.metalRenderer == nil ? CALayer() : nil
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        if let metalRenderer {
            metalRenderer.metalLayer.frame = bounds
            layer?.addSublayer(metalRenderer.metalLayer)
            metalRenderer.updateDrawableSize(bounds: bounds, backingScale: 2.0)
        } else if let fallbackImageLayer {
            fallbackImageLayer.contentsGravity = .resizeAspect
            fallbackImageLayer.frame = bounds
            fallbackImageLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            layer?.addSublayer(fallbackImageLayer)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }

    override func layout() {
        super.layout()
        if let metalRenderer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            metalRenderer.metalLayer.frame = bounds
            CATransaction.commit()
            metalRenderer.updateDrawableSize(
                bounds: bounds,
                backingScale: window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            )
        } else if let fallbackImageLayer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fallbackImageLayer.frame = bounds
            CATransaction.commit()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        metalRenderer?.updateDrawableSize(
            bounds: bounds,
            backingScale: window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        )
    }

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
        if event.phase == .began || event.phase == .mayBegin {
            scrollAccumulator.reset()
        }
        let precise = event.hasPreciseScrollingDeltas
        guard let (dx, dy) = scrollAccumulator.consume(
            dx: event.scrollingDeltaX,
            dy: event.scrollingDeltaY,
            precise: precise
        ) else { return }
        var payload = modifiers(event)
        payload["type"] = "mouse_wheel"
        payload["dx"] = dx
        payload["dy"] = dy
        payload["precise"] = precise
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
        metalRenderer?.updateDrawableSize(bounds: bounds, backingScale: window.backingScaleFactor)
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
        remoteSize = .zero
        if let metalRenderer {
            metalRenderer.clear()
        } else if let fallbackImageLayer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fallbackImageLayer.contents = nil
            CATransaction.commit()
        }
    }

    func updateImage(_ frame: VideoFrame) {
        remoteSize = CGSize(width: frame.width, height: frame.height)
        remoteOrigin = FrameSink.desktopOrigin(for: frame, displays: displays, selectedDisplay: selectedDisplay)
        if let metalRenderer {
            metalRenderer.render(frame)
            return
        }
        guard let fallbackImageLayer, let image = frame.makeImage() else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fallbackImageLayer.contents = image
        CATransaction.commit()
    }
}

/// Hosts the Metal-backed remote desktop view. Frame delivery is pushed directly
/// from `FrameSink` into `RemoteViewNSView`, completely bypassing SwiftUI diffing
/// and `updateNSView` on every frame for 60–120 Hz zero-overhead rendering.
struct RemoteDesktopView: View {
    let frames: FrameSink
    let displays: [PeerDisplay]
    let selectedDisplay: Int?
    let acceptsKeyboardInput: Bool
    let onInput: ([String: Any]) -> Bool

    var body: some View {
        RemoteImageView(
            frames: frames,
            displays: displays,
            selectedDisplay: selectedDisplay,
            acceptsKeyboardInput: acceptsKeyboardInput,
            onInput: onInput
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct RemoteImageView: NSViewRepresentable {
    let frames: FrameSink
    let displays: [PeerDisplay]
    let selectedDisplay: Int?
    let acceptsKeyboardInput: Bool
    let onInput: ([String: Any]) -> Bool

    func makeNSView(context: Context) -> RemoteViewNSView {
        let view = RemoteViewNSView()
        view.onInput = onInput
        view.displays = displays
        view.selectedDisplay = selectedDisplay
        view.acceptsKeyboardInput = acceptsKeyboardInput
        context.coordinator.bind(frames: frames, to: view)
        return view
    }

    func updateNSView(_ view: RemoteViewNSView, context: Context) {
        view.onInput = onInput
        view.displays = displays
        view.selectedDisplay = selectedDisplay
        view.acceptsKeyboardInput = acceptsKeyboardInput
        if let latest = frames.latest {
            view.remoteSize = CGSize(width: latest.width, height: latest.height)
            view.remoteOrigin = FrameSink.desktopOrigin(
                for: latest, displays: displays, selectedDisplay: selectedDisplay
            )
        } else {
            view.remoteOrigin = nil
        }
        context.coordinator.bind(frames: frames, to: view)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func dismantleNSView(_ view: RemoteViewNSView, coordinator: Coordinator) {
        coordinator.unbind()
        view.stopKeyboardInput()
        view.onInput = nil
    }

    final class Coordinator {
        private weak var boundSink: FrameSink?

        func bind(frames: FrameSink, to view: RemoteViewNSView) {
            if boundSink !== frames {
                boundSink?.onDirectFrame = nil
                boundSink = frames
                frames.onDirectFrame = { [weak view] frame in
                    guard let view else { return }
                    if let frame {
                        view.updateImage(frame)
                    } else {
                        view.clearImage()
                    }
                }
                if let latest = frames.latest {
                    view.updateImage(latest)
                }
            }
        }

        func unbind() {
            boundSink?.onDirectFrame = nil
            boundSink = nil
        }
    }
}

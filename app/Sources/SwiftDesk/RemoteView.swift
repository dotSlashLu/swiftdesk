import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenSwoopCommon
import SwiftUI

enum SystemShortcutCaptureAccess {
    /// Active `CGEventTap` interception requires Accessibility (`.cgSessionEventTap`)
    /// or Input Monitoring / Accessibility (`.cghidEventTap`), and is disabled in sandboxed Store builds.
    static var canAttemptEventTap: Bool {
        guard AppDistribution.current.product.supportsSystemShortcutEventTap else { return false }
        return AXIsProcessTrusted() || CGPreflightListenEventAccess() || CGPreflightPostEventAccess()
    }

    static var canSuppressSymbolicHotKeys: Bool {
        guard AppDistribution.current.product.supportsSystemShortcutEventTap else { return false }
        return AXIsProcessTrusted()
    }

    static func requestAccess() -> Bool {
        guard AppDistribution.current.product.supportsSystemShortcutEventTap else { return false }
        let promptKey = "AXTrustedCheckOptionPrompt" as CFString
        let options = [promptKey: kCFBooleanTrue!] as CFDictionary
        let axGranted = AXIsProcessTrustedWithOptions(options)
        let listenGranted = CGPreflightListenEventAccess() || CGRequestListenEventAccess()
        return axGranted || listenGranted
    }
}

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

/// Maps AppKit `NSEvent.Phase` bitmasks to CoreGraphics `CGScrollPhase` and
/// `CGMomentumScrollPhase` constants used on `kCGScrollWheelEventScrollPhase` (99)
/// and `kCGScrollWheelEventMomentumPhase` (123).
enum TrackpadScrollPhase {
    static let mayBegin: UInt32 = 128
    static let began: UInt32 = 1
    static let changed: UInt32 = 2
    static let ended: UInt32 = 4
    static let cancelled: UInt32 = 8

    static let momentumBegin: UInt32 = 1
    static let momentumContinue: UInt32 = 2
    static let momentumEnd: UInt32 = 3

    static func cgScrollPhase(_ phase: NSEvent.Phase) -> UInt32 {
        if phase.contains(.mayBegin) { return mayBegin }
        if phase.contains(.began) { return began }
        if phase.contains(.changed) { return changed }
        if phase.contains(.ended) { return ended }
        if phase.contains(.cancelled) { return cancelled }
        return 0
    }

    static func cgMomentumPhase(_ phase: NSEvent.Phase) -> UInt32 {
        if phase.contains(.began) { return momentumBegin }
        if phase.contains(.changed) { return momentumContinue }
        if phase.contains(.ended) || phase.contains(.cancelled) { return momentumEnd }
        return 0
    }

    static func isBoundary(scrollPhase: UInt32, momentumPhase: UInt32) -> Bool {
        scrollPhase == mayBegin
            || scrollPhase == began
            || scrollPhase == ended
            || scrollPhase == cancelled
            || momentumPhase == momentumBegin
            || momentumPhase == momentumEnd
    }

    static func isTerminal(scrollPhase: UInt32, momentumPhase: UInt32) -> Bool {
        scrollPhase == ended || scrollPhase == cancelled || momentumPhase == momentumEnd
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

    mutating func consume(
        dx: CGFloat,
        dy: CGFloat,
        precise: Bool,
        scrollPhase: UInt32 = 0,
        momentumPhase: UInt32 = 0
    ) -> (Int, Int)? {
        if precise {
            if scrollPhase == TrackpadScrollPhase.mayBegin || scrollPhase == TrackpadScrollPhase.began {
                reset()
            }
            residualX += dx
            residualY += dy
            let outX = Int(residualX.rounded(.towardZero))
            let outY = Int(residualY.rounded(.towardZero))
            residualX -= CGFloat(outX)
            residualY -= CGFloat(outY)
            if TrackpadScrollPhase.isTerminal(scrollPhase: scrollPhase, momentumPhase: momentumPhase) {
                reset()
            }
            if TrackpadScrollPhase.isBoundary(scrollPhase: scrollPhase, momentumPhase: momentumPhase) {
                return (outX, outY)
            }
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
    var isTopBarVisible = false {
        didSet {
            guard oldValue != isTopBarVisible else { return }
            syncSymbolicHotKeySuppression()
        }
    }
    var onTopTriggerZoneChange: ((Bool) -> Void)?
    var onCanvasInteraction: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?
    var onWillPaste: (() -> Bool)?
    var onDropFiles: (([URL]) -> Bool)?
    var onPasteAsKeystrokes: (() -> Void)?
    var onSystemShortcutCaptureChange: ((Bool) -> Void)?
    var acceptsKeyboardInput = false {
        didSet {
            guard oldValue != acceptsKeyboardInput else { return }
            if acceptsKeyboardInput {
                if let window, window.isKeyWindow, !(window.firstResponder is NSText) {
                    window.makeFirstResponder(self)
                }
                startKeyboardTap()
            } else {
                stopKeyboardTap()
            }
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
    private var inTrackpadGesture = false
    private var keyboard = RemoteKeyboard()
    private var keyboardTap: CFMachPort?
    private var keyboardTapSource: CFRunLoopSource?
    private var symbolicHotKeyToken: UnsafeMutableRawPointer?
    private var systemShortcutsCaptured = false
    private var keyboardObservers: [NSObjectProtocol] = []
    private var inTopTriggerZone = false
    private var remoteCursor: NSCursor?
    private var appliedRemoteCursor = false

    override init(frame frameRect: NSRect) {
        self.metalRenderer = MetalVideoRenderer()
        self.fallbackImageLayer = self.metalRenderer == nil ? CALayer() : nil
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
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
    override var mouseDownCanMoveWindow: Bool { false }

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
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    private func remotePoint(_ event: NSEvent, clamp: Bool = false) -> (Int, Int)? {
        let origin = remoteOrigin ?? .zero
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

    private func updateTopTriggerZone(_ inZone: Bool) {
        guard inTopTriggerZone != inZone else { return }
        inTopTriggerZone = inZone
        onTopTriggerZoneChange?(inZone)
    }

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let inZone = pressedButtons.isEmpty
            && NSEvent.pressedMouseButtons == 0
            && SessionTopBarTrigger.isInTriggerZone(
                distanceFromTop: bounds.maxY - local.y,
                x: local.x,
                width: bounds.width,
                isBarVisible: isTopBarVisible
            )
        updateTopTriggerZone(inZone)
        applyCursorForCurrentPointer()
        syncSymbolicHotKeySuppression()
        reconcileModifiers(with: event.modifierFlags)
        guard let point = remotePoint(event) else { return }
        sendInput(mouseEvent("mouse_move", event, at: point))
    }

    override func mouseExited(with event: NSEvent) {
        updateTopTriggerZone(false)
        restoreLocalCursor()
        updateSymbolicHotKeySuppression(active: false)
        super.mouseExited(with: event)
    }

    override func cursorUpdate(with event: NSEvent) {
        if let remoteCursor, isPointerOverRemoteCanvas() {
            remoteCursor.set()
            appliedRemoteCursor = true
        } else {
            appliedRemoteCursor = false
            super.cursorUpdate(with: event)
        }
    }

    func updateRemoteCursor(_ cursor: NSCursor?) {
        remoteCursor = cursor
        applyCursorForCurrentPointer()
    }

    private func isPointerOverRemoteCanvas() -> Bool {
        guard NSApp.isActive, let window, window.isKeyWindow, window.isOnActiveSpace,
              window.attachedSheet == nil, NSApp.modalWindow == nil,
              !isHiddenOrHasHiddenAncestor,
              isPointerOverImage(in: window)
        else { return false }
        if pressedButtons.isEmpty, let contentView = window.contentView {
            let pointer = window.mouseLocationOutsideOfEventStream
            let hitPoint = contentView.superview?.convert(pointer, from: nil) ?? pointer
            if let hitView = contentView.hitTest(hitPoint), hitView !== self {
                return false
            }
        }
        return true
    }

    private func applyCursorForCurrentPointer() {
        if let remoteCursor, isPointerOverRemoteCanvas() {
            remoteCursor.set()
            appliedRemoteCursor = true
        } else {
            restoreLocalCursor()
        }
    }

    private func restoreLocalCursor() {
        guard appliedRemoteCursor else { return }
        appliedRemoteCursor = false
        NSCursor.arrow.set()
    }

    override func mouseDragged(with event: NSEvent) {
        sendDrag("left", event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        sendDrag("right", event)
    }

    private func sendDrag(_ button: String, _ event: NSEvent) {
        updateTopTriggerZone(false)
        guard pressedButtons[button] != nil, let point = remotePoint(event, clamp: true) else { return }
        pressedButtons[button] = point
        sendInput(mouseEvent("mouse_move", event, at: point, extra: ["button": button, "down": true]))
    }

    private func sendMouseDown(_ button: String, _ event: NSEvent) {
        window?.makeFirstResponder(self)
        updateTopTriggerZone(false)
        onCanvasInteraction?()
        reconcileModifiers(with: event.modifierFlags)
        guard let point = remotePoint(event) else { return }
        pressedButtons[button] = point
        sendInput(mouseEvent(
            "mouse_button",
            event,
            at: point,
            extra: ["button": button, "down": true, "click_count": max(1, event.clickCount)]
        ))
    }

    private func sendMouseUp(_ button: String, _ event: NSEvent) {
        reconcileModifiers(with: event.modifierFlags)
        guard let lastPoint = pressedButtons.removeValue(forKey: button) else { return }
        let point = remotePoint(event, clamp: true) ?? lastPoint
        sendInput(mouseEvent("mouse_button", event, at: point, extra: ["button": button, "down": false]))
    }

    private func releasePressedButtons() {
        guard !pressedButtons.isEmpty else { return }
        let buttons = pressedButtons
        pressedButtons.removeAll()
        for (button, point) in buttons {
            sendInput([
                "type": "mouse_button",
                "x": point.0,
                "y": point.1,
                "button": button,
                "down": false,
                "command": false,
                "ctrl": false,
                "alt": false,
                "shift": false,
            ])
        }
    }

    private func reconcileModifiers(with flags: NSEvent.ModifierFlags, ignoring ignoredCode: UInt16? = nil) {
        let releases = keyboard.reconcileModifiers(with: flags, ignoring: ignoredCode)
        for payload in releases {
            sendInput(payload)
        }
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
        let precise = event.hasPreciseScrollingDeltas
        let scrollPhase = precise ? TrackpadScrollPhase.cgScrollPhase(event.phase) : 0
        let momentumPhase = precise ? TrackpadScrollPhase.cgMomentumPhase(event.momentumPhase) : 0
        let isGestureEnd = TrackpadScrollPhase.isTerminal(scrollPhase: scrollPhase, momentumPhase: momentumPhase)
        let inside = remotePoint(event) != nil
        guard inside || (inTrackpadGesture && isGestureEnd) else { return }

        if scrollPhase == TrackpadScrollPhase.mayBegin
            || scrollPhase == TrackpadScrollPhase.began
            || momentumPhase == TrackpadScrollPhase.momentumBegin
        {
            inTrackpadGesture = true
        } else if isGestureEnd {
            inTrackpadGesture = false
        }

        guard let (dx, dy) = scrollAccumulator.consume(
            dx: event.scrollingDeltaX,
            dy: event.scrollingDeltaY,
            precise: precise,
            scrollPhase: scrollPhase,
            momentumPhase: momentumPhase
        ) else { return }
        var payload = modifiers(event)
        payload["type"] = "mouse_wheel"
        payload["dx"] = dx
        payload["dy"] = dy
        payload["precise"] = precise
        if scrollPhase != 0 { payload["scroll_phase"] = Int(scrollPhase) }
        if momentumPhase != 0 { payload["momentum_phase"] = Int(momentumPhase) }
        if precise { payload["scroll_inverted"] = event.isDirectionInvertedFromDevice }
        sendInput(payload)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        acceptsKeyboardInput && sender.draggingSourceOperationMask.contains(.copy) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard acceptsKeyboardInput, let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] else { return false }
        return onDropFiles?(urls) == true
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
        if event.type == .keyDown, !event.isARepeat {
            if ClipboardPolicy.isPasteAsKeystrokesShortcut(keyCode: event.keyCode, modifiers: event.modifierFlags) {
                releaseKeys()
                onPasteAsKeystrokes?()
                return true
            }
            if ClipboardPolicy.isPasteShortcut(keyCode: event.keyCode, modifiers: event.modifierFlags) {
                if onWillPaste?() == true { return true }
            }
        }
        reconcileModifiers(with: event.modifierFlags, ignoring: event.keyCode)
        var updated = keyboard
        guard let payload = updated.payload(for: event), sendInput(payload) else { return false }
        keyboard = updated
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown,
           !event.modifierFlags.intersection([.command, .control]).isEmpty,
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
        guard visibleRect.contains(local) else { return false }
        if window.styleMask.contains(.fullScreen) {
            // In fullscreen the whole canvas is the remote desktop, including letterbox
            // margins and areas beneath macOS's auto-hidden menu bar strip.
            if !isTopBarVisible { return true }
            if let contentView = window.contentView {
                let hitPoint = contentView.superview?.convert(pointer, from: nil) ?? pointer
                return contentView.hitTest(hitPoint) === self
            }
            return true
        }
        guard RemotePointerMapping.point(local, in: bounds, frameSize: remoteSize, origin: .zero) != nil else { return false }
        let screenPoint = window.convertPoint(toScreen: pointer)
        return NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0) == window.windowNumber
    }

    private func notifySystemShortcutCapture(_ active: Bool) {
        guard systemShortcutsCaptured != active else { return }
        systemShortcutsCaptured = active
        onSystemShortcutCaptureChange?(active)
    }

    private func updateSymbolicHotKeySuppression(active: Bool) {
        let shouldSuppress = active && SystemShortcutCaptureAccess.canSuppressSymbolicHotKeys
        if shouldSuppress {
            if symbolicHotKeyToken == nil {
                symbolicHotKeyToken = PushSymbolicHotKeyMode(
                    OptionBits(kHIHotKeyModeAllDisabledExceptUniversalAccess)
                )
            }
        } else if let token = symbolicHotKeyToken {
            PopSymbolicHotKeyMode(token)
            symbolicHotKeyToken = nil
        }
    }

    private func syncSymbolicHotKeySuppression() {
        guard acceptsKeyboardInput, NSApp.isActive, let window, window.isKeyWindow,
              window.isOnActiveSpace, !(window.firstResponder is NSText),
              window.attachedSheet == nil, NSApp.modalWindow == nil,
              !isHiddenOrHasHiddenAncestor,
              isPointerOverImage(in: window)
        else {
            updateSymbolicHotKeySuppression(active: false)
            return
        }
        updateSymbolicHotKeySuppression(active: true)
    }

    private func startKeyboardTap() {
        guard acceptsKeyboardInput, window?.isKeyWindow == true, NSApp.isActive else {
            updateSymbolicHotKeySuppression(active: false)
            return
        }
        if keyboardTap != nil {
            notifySystemShortcutCapture(true)
            syncSymbolicHotKeySuppression()
            return
        }
        guard SystemShortcutCaptureAccess.canAttemptEventTap else {
            notifySystemShortcutCapture(false)
            updateSymbolicHotKeySuppression(active: false)
            return
        }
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
            keyboardTapSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            notifySystemShortcutCapture(true)
            syncSymbolicHotKeySuppression()
            return
        }
        notifySystemShortcutCapture(SystemShortcutCaptureAccess.canSuppressSymbolicHotKeys)
        syncSymbolicHotKeySuppression()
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
              window.isOnActiveSpace, !(window.firstResponder is NSText), window.attachedSheet == nil,
              NSApp.modalWindow == nil, RunLoop.current.currentMode != .eventTracking,
              !isHiddenOrHasHiddenAncestor, !RemoteKeyboard.isRemoteInjection(event),
              let keyEvent = NSEvent(cgEvent: event),
              keyboard.shouldCapture(keyEvent, pointerOverImage: isPointerOverImage(in: window)) else { return false }
        if window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
        return sendKey(keyEvent)
    }

    private func stopKeyboardTap() {
        updateSymbolicHotKeySuppression(active: false)
        if let source = keyboardTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            keyboardTapSource = nil
        }
        if let keyboardTap {
            CFMachPortInvalidate(keyboardTap)
            self.keyboardTap = nil
        }
        releasePressedButtons()
        releaseKeys()
    }

    override func resignFirstResponder() -> Bool {
        updateSymbolicHotKeySuppression(active: false)
        releasePressedButtons()
        releaseKeys()
        return super.resignFirstResponder()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopKeyboardInput()
        guard let window else { return }
        window.acceptsMouseMovedEvents = true
        metalRenderer?.updateDrawableSize(bounds: bounds, backingScale: window.backingScaleFactor)
        let center = NotificationCenter.default
        keyboardObservers = [
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) {
                [weak self] _ in
                guard let self else { return }
                if self.acceptsKeyboardInput, !(self.window?.firstResponder is NSText) {
                    self.window?.makeFirstResponder(self)
                }
                self.startKeyboardTap()
                self.applyCursorForCurrentPointer()
                self.onFocusChange?(true)
            },
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) {
                [weak self] _ in
                self?.stopKeyboardTap()
                self?.restoreLocalCursor()
                self?.onFocusChange?(false)
            },
            center.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) {
                [weak self] _ in
                guard let self else { return }
                if self.acceptsKeyboardInput, !(self.window?.firstResponder is NSText) {
                    self.window?.makeFirstResponder(self)
                }
                self.startKeyboardTap()
                self.syncSymbolicHotKeySuppression()
            },
            center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) {
                [weak self] _ in
                guard let self else { return }
                if self.acceptsKeyboardInput, !(self.window?.firstResponder is NSText) {
                    self.window?.makeFirstResponder(self)
                }
                self.startKeyboardTap()
                self.syncSymbolicHotKeySuppression()
            },
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: NSApp, queue: .main) {
                [weak self] _ in
                guard let self else { return }
                if self.acceptsKeyboardInput, self.window?.isKeyWindow == true, !(self.window?.firstResponder is NSText) {
                    self.window?.makeFirstResponder(self)
                }
                self.startKeyboardTap()
                self.applyCursorForCurrentPointer()
                if self.window?.isKeyWindow == true {
                    self.onFocusChange?(true)
                }
            },
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main) {
                [weak self] _ in
                self?.stopKeyboardTap()
                self?.restoreLocalCursor()
                self?.onFocusChange?(false)
            },
        ]
        window.makeFirstResponder(self)
        startKeyboardTap()
        onFocusChange?(NSApp.isActive && window.isKeyWindow)
    }

    func stopKeyboardInput() {
        stopKeyboardTap()
        restoreLocalCursor()
        for observer in keyboardObservers { NotificationCenter.default.removeObserver(observer) }
        keyboardObservers.removeAll()
    }

    deinit {
        if let token = symbolicHotKeyToken { PopSymbolicHotKeyMode(token) }
        if let source = keyboardTapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let keyboardTap { CFMachPortInvalidate(keyboardTap) }
        for observer in keyboardObservers { NotificationCenter.default.removeObserver(observer) }
    }

    func clearImage() {
        remoteSize = .zero
        restoreLocalCursor()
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
        let hadImage = remoteSize != .zero
        remoteSize = CGSize(width: frame.width, height: frame.height)
        remoteOrigin = FrameSink.desktopOrigin(for: frame, displays: displays, selectedDisplay: selectedDisplay)
        if !hadImage {
            applyCursorForCurrentPointer()
        }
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

/// Container that guarantees SwiftUI HUD overlays render in AppKit z-order above
/// `RemoteViewNSView`'s `CAMetalLayer` without intercepting clicks outside their own frames.
final class RemoteCanvasContainerView: NSView {
    let remoteView = RemoteViewNSView()
    let leadingOverlayHost: NSHostingView<AnyView>
    let topBarHost: NSHostingView<AnyView>

    override init(frame frameRect: NSRect) {
        self.leadingOverlayHost = NSHostingView(rootView: AnyView(EmptyView()))
        self.topBarHost = NSHostingView(rootView: AnyView(EmptyView()))
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        remoteView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(remoteView)

        for host in [leadingOverlayHost, topBarHost] {
            host.translatesAutoresizingMaskIntoConstraints = false
            host.sizingOptions = [.intrinsicContentSize]
            host.safeAreaRegions = []
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.clear.cgColor
            host.layer?.zPosition = 100
            addSubview(host)
        }

        NSLayoutConstraint.activate([
            remoteView.leadingAnchor.constraint(equalTo: leadingAnchor),
            remoteView.trailingAnchor.constraint(equalTo: trailingAnchor),
            remoteView.topAnchor.constraint(equalTo: topAnchor),
            remoteView.bottomAnchor.constraint(equalTo: bottomAnchor),

            topBarHost.topAnchor.constraint(equalTo: topAnchor),
            topBarHost.centerXAnchor.constraint(equalTo: centerXAnchor),

            leadingOverlayHost.topAnchor.constraint(equalTo: topAnchor),
            leadingOverlayHost.leadingAnchor.constraint(equalTo: leadingAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override var mouseDownCanMoveWindow: Bool { false }

    func updateOverlays(topBar: AnyView, leading: AnyView) {
        topBarHost.rootView = topBar
        leadingOverlayHost.rootView = leading
        topBarHost.invalidateIntrinsicContentSize()
        leadingOverlayHost.invalidateIntrinsicContentSize()
    }
}

/// Hosts the Metal-backed remote desktop view. Frame delivery is pushed directly
/// from `FrameSink` into `RemoteViewNSView`, completely bypassing SwiftUI diffing
/// and `updateNSView` on every frame for 60–120 Hz zero-overhead rendering.
struct RemoteDesktopView<TopBar: View, LeadingOverlay: View>: View {
    let frames: FrameSink
    let cursors: CursorSink
    let displays: [PeerDisplay]
    let selectedDisplay: Int?
    let acceptsKeyboardInput: Bool
    var isTopBarVisible: Bool = false
    var onTopTriggerZoneChange: ((Bool) -> Void)? = nil
    var onCanvasInteraction: (() -> Void)? = nil
    var onFocusChange: ((Bool) -> Void)? = nil
    var onWillPaste: (() -> Bool)? = nil
    var onDropFiles: (([URL]) -> Bool)?
    var onPasteAsKeystrokes: (() -> Void)? = nil
    var onSystemShortcutCaptureChange: ((Bool) -> Void)? = nil
    let onInput: ([String: Any]) -> Bool
    @ViewBuilder let topBar: () -> TopBar
    @ViewBuilder let leadingOverlay: () -> LeadingOverlay

    var body: some View {
        RemoteImageView(
            frames: frames,
            cursors: cursors,
            displays: displays,
            selectedDisplay: selectedDisplay,
            acceptsKeyboardInput: acceptsKeyboardInput,
            isTopBarVisible: isTopBarVisible,
            onTopTriggerZoneChange: onTopTriggerZoneChange,
            onCanvasInteraction: onCanvasInteraction,
            onFocusChange: onFocusChange,
            onWillPaste: onWillPaste,
            onDropFiles: onDropFiles,
            onPasteAsKeystrokes: onPasteAsKeystrokes,
            onSystemShortcutCaptureChange: onSystemShortcutCaptureChange,
            onInput: onInput,
            topBar: AnyView(topBar()),
            leadingOverlay: AnyView(leadingOverlay())
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct RemoteImageView: NSViewRepresentable {
    let frames: FrameSink
    let cursors: CursorSink
    let displays: [PeerDisplay]
    let selectedDisplay: Int?
    let acceptsKeyboardInput: Bool
    let isTopBarVisible: Bool
    let onTopTriggerZoneChange: ((Bool) -> Void)?
    let onCanvasInteraction: (() -> Void)?
    let onFocusChange: ((Bool) -> Void)?
    let onWillPaste: (() -> Bool)?
    let onDropFiles: (([URL]) -> Bool)?
    let onPasteAsKeystrokes: (() -> Void)?
    let onSystemShortcutCaptureChange: ((Bool) -> Void)?
    let onInput: ([String: Any]) -> Bool
    let topBar: AnyView
    let leadingOverlay: AnyView

    func makeNSView(context: Context) -> RemoteCanvasContainerView {
        let container = RemoteCanvasContainerView()
        let view = container.remoteView
        view.onInput = onInput
        view.isTopBarVisible = isTopBarVisible
        view.onTopTriggerZoneChange = onTopTriggerZoneChange
        view.onCanvasInteraction = onCanvasInteraction
        view.onFocusChange = onFocusChange
        view.onWillPaste = onWillPaste
        view.onDropFiles = onDropFiles
        view.onPasteAsKeystrokes = onPasteAsKeystrokes
        view.onSystemShortcutCaptureChange = onSystemShortcutCaptureChange
        view.displays = displays
        view.selectedDisplay = selectedDisplay
        view.acceptsKeyboardInput = acceptsKeyboardInput
        container.updateOverlays(topBar: topBar, leading: leadingOverlay)
        context.coordinator.bind(frames: frames, cursors: cursors, to: view)
        return container
    }

    func updateNSView(_ container: RemoteCanvasContainerView, context: Context) {
        let view = container.remoteView
        view.onInput = onInput
        view.isTopBarVisible = isTopBarVisible
        view.onTopTriggerZoneChange = onTopTriggerZoneChange
        view.onCanvasInteraction = onCanvasInteraction
        view.onFocusChange = onFocusChange
        view.onWillPaste = onWillPaste
        view.onDropFiles = onDropFiles
        view.onPasteAsKeystrokes = onPasteAsKeystrokes
        view.onSystemShortcutCaptureChange = onSystemShortcutCaptureChange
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
        container.updateOverlays(topBar: topBar, leading: leadingOverlay)
        context.coordinator.bind(frames: frames, cursors: cursors, to: view)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func dismantleNSView(_ container: RemoteCanvasContainerView, coordinator: Coordinator) {
        coordinator.unbind()
        let view = container.remoteView
        view.stopKeyboardInput()
        view.onInput = nil
        view.onTopTriggerZoneChange = nil
        view.onCanvasInteraction = nil
        view.onFocusChange = nil
        view.onWillPaste = nil
        view.onDropFiles = nil
        view.onPasteAsKeystrokes = nil
        view.onSystemShortcutCaptureChange = nil
    }

    @MainActor
    final class Coordinator {
        private weak var boundSink: FrameSink?
        private weak var boundCursors: CursorSink?

        func bind(frames: FrameSink, cursors: CursorSink, to view: RemoteViewNSView) {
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
            if boundCursors !== cursors {
                boundCursors?.onDirectCursor = nil
                boundCursors = cursors
                cursors.onDirectCursor = { [weak view] cursor in
                    view?.updateRemoteCursor(cursor)
                }
                view.updateRemoteCursor(cursors.activeCursor)
            }
        }

        func unbind() {
            boundSink?.onDirectFrame = nil
            boundSink = nil
            boundCursors?.onDirectCursor = nil
            boundCursors = nil
        }
    }
}

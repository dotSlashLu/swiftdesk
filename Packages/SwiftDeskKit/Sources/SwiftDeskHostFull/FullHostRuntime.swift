// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

#if os(macOS)
import ApplicationServices
import CoreGraphics
import Foundation
import SwiftDeskCore
import SwiftDeskHostBasic
import SwiftDeskHostCore

/// Full macOS `HostRuntime` providing adaptive Retina virtual displays, window relocation,
/// remote keyboard/mouse injection, cursor shape sync, physical display management, and
/// disconnect screen locking.
///
/// Isolated inside `SwiftDeskHostFull` and compiled ONLY into ScreenSwoop Direct and
/// ScreenSwoop Host (never into ScreenSwoop Store or Mobile).
public final class FullHostRuntime: HostRuntime, @unchecked Sendable {
    public let edition: HostEdition = .full
    public let captureEngine: ScreenCaptureEngine
    public let inputInjector: InputInjector
    public let clipboardBridge: SystemClipboardBridge

    public var frameSource: any HostFrameSource { captureEngine }

    public var onActiveDisplayChanged: (@Sendable (CGDirectDisplayID) -> Void)?

    public init(
        captureEngine: ScreenCaptureEngine = ScreenCaptureEngine(),
        inputInjector: InputInjector = InputInjector(),
        clipboardBridge: SystemClipboardBridge = SystemClipboardBridge()
    ) {
        self.captureEngine = captureEngine
        self.inputInjector = inputInjector
        self.clipboardBridge = clipboardBridge

        self.captureEngine.onActiveDisplayChanged = { [weak self, inputInjector] displayID in
            inputInjector.setActiveDisplay(displayID)
            self?.onActiveDisplayChanged?(displayID)
        }
    }

    public func currentCapabilities() -> HostCapabilities {
        let perms = permissionState()
        let virtualDisplayOK = VirtualDisplayManager.isVirtualDisplayAPIAvailable
        let physicalDisableOK = virtualDisplayOK && VirtualDisplayManager.isPhysicalDisplayDisablingAvailable
        return HostCapabilities(
            edition: .full,
            screenCapture: true,
            systemAudio: true,
            remoteInput: perms.postEvents,
            adaptiveDisplay: virtualDisplayOK,
            hiDPI: virtualDisplayOK,
            displaySwitching: true,
            clipboard: true,
            fileTransfer: true,
            lockScreenOnDisconnect: LockScreenController.isLockScreenAvailable,
            physicalDisplayManagement: physicalDisableOK,
            cursorShapeSync: true
        )
    }

    public func permissionState() -> HostPermissionState {
        HostPermissionState(
            screenRecording: ScreenCaptureEngine.hasScreenRecordingPermission(),
            accessibility: InputInjector.hasAccessibilityPermission(),
            postEvents: InputInjector.hasPostEventPermission(),
            supportsInputPermissions: true
        )
    }

    public func requestPermission(_ kind: HostPermissionKind) -> HostPermissionState {
        switch kind {
        case .screenRecording:
            _ = ScreenCaptureEngine.requestScreenRecordingPermission()
        case .postEvents:
            _ = CGRequestPostEventAccess()
        case .accessibility:
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
        return permissionState()
    }

    public func injectInput(_ event: RemoteInputEvent) {
        inputInjector.inject(event)
    }

    public func applyRemoteClipboard(_ payload: ClipboardPayload) {
        clipboardBridge.applyRemotePayload(payload)
    }

    public func startCursorMonitoring(onShape: @escaping @Sendable (CursorShape) -> Void) -> (@Sendable () -> Void)? {
        let monitor = CursorMonitor()
        monitor.start(onShape: onShape)
        return {
            monitor.stop()
        }
    }

    public func isScreenLocked() -> Bool {
        LockScreenController.isScreenLocked()
    }

    public func handleScreenLockChanged() async {
        await captureEngine.showLockScreenDisplayIfNeeded()
    }

    public func setDeferredResizeHandler(_ handler: (@Sendable (ViewportResizeRequest) -> Void)?) {
        captureEngine.onDeferredResize = handler
    }

    public func lockScreenOnDisconnect() {
        LockScreenController.lockScreen()
    }
}
#endif

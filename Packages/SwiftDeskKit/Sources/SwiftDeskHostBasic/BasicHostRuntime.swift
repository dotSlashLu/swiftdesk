// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

#if os(macOS)
import Foundation
import SwiftDeskCore
import SwiftDeskHostCore

/// App Store / App Sandbox-compatible `HostRuntime` built strictly on Apple public APIs.
///
/// Capabilities:
/// - Real screen sharing over `ScreenCaptureKit` + `VideoToolbox` HEVC + `Network.framework` QUIC / E2EE Relay
/// - Physical display selection (when multiple monitors are attached)
/// - Optional system audio capture (degrades cleanly to video-only if unavailable)
/// - Optional text/image clipboard receive via `NSPasteboard`
/// - Strictly view-only: rejects all remote keyboard/mouse injection and virtual display resize requests
/// - Zero private APIs, zero Accessibility / CGEventTap / SkyLight / login.framework usage
public final class BasicHostRuntime: HostRuntime, @unchecked Sendable {
    public let edition: HostEdition = .basic
    public let captureSource: PublicScreenCaptureSource
    public var frameSource: any HostFrameSource { captureSource }

    private let clipboardBridge: SystemClipboardBridge

    public init(
        captureSource: PublicScreenCaptureSource = PublicScreenCaptureSource(showsCursor: true),
        clipboardBridge: SystemClipboardBridge = SystemClipboardBridge()
    ) {
        self.captureSource = captureSource
        self.clipboardBridge = clipboardBridge
    }

    public func currentCapabilities() -> HostCapabilities {
        HostCapabilities(
            edition: .basic,
            screenCapture: true,
            systemAudio: true,
            remoteInput: false,
            adaptiveDisplay: false,
            hiDPI: false,
            displaySwitching: true,
            clipboard: true,
            fileTransfer: false,
            lockScreenOnDisconnect: false,
            physicalDisplayManagement: false,
            cursorShapeSync: false
        )
    }

    public func permissionState() -> HostPermissionState {
        HostPermissionState(
            screenRecording: PublicScreenCaptureSource.hasScreenRecordingPermission(),
            accessibility: false,
            postEvents: false,
            supportsInputPermissions: false
        )
    }

    public func requestPermission(_ kind: HostPermissionKind) -> HostPermissionState {
        switch kind {
        case .screenRecording:
            _ = PublicScreenCaptureSource.requestScreenRecordingPermission()
        case .accessibility, .postEvents:
            // Basic Host is strictly view-only and does not request Accessibility or input permissions.
            break
        }
        return permissionState()
    }

    public func injectInput(_ event: RemoteInputEvent) {
        // Basic Host never injects input events.
    }

    public func applyRemoteClipboard(_ payload: ClipboardPayload) {
        clipboardBridge.applyRemotePayload(payload)
    }
}
#endif

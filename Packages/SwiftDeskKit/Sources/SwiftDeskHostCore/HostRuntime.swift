// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import Foundation
@_exported import SwiftDeskCore

/// Public summary of a connected remote peer session on the host.
public struct HostSessionSummary: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let clientDeviceID: String
    public let clientName: String
    public let connectedAt: Date
    public let capabilities: HostCapabilities

    public init(
        id: UUID,
        clientDeviceID: String,
        clientName: String,
        connectedAt: Date = Date(),
        capabilities: HostCapabilities
    ) {
        self.id = id
        self.clientDeviceID = clientDeviceID
        self.clientName = clientName
        self.connectedAt = connectedAt
        self.capabilities = capabilities
    }
}

/// Platform/edition runtime abstraction that decouples `SwiftDeskHost` from concrete capture,
/// input injection, virtual display, cursor, and lock-screen implementations.
///
/// - `BasicHostRuntime` (in `SwiftDeskHostBasic`) implements this using only public, App Sandbox-safe APIs.
/// - `FullHostRuntime` (in `SwiftDeskHostFull`) implements this with virtual displays, window relocation,
///   input injection, cursor sync, and lock-screen support.
/// - `FrameSourceHostRuntime` adapts `SyntheticFrameSource` or test doubles for headless testing.
public protocol HostRuntime: AnyObject, Sendable {
    var edition: HostEdition { get }
    var frameSource: any HostFrameSource { get }

    /// Computes live capabilities from build edition + OS availability + current permissions.
    func currentCapabilities() -> HostCapabilities

    /// Returns the current macOS permission state for this host runtime.
    func permissionState() -> HostPermissionState

    /// Requests a specific permission when supported by this runtime, returning updated state.
    func requestPermission(_ kind: HostPermissionKind) -> HostPermissionState

    /// Injects a remote input event when supported and authorized.
    func injectInput(_ event: RemoteInputEvent)

    /// Applies an incoming remote clipboard payload when supported and authorized.
    func applyRemoteClipboard(_ payload: ClipboardPayload)

    /// Starts cursor appearance monitoring for a session if supported; returns a stop closure.
    func startCursorMonitoring(onShape: @escaping @Sendable (CursorShape) -> Void) -> (@Sendable () -> Void)?

    /// Whether the host desktop is currently presenting its lock screen.
    func isScreenLocked() -> Bool

    /// Reacts to a lock/unlock transition (e.g., switching capture back to the physical login display).
    func handleScreenLockChanged() async

    /// Registers a handler invoked when a viewport resize deferred during screen lock becomes eligible.
    func setDeferredResizeHandler(_ handler: (@Sendable (ViewportResizeRequest) -> Void)?)

    /// Locks the host screen after the last authenticated session disconnects, if supported.
    func lockScreenOnDisconnect()
}

public extension HostRuntime {
    func injectInput(_ event: RemoteInputEvent) {}
    func applyRemoteClipboard(_ payload: ClipboardPayload) {}
    func startCursorMonitoring(onShape: @escaping @Sendable (CursorShape) -> Void) -> (@Sendable () -> Void)? { nil }
    func isScreenLocked() -> Bool { false }
    func handleScreenLockChanged() async {}
    func setDeferredResizeHandler(_ handler: (@Sendable (ViewportResizeRequest) -> Void)?) {}
    func lockScreenOnDisconnect() {}
}

/// Lightweight `HostRuntime` adapter around any `HostFrameSource` (used by `SyntheticFrameSource`,
/// unit tests, and backward-compatible `SwiftDeskHostConfiguration(frameSource:)` callers).
public final class FrameSourceHostRuntime: HostRuntime, @unchecked Sendable {
    public let edition: HostEdition
    public let frameSource: any HostFrameSource
    private let baseCapabilities: HostCapabilities
    private let onInputEvent: (@Sendable (RemoteInputEvent) -> Void)?
    private let onClipboard: (@Sendable (ClipboardPayload) -> Void)?

    public init(
        frameSource: any HostFrameSource,
        edition: HostEdition = .synthetic,
        capabilities: HostCapabilities? = nil,
        onInputEvent: (@Sendable (RemoteInputEvent) -> Void)? = nil,
        onClipboard: (@Sendable (ClipboardPayload) -> Void)? = nil
    ) {
        self.frameSource = frameSource
        self.edition = edition
        self.onInputEvent = onInputEvent
        self.onClipboard = onClipboard
        self.baseCapabilities = capabilities ?? HostCapabilities(
            edition: edition,
            screenCapture: true,
            systemAudio: true,
            remoteInput: onInputEvent != nil,
            adaptiveDisplay: true,
            hiDPI: true,
            displaySwitching: true,
            clipboard: onClipboard != nil,
            fileTransfer: true,
            lockScreenOnDisconnect: false,
            physicalDisplayManagement: false,
            cursorShapeSync: false
        )
    }

    public func currentCapabilities() -> HostCapabilities {
        baseCapabilities
    }

    public func permissionState() -> HostPermissionState {
        HostPermissionState(
            screenRecording: true,
            accessibility: baseCapabilities.remoteInput,
            postEvents: baseCapabilities.remoteInput,
            supportsInputPermissions: baseCapabilities.remoteInput
        )
    }

    public func requestPermission(_ kind: HostPermissionKind) -> HostPermissionState {
        permissionState()
    }

    public func injectInput(_ event: RemoteInputEvent) {
        onInputEvent?(event)
    }

    public func applyRemoteClipboard(_ payload: ClipboardPayload) {
        onClipboard?(payload)
    }
}

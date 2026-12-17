// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import Foundation

/// Distinguishes which host implementation backs a `SwiftDeskHost` instance.
public enum HostEdition: String, Codable, Sendable, Equatable {
    /// Full macOS host with adaptive virtual displays, input injection, window relocation, and lock-screen handling.
    case full
    /// Public-API sandbox-compatible macOS host (read-only screen sharing + optional audio/clipboard).
    case basic
    /// Synthetic test / preview frame source.
    case synthetic
}

/// Permission kinds that a macOS host may require or check.
public enum HostPermissionKind: String, Codable, Sendable, Equatable, CaseIterable {
    case screenRecording
    case accessibility
    case postEvents
}

/// Snapshot of macOS TCC permission grants relevant to hosting.
public struct HostPermissionState: Codable, Sendable, Equatable {
    public let screenRecording: Bool
    public let accessibility: Bool
    public let postEvents: Bool
    /// Whether the running host edition even supports requesting/using input & accessibility permissions.
    public let supportsInputPermissions: Bool

    public init(
        screenRecording: Bool,
        accessibility: Bool,
        postEvents: Bool,
        supportsInputPermissions: Bool = true
    ) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.postEvents = postEvents
        self.supportsInputPermissions = supportsInputPermissions
    }

    public var readyForScreenSharing: Bool { screenRecording }
    public var readyForRemoteControl: Bool { supportsInputPermissions && screenRecording && accessibility && postEvents }
}

/// User-configured host policy (independent of build edition, OS support, and TCC permissions).
public struct HostPolicy: Codable, Sendable, Equatable {
    public var allowAudio: Bool
    public var allowInput: Bool
    public var allowAdaptiveDisplay: Bool
    public var allowDisplaySwitching: Bool
    public var allowClipboard: Bool
    public var allowFileTransfer: Bool
    public var lockScreenOnDisconnect: Bool

    public init(
        allowAudio: Bool = true,
        allowInput: Bool = true,
        allowAdaptiveDisplay: Bool = true,
        allowDisplaySwitching: Bool = true,
        allowClipboard: Bool = true,
        allowFileTransfer: Bool = true,
        lockScreenOnDisconnect: Bool = false
    ) {
        self.allowAudio = allowAudio
        self.allowInput = allowInput
        self.allowAdaptiveDisplay = allowAdaptiveDisplay
        self.allowDisplaySwitching = allowDisplaySwitching
        self.allowClipboard = allowClipboard
        self.allowFileTransfer = allowFileTransfer
        self.lockScreenOnDisconnect = lockScreenOnDisconnect
    }
}

/// Concrete capabilities advertised and enforced by a host runtime or negotiated for a remote session.
///
/// The effective session capabilities are computed on the host as the intersection of:
/// 1. Build capabilities (`HostEdition`: basic vs full)
/// 2. Runtime OS/environment availability (e.g. `CGVirtualDisplay` availability, sandbox state)
/// 3. User-granted macOS permissions (`HostPermissionState`)
/// 4. User-configured policy (`HostPolicy`)
/// 5. Client session request (`SessionPreferences`)
public struct HostCapabilities: Codable, Sendable, Equatable {
    public var edition: HostEdition
    public var screenCapture: Bool
    public var systemAudio: Bool
    public var remoteInput: Bool
    public var adaptiveDisplay: Bool
    public var hiDPI: Bool
    public var displaySwitching: Bool
    public var clipboard: Bool
    public var fileTransfer: Bool
    public var lockScreenOnDisconnect: Bool
    public var physicalDisplayManagement: Bool
    public var cursorShapeSync: Bool

    public init(
        edition: HostEdition = .full,
        screenCapture: Bool = true,
        systemAudio: Bool = true,
        remoteInput: Bool = true,
        adaptiveDisplay: Bool = true,
        hiDPI: Bool = true,
        displaySwitching: Bool = true,
        clipboard: Bool = true,
        fileTransfer: Bool = true,
        lockScreenOnDisconnect: Bool = false,
        physicalDisplayManagement: Bool = false,
        cursorShapeSync: Bool = false
    ) {
        self.edition = edition
        self.screenCapture = screenCapture
        self.systemAudio = systemAudio
        self.remoteInput = remoteInput
        self.adaptiveDisplay = adaptiveDisplay
        self.hiDPI = hiDPI
        self.displaySwitching = displaySwitching
        self.clipboard = clipboard
        self.fileTransfer = fileTransfer
        self.lockScreenOnDisconnect = lockScreenOnDisconnect
        self.physicalDisplayManagement = physicalDisplayManagement
        self.cursorShapeSync = cursorShapeSync
    }

    /// Baseline capabilities for the sandbox-safe public-API Basic Host.
    public static let basicDefault = HostCapabilities(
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

    /// Baseline capabilities for the Full Host when all OS APIs and permissions are available.
    public static let fullDefault = HostCapabilities(
        edition: .full,
        screenCapture: true,
        systemAudio: true,
        remoteInput: true,
        adaptiveDisplay: true,
        hiDPI: true,
        displaySwitching: true,
        clipboard: true,
        fileTransfer: true,
        lockScreenOnDisconnect: true,
        physicalDisplayManagement: true,
        cursorShapeSync: true
    )

    /// Applies user policy and client preferences to produce the authoritative server-enforced session capabilities.
    public func negotiated(
        policy: HostPolicy,
        clientRequested: SessionPreferences,
        hasFileHandlers: Bool,
        hasClipboardHandler: Bool
    ) -> HostCapabilities {
        let effectiveAudio = systemAudio && policy.allowAudio && clientRequested.audioEnabled
        let effectiveInput = remoteInput && policy.allowInput
        let effectiveAdaptive = adaptiveDisplay && policy.allowAdaptiveDisplay && clientRequested.adaptiveDisplay
        let effectiveHiDPI = hiDPI && effectiveAdaptive
        let effectiveDisplaySwitching = displaySwitching && policy.allowDisplaySwitching
        let effectiveClipboard = clipboard && policy.allowClipboard && hasClipboardHandler && clientRequested.clipboardEnabled
        let effectiveFiles = fileTransfer && policy.allowFileTransfer && hasFileHandlers && (clientRequested.fileTransferRequested == true)
        let effectiveLock = lockScreenOnDisconnect && policy.lockScreenOnDisconnect
        let effectivePhysicalMgmt = physicalDisplayManagement && effectiveAdaptive

        return HostCapabilities(
            edition: edition,
            screenCapture: screenCapture,
            systemAudio: effectiveAudio,
            remoteInput: effectiveInput,
            adaptiveDisplay: effectiveAdaptive,
            hiDPI: effectiveHiDPI,
            displaySwitching: effectiveDisplaySwitching,
            clipboard: effectiveClipboard,
            fileTransfer: effectiveFiles,
            lockScreenOnDisconnect: effectiveLock,
            physicalDisplayManagement: effectivePhysicalMgmt,
            cursorShapeSync: cursorShapeSync
        )
    }

    /// Reconstructs conservative capabilities when connected to a legacy host that did not send `hostCapabilities`.
    public static func inferredFromLegacy(_ negotiated: SessionPreferences) -> HostCapabilities {
        HostCapabilities(
            edition: .full,
            screenCapture: true,
            systemAudio: negotiated.audioEnabled,
            remoteInput: negotiated.inputAllowed ?? true,
            adaptiveDisplay: negotiated.adaptiveDisplay,
            hiDPI: negotiated.hiDPIAllowed ?? negotiated.adaptiveDisplay,
            displaySwitching: negotiated.displaySwitchingAllowed ?? true,
            clipboard: negotiated.clipboardEnabled,
            fileTransfer: negotiated.fileTransferAccepted == true,
            lockScreenOnDisconnect: false,
            physicalDisplayManagement: negotiated.adaptiveDisplay,
            cursorShapeSync: true
        )
    }
}

// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import Foundation

/// Current wire protocol version for SwiftDesk.
public enum SwiftDeskProtocol {
    public static let version: UInt16 = 1
    public static let alpn: String = "swiftdesk-v1"
    public static let bonjourServiceType: String = "_swiftdesk._udp"
    public static let defaultPort: UInt16 = 24800
    public static let maxControlFrameBytes: Int = 4 * 1024 * 1024
    public static let maxVideoFrameBytes: Int = 16 * 1024 * 1024
    public static let maxAudioFrameBytes: Int = 256 * 1024
}

/// Logical QUIC stream channel identifiers.
/// Each newly opened QUIC stream begins with a 1-byte `StreamKind` tag so
/// control, video, audio, and bulk transfers never block each other.
public enum StreamKind: UInt8, Sendable {
    case control = 1
    case video = 2
    case audio = 3
    case bulk = 4
}

/// Supported video codecs on the wire.
public enum VideoCodecKind: UInt8, Codable, Sendable, Equatable {
    case hevc = 1
    case h264 = 2
}

/// Supported audio codecs on the wire.
public enum AudioCodecKind: UInt8, Codable, Sendable, Equatable {
    case aacELD = 1
    case pcm16 = 2
}

/// Display metadata reported by the macOS host.
public struct DisplayDescriptor: Codable, Sendable, Equatable, Identifiable {
    public let id: UInt32
    public let name: String
    public let width: Int
    public let height: Int
    public let scaleFactor: Double
    public let isVirtual: Bool
    public let isPrimary: Bool
    /// The captured display may differ from the physical main display.
    public let isActive: Bool?
    /// True when the host temporarily disabled this physical display while Fit-to-Window is active.
    public let isDisabled: Bool?
    /// True on the captured physical display while macOS presents its lock screen.
    public let showsLockScreen: Bool?

    public init(
        id: UInt32,
        name: String,
        width: Int,
        height: Int,
        scaleFactor: Double,
        isVirtual: Bool,
        isPrimary: Bool,
        isActive: Bool? = nil,
        isDisabled: Bool? = nil,
        showsLockScreen: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.scaleFactor = scaleFactor
        self.isVirtual = isVirtual
        self.isPrimary = isPrimary
        self.isActive = isActive
        self.isDisabled = isDisabled
        self.showsLockScreen = showsLockScreen
    }
}

/// Negotiated session parameters.
public struct SessionPreferences: Codable, Sendable, Equatable {
    public var preferredCodec: VideoCodecKind
    public var targetFPS: Int
    public var initialBitrateBps: Int
    public var audioEnabled: Bool
    public var clipboardEnabled: Bool
    public var fileTransferRequested: Bool?
    public var fileTransferAccepted: Bool?
    public var inputAllowed: Bool?
    public var adaptiveDisplay: Bool
    public var hiDPIAllowed: Bool?
    public var displaySwitchingAllowed: Bool?
    public var hostCapabilities: HostCapabilities?

    public init(
        preferredCodec: VideoCodecKind = .hevc,
        targetFPS: Int = 60,
        initialBitrateBps: Int = 12_000_000,
        audioEnabled: Bool = true,
        clipboardEnabled: Bool = true,
        adaptiveDisplay: Bool = true,
        hiDPIAllowed: Bool? = nil,
        displaySwitchingAllowed: Bool? = nil,
        hostCapabilities: HostCapabilities? = nil
    ) {
        self.preferredCodec = preferredCodec
        self.targetFPS = targetFPS
        self.initialBitrateBps = initialBitrateBps
        self.audioEnabled = audioEnabled
        self.clipboardEnabled = clipboardEnabled
        self.adaptiveDisplay = adaptiveDisplay
        self.hiDPIAllowed = hiDPIAllowed
        self.displaySwitchingAllowed = displaySwitchingAllowed
        self.hostCapabilities = hostCapabilities
    }
}

/// Viewport resize request from client (Mac window or iPhone/iPad screen).
public struct ViewportResizeRequest: Codable, Sendable, Equatable {
    public let requestID: UInt64
    public let widthPoints: Int
    public let heightPoints: Int
    public let scaleFactor: Double

    public init(requestID: UInt64, widthPoints: Int, heightPoints: Int, scaleFactor: Double) {
        self.requestID = requestID
        self.widthPoints = widthPoints
        self.heightPoints = heightPoints
        self.scaleFactor = scaleFactor
    }
}

/// Host acknowledgment for a viewport resize request.
public struct ViewportResizeAck: Codable, Sendable, Equatable {
    public let requestID: UInt64
    public let accepted: Bool
    public let actualWidth: Int
    public let actualHeight: Int
    public let actualScaleFactor: Double
    public let errorMessage: String?

    public init(
        requestID: UInt64,
        accepted: Bool,
        actualWidth: Int,
        actualHeight: Int,
        actualScaleFactor: Double,
        errorMessage: String? = nil
    ) {
        self.requestID = requestID
        self.accepted = accepted
        self.actualWidth = actualWidth
        self.actualHeight = actualHeight
        self.actualScaleFactor = actualScaleFactor
        self.errorMessage = errorMessage
    }
}

/// Remote pointer / keyboard input event.
public enum RemoteInputEvent: Codable, Sendable, Equatable {
    public enum MouseButton: UInt8, Codable, Sendable {
        case left = 0
        case right = 1
        case middle = 2
    }

    public struct Modifiers: OptionSet, Codable, Sendable, Equatable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }

        public static let shift = Modifiers(rawValue: 1 << 0)
        public static let control = Modifiers(rawValue: 1 << 1)
        public static let option = Modifiers(rawValue: 1 << 2)
        public static let command = Modifiers(rawValue: 1 << 3)
        public static let capsLock = Modifiers(rawValue: 1 << 4)
    }

    /// Normalized pointer position in [0.0, 1.0] across the active display.
    case mouseMove(x: Double, y: Double)
    case mouseDown(button: MouseButton, x: Double, y: Double, clickCount: Int)
    case mouseUp(button: MouseButton, x: Double, y: Double)
    case scroll(deltaX: Double, deltaY: Double, isPrecise: Bool)
    /// macOS virtual key code (kVK_*).
    case keyDown(keyCode: UInt16, modifiers: Modifiers, characters: String?)
    case keyUp(keyCode: UInt16, modifiers: Modifiers)
    case flagsChanged(modifiers: Modifiers)
    case textInput(text: String)
    /// These events are discarded if the host has already unlocked.
    case lockScreenText(text: String)
    case lockScreenKey(keyCode: UInt16, down: Bool, modifiers: Modifiers)
    case lockScreenFlagsChanged(modifiers: Modifiers)
    case focusLoginField

    /// Bind the destination before queueing. An unlock must never retarget a queued keystroke.
    public func targetingLockScreen() -> Self {
        switch self {
        case .keyDown(let code, let modifiers, _):
            return .lockScreenKey(keyCode: code, down: true, modifiers: modifiers)
        case .keyUp(let code, let modifiers):
            return .lockScreenKey(keyCode: code, down: false, modifiers: modifiers)
        case .flagsChanged(let modifiers):
            return .lockScreenFlagsChanged(modifiers: modifiers)
        case .textInput(let text):
            return .lockScreenText(text: text)
        default:
            return self
        }
    }
}

/// Clipboard payload for bidirectional synchronization.
public struct ClipboardPayload: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case plainText
        case pngImage
    }

    public let kind: Kind
    public let data: Data
    public let sequence: UInt64

    public init(kind: Kind, data: Data, sequence: UInt64) {
        self.kind = kind
        self.data = data
        self.sequence = sequence
    }
}

/// Remote cursor shape update so viewers render zero-latency local hardware cursors
/// matching the host's active cursor (Arrow, I-beam, Hand, Resize, Crosshair, etc.).
/// When `rgba` is `nil`, the viewer selects a previously cached cursor by `id`.
public struct CursorShape: Codable, Sendable, Equatable {
    public let id: String
    public let width: Int
    public let height: Int
    public let hotX: Int
    public let hotY: Int
    public let scale: Double
    /// Straight-alpha 8-bit RGBA (`width * height * 4` bytes), or `nil` for cache-hit select.
    public let rgba: Data?

    public init(
        id: String,
        width: Int,
        height: Int,
        hotX: Int,
        hotY: Int,
        scale: Double,
        rgba: Data?
    ) {
        self.id = id
        self.width = width
        self.height = height
        self.hotX = hotX
        self.hotY = hotY
        self.scale = scale
        self.rgba = rgba
    }
}

/// Control-channel messages serialized over the QUIC control stream.
public enum ControlMessage: Codable, Sendable, Equatable {
    // Authentication handshake
    case clientHello(ClientHello)
    case serverChallenge(ServerChallenge)
    case clientAuthResponse(ClientAuthResponse)
    case serverAuthResult(ServerAuthResult)

    // Session lifecycle & configuration
    case displayList([DisplayDescriptor])
    case selectDisplay(displayID: UInt32)
    case viewportResize(ViewportResizeRequest)
    case viewportResizeAck(ViewportResizeAck)
    case requestKeyframe
    case updateBitrate(bps: Int)
    case updateFPS(fps: Int)

    // Interactive events
    case input(RemoteInputEvent)
    case clipboard(ClipboardPayload)
    case cursorShape(CursorShape)

    // Diagnostics & keepalive
    case ping(timestampMicros: UInt64)
    case pong(timestampMicros: UInt64)
    case disconnect(reason: String)
}

// MARK: - Auth Handshake Payloads

public struct ClientHello: Codable, Sendable, Equatable {
    public let protocolVersion: UInt16
    public let clientDeviceID: String
    public let clientPublicKey: Data
    public let clientName: String
    public let clientNonce: Data
    public let preferences: SessionPreferences

    public init(
        protocolVersion: UInt16 = SwiftDeskProtocol.version,
        clientDeviceID: String,
        clientPublicKey: Data,
        clientName: String,
        clientNonce: Data,
        preferences: SessionPreferences
    ) {
        self.protocolVersion = protocolVersion
        self.clientDeviceID = clientDeviceID
        self.clientPublicKey = clientPublicKey
        self.clientName = clientName
        self.clientNonce = clientNonce
        self.preferences = preferences
    }
}

public struct ServerChallenge: Codable, Sendable, Equatable {
    public let protocolVersion: UInt16
    public let hostDeviceID: String
    public let hostPublicKey: Data
    public let hostName: String
    public let hostNonce: Data
    public let passwordSalt: Data
    public let requiresPassword: Bool
    public let hostSignature: Data

    public init(
        protocolVersion: UInt16 = SwiftDeskProtocol.version,
        hostDeviceID: String,
        hostPublicKey: Data,
        hostName: String,
        hostNonce: Data,
        passwordSalt: Data,
        requiresPassword: Bool,
        hostSignature: Data
    ) {
        self.protocolVersion = protocolVersion
        self.hostDeviceID = hostDeviceID
        self.hostPublicKey = hostPublicKey
        self.hostName = hostName
        self.hostNonce = hostNonce
        self.passwordSalt = passwordSalt
        self.requiresPassword = requiresPassword
        self.hostSignature = hostSignature
    }
}

public struct ClientAuthResponse: Codable, Sendable, Equatable {
    public let passwordProof: Data
    public let clientSignature: Data

    public init(passwordProof: Data, clientSignature: Data) {
        self.passwordProof = passwordProof
        self.clientSignature = clientSignature
    }
}

public struct ServerAuthResult: Codable, Sendable, Equatable {
    public let accepted: Bool
    public let errorMessage: String?
    public let displays: [DisplayDescriptor]
    public let negotiated: SessionPreferences
    public let hostCapabilities: HostCapabilities?

    public init(
        accepted: Bool,
        errorMessage: String? = nil,
        displays: [DisplayDescriptor] = [],
        negotiated: SessionPreferences = SessionPreferences(),
        hostCapabilities: HostCapabilities? = nil
    ) {
        self.accepted = accepted
        self.errorMessage = errorMessage
        self.displays = displays
        self.negotiated = negotiated
        self.hostCapabilities = hostCapabilities
    }
}

// MARK: - Media Packet Headers (Compact Binary, Zero JSON Overhead)

/// Compact binary header for encoded video frames over the QUIC video stream.
/// Wire layout (28 bytes big-endian):
/// - [0]      codec (VideoCodecKind rawValue)
/// - [1]      flags (bit 0 = keyframe, bit 1 = hasParameterSets)
/// - [2..4]   width (UInt16)
/// - [4..6]   height (UInt16)
/// - [6..8]   reserved (UInt16, scaleFactor * 100)
/// - [8..16]  frameIndex (UInt64)
/// - [16..24] presentationTimeMicros (UInt64)
/// - [24..28] parameterSetLength (UInt32)
public struct VideoPacket: Sendable, Equatable {
    public static let headerSize = 28

    public let codec: VideoCodecKind
    public let isKeyframe: Bool
    public let width: UInt16
    public let height: UInt16
    public let scaleFactorPercent: UInt16
    public let frameIndex: UInt64
    public let presentationTimeMicros: UInt64
    /// Optional concatenated length-prefixed parameter sets (VPS/SPS/PPS for HEVC, SPS/PPS for H.264).
    public let parameterSets: Data
    /// AVCC / HVCC length-prefixed NAL unit payload.
    public let payload: Data

    public init(
        codec: VideoCodecKind,
        isKeyframe: Bool,
        width: UInt16,
        height: UInt16,
        scaleFactorPercent: UInt16 = 200,
        frameIndex: UInt64,
        presentationTimeMicros: UInt64,
        parameterSets: Data = Data(),
        payload: Data
    ) {
        self.codec = codec
        self.isKeyframe = isKeyframe
        self.width = width
        self.height = height
        self.scaleFactorPercent = scaleFactorPercent
        self.frameIndex = frameIndex
        self.presentationTimeMicros = presentationTimeMicros
        self.parameterSets = parameterSets
        self.payload = payload
    }
}

/// Compact binary header for encoded audio packets over the QUIC audio stream.
/// Wire layout (20 bytes big-endian):
/// - [0]      codec (AudioCodecKind rawValue)
/// - [1]      channels (UInt8)
/// - [2..6]   sampleRate (UInt32)
/// - [6..8]   frameCount (UInt16)
/// - [8..16]  presentationTimeMicros (UInt64)
/// - [16..20] sequence (UInt32)
public struct AudioPacket: Sendable, Equatable {
    public static let headerSize = 20

    public let codec: AudioCodecKind
    public let channels: UInt8
    public let sampleRate: UInt32
    public let frameCount: UInt16
    public let presentationTimeMicros: UInt64
    public let sequence: UInt32
    public let payload: Data

    public init(
        codec: AudioCodecKind,
        channels: UInt8,
        sampleRate: UInt32,
        frameCount: UInt16,
        presentationTimeMicros: UInt64,
        sequence: UInt32,
        payload: Data
    ) {
        self.codec = codec
        self.channels = channels
        self.sampleRate = sampleRate
        self.frameCount = frameCount
        self.presentationTimeMicros = presentationTimeMicros
        self.sequence = sequence
        self.payload = payload
    }
}

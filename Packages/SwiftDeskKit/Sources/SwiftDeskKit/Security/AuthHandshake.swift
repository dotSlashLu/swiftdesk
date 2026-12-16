// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CryptoKit
import Foundation
import Security

public enum AuthHandshakeError: Error, Equatable, LocalizedError {
    case unsupportedProtocolVersion(UInt16)
    case invalidHostIdentity
    case unexpectedHostDeviceID(expected: String, actual: String)
    case invalidClientSignature
    case authenticationRejected(String)
    case invalidNonceLength

    public var errorDescription: String? {
        switch self {
        case .unsupportedProtocolVersion(let v):
            return "Unsupported ScreenSwoop protocol version \(v)."
        case .invalidHostIdentity:
            return "Host cryptographic signature failed verification."
        case .unexpectedHostDeviceID(let expected, let actual):
            return "Host identity mismatch (expected \(expected), got \(actual))."
        case .invalidClientSignature:
            return "Client cryptographic signature failed verification."
        case .authenticationRejected(let reason):
            return reason
        case .invalidNonceLength:
            return "Authentication nonce must be 32 bytes."
        }
    }
}

/// Mutual Ed25519 challenge-response + salted password proof bound to the TLS 1.3 channel fingerprint.
public enum AuthHandshake {
    private static let hostDomain = Data("SwiftDesk-HostAuth-v1".utf8)
    private static let clientDomain = Data("SwiftDesk-ClientAuth-v1".utf8)
    private static let passwordDomain = Data("SwiftDesk-PasswordProof-v1".utf8)

    public static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed with status \(status)")
        return Data(bytes)
    }

    public static func hostTranscript(
        hostNonce: Data,
        clientNonce: Data,
        clientPublicKey: Data,
        channelBinding: Data
    ) -> Data {
        var data = Data()
        data.append(hostDomain)
        data.append(hostNonce)
        data.append(clientNonce)
        data.append(clientPublicKey)
        data.append(channelBinding)
        return data
    }

    public static func clientTranscript(
        hostNonce: Data,
        clientNonce: Data,
        hostPublicKey: Data,
        channelBinding: Data
    ) -> Data {
        var data = Data()
        data.append(clientDomain)
        data.append(hostNonce)
        data.append(clientNonce)
        data.append(hostPublicKey)
        data.append(channelBinding)
        return data
    }

    /// Computes a nonce- and channel-bound HMAC proof of the password without transmitting the password.
    public static func computePasswordProof(
        password: String,
        salt: Data,
        hostNonce: Data,
        clientNonce: Data,
        hostPublicKey: Data,
        channelBinding: Data
    ) -> Data {
        var keyMaterial = Data()
        keyMaterial.append(passwordDomain)
        keyMaterial.append(Data(password.utf8))
        keyMaterial.append(salt)
        let derivedKey = SymmetricKey(data: SHA256.hash(data: keyMaterial))

        var message = Data()
        message.append(hostNonce)
        message.append(clientNonce)
        message.append(hostPublicKey)
        message.append(channelBinding)

        let mac = HMAC<SHA256>.authenticationCode(for: message, using: derivedKey)
        return Data(mac)
    }

    /// Constant-time comparison to avoid timing side channels.
    public static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= (a ^ b)
        }
        return diff == 0
    }

    // MARK: - Host Helpers

    public static func makeServerChallenge(
        hostIdentity: DeviceIdentity,
        hostName: String,
        clientHello: ClientHello,
        requiresPassword: Bool,
        channelBinding: Data
    ) throws -> ServerChallenge {
        guard clientHello.protocolVersion == SwiftDeskProtocol.version else {
            throw AuthHandshakeError.unsupportedProtocolVersion(clientHello.protocolVersion)
        }
        guard clientHello.clientNonce.count == 32 else {
            throw AuthHandshakeError.invalidNonceLength
        }
        let hostNonce = randomBytes(32)
        let salt = randomBytes(16)
        let transcript = hostTranscript(
            hostNonce: hostNonce,
            clientNonce: clientHello.clientNonce,
            clientPublicKey: clientHello.clientPublicKey,
            channelBinding: channelBinding
        )
        let signature = try hostIdentity.sign(transcript)
        return ServerChallenge(
            protocolVersion: SwiftDeskProtocol.version,
            hostDeviceID: hostIdentity.deviceID,
            hostPublicKey: hostIdentity.publicKeyData,
            hostName: hostName,
            hostNonce: hostNonce,
            passwordSalt: salt,
            requiresPassword: requiresPassword,
            hostSignature: signature
        )
    }

    public static func verifyClientResponse(
        _ response: ClientAuthResponse,
        clientHello: ClientHello,
        challenge: ServerChallenge,
        expectedPassword: String?,
        trustedClientPublicKeys: Set<Data>,
        channelBinding: Data
    ) throws {
        let transcript = clientTranscript(
            hostNonce: challenge.hostNonce,
            clientNonce: clientHello.clientNonce,
            hostPublicKey: challenge.hostPublicKey,
            channelBinding: channelBinding
        )
        guard DeviceIdentity.verify(
            signature: response.clientSignature,
            for: transcript,
            publicKeyData: clientHello.clientPublicKey
        ) else {
            throw AuthHandshakeError.invalidClientSignature
        }

        // Trusted peer key bypasses password prompt when explicitly pre-authorized.
        if trustedClientPublicKeys.contains(clientHello.clientPublicKey) {
            return
        }

        if challenge.requiresPassword {
            guard let expectedPassword, !expectedPassword.isEmpty else {
                throw AuthHandshakeError.authenticationRejected("Host password is not configured.")
            }
            let expectedProof = computePasswordProof(
                password: expectedPassword,
                salt: challenge.passwordSalt,
                hostNonce: challenge.hostNonce,
                clientNonce: clientHello.clientNonce,
                hostPublicKey: challenge.hostPublicKey,
                channelBinding: channelBinding
            )
            guard constantTimeEqual(response.passwordProof, expectedProof) else {
                throw AuthHandshakeError.authenticationRejected("Incorrect connection password.")
            }
        }
    }

    // MARK: - Client Helpers

    public static func verifyChallengeAndRespond(
        challenge: ServerChallenge,
        clientIdentity: DeviceIdentity,
        clientNonce: Data,
        expectedHostDeviceID: String?,
        password: String,
        channelBinding: Data
    ) throws -> ClientAuthResponse {
        guard challenge.protocolVersion == SwiftDeskProtocol.version else {
            throw AuthHandshakeError.unsupportedProtocolVersion(challenge.protocolVersion)
        }
        guard challenge.hostNonce.count == 32 else {
            throw AuthHandshakeError.invalidNonceLength
        }
        let derivedHostID = DeviceIdentity.deriveDeviceID(from: challenge.hostPublicKey)
        guard derivedHostID == challenge.hostDeviceID else {
            throw AuthHandshakeError.invalidHostIdentity
        }
        if let expectedHostDeviceID, !expectedHostDeviceID.isEmpty, expectedHostDeviceID != derivedHostID {
            throw AuthHandshakeError.unexpectedHostDeviceID(
                expected: expectedHostDeviceID,
                actual: derivedHostID
            )
        }
        let hostTranscript = hostTranscript(
            hostNonce: challenge.hostNonce,
            clientNonce: clientNonce,
            clientPublicKey: clientIdentity.publicKeyData,
            channelBinding: channelBinding
        )
        guard DeviceIdentity.verify(
            signature: challenge.hostSignature,
            for: hostTranscript,
            publicKeyData: challenge.hostPublicKey
        ) else {
            throw AuthHandshakeError.invalidHostIdentity
        }

        let clientTranscript = clientTranscript(
            hostNonce: challenge.hostNonce,
            clientNonce: clientNonce,
            hostPublicKey: challenge.hostPublicKey,
            channelBinding: channelBinding
        )
        let signature = try clientIdentity.sign(clientTranscript)
        let proof = computePasswordProof(
            password: password,
            salt: challenge.passwordSalt,
            hostNonce: challenge.hostNonce,
            clientNonce: clientNonce,
            hostPublicKey: challenge.hostPublicKey,
            channelBinding: channelBinding
        )
        return ClientAuthResponse(passwordProof: proof, clientSignature: signature)
    }
}

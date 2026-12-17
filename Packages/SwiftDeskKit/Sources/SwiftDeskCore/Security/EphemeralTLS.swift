// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CryptoKit
import Foundation
import Security

public enum EphemeralTLSError: Error, LocalizedError {
    case keyGenerationFailed(String)
    case certificateCreationFailed
    case identityImportFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .keyGenerationFailed(let detail):
            return "Failed to generate ephemeral TLS key: \(detail)"
        case .certificateCreationFailed:
            return "Failed to assemble self-signed X.509 certificate."
        case .identityImportFailed(let status):
            return "Failed to build SecIdentity for QUIC TLS (OSStatus \(status))."
        }
    }
}

/// Generates an ephemeral P-256 self-signed X.509 certificate and `SecIdentity` in pure Swift
/// (zero OpenSSL dependency) so `NWProtocolQUIC` can run TLS 1.3 out of the box on macOS and iOS.
///
/// Trust is NOT delegated to WebPKI; instead, `certificateSHA256` is cryptographically bound into
/// `AuthHandshake` and signed by the host's persistent Ed25519 `DeviceIdentity`.
public final class EphemeralTLSIdentity: @unchecked Sendable {
    public let secIdentity: SecIdentity
    public let certificateDER: Data
    public let certificateSHA256: Data

    private init(secIdentity: SecIdentity, certificateDER: Data) {
        self.secIdentity = secIdentity
        self.certificateDER = certificateDER
        self.certificateSHA256 = Data(SHA256.hash(data: certificateDER))
    }

    public static func generate(commonName: String = "ScreenSwoop Host") throws -> EphemeralTLSIdentity {
        let p256Key = P256.Signing.PrivateKey()
        let certDER = try Self.makeSelfSignedCertificateDER(
            privateKey: p256Key,
            commonName: commonName
        )
        guard let cert = SecCertificateCreateWithData(nil, certDER as CFData) else {
            throw EphemeralTLSError.certificateCreationFailed
        }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 256
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(p256Key.x963Representation as CFData, attributes as CFDictionary, &error) else {
            throw EphemeralTLSError.keyGenerationFailed(error?.takeRetainedValue().localizedDescription ?? "P-256")
        }
        guard let identity = SecIdentityCreate(nil, cert, key) else {
            throw EphemeralTLSError.identityImportFailed(errSecInvalidKeyRef)
        }
        return EphemeralTLSIdentity(secIdentity: identity, certificateDER: certDER)
    }

    // MARK: - Minimal ASN.1 DER X.509 v3 Self-Signed Certificate Builder

    private static func makeSelfSignedCertificateDER(
        privateKey: P256.Signing.PrivateKey,
        commonName: String
    ) throws -> Data {
        // Serial number (positive 8-byte random integer)
        var serialBytes = AuthHandshake.randomBytes(8)
        serialBytes[0] &= 0x7F
        serialBytes[0] |= 0x01
        let serial = derInteger(serialBytes)

        // AlgorithmIdentifier: ecdsa-with-SHA256 (1.2.840.10045.4.3.2)
        let sigAlg = derSequence(derOID([1, 2, 840, 10045, 4, 3, 2]))

        // Name: CN=<commonName>
        let cnAttr = derSequence(
            derOID([2, 5, 4, 3]) + derUTF8String(commonName)
        )
        let name = derSequence(derSet(cnAttr))

        // Validity: now - 5 minutes ... now + 365 days
        let now = Date()
        let notBefore = derUTCTime(now.addingTimeInterval(-300))
        let notAfter = derUTCTime(now.addingTimeInterval(365 * 24 * 3600))
        let validity = derSequence(notBefore + notAfter)

        // SubjectPublicKeyInfo: id-ecPublicKey (1.2.840.10045.2.1), prime256v1 (1.2.840.10045.3.1.7)
        let spkiAlg = derSequence(
            derOID([1, 2, 840, 10045, 2, 1]) + derOID([1, 2, 840, 10045, 3, 1, 7])
        )
        var uncompressedPubKey = Data([0x04])
        uncompressedPubKey.append(privateKey.publicKey.rawRepresentation)
        let spki = derSequence(spkiAlg + derBitString(uncompressedPubKey))

        // Extensions: BasicConstraints (CA:FALSE) + ExtendedKeyUsage (serverAuth) + SubjectAltName (localhost)
        let san = derSequence(
            derOID([2, 5, 29, 17]) +
            derOctetString(derSequence(derContextPrimitive(tag: 2, Data("localhost".utf8))))
        )
        let eku = derSequence(
            derOID([2, 5, 29, 37]) +
            derOctetString(derSequence(derOID([1, 3, 6, 1, 5, 5, 7, 3, 1])))
        )
        let extensions = derContextConstructed(tag: 3, derSequence(san + eku))

        // TBSCertificate
        let version = derContextConstructed(tag: 0, derInteger(Data([0x02]))) // v3
        let tbs = derSequence(
            version + serial + sigAlg + name + validity + name + spki + extensions
        )

        // Sign TBSCertificate with P-256 ECDSA-SHA256
        let signature = try privateKey.signature(for: tbs).derRepresentation
        return derSequence(tbs + sigAlg + derBitString(signature))
    }

    // MARK: - ASN.1 DER Primitives

    private static func derLength(_ length: Int) -> Data {
        if length < 0x80 {
            return Data([UInt8(length)])
        }
        var bytes: [UInt8] = []
        var remaining = length
        while remaining > 0 {
            bytes.insert(UInt8(remaining & 0xFF), at: 0)
            remaining >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    private static func derTLV(_ tag: UInt8, _ value: Data) -> Data {
        var out = Data([tag])
        out.append(derLength(value.count))
        out.append(value)
        return out
    }

    private static func derSequence(_ content: Data) -> Data { derTLV(0x30, content) }
    private static func derSet(_ content: Data) -> Data { derTLV(0x31, content) }
    private static func derOctetString(_ content: Data) -> Data { derTLV(0x04, content) }
    private static func derUTF8String(_ string: String) -> Data { derTLV(0x0C, Data(string.utf8)) }
    private static func derContextConstructed(tag: UInt8, _ content: Data) -> Data { derTLV(0xA0 | tag, content) }
    private static func derContextPrimitive(tag: UInt8, _ content: Data) -> Data { derTLV(0x80 | tag, content) }

    private static func derInteger(_ raw: Data) -> Data {
        var bytes = raw
        if let first = bytes.first, first & 0x80 != 0 {
            bytes.insert(0x00, at: 0)
        }
        return derTLV(0x02, bytes)
    }

    private static func derBitString(_ raw: Data) -> Data {
        var content = Data([0x00]) // 0 unused bits
        content.append(raw)
        return derTLV(0x03, content)
    }

    private static func derOID(_ components: [UInt64]) -> Data {
        precondition(components.count >= 2)
        var bytes: [UInt8] = [UInt8(components[0] * 40 + components[1])]
        for component in components.dropFirst(2) {
            if component < 128 {
                bytes.append(UInt8(component))
            } else {
                var encoded: [UInt8] = [UInt8(component & 0x7F)]
                var val = component >> 7
                while val > 0 {
                    encoded.insert(UInt8((val & 0x7F) | 0x80), at: 0)
                    val >>= 7
                }
                bytes.append(contentsOf: encoded)
            }
        }
        return derTLV(0x06, Data(bytes))
    }

    private static func derUTCTime(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        return derTLV(0x17, Data(formatter.string(from: date).utf8))
    }
}

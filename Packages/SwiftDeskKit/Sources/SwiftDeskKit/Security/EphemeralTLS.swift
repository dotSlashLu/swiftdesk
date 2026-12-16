// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CryptoKit
#if os(macOS)
import Darwin
#endif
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
    #if os(macOS)
    private let tempKeychain: SecKeychain?
    private let tempKeychainURL: URL?
    #endif

    #if os(macOS)
    private init(
        secIdentity: SecIdentity,
        certificateDER: Data,
        certificateSHA256: Data,
        tempKeychain: SecKeychain?,
        tempKeychainURL: URL?
    ) {
        self.secIdentity = secIdentity
        self.certificateDER = certificateDER
        self.certificateSHA256 = certificateSHA256
        self.tempKeychain = tempKeychain
        self.tempKeychainURL = tempKeychainURL
    }

    deinit {
        if let kc = tempKeychain {
            SecKeychainDelete(kc)
        }
        if let url = tempKeychainURL {
            try? FileManager.default.removeItem(at: url)
        }
    }
    #else
    private init(
        secIdentity: SecIdentity,
        certificateDER: Data,
        certificateSHA256: Data
    ) {
        self.secIdentity = secIdentity
        self.certificateDER = certificateDER
        self.certificateSHA256 = certificateSHA256
    }
    #endif

    public static func generate(commonName: String = "ScreenSwoop Host") throws -> EphemeralTLSIdentity {
        let p256Key = P256.Signing.PrivateKey()
        let certDER = try Self.makeSelfSignedCertificateDER(
            privateKey: p256Key,
            commonName: commonName
        )
        let fingerprint = Data(SHA256.hash(data: certDER))
        #if os(macOS)
        let (secIdentity, kc, url) = try Self.makeSecIdentityMacOS(
            privateKey: p256Key,
            certificateDER: certDER
        )
        return EphemeralTLSIdentity(
            secIdentity: secIdentity,
            certificateDER: certDER,
            certificateSHA256: fingerprint,
            tempKeychain: kc,
            tempKeychainURL: url
        )
        #else
        let secIdentity = try Self.makeSecIdentityiOS(
            privateKey: p256Key,
            certificateDER: certDER
        )
        return EphemeralTLSIdentity(
            secIdentity: secIdentity,
            certificateDER: certDER,
            certificateSHA256: fingerprint
        )
        #endif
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

    // MARK: - SecIdentity Construction (macOS & iOS compatible)

    #if os(macOS)
    private typealias SecIdentityCreateFn = @convention(c) (CFAllocator?, SecCertificate, SecKey) -> Unmanaged<SecIdentity>?

    private static let secIdentityCreateFn: SecIdentityCreateFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
              let sym = dlsym(handle, "SecIdentityCreate") else {
            return nil
        }
        return unsafeBitCast(sym, to: SecIdentityCreateFn.self)
    }()

    /// Creates a pure in-memory `SecIdentity` on macOS (zero file-based keychain), so the QUIC
    /// server TLS identity NEVER locks after 5 minutes, on display sleep, or on macOS lock screen.
    private static func makeSecIdentityMacOS(
        privateKey: P256.Signing.PrivateKey,
        certificateDER: Data
    ) throws -> (SecIdentity, SecKeychain?, URL?) {
        guard let secCert = SecCertificateCreateWithData(nil, certificateDER as CFData) else {
            throw EphemeralTLSError.certificateCreationFailed
        }

        // Primary path: pure in-memory P-256 SecKey (X9.63: 0x04 || X || Y || d) + SecIdentityCreate.
        if let createIdentity = secIdentityCreateFn {
            var x963 = Data(capacity: 1 + 64 + 32)
            x963.append(0x04)
            x963.append(privateKey.publicKey.rawRepresentation)
            x963.append(privateKey.rawRepresentation)
            let attrs: [String: Any] = [
                kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
                kSecAttrKeySizeInBits as String: 256,
            ]
            var cfError: Unmanaged<CFError>?
            if let secKey = SecKeyCreateWithData(x963 as CFData, attrs as CFDictionary, &cfError),
               let identity = createIdentity(kCFAllocatorDefault, secCert, secKey)?.takeRetainedValue() {
                return (identity, nil, nil)
            }
        }

        // Fallback path if in-memory SecIdentityCreate is unavailable.
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftdesk-ephemeral-\(UUID().uuidString).keychain-db")
        let passphrase = UUID().uuidString

        var tempKeychain: SecKeychain?
        let createStatus = SecKeychainCreate(
            tempURL.path,
            UInt32(passphrase.utf8.count),
            passphrase,
            false,
            nil,
            &tempKeychain
        )
        guard createStatus == errSecSuccess, let kc = tempKeychain else {
            try? FileManager.default.removeItem(at: tempURL)
            throw EphemeralTLSError.identityImportFailed(createStatus)
        }
        _ = SecKeychainUnlock(kc, UInt32(passphrase.utf8.count), passphrase, true)
        var settings = SecKeychainSettings(
            version: UInt32(SEC_KEYCHAIN_SETTINGS_VERS1),
            lockOnSleep: false,
            useLockInterval: false,
            lockInterval: UInt32.max
        )
        _ = SecKeychainSetSettings(kc, &settings)

        // Build RFC 5915 SEC1 ECPrivateKey DER for Apple SecItemImport:
        // SEQUENCE { version(1), OCTET STRING(d), [0] OID(prime256v1), [1] BIT STRING(0x04||X||Y) }
        var uncompressedPub = Data([0x04])
        uncompressedPub.append(privateKey.publicKey.rawRepresentation)
        let sec1KeyDER = derSequence(
            derInteger(Data([0x01])) +
            derOctetString(privateKey.rawRepresentation) +
            derContextConstructed(tag: 0, derOID([1, 2, 840, 10045, 3, 1, 7])) +
            derContextConstructed(tag: 1, derBitString(uncompressedPub))
        )
        var inputFormat: SecExternalFormat = .formatOpenSSL
        var itemType: SecExternalItemType = .itemTypePrivateKey
        var keyParams = SecItemImportExportKeyParameters()
        keyParams.version = UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION)
        keyParams.flags = .noAccessControl
        var importedKeys: CFArray?
        let keyStatus = SecItemImport(
            sec1KeyDER as CFData,
            nil,
            &inputFormat,
            &itemType,
            [],
            &keyParams,
            kc,
            &importedKeys
        )
        guard keyStatus == errSecSuccess else {
            SecKeychainDelete(kc)
            try? FileManager.default.removeItem(at: tempURL)
            throw EphemeralTLSError.identityImportFailed(keyStatus)
        }

        // Import X.509 DER certificate into the same ephemeral keychain.
        var certFormat: SecExternalFormat = .formatX509Cert
        var certType: SecExternalItemType = .itemTypeCertificate
        var importedCerts: CFArray?
        let certStatus = SecItemImport(
            certificateDER as CFData,
            nil,
            &certFormat,
            &certType,
            [],
            nil,
            kc,
            &importedCerts
        )
        guard certStatus == errSecSuccess else {
            SecKeychainDelete(kc)
            try? FileManager.default.removeItem(at: tempURL)
            throw EphemeralTLSError.identityImportFailed(certStatus)
        }

        var identity: SecIdentity?
        let idStatus = SecIdentityCreateWithCertificate(kc, secCert, &identity)
        guard idStatus == errSecSuccess, let identity else {
            SecKeychainDelete(kc)
            try? FileManager.default.removeItem(at: tempURL)
            throw EphemeralTLSError.identityImportFailed(idStatus)
        }
        return (identity, kc, tempURL)
    }
    #else
    private static func makeSecIdentityiOS(
        privateKey: P256.Signing.PrivateKey,
        certificateDER: Data
    ) throws -> SecIdentity {
        guard let secCert = SecCertificateCreateWithData(nil, certificateDER as CFData) else {
            throw EphemeralTLSError.certificateCreationFailed
        }
        let tag = Data("com.swiftdesk.ephemeral.\(UUID().uuidString)".utf8)
        let addCert: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: secCert,
            kSecAttrLabel as String: String(decoding: tag, as: UTF8.self),
            kSecUseDataProtectionKeychain as String: true
        ]
        _ = SecItemAdd(addCert as CFDictionary, nil)
        var result: CFTypeRef?
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecReturnRef as String: true,
            kSecUseDataProtectionKeychain as String: true
        ]
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let identity = result as! SecIdentity? else {
            throw EphemeralTLSError.identityImportFailed(status)
        }
        return identity
    }
    #endif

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

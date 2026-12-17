// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CryptoKit
import Foundation

/// Cryptographic Ed25519 identity for a SwiftDesk host or client device.
public struct DeviceIdentity: Sendable {
    public let signingKey: Curve25519.Signing.PrivateKey
    public let publicKeyData: Data
    public let deviceID: String

    public init(signingKey: Curve25519.Signing.PrivateKey = Curve25519.Signing.PrivateKey()) {
        self.signingKey = signingKey
        let pub = signingKey.publicKey.rawRepresentation
        self.publicKeyData = pub
        self.deviceID = Self.deriveDeviceID(from: pub)
    }

    public init(rawPrivateKey: Data) throws {
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: rawPrivateKey)
        self.init(signingKey: key)
    }

    public var rawPrivateKey: Data {
        signingKey.rawRepresentation
    }

    public func sign(_ data: Data) throws -> Data {
        try signingKey.signature(for: data)
    }

    public static func verify(signature: Data, for data: Data, publicKeyData: Data) -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData) else {
            return false
        }
        return key.isValidSignature(signature, for: data)
    }

    /// Derives a compact, human-readable 16-character device identifier from the Ed25519 public key.
    public static func deriveDeviceID(from publicKeyData: Data) -> String {
        let digest = SHA256.hash(data: publicKeyData)
        let bytes = Array(digest.prefix(8))
        let hex = bytes.map { String(format: "%02X", $0) }.joined()
        // Format as XXXX-XXXX-XXXX-XXXX for readability.
        var formatted = ""
        for (idx, ch) in hex.enumerated() {
            if idx > 0 && idx % 4 == 0 {
                formatted.append("-")
            }
            formatted.append(ch)
        }
        return formatted
    }

    /// Loads an existing identity from disk or generates and persists a new one with 0600 permissions.
    public static func loadOrCreate(at url: URL) throws -> DeviceIdentity {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            let raw = try Data(contentsOf: url)
            return try DeviceIdentity(rawPrivateKey: raw)
        }
        let identity = DeviceIdentity()
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try identity.rawPrivateKey.write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return identity
    }
}

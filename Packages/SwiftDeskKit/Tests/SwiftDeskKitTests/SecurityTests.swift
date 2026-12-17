// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import Foundation
import XCTest
@testable import SwiftDeskCore
@testable import SwiftDeskKit

final class SecurityTests: XCTestCase {
    func testDeviceIdentityPersistenceAndDerivation() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftdesk-id-test-\(UUID().uuidString)/identity.key")
        defer { try? FileManager.default.removeItem(at: tempURL.deletingLastPathComponent()) }

        let created = try DeviceIdentity.loadOrCreate(at: tempURL)
        let loaded = try DeviceIdentity.loadOrCreate(at: tempURL)

        XCTAssertEqual(created.deviceID, loaded.deviceID)
        XCTAssertEqual(created.publicKeyData, loaded.publicKeyData)
        XCTAssertEqual(created.deviceID.count, 19) // XXXX-XXXX-XXXX-XXXX

        let msg = Data("swiftdesk-signature-check".utf8)
        let sig = try created.sign(msg)
        XCTAssertTrue(DeviceIdentity.verify(signature: sig, for: msg, publicKeyData: loaded.publicKeyData))
        XCTAssertFalse(DeviceIdentity.verify(signature: sig, for: Data("tampered".utf8), publicKeyData: loaded.publicKeyData))
    }

    func testMutualAuthHandshakeSuccessAndMitmRejection() throws {
        let hostID = DeviceIdentity()
        let clientID = DeviceIdentity()
        let channelBinding = AuthHandshake.randomBytes(32)
        let clientNonce = AuthHandshake.randomBytes(32)

        let hello = ClientHello(
            clientDeviceID: clientID.deviceID,
            clientPublicKey: clientID.publicKeyData,
            clientName: "Test iPad",
            clientNonce: clientNonce,
            preferences: SessionPreferences()
        )

        let challenge = try AuthHandshake.makeServerChallenge(
            hostIdentity: hostID,
            hostName: "Studio Mac",
            clientHello: hello,
            requiresPassword: true,
            channelBinding: channelBinding
        )

        // Valid handshake
        let response = try AuthHandshake.verifyChallengeAndRespond(
            challenge: challenge,
            clientIdentity: clientID,
            clientNonce: clientNonce,
            expectedHostDeviceID: hostID.deviceID,
            password: "correct-horse-battery-staple",
            channelBinding: channelBinding
        )

        XCTAssertNoThrow(
            try AuthHandshake.verifyClientResponse(
                response,
                clientHello: hello,
                challenge: challenge,
                expectedPassword: "correct-horse-battery-staple",
                trustedClientPublicKeys: [],
                channelBinding: channelBinding
            )
        )

        // Wrong password must fail
        XCTAssertThrowsError(
            try AuthHandshake.verifyClientResponse(
                response,
                clientHello: hello,
                challenge: challenge,
                expectedPassword: "wrong-password",
                trustedClientPublicKeys: [],
                channelBinding: channelBinding
            )
        )

        // Different TLS channel binding (MITM cert swap) must fail client verification
        let mitmBinding = AuthHandshake.randomBytes(32)
        XCTAssertThrowsError(
            try AuthHandshake.verifyChallengeAndRespond(
                challenge: challenge,
                clientIdentity: clientID,
                clientNonce: clientNonce,
                expectedHostDeviceID: hostID.deviceID,
                password: "correct-horse-battery-staple",
                channelBinding: mitmBinding
            )
        ) { error in
            XCTAssertEqual(error as? AuthHandshakeError, .invalidHostIdentity)
        }
    }

    func testEphemeralTLSIdentityGeneration() throws {
        let tls = try EphemeralTLSIdentity.generate(commonName: "SwiftDesk Test")
        XCTAssertEqual(tls.certificateSHA256.count, 32)
        XCTAssertGreaterThan(tls.certificateDER.count, 200)
    }
}

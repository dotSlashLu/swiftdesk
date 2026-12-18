// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

#if os(macOS)
import Darwin
import Foundation
import SwiftDeskCore
import XCTest
@testable import SwiftDeskHostIntegration

final class LocalHostControlTests: XCTestCase {
    @MainActor
    func testControlReturnsHandlerDecisionAndRequiresBothPeers() async throws {
        let path = "/tmp/swiftdesk-control-\(UUID())"
        let pid = getpid()
        var handled: [HostControlCommand] = []
        let server = try XCTUnwrap(LocalHostControlServer(path: path, authorize: { StatusSocket.peerPID($0) == pid }) { command in
            handled.append(command)
            return command == .setIncoming(true)
        })
        defer { server.stop() }

        let accepted = await Task.detached {
            LocalHostControlClient.exchange(.setIncoming(true), path: path, pid: pid) { _ in true }
        }.value
        let rejected = await Task.detached {
            LocalHostControlClient.exchange(.disconnectAll, path: path, pid: pid) { _ in true }
        }.value
        let wrongPID = await Task.detached {
            LocalHostControlClient.exchange(.quit, path: path, pid: pid + 1) { _ in true }
        }.value
        let clientRejectedPeer = await Task.detached {
            LocalHostControlClient.exchange(.quit, path: path, pid: pid) { _ in false }
        }.value

        XCTAssertTrue(accepted)
        XCTAssertFalse(rejected)
        XCTAssertFalse(wrongPID)
        XCTAssertFalse(clientRejectedPeer)
        XCTAssertEqual(handled, [.setIncoming(true), .disconnectAll])

        server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        let afterStop = await Task.detached {
            LocalHostControlClient.exchange(.quit, path: path, pid: pid) { _ in true }
        }.value
        XCTAssertFalse(afterStop)
    }

    @MainActor
    func testControlRejectsOversizedPayloadAndTimesOutIncompleteRequest() async throws {
        let path = "/tmp/swiftdesk-control-\(UUID())"
        var handled = false
        let server = try XCTUnwrap(LocalHostControlServer(path: path, authorize: { _ in true }) { _ in
            handled = true
            return true
        })
        defer { server.stop() }

        let result = await Task.detached {
            // An otherwise valid frame followed by padding exceeds the byte limit.
            let expiry = (DispatchTime.now() + .seconds(1)).uptimeNanoseconds
            let json = "{\"version\":1,\"expiresAt\":\(expiry),\"operation\":{\"command\":{\"_0\":{\"quit\":{}}}}}"
            let oversized = Data((json + String(repeating: " ", count: 1024)).utf8)
            guard let fd = StatusSocket.open(path, server: false) else { return false }
            defer { close(fd) }
            let written = oversized.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
            guard written == oversized.count, shutdown(fd, SHUT_WR) == 0, Self.didClose(fd) else { return false }

            guard let stalled = StatusSocket.open(path, server: false) else { return false }
            defer { close(stalled) }
            return Self.didClose(stalled)
        }.value
        XCTAssertTrue(result)
        XCTAssertFalse(handled)
    }

    @MainActor
    func testControlRejectsUnverifiedClient() async throws {
        let path = "/tmp/swiftdesk-control-\(UUID())"
        var handled = false
        let server = try XCTUnwrap(LocalHostControlServer(path: path, authorize: { _ in false }) { _ in
            handled = true
            return true
        })
        defer { server.stop() }
        let accepted = await Task.detached {
            LocalHostControlClient.exchange(.quit, path: path, pid: getpid()) { _ in true }
        }.value
        XCTAssertFalse(accepted)
        XCTAssertFalse(handled)
    }

    @MainActor
    func testRevealRequiresAuthenticationAndOnlyReturnsSixASCIIAlphanumerics() async throws {
        let path = "/tmp/swiftdesk-control-\(UUID())"
        var password: String? = "aB90zZ"
        var reveals = 0
        let server = try XCTUnwrap(LocalHostControlServer(path: path, authorize: { StatusSocket.peerPID($0) == getpid() }, temporaryPassword: {
            reveals += 1
            return password
        }) { _ in
            XCTFail("A reveal cannot invoke the command handler")
            return false
        })
        defer { server.stop() }

        let serverRejected = await Task.detached {
            LocalHostControlClient.revealTemporaryPassword(path: path, pid: getpid()) { _ in false }
        }.value
        XCTAssertNil(serverRejected)
        XCTAssertEqual(reveals, 0)

        let response = await Task.detached {
            LocalHostControlClient.revealTemporaryPassword(path: path, pid: getpid()) { _ in true }
        }.value
        XCTAssertEqual(response, password)
        XCTAssertEqual(reveals, 1)

        for invalid in [nil, "abc12", "abc1234", "aBc&12", "éabc12"] {
            password = invalid
            let response = await Task.detached {
                LocalHostControlClient.revealTemporaryPassword(path: path, pid: getpid()) { _ in true }
            }.value
            XCTAssertNil(response)
        }
        XCTAssertEqual(reveals, 6)
    }

    @MainActor
    func testRevealDoesNotInvokeProviderWhenClientIsUnverified() async throws {
        let path = "/tmp/swiftdesk-control-\(UUID())"
        let server = try XCTUnwrap(LocalHostControlServer(path: path, authorize: { _ in false }, temporaryPassword: {
            XCTFail("An unverified client cannot access the password provider")
            return nil
        }) { _ in
            XCTFail("An unverified client cannot invoke the command handler")
            return false
        })
        defer { server.stop() }
        let password = await Task.detached {
            LocalHostControlClient.revealTemporaryPassword(path: path, pid: getpid()) { _ in true }
        }.value
        XCTAssertNil(password)
    }

    @MainActor
    func testControlReclaimsStaleSocketAndPreservesLiveListener() async throws {
        let path = "/tmp/swiftdesk-control-\(UUID())"
        defer { unlink(path) }
        let stale = try XCTUnwrap(StatusSocket.open(path, server: true))
        close(stale)
        let server = try XCTUnwrap(LocalHostControlServer(path: path, authorize: { _ in true }) { _ in true })
        defer { server.stop() }
        XCTAssertNil(LocalHostControlServer(path: path, authorize: { _ in true }) { _ in false })
        let accepted = await Task.detached {
            LocalHostControlClient.exchange(.quit, path: path, pid: getpid()) { _ in true }
        }.value
        XCTAssertTrue(accepted)
    }

    private static func didClose(_ fd: Int32) -> Bool {
        var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var byte: UInt8 = 0
        return poll(&item, 1, 1_500) > 0 && recv(fd, &byte, 1, 0) == 0
    }
}
#endif

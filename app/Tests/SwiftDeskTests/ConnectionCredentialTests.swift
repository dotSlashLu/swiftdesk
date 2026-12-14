import XCTest
@testable import SwiftDesk

final class ConnectionCredentialTests: XCTestCase {
    func testSaveLoadUpdateAndRemoveRoundTripWithNormalizedPeerID() throws {
        let service = "com.swiftdesk.tests.credential.\(UUID().uuidString)"
        let groupedPeer = "160 634 991"
        let normalizedPeer = "160634991"
        defer { try? ConnectionCredential.remove(for: normalizedPeer, service: service) }

        XCTAssertNil(try ConnectionCredential.load(for: groupedPeer, service: service))

        let initial = ConnectionCredential(password: "first!pass", hostDeviceID: "160634991")
        try initial.save(for: groupedPeer, service: service)
        XCTAssertEqual(try ConnectionCredential.load(for: normalizedPeer, service: service), initial)

        let updated = ConnectionCredential(password: "second@pass", hostDeviceID: "160634991")
        try updated.save(for: normalizedPeer, service: service)
        XCTAssertEqual(try ConnectionCredential.load(for: groupedPeer, service: service), updated)

        try ConnectionCredential.remove(for: groupedPeer, service: service)
        XCTAssertNil(try ConnectionCredential.load(for: normalizedPeer, service: service))
        // Removing an already-absent credential succeeds silently.
        try ConnectionCredential.remove(for: normalizedPeer, service: service)
    }

    func testBlankPeerIsIgnored() throws {
        let service = "com.swiftdesk.tests.credential.\(UUID().uuidString)"
        let credential = ConnectionCredential(password: "secret", hostDeviceID: "123456789")
        try credential.save(for: "  \n ", service: service)
        XCTAssertNil(try ConnectionCredential.load(for: "  ", service: service))
        try ConnectionCredential.remove(for: "", service: service)
    }
}

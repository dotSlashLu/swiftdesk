import XCTest
@testable import SwiftDesk

@MainActor
final class SavedHostsTests: XCTestCase {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
        let suite = "com.swiftdesk.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    func testReconnectDeduplicatesGroupedIDAndKeepsCustomName() async throws {
        try withDefaults { defaults in
            let hosts = SavedHosts(defaults: defaults)
            hosts.save(id: "160 634 991", name: "Studio", forceRelay: true, favorite: true)
            let date = Date(timeIntervalSince1970: 100)
            hosts.recordConnection(id: " 160634991\n", hostname: "Mac-mini", forceRelay: false, at: date)
            let restored = SavedHosts(defaults: defaults)
            let host = try XCTUnwrap(restored.hosts.first)
            XCTAssertEqual(restored.hosts.count, 1)
            XCTAssertEqual(host.name, "Studio")
            XCTAssertEqual(host.hostname, "Mac-mini")
            XCTAssertEqual(host.lastConnected, date)
            XCTAssertTrue(host.favorite)
            XCTAssertFalse(host.forceRelay)
            let stored = try XCTUnwrap(defaults.data(forKey: "savedHosts.v1"))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [[String: Any]])
            XCTAssertNil(json.first?["password"])
        }
    }

    func testFavoritesSortBeforeRecentsAndSearchIncludesDiscoveredHostname() async {
        let hosts = SavedHosts(preview: [])
        hosts.save(id: "1", name: "Office", forceRelay: false, favorite: true)
        hosts.recordConnection(id: "2", hostname: "Studio-Mac", forceRelay: true)
        XCTAssertEqual(hosts.matching("").map(\.id), ["1", "2"])
        XCTAssertEqual(hosts.matching("studio").map(\.id), ["2"])
        XCTAssertTrue(hosts.matching("studio", favoritesOnly: true).isEmpty)
        XCTAssertEqual(hosts.matching("  OFFICE ", favoritesOnly: true).map(\.id), ["1"])
    }

    func testLastUsedIDMigratesOnceAndRemovedHostStaysRemoved() async {
        withDefaults { defaults in
            defaults.set(" 160 634 991 ", forKey: "peerID")
            let hosts = SavedHosts(defaults: defaults)
            XCTAssertEqual(hosts.hosts.map(\.id), ["160634991"])
            hosts.remove(hosts.hosts[0])
            XCTAssertTrue(SavedHosts(defaults: defaults).hosts.isEmpty)
        }
    }

    func testEditingKeepsHistoryAndRemovingOneHostKeepsOthers() async throws {
        let hosts = SavedHosts(preview: [])
        hosts.recordConnection(id: "1", hostname: "Mac", forceRelay: false, at: .distantPast)
        hosts.save(id: "1", name: "Renamed", forceRelay: true, favorite: true)
        XCTAssertEqual(hosts.host(for: "1")?.lastConnected, .distantPast)
        hosts.save(id: "2", name: "Second", forceRelay: false)
        hosts.remove(try XCTUnwrap(hosts.host(for: "1")))
        XCTAssertEqual(hosts.hosts.map(\.id), ["2"])
    }

    func testBlankIDsAreIgnoredAndAddressesKeepTheirSyntax() async {
        let hosts = SavedHosts(preview: [])
        hosts.save(id: "\n ", name: "Blank", forceRelay: false)
        XCTAssertTrue(hosts.hosts.isEmpty)
        XCTAssertEqual(SavedHosts.normalize(" host.example:21118 "), "host.example:21118")
    }
}

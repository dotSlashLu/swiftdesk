import Foundation
import ScreenSwoopCommon
import Security

/// Stores a remembered connection password alongside the verified host identity
/// so reconnects to reassigned network addresses never replay credentials to a different Mac.
struct ConnectionCredential: Codable, Equatable {
    static var defaultService: String { AppDistribution.current.keychainService }

    let password: String
    let hostDeviceID: String

    private static func normalizedAccount(for peer: String) -> String {
        SavedHosts.normalize(peer)
    }

    private static func query(for peer: String, service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: normalizedAccount(for: peer)
        ]
    }

    static func load(for peer: String, service: String = defaultService) throws -> Self? {
        let account = normalizedAccount(for: peer)
        guard !account.isEmpty else { return nil }
        var query = query(for: account, service: service)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecDecode))
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func save(for peer: String, service: String = defaultService) throws {
        let account = Self.normalizedAccount(for: peer)
        guard !account.isEmpty else { return }
        let query = Self.query(for: account, service: service)
        let data = try JSONEncoder().encode(self)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrLabel as String: "ScreenSwoop (\(account))",
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let item = query.merging(attributes) { _, value in value }
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            try Self.check(SecItemUpdate(query as CFDictionary, attributes as CFDictionary))
        } else {
            try Self.check(status)
        }
    }

    static func remove(for peer: String, service: String = defaultService) throws {
        let account = normalizedAccount(for: peer)
        guard !account.isEmpty else { return }
        let status = SecItemDelete(query(for: account, service: service) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}

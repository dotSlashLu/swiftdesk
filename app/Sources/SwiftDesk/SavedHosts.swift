import Foundation
import Combine

struct SavedHost: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var hostname: String = ""
    var favorite = false
    var forceRelay = false
    var lastConnected: Date?

    var displayName: String {
        if !name.isEmpty { return name }
        if !hostname.isEmpty { return hostname }
        return id
    }
}

/// Only device metadata lives here. Connection passwords are stored in macOS Keychain via `ConnectionCredential`.
@MainActor
final class SavedHosts: ObservableObject {
    @Published private(set) var hosts: [SavedHost]
    private let defaults: UserDefaults?
    private static let storageKey = "savedHosts.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        hosts = defaults.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode([SavedHost].self, from: $0) } ?? []
        if !defaults.bool(forKey: "savedHosts.migrated") {
            let previous = Self.normalize(defaults.string(forKey: "peerID") ?? "")
            if !previous.isEmpty, !hosts.contains(where: { $0.id == previous }) {
                hosts.append(SavedHost(id: previous, name: ""))
                persist()
            }
            defaults.set(true, forKey: "savedHosts.migrated")
        }
    }

    init(preview hosts: [SavedHost]) {
        defaults = nil
        self.hosts = hosts
    }

    nonisolated static func normalize(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let unspaced = trimmed.filter { !$0.isWhitespace }
        return !unspaced.isEmpty && unspaced.allSatisfy(\.isNumber) ? unspaced : trimmed
    }

    func host(for id: String) -> SavedHost? {
        hosts.first { $0.id == Self.normalize(id) }
    }

    func matching(_ query: String, favoritesOnly: Bool = false) -> [SavedHost] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return hosts.filter {
            (!favoritesOnly || $0.favorite) && (query.isEmpty
                || $0.displayName.localizedCaseInsensitiveContains(query)
                || $0.hostname.localizedCaseInsensitiveContains(query)
                || $0.id.localizedCaseInsensitiveContains(query))
        }.sorted {
            if $0.favorite != $1.favorite { return $0.favorite }
            if $0.lastConnected != $1.lastConnected {
                return ($0.lastConnected ?? .distantPast) > ($1.lastConnected ?? .distantPast)
            }
            return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    func save(id: String, name: String, forceRelay: Bool, favorite: Bool = false) {
        let id = Self.normalize(id)
        guard !id.isEmpty else { return }
        if let index = hosts.firstIndex(where: { $0.id == id }) {
            hosts[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            hosts[index].forceRelay = forceRelay
            hosts[index].favorite = favorite
        } else {
            hosts.append(SavedHost(id: id, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                   favorite: favorite, forceRelay: forceRelay))
        }
        persist()
    }

    func recordConnection(id: String, hostname: String, forceRelay: Bool, at date: Date = Date()) {
        let id = Self.normalize(id)
        guard !id.isEmpty else { return }
        if let index = hosts.firstIndex(where: { $0.id == id }) {
            if !hostname.isEmpty { hosts[index].hostname = hostname }
            hosts[index].lastConnected = date
            hosts[index].forceRelay = forceRelay
        } else {
            hosts.append(SavedHost(id: id, name: "", hostname: hostname,
                                   forceRelay: forceRelay, lastConnected: date))
        }
        persist()
    }

    func toggleFavorite(_ host: SavedHost) {
        guard let index = hosts.firstIndex(where: { $0.id == host.id }) else { return }
        hosts[index].favorite.toggle()
        persist()
    }

    func remove(_ host: SavedHost) {
        hosts.removeAll { $0.id == host.id }
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(hosts) else { return }
        defaults?.set(data, forKey: Self.storageKey)
    }
}

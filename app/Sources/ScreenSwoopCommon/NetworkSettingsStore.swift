// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import Foundation

/// Writers compare the form's original Relay credentials with a fresh snapshot under the
/// same directory lock. Readers always get the address and token from a single defaults value.
struct NetworkSettingsStore {
    let defaults: UserDefaults
    let directory: URL

    private enum Keys {
        static let credentials = "native.network.relayCredentials"
        static let directAccessEnabled = "native.network.directAccessEnabled"
        static let directAccessPort = "native.network.directAccessPort"
        static let lanDiscovery = "native.network.lanDiscovery"
    }

    func read() -> NetworkSettings {
        let pair = defaults.dictionary(forKey: Keys.credentials) as? [String: String]
        return NetworkSettings(
            relay: pair?["server"] ?? "",
            relayToken: pair?["token"] ?? "",
            directAccessEnabled: defaults.object(forKey: Keys.directAccessEnabled) as? Bool ?? true,
            directAccessPort: defaults.string(forKey: Keys.directAccessPort) ?? "",
            lanDiscoveryEnabled: defaults.object(forKey: Keys.lanDiscovery) as? Bool ?? false
        )
    }

    func setDirectAccessEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Keys.directAccessEnabled)
    }

    func save(_ draft: NetworkSettings, changingFrom baseline: NetworkSettings) -> NetworkSettingsSaveOutcome {
        let credentials = draft.relayCredentials
        let original = baseline.relayCredentials
        let relayEdited = credentials != original
        let lock = relayEdited ? SharedDirectoryLock(directory: directory) : nil
        defer { lock?.release() }

        // UserDefaults caches values across processes. Refresh after acquiring the lock and
        // flush before releasing it so the next editor compares against this commit.
        if relayEdited {
            guard lock != nil, defaults.synchronize() else { return .unavailable }
            let latest = read().relayCredentials
            guard latest == original || latest == credentials else { return .conflict }
            if latest != credentials {
                defaults.set(credentials, forKey: Keys.credentials)
            }
        }
        if draft.directAccessEnabled != baseline.directAccessEnabled {
            setDirectAccessEnabled(draft.directAccessEnabled)
        }
        if draft.trimmedDirectAccessPort != baseline.trimmedDirectAccessPort {
            defaults.set(draft.trimmedDirectAccessPort, forKey: Keys.directAccessPort)
        }
        if draft.lanDiscoveryEnabled != baseline.lanDiscoveryEnabled {
            defaults.set(draft.lanDiscoveryEnabled, forKey: Keys.lanDiscovery)
        }
        if relayEdited && !defaults.synchronize() { return .unavailable }
        return .applied
    }
}

private extension NetworkSettings {
    var relayCredentials: [String: String] {
        [
            "server": relay.trimmingCharacters(in: .whitespacesAndNewlines),
            "token": relayToken.trimmingCharacters(in: .whitespacesAndNewlines)
        ]
    }
}

// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import Foundation
import Network

/// A SwiftDesk host discovered automatically over the local network via Bonjour (mDNS).
public struct DiscoveredHost: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let name: String
    public let deviceID: String
    public let endpoint: NWEndpoint

    public init(id: String, name: String, deviceID: String, endpoint: NWEndpoint) {
        self.id = id
        self.name = name
        self.deviceID = deviceID
        self.endpoint = endpoint
    }
}

/// Discovers SwiftDesk hosts on the local network using Apple's native `NWBrowser`.
public final class BonjourHostBrowser: @unchecked Sendable {
    private let browser: NWBrowser
    private let queue: DispatchQueue
    private let onUpdate: @Sendable ([DiscoveredHost]) -> Void

    public init(
        queue: DispatchQueue = DispatchQueue(label: "com.swiftdesk.bonjour.browser"),
        onUpdate: @escaping @Sendable ([DiscoveredHost]) -> Void
    ) {
        self.queue = queue
        self.onUpdate = onUpdate
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
            type: SwiftDeskProtocol.bonjourServiceType,
            domain: nil
        )
        let params = NWParameters()
        params.includePeerToPeer = true
        self.browser = NWBrowser(for: descriptor, using: params)
    }

    public func start() {
        let callback = onUpdate
        browser.browseResultsChangedHandler = { results, _ in
            var hosts: [DiscoveredHost] = []
            for result in results {
                guard case let .service(name, _, _, _) = result.endpoint else { continue }
                var deviceID = ""
                if case let .bonjour(txt) = result.metadata, let idValue = txt["device_id"] {
                    deviceID = idValue
                }
                guard !deviceID.isEmpty, !hosts.contains(where: { $0.id == deviceID }) else { continue }
                hosts.append(
                    DiscoveredHost(
                        id: deviceID,
                        name: name,
                        deviceID: deviceID,
                        endpoint: result.endpoint
                    )
                )
            }
            hosts.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            callback(hosts)
        }
        browser.start(queue: queue)
    }

    public func stop() {
        browser.cancel()
    }
}

// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

#if os(macOS)
import Foundation
import Darwin
import Security
import SwiftDeskCore
import SwiftDeskHostCore

public struct LocalHostSession: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let clientName: String
    public let clientDeviceID: String

    public init(id: UUID, clientName: String, clientDeviceID: String) {
        self.id = id
        self.clientName = clientName
        self.clientDeviceID = clientDeviceID
    }
}

/// Read-only status. Never include passwords, tokens or private keys.
public struct LocalHostStatusSnapshot: Codable, Sendable, Equatable {
    public static let currentProtocolVersion = 1

    public let protocolVersion: Int
    public let bundleIdentifier: String
    public let channel: DistributionChannel
    public let edition: HostEdition
    public let pid: Int32
    /// Listener ownership, independent of macOS permission grants.
    public let isSharing: Bool
    /// The serving process checks its own grants when answering a verified query.
    public var permissionState: HostPermissionState?
    public let allowsInput: Bool?
    /// Only set by a standalone Host that has user consent and is waiting for Store to drain.
    public let awaitingStoreRelease: Bool?
    public let incomingEnabled: Bool?
    public let controlAvailable: Bool?
    public let sessions: [LocalHostSession]?
    public let launchAtLogin: Bool?
    public let relayConnected: Bool?
    public let hasServiceError: Bool?
    public let isUsingTemporaryPassword: Bool?
    public let listeningPort: UInt16?
    public let activeSessionCount: Int
    public let bonjourAdvertising: Bool
    public let relayConfigured: Bool
    public let deviceID: String
    public let capabilities: HostCapabilities
    public let timestamp: Date

    public init(
        protocolVersion: Int = LocalHostStatusSnapshot.currentProtocolVersion,
        bundleIdentifier: String,
        channel: DistributionChannel,
        edition: HostEdition,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        isSharing: Bool,
        listeningPort: UInt16?,
        activeSessionCount: Int,
        bonjourAdvertising: Bool,
        relayConfigured: Bool,
        deviceID: String,
        capabilities: HostCapabilities,
        permissionState: HostPermissionState? = nil,
        allowsInput: Bool? = nil,
        awaitingStoreRelease: Bool? = nil,
        incomingEnabled: Bool? = nil,
        controlAvailable: Bool? = nil,
        sessions: [LocalHostSession]? = nil,
        launchAtLogin: Bool? = nil,
        relayConnected: Bool? = nil,
        hasServiceError: Bool? = nil,
        isUsingTemporaryPassword: Bool? = nil,
        timestamp: Date = Date()
    ) {
        self.protocolVersion = protocolVersion
        self.bundleIdentifier = bundleIdentifier
        self.channel = channel
        self.edition = edition
        self.pid = pid
        self.isSharing = isSharing
        self.permissionState = permissionState
        self.allowsInput = allowsInput
        self.awaitingStoreRelease = awaitingStoreRelease
        self.incomingEnabled = incomingEnabled
        self.controlAvailable = controlAvailable
        self.sessions = sessions
        self.launchAtLogin = launchAtLogin
        self.relayConnected = relayConnected
        self.hasServiceError = hasServiceError
        self.isUsingTemporaryPassword = isUsingTemporaryPassword
        self.listeningPort = listeningPort
        self.activeSessionCount = activeSessionCount
        self.bonjourAdvertising = bonjourAdvertising
        self.relayConfigured = relayConfigured
        self.deviceID = deviceID
        self.capabilities = capabilities
        self.timestamp = timestamp
    }
}

/// Per-process socket inside the team's macOS App Group. No public TCP listener.
/// The path is only for discovery. Identity comes from the kernel on each connection.
enum StatusSocket {
    static let maxBytes = 64 * 1024

    static func path(team: String, pid: pid_t, prefix: String = "s") -> String? {
        guard !team.isEmpty, pid > 0 else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: team + ".screenswoop")?.appendingPathComponent("\(prefix)-\(pid)").path
    }

    static func open(_ path: String, server: Bool) -> Int32? {
        var address = sockaddr_un()
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                let size = socklen_t(MemoryLayout<sockaddr_un>.size)
                return server ? Darwin.bind(fd, ptr, size) : Darwin.connect(fd, ptr, size)
            }
        }
        guard result == 0 else { close(fd); return nil }
        return fd
    }

    static func peerPID(_ fd: Int32) -> pid_t? {
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout.size(ofValue: pid))
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 0 else { return nil }
        return pid
    }

    /// Validate the live peer using its audit token, including PID generation.
    static func authenticates(_ fd: Int32, team: String, bundleIDs: Set<String>) -> Bool {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout.size(ofValue: token))
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0 else { return false }
        // Ask Security.framework for the live signature. The sandbox cannot
        // inspect another process's executable via the default guest lookup.
        let attributes: [String: Any] = [
            kSecGuestAttributeDynamicCode as String: true,
            kSecGuestAttributeAudit as String: withUnsafeBytes(of: token) { Data($0) }
        ]
        var guest: SecCode?
        var code: SecStaticCode?
        var info: CFDictionary?
        var requirement: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &guest) == errSecSuccess,
              let guest,
              SecRequirementCreateWithString("anchor apple generic" as CFString, [], &requirement) == errSecSuccess,
              SecCodeCheckValidity(guest, [], requirement) == errSecSuccess,
              SecCodeCopyStaticCode(guest, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              dict[kSecCodeInfoTeamIdentifier as String] as? String == team,
              let identifier = dict[kSecCodeInfoIdentifier as String] as? String else { return false }
        return bundleIDs.contains(identifier)
    }
}

public final class LocalHostStatusServer {
    private let source: DispatchSourceRead
    private let path: String

    public convenience init?(
        bundleIDs: ScreenSwoopBundleIdentifiers,
        statusProvider: @escaping @Sendable () -> LocalHostStatusSnapshot
    ) {
        guard let team = HostAppDiscovery.currentProcessTeamID(),
              let path = StatusSocket.path(team: team, pid: getpid()) else { return nil }
        self.init(path: path, authorize: {
            StatusSocket.authenticates($0, team: team, bundleIDs: [bundleIDs.direct, bundleIDs.store, bundleIDs.standaloneHost])
        }, statusProvider: statusProvider)
    }

    init?(path: String, authorize: @escaping @Sendable (Int32) -> Bool,
          statusProvider: @escaping @Sendable () -> LocalHostStatusSnapshot) {
        self.path = path
        unlink(path)
        guard let listener = StatusSocket.open(path, server: true) else { return nil }
        guard chmod(path, 0o600) == 0, listen(listener, 8) == 0 else {
            close(listener)
            unlink(path)
            return nil
        }
        let queue = DispatchQueue(label: "com.swiftdesk.status.server", qos: .utility)
        source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        source.setCancelHandler { close(listener) }
        source.setEventHandler {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var yes: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  authorize(fd), let data = try? JSONEncoder().encode(statusProvider()),
                  data.count <= StatusSocket.maxBytes else { return }
            data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let sent = send(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, MSG_DONTWAIT)
                    guard sent > 0 else { return }
                    offset += sent
                }
            }
        }
        source.resume()
    }

    public func stop() {
        guard !source.isCancelled else { return }
        source.cancel()
        unlink(path)
    }

    deinit { stop() }
}

enum LocalHostStatusClient {
    static func queryVerifiedStatus(app: DiscoveredScreenSwoopApp, team: String) async -> LocalHostStatusSnapshot? {
        guard let pid = app.runningPID, let path = StatusSocket.path(team: team, pid: pid) else { return nil }
        return await query(path: path, pid: pid, bundleID: app.bundleIdentifier, channel: app.channel) {
            StatusSocket.authenticates($0, team: team, bundleIDs: [app.bundleIdentifier])
        }
    }

    static func query(path: String, pid: pid_t, bundleID: String, channel: DistributionChannel,
                      timeout: Duration = .milliseconds(350),
                      authorize: @escaping @Sendable (Int32) -> Bool) async -> LocalHostStatusSnapshot? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let result = read(path: path, pid: pid, timeout: timeout, authorize: authorize)
                guard let result, result.protocolVersion == LocalHostStatusSnapshot.currentProtocolVersion,
                      result.pid == pid, result.bundleIdentifier == bundleID, result.channel == channel,
                      abs(result.timestamp.timeIntervalSinceNow) <= 5 else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: result)
            }
        }
    }

    // One bounded read loop owns the deadline and the descriptor. EOF frames the JSON.
    private static func read(path: String, pid: pid_t, timeout: Duration,
                             authorize: (Int32) -> Bool) -> LocalHostStatusSnapshot? {
        let deadline = ContinuousClock.now + timeout
        guard let fd = StatusSocket.open(path, server: false) else { return nil }
        defer { close(fd) }
        guard StatusSocket.peerPID(fd) == pid, authorize(fd) else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 512)
        var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while data.count <= StatusSocket.maxBytes {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return nil }
            let parts = remaining.components
            let milliseconds = Int32(clamping: parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
            guard poll(&item, 1, max(1, milliseconds)) > 0 else { return nil }
            let count = recv(fd, &buffer, buffer.count, 0)
            if count == 0 { return try? JSONDecoder().decode(LocalHostStatusSnapshot.self, from: data) }
            guard count > 0 else { return nil }
            data.append(contentsOf: buffer.prefix(count))
        }
        return nil
    }
}
#endif

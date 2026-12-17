// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import CoreFoundation
import Darwin
import Foundation
import SwiftDeskCore
import SwiftDeskHostIntegration

public extension Notification.Name {
    /// Posted in-process after shared host settings change (locally or in another ScreenSwoop app).
    static let sharedHostSettingsDidChange = Notification.Name("xyz.pan1c.remote.sharedHostSettingsDidChange")
}

/// Cross-process signal for App Group shared host settings. Darwin notifications work in the
/// App Sandbox and reach other processes immediately; in-process observers are notified directly.
public enum SharedHostSettingsSignal {
    private static let darwinName = "xyz.pan1c.remote.sharedHostSettingsChanged" as CFString
    private static let callback: CFNotificationCallback = { _, _, _, _, _ in
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .sharedHostSettingsDidChange, object: nil)
        }
    }
    private static let center: CFNotificationCenter? = {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterAddObserver(center, nil, callback, darwinName, nil, .deliverImmediately)
        return center
    }()

    public static func startObserving() {
        _ = center
    }

    public static func post() {
        NotificationCenter.default.post(name: .sharedHostSettingsDidChange, object: nil)
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(darwinName),
            nil, nil, true
        )
    }
}

/// Team-scoped macOS App Group shared by ScreenSwoop Store, Direct, and Standalone Host.
public enum ScreenSwoopAppGroup {
    public static let identifierSuffix = ".screenswoop"

    public static func identifier(teamID: String? = HostAppDiscovery.currentProcessTeamID()) -> String? {
        guard let teamID, !teamID.isEmpty else { return nil }
        return teamID + identifierSuffix
    }

    public static func containerURL(teamID: String? = HostAppDiscovery.currentProcessTeamID()) -> URL? {
        guard let identifier = identifier(teamID: teamID) else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
    }

    public static func sharedDefaults(teamID: String? = HostAppDiscovery.currentProcessTeamID()) -> UserDefaults? {
        guard let identifier = identifier(teamID: teamID) else { return nil }
        return UserDefaults(suiteName: identifier)
    }
}

/// Stores the one Ed25519 device identity per Mac inside the shared App Group container.
/// The read-generate-write cycle is serialized with a cross-process file lock so two apps
/// launching for the first time at the same moment always converge on the same identity.
public enum SharedDeviceIdentityStore {
    public static let identityFileName = "device-identity.key"

    @discardableResult
    public static func loadOrCreate(
        in directory: URL,
        fileManager: FileManager = .default
    ) -> DeviceIdentity {
        let url = directory.appendingPathComponent(identityFileName)
        // Atomic writes mean a complete, valid key is safe to read without taking the lock.
        if let identity = readIdentity(at: url) {
            return identity
        }

        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            return DeviceIdentity()
        }

        guard let lock = SharedDirectoryLock(directory: directory) else {
            // Without a reliable inter-process lock, never write: writing a racing key would
            // leave this process and the on-disk identity permanently out of sync.
            return DeviceIdentity()
        }
        defer { lock.release() }

        // Another app may have generated the identity while this one waited for the lock.
        if let identity = readIdentity(at: url) {
            return identity
        }

        let identity = DeviceIdentity()
        writeIdentity(identity, to: url, fileManager: fileManager)
        return identity
    }

    private static func readIdentity(at url: URL) -> DeviceIdentity? {
        guard let raw = try? Data(contentsOf: url),
              let identity = try? DeviceIdentity(rawPrivateKey: raw) else {
            return nil
        }
        return identity
    }

    private static func writeIdentity(_ identity: DeviceIdentity, to url: URL, fileManager: FileManager) {
        let directory = url.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try identity.rawPrivateKey.write(to: url, options: .atomic)
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            // The in-memory identity still works for this launch if the shared container is unavailable.
        }
    }
}

/// Cross-process exclusive lock on an existing shared directory.
struct SharedDirectoryLock {
    private let descriptor: Int32

    init?(directory: URL) {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else {
                close(fd)
                return nil
            }
        }
        descriptor = fd
    }

    func release() {
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

/// Exclusive cross-process lease shared by every ScreenSwoop host on this Mac — Store Basic,
/// Direct Full, and Standalone Host — so concurrent starts can never host simultaneously.
/// Lives in the App Group container so the sandboxed Store app takes part in the same lock.
public final class SharedHostLease {
    public enum LeaseError: LocalizedError {
        case busy
        case unavailable

        public var errorDescription: String? {
            switch self {
            case .busy:
                return "Another ScreenSwoop host is using this Mac. Stop sharing there first."
            case .unavailable:
                return "Sharing is unavailable because ScreenSwoop could not coordinate host ownership."
            }
        }
    }

    public static let fileName = "host-lease.lock"
    private let descriptor: Int32

    public init(directory: URL, fileName: String = SharedHostLease.fileName) throws {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent(fileName).path
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK, 0o600)
        guard fd >= 0 else {
            if errno == EWOULDBLOCK || errno == EAGAIN {
                throw LeaseError.busy
            }
            throw LeaseError.unavailable
        }
        descriptor = fd
    }

    deinit {
        close(descriptor)
    }
}

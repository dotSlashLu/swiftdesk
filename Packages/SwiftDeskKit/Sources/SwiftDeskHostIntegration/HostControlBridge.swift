// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

#if os(macOS)
import Darwin
import Foundation
import SwiftDeskCore
import os

public enum HostControlCommand: Codable, Sendable, Equatable {
    case setIncoming(Bool)
    case requestPermission(HostPermissionKind)
    case copyTemporaryPassword
    case regenerateTemporaryPassword
    case disconnect(UUID)
    case disconnectAll
    case quit
    case restart
    case setLaunchAtLogin(Bool)
}

/// A separate App Group socket for commands from the signed Store application.
public final class LocalHostControlServer: Sendable {
    private struct ListenerState {
        var stopped = false
        var connection: Int32?
    }

    private let state = OSAllocatedUnfairLock(initialState: ListenerState())
    private let source: DispatchSourceRead
    private let path: String

    public convenience init?(
        bundleIDs: ScreenSwoopBundleIdentifiers,
        temporaryPassword: @escaping @MainActor @Sendable () -> String? = { nil },
        handler: @escaping @MainActor @Sendable (HostControlCommand) -> Bool
    ) {
        guard bundleIDs.standaloneHost != bundleIDs.store,
              Bundle.main.bundleIdentifier == bundleIDs.standaloneHost,
              let team = HostAppDiscovery.currentProcessTeamID(),
              let path = ControlSocket.path(team: team, pid: getpid()) else { return nil }
        self.init(path: path, authorize: {
            StatusSocket.peerPID($0) != nil && StatusSocket.authenticates($0, team: team, bundleIDs: [bundleIDs.store])
        }, temporaryPassword: temporaryPassword, handler: handler)
    }

    init?(path: String, authorize: @escaping @Sendable (Int32) -> Bool,
          temporaryPassword: @escaping @MainActor @Sendable () -> String? = { nil },
          handler: @escaping @MainActor @Sendable (HostControlCommand) -> Bool) {
        self.path = path
        guard let listener = ControlSocket.listen(at: path) else { return nil }
        let queue = DispatchQueue(label: "com.swiftdesk.control.server", qos: .userInitiated)
        source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        let state = self.state
        source.setCancelHandler { close(listener) }
        source.setEventHandler {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            defer {
                state.withLock { state in
                    state.connection = nil
                    close(fd)
                }
            }
            let active = state.withLock { state in
                guard !state.stopped else { return false }
                state.connection = fd
                return true
            }
            guard active, ControlSocket.configure(fd), authorize(fd) else { return }
            let readDeadline = DispatchTime.now() + .milliseconds(350)
            guard let data = ControlSocket.read(fd, maxBytes: ControlSocket.maxRequestBytes, deadline: readDeadline),
                  let request = try? JSONDecoder().decode(ControlSocket.Request.self, from: data),
                  request.version == ControlSocket.version else { return }
            let responseDeadline = min(DispatchTime(uptimeNanoseconds: request.expiresAt), DispatchTime.now() + .milliseconds(500))
            let response = OSAllocatedUnfairLock<Data?>(initialState: nil)
            let completed = DispatchSemaphore(value: 0)
            let execution = Task { @MainActor in
                defer { completed.signal() }
                guard !Task.isCancelled, DispatchTime.now() < responseDeadline,
                      state.withLock({ !$0.stopped }) else { return }
                let payload: Data?
                switch request.operation {
                case .command(let command):
                    payload = Data([handler(command) ? 1 : 0])
                case .revealTemporaryPassword:
                    payload = temporaryPassword().map { Data($0.utf8.prefix(ControlSocket.passwordLength + 1)) }.flatMap { data in
                        ControlSocket.validPassword(data) ? data : nil
                    }
                }
                response.withLock { $0 = payload }
            }
            guard completed.wait(timeout: responseDeadline) == .success else {
                execution.cancel()
                return
            }
            if let payload = response.withLock({ $0 }) {
                _ = ControlSocket.write(payload, to: fd, deadline: responseDeadline)
            }
        }
        source.resume()
    }

    public func stop() {
        state.withLock { state in
            guard !state.stopped else { return }
            state.stopped = true
            if let fd = state.connection { shutdown(fd, SHUT_RDWR) }
            source.cancel()
            ControlSocket.removeListener(at: path)
        }
    }

    deinit { stop() }
}

public enum LocalHostControlClient {
    public static func send(_ command: HostControlCommand, to app: DiscoveredScreenSwoopApp) async -> Bool {
        await send(command, to: app, bundleIDs: .default)
    }

    static func send(_ command: HostControlCommand, to app: DiscoveredScreenSwoopApp,
                     bundleIDs: ScreenSwoopBundleIdentifiers) async -> Bool {
        await exchange(.command(command), to: app, bundleIDs: bundleIDs) == Data([1])
    }

    /// Requests the current temporary password for an explicit reveal in the Store UI.
    public static func revealTemporaryPassword(of app: DiscoveredScreenSwoopApp) async -> String? {
        await exchange(.revealTemporaryPassword, to: app, bundleIDs: .default).flatMap(ControlSocket.password)
    }

    private static func exchange(_ operation: ControlSocket.Operation, to app: DiscoveredScreenSwoopApp,
                                 bundleIDs: ScreenSwoopBundleIdentifiers) async -> Data? {
        guard bundleIDs.store != bundleIDs.standaloneHost,
              Bundle.main.bundleIdentifier == bundleIDs.store,
              app.bundleIdentifier == bundleIDs.standaloneHost,
              app.channel == .standaloneHost, app.isRunning,
              let pid = app.runningPID, case let .verified(teamID) = app.trust else { return nil }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                guard HostAppDiscovery.currentProcessTeamID() == teamID,
                      let path = ControlSocket.path(team: teamID, pid: pid) else {
                    continuation.resume(returning: nil)
                    return
                }
                let response = exchange(operation, path: path, pid: pid) {
                    StatusSocket.authenticates($0, team: teamID, bundleIDs: [bundleIDs.standaloneHost])
                }
                continuation.resume(returning: response)
            }
        }
    }

    // One connection per action. A lost reply never causes a repeat.
    static func exchange(_ command: HostControlCommand, path: String, pid: pid_t,
                         authorize: (Int32) -> Bool) -> Bool {
        exchange(.command(command), path: path, pid: pid, authorize: authorize) == Data([1])
    }

    static func revealTemporaryPassword(path: String, pid: pid_t, authorize: (Int32) -> Bool) -> String? {
        exchange(.revealTemporaryPassword, path: path, pid: pid, authorize: authorize).flatMap(ControlSocket.password)
    }

    private static func exchange(_ operation: ControlSocket.Operation, path: String, pid: pid_t,
                                 authorize: (Int32) -> Bool) -> Data? {
        let deadline = DispatchTime.now() + .seconds(1)
        guard let fd = StatusSocket.open(path, server: false) else { return nil }
        defer { close(fd) }
        guard ControlSocket.configure(fd), StatusSocket.peerPID(fd) == pid, authorize(fd),
              let data = try? JSONEncoder().encode(ControlSocket.Request(expiresAt: deadline.uptimeNanoseconds, operation: operation)),
              data.count <= ControlSocket.maxRequestBytes,
              ControlSocket.write(data, to: fd, deadline: deadline), shutdown(fd, SHUT_WR) == 0 else { return nil }
        return ControlSocket.read(fd, maxBytes: operation.maxResponseBytes, deadline: deadline)
    }
}

private enum ControlSocket {
    static let version = 1
    static let maxRequestBytes = 1024
    static let passwordLength = 6
    private static let listenerLock = OSAllocatedUnfairLock()

    enum Operation: Codable {
        case command(HostControlCommand)
        case revealTemporaryPassword

        var maxResponseBytes: Int {
            switch self {
            case .command: 1
            case .revealTemporaryPassword: ControlSocket.passwordLength
            }
        }
    }

    struct Request: Codable {
        var version = ControlSocket.version
        let expiresAt: UInt64
        let operation: Operation
    }

    static func path(team: String, pid: pid_t) -> String? {
        StatusSocket.path(team: team, pid: pid, prefix: "c")
    }

    static func listen(at path: String) -> Int32? {
        listenerLock.withLock {
            var listener = StatusSocket.open(path, server: true)
            if listener == nil, removeStaleSocket(at: path) {
                listener = StatusSocket.open(path, server: true)
            }
            guard let listener else { return nil }
            guard chmod(path, 0o600) == 0, Darwin.listen(listener, 4) == 0 else {
                close(listener)
                unlink(path)
                return nil
            }
            return listener
        }
    }

    static func removeListener(at path: String) {
        _ = listenerLock.withLock { unlink(path) }
    }

    private static func removeStaleSocket(at path: String) -> Bool {
        var before = stat()
        guard lstat(path, &before) == 0, before.st_mode & S_IFMT == S_IFSOCK else { return false }
        if let fd = StatusSocket.open(path, server: false) {
            close(fd)
            return false
        }
        var after = stat()
        guard errno == ECONNREFUSED, lstat(path, &after) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino else { return false }
        return unlink(path) == 0
    }

    static func validPassword(_ data: Data) -> Bool {
        data.count == passwordLength && data.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        }
    }

    static func password(_ data: Data) -> String? {
        guard validPassword(data) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func configure(_ fd: Int32) -> Bool {
        var yes: Int32 = 1
        return fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fcntl(fd, F_SETFL, O_NONBLOCK) == 0 &&
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    // Half-close frames each message, so excess bytes invalidate the entire request.
    static func read(_ fd: Int32, maxBytes: Int, deadline: DispatchTime) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(256, maxBytes + 1))
        while ready(fd, events: Int16(POLLIN), deadline: deadline) {
            let count = recv(fd, &buffer, min(buffer.count, maxBytes - data.count + 1), 0)
            if count == 0 { return data }
            if count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
            guard count > 0, data.count + count <= maxBytes else { return nil }
            data.append(contentsOf: buffer.prefix(count))
        }
        return nil
    }

    static func write(_ data: Data, to fd: Int32, deadline: DispatchTime) -> Bool {
        data.withUnsafeBytes { buffer in
            guard let start = buffer.baseAddress else { return false }
            var offset = 0
            while offset < buffer.count {
                guard ready(fd, events: Int16(POLLOUT), deadline: deadline) else { return false }
                let count = send(fd, start.advanced(by: offset), buffer.count - offset, 0)
                if count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }

    private static func ready(_ fd: Int32, events: Int16, deadline: DispatchTime) -> Bool {
        var item = pollfd(fd: fd, events: events, revents: 0)
        while DispatchTime.now() < deadline {
            let now = DispatchTime.now().uptimeNanoseconds
            let remaining = deadline.uptimeNanoseconds - min(now, deadline.uptimeNanoseconds)
            let milliseconds = max(1, Int32(clamping: remaining / 1_000_000))
            let result = poll(&item, 1, milliseconds)
            if result == -1 && errno == EINTR { continue }
            if result == 0 { continue }
            return result > 0 && item.revents & (events | Int16(POLLHUP)) != 0 && DispatchTime.now() < deadline
        }
        return false
    }
}
#endif

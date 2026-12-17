// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import AppKit
import Combine
import Foundation
import SwiftDeskCore
import SwiftDeskHostCore
import SwiftDeskHostIntegration

public enum HostPasswordMode: String, CaseIterable, Sendable {
    case both, temporary, permanent

    public var title: String {
        switch self {
        case .both: "Temporary or permanent"
        case .temporary: "Temporary only"
        case .permanent: "Permanent only"
        }
    }
}

public enum IncomingPermission: String, CaseIterable, Sendable {
    case keyboard = "enable-keyboard"
    case clipboard = "enable-clipboard"
    case audio = "enable-audio"
    case fileTransfer = "enable-file-transfer"
    case camera = "enable-camera"
    case portForwarding = "enable-tunnel"

    public var title: String {
        switch self {
        case .keyboard: "Keyboard and mouse"
        case .clipboard: "Clipboard sync"
        case .audio: "Remote audio"
        case .fileTransfer: "File transfer"
        case .camera: "Camera access"
        case .portForwarding: "Port forwarding"
        }
    }
}

public struct HostPreferences: Equatable, Sendable {
    public let incomingEnabled: Bool
    public let passwordMode: HostPasswordMode
    public let permissions: [String: Bool]

    public init(incomingEnabled: Bool, passwordMode: HostPasswordMode, permissions: [String: Bool]) {
        self.incomingEnabled = incomingEnabled
        self.passwordMode = passwordMode
        self.permissions = permissions
    }
}

public struct NetworkSettings: Equatable, Sendable {
    public static let defaultDirectAccessPort = Int(SwiftDeskProtocol.defaultPort)

    public var relay = ""
    public var relayToken = ""
    public var directAccessEnabled = true
    public var directAccessPort = ""
    public var lanDiscoveryEnabled = false

    public init(
        relay: String = "",
        relayToken: String = "",
        directAccessEnabled: Bool = true,
        directAccessPort: String = "",
        lanDiscoveryEnabled: Bool = false
    ) {
        self.relay = relay
        self.relayToken = relayToken
        self.directAccessEnabled = directAccessEnabled
        self.directAccessPort = directAccessPort
        self.lanDiscoveryEnabled = lanDiscoveryEnabled
    }

    public var trimmedDirectAccessPort: String {
        directAccessPort.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var directAccessPortIsValid: Bool {
        let port = trimmedDirectAccessPort
        return port.isEmpty || (UInt16(port) ?? 0) > 0
    }
}

/// Reusable, distribution-agnostic host lifecycle controller shared by
/// ScreenSwoop Direct, ScreenSwoop Store (Basic Host), and ScreenSwoop Host (Standalone).
@MainActor
public final class HostServiceController: ObservableObject {
    @Published public private(set) var isRunning = false
    @Published public private(set) var isTransitioning = false
    @Published public private(set) var boundPort: UInt16?
    @Published public private(set) var relayConnected = false
    @Published public private(set) var relayError: String?
    @Published public private(set) var serviceError: LocalizedMessage?
    @Published public private(set) var activeSessions: [HostSessionSummary] = []
    @Published public private(set) var peerHosts: [PeerHostOverview] = []
    @Published public private(set) var handoff: HostHandoff = .none
    @Published public private(set) var showsHostMenu = true
    @Published public private(set) var ownershipConflict: HostOwnershipDecision?
    @Published public private(set) var permissionState: HostPermissionState
    @Published public private(set) var hostCapabilities: HostCapabilities
    @Published public private(set) var preferences: HostPreferences
    @Published public private(set) var networkSettings: NetworkSettings
    @Published public private(set) var temporaryPassword: String
    @Published public private(set) var permanentPasswordSet: Bool

    public let profile: AppDistributionProfile
    public let identity: DeviceIdentity

    private let defaults: UserDefaults
    private var hostRuntime: any HostRuntime
    private var hostServer: SwiftDeskHost?
    private var lifecycleActive = false
    private var transition: Task<Void, Never>?
    private var revision: UInt64 = 0
    private var serverID: UUID?
    private var displayLease: FullHostLease?
    private var statusTask: Task<Void, Never>?
    private var statusServer: LocalHostStatusServer?
    private var basicSuspended = false
    private var discoverySequence = 0
    private var peerRefreshTask: Task<Void, Never>?
    private let fileHandlersBuilder: ((@escaping @Sendable () -> Bool, @escaping @Sendable () -> Bool) -> FileTransferHandlers?)?
    private let logger: (@Sendable (String) -> Void)?

    private enum Keys {
        static let incomingEnabled = "native.host.incomingEnabled"
        static let passwordMode = "native.host.passwordMode"
        static let permanentPassword = "native.host.permanentPassword"
        static let directAccessEnabled = "native.network.directAccessEnabled"
        static let directAccessPort = "native.network.directAccessPort"
        static let lanDiscovery = "native.network.lanDiscovery"
        static let relayServer = "native.network.relayServer"
        static let relayToken = "native.network.relayToken"
        static let permissionPrefix = "native.host.perm."
    }

    public init(
        profile: AppDistributionProfile,
        defaults: UserDefaults = .standard,
        fileHandlersBuilder: ((@escaping @Sendable () -> Bool, @escaping @Sendable () -> Bool) -> FileTransferHandlers?)? = nil,
        logger: (@Sendable (String) -> Void)? = nil
    ) {
        self.profile = profile
        if profile.product.channel == .standaloneHost {
            let store = HostAppDiscovery.discover(channel: .appStore, bundleIDs: profile.bundleIdentifiers)
            self.showsHostMenu = !(store?.isRunning == true && store?.trust.isTrusted == true)
        }
        self.defaults = defaults
        self.fileHandlersBuilder = fileHandlersBuilder
        self.logger = logger
        self.identity = (try? DeviceIdentity.loadOrCreate(at: profile.identityFileURL)) ?? DeviceIdentity()
        let runtime = profile.makeHostRuntime()
        self.hostRuntime = runtime
        self.permissionState = runtime.permissionState()
        self.hostCapabilities = runtime.currentCapabilities()
        self.temporaryPassword = Self.generateTemporaryPassword()
        self.permanentPasswordSet = !(defaults.string(forKey: Keys.permanentPassword) ?? "").isEmpty
        self.preferences = Self.readHostPreferences(defaults: defaults, defaultIncoming: profile.product.channel == .direct)
        self.networkSettings = Self.readNetworkSettings(defaults: defaults)
    }

    public static func generateTemporaryPassword() -> String {
        let chars = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
        let bytes = AuthHandshake.randomBytes(6)
        return String(bytes.map { chars[Int($0) % chars.count] })
    }

    public var isHostingPaused: Bool { !preferences.incomingEnabled }

    public var trustedStandaloneHost: PeerHostOverview? {
        peerHosts.first { $0.app.channel == .standaloneHost && $0.app.trust.isTrusted }
    }

    public var trustedDirectApp: PeerHostOverview? {
        peerHosts.first { $0.app.channel == .direct && $0.app.trust.isTrusted }
    }

    public var activePeerFullHost: PeerHostOverview? {
        peerHosts.first {
            $0.app.trust.isTrusted && $0.isActivelySharing && ($0.app.channel == .standaloneHost || $0.app.channel == .direct)
        }
    }

    public func refreshPermissions() -> HostPermissionState {
        let state = hostRuntime.permissionState()
        permissionState = state
        hostCapabilities = hostRuntime.currentCapabilities()
        return state
    }

    public func requestPermission(_ kind: HostPermissionKind) -> HostPermissionState {
        let state = hostRuntime.requestPermission(kind)
        permissionState = state
        hostCapabilities = hostRuntime.currentCapabilities()
        return state
    }

    public func startLifecycle() {
        guard !lifecycleActive else { return }
        lifecycleActive = true
        startStatusServerIfNeeded()
        startPeerMonitor()
        reconcile()
    }

    public func stopLifecycle() async {
        lifecycleActive = false
        peerRefreshTask?.cancel()
        peerRefreshTask = nil
        statusTask?.cancel()
        statusTask = nil
        statusServer?.stop()
        statusServer = nil
        reconcile()
        await waitForTransition()
    }

    public func waitForTransition() async {
        await transition?.value
    }

    // MainActor methods can interleave at every await. Serialize the entire stop/start
    // operation and discard stale requests, including starts racing a pause or quit.
    private func reconcile() {
        revision &+= 1
        let requested = revision
        isTransitioning = true
        let previous = transition
        transition = Task { [weak self] in
            await previous?.value
            guard let self, requested == self.revision else { return }
            defer { if requested == self.revision { self.isTransitioning = false } }
            await self.stopHost()
            guard self.lifecycleActive, requested == self.revision else { return }
            await self.refreshPeerHosts()
            guard self.lifecycleActive, requested == self.revision else { return }
            guard self.preferences.incomingEnabled, self.networkSettings.directAccessEnabled else {
                self.handoff = .none
                self.basicSuspended = false
                self.ownershipConflict = nil
                return
            }
            let action = self.handoffDecision()
            switch action {
            case .releaseBasic, .waitForRelease, .waitForAccess, .waitForViewer:
                self.basicSuspended = self.profile.product.channel == .appStore
                self.handoff = action
                self.ownershipConflict = nil
                return
            case .fullActive:
                self.completeTransfer()
                return
            case .resumeBasic, .none:
                self.basicSuspended = false
            }
            // Keep publishing the request until start succeeds or fails.
            await self.startHost(revision: requested)
            if requested == self.revision { self.handoff = .none }
        }
    }

    private func handoffDecision() -> HostHandoff {
        HostOwnershipCoordinator.handoff(
            channel: profile.product.channel, peers: peerHosts,
            readyForControl: permissionState.readyForRemoteControl, basicSuspended: basicSuspended
        )
    }

    private func completeTransfer() {
        // A subsequent pause in the full app must not silently re-enable Basic.
        defaults.set(false, forKey: Keys.incomingEnabled)
        preferences = Self.readHostPreferences(defaults: defaults, defaultIncoming: false)
        basicSuspended = false
        handoff = .none
        ownershipConflict = nil
        serviceError = nil
    }

    public func refreshPeerHosts() async {
        guard profile.product.supportsStandaloneHostIntegration else { return }
        discoverySequence &+= 1
        let sequence = discoverySequence
        let peers = await HostOwnershipCoordinator.inspectPeers(
            excluding: profile.product.channel,
            bundleIDs: profile.bundleIdentifiers
        )
        guard sequence == discoverySequence, !Task.isCancelled else { return }
        peerHosts = peers
        if profile.product.channel == .standaloneHost {
            showsHostMenu = !peers.contains { $0.app.channel == .appStore && $0.app.isRunning && $0.app.trust.isTrusted }
            if handoff == .waitForAccess { _ = refreshPermissions() }
        }
        guard lifecycleActive, !isTransitioning, preferences.incomingEnabled,
              networkSettings.directAccessEnabled else { return }

        let action = handoffDecision()
        switch profile.product.channel {
        case .appStore:
            if isRunning && (action == .releaseBasic || action == .fullActive) {
                guard hostServer?.reserveIdleShutdownForHandoff() == true else { return }
                basicSuspended = true
                handoff = .waitForRelease
                reconcile()
            } else if basicSuspended && action == .resumeBasic {
                reconcile()
            } else if !isRunning && action == .fullActive {
                completeTransfer()
            }
        case .standaloneHost:
            // A failed bind ends this attempt. Do not repeatedly evict a
            // recovered Store listener while the failure is still present.
            guard !isRunning, handoff != .none else { return }
            if action == .none {
                // A timeout is not acknowledgement of the old listener closing.
                guard !peers.contains(where: {
                    $0.app.channel == .appStore && $0.app.isRunning && $0.status == nil
                }) else { return }
                reconcile()
            } else if action != handoff {
                ownershipConflict = nil
                serviceError = nil
                handoff = action
            }
        default: break
        }
    }

    private func startHost(revision requested: UInt64) async {
        let desiredPort = UInt16(networkSettings.trimmedDirectAccessPort) ?? SwiftDeskProtocol.defaultPort
        let decision = HostOwnershipCoordinator.evaluateOwnership(
            for: profile.product.channel,
            desiredPort: desiredPort,
            peers: peerHosts
        )
        if case let .conflict(peer, reason) = decision {
            ownershipConflict = decision
            switch reason {
            case .portInUse(let port):
                serviceError = LocalizedMessage(
                    "Another ScreenSwoop host (%@) is already sharing on UDP port %@. Stop sharing there or choose another port.",
                    LocalizedMessage(peer.app.channel == .standaloneHost ? "ScreenSwoop Host" : "ScreenSwoop"),
                    LocalizedMessage(String(port))
                )
            case .fullHostAlreadyActive:
                serviceError = LocalizedMessage(
                    "Full sharing is already active in %@.",
                    LocalizedMessage(peer.app.channel == .standaloneHost ? "ScreenSwoop Host" : "ScreenSwoop")
                )
            }
            logger?("host start deferred due to peer ownership conflict: \(reason)")
            return
        }
        ownershipConflict = nil

        let runtime = profile.makeHostRuntime()
        if runtime.edition == .full {
            do {
                displayLease = try FullHostLease()
            } catch {
                serviceError = LocalizedMessage(error: error)
                return
            }
        }
        let id = UUID()
        serverID = id
        hostRuntime = runtime
        permissionState = runtime.permissionState()
        hostCapabilities = runtime.currentCapabilities()

        let perms = preferences.permissions
        let allowKeyboard = perms[IncomingPermission.keyboard.rawValue] == true
        let allowClipboard = perms[IncomingPermission.clipboard.rawValue] == true
        let allowAudio = perms[IncomingPermission.audio.rawValue] == true
        let allowFiles = allowClipboard && perms[IncomingPermission.fileTransfer.rawValue] == true && runtime.edition == .full

        let policy = HostPolicy(
            allowAudio: allowAudio,
            allowInput: allowKeyboard,
            allowAdaptiveDisplay: runtime.edition == .full,
            allowDisplaySwitching: true,
            allowClipboard: allowClipboard,
            allowFileTransfer: allowFiles,
            lockScreenOnDisconnect: runtime.edition == .full
        )

        let files: FileTransferHandlers? = allowFiles
            ? fileHandlersBuilder?(
                { allowClipboard && allowFiles },
                { allowKeyboard }
            )
            : nil

        let relayProvider = SelfHostedRelayProvider(
            serverInput: networkSettings.relay,
            authToken: networkSettings.relayToken
        )
        let relayConfig = relayProvider.resolveRelayConfiguration()
        let hostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName

        let host = SwiftDeskHost(configuration: SwiftDeskHostConfiguration(
            files: files,
            identity: identity,
            hostName: hostName,
            port: desiredPort,
            password: currentHostPassword(),
            advertiseBonjour: networkSettings.lanDiscoveryEnabled,
            lockScreenOnDisconnect: runtime.edition == .full,
            relay: relayConfig,
            onRelayStatusChange: { [weak self] online, err in
                Task { @MainActor [weak self] in
                    guard self?.serverID == id else { return }
                    self?.relayConnected = online
                    self?.relayError = err
                }
            },
            runtime: runtime,
            policy: policy,
            onActiveSessionsChanged: { [weak self] sessions in
                Task { @MainActor [weak self] in
                    guard self?.serverID == id else { return }
                    self?.activeSessions = sessions
                }
            }
        ))

        do {
            let actualPort = try await host.start()
            hostServer = host
            guard requested == revision else {
                await stopHost()
                return
            }
            isRunning = true
            boundPort = actualPort
            serviceError = nil
            logger?("host started (\(runtime.edition.rawValue)) on UDP \(actualPort) ID=\(identity.deviceID)")
        } catch {
            hostServer = host
            await stopHost()
            serviceError = LocalizedMessage(error: error)
            logger?("failed to start host: \(error.localizedDescription)")
        }
    }

    private func stopHost() async {
        serverID = nil
        serviceError = nil
        let current = hostServer
        hostServer = nil
        if let current { await current.stop() }
        isRunning = false
        boundPort = nil
        relayConnected = false
        relayError = nil
        activeSessions = []
        displayLease = nil
    }

    public func setIncomingEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Keys.incomingEnabled)
        reloadPolicy()
    }

    private func reloadPolicy() {
        preferences = Self.readHostPreferences(defaults: defaults, defaultIncoming: profile.product.channel == .direct)
        reconcile()
    }

    public func setPasswordMode(_ mode: HostPasswordMode) {
        defaults.set(mode.rawValue, forKey: Keys.passwordMode)
        reloadPolicy()
    }

    public func setPermanentPassword(_ password: String) {
        defaults.set(password, forKey: Keys.permanentPassword)
        permanentPasswordSet = !password.isEmpty
        reconcile()
    }

    public func regenerateTemporaryPassword() {
        temporaryPassword = Self.generateTemporaryPassword()
        reconcile()
    }

    public func setPermission(_ permission: IncomingPermission, enabled: Bool) {
        defaults.set(enabled, forKey: Keys.permissionPrefix + permission.rawValue)
        reloadPolicy()
    }

    public func saveNetworkSettings(_ settings: NetworkSettings) {
        defaults.set(settings.relay.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.relayServer)
        defaults.set(settings.relayToken.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.relayToken)
        defaults.set(settings.directAccessEnabled, forKey: Keys.directAccessEnabled)
        defaults.set(settings.trimmedDirectAccessPort, forKey: Keys.directAccessPort)
        defaults.set(settings.lanDiscoveryEnabled, forKey: Keys.lanDiscovery)
        networkSettings = Self.readNetworkSettings(defaults: defaults)
        reconcile()
    }

    public func disconnectSession(_ id: UUID) {
        guard let host = hostServer else { return }
        Task { await host.disconnectSession(id) }
    }

    public func disconnectAllSessions() {
        guard let host = hostServer else { return }
        Task { await host.disconnectAllSessions() }
    }

    public func openTrustedPeerHost(_ peer: PeerHostOverview) {
        HostAppDiscovery.openTrustedApp(peer.app)
    }

    // MARK: - Private

    private func currentHostPassword() -> String {
        let permanent = defaults.string(forKey: Keys.permanentPassword) ?? ""
        switch preferences.passwordMode {
        case .permanent:
            return permanent.isEmpty ? temporaryPassword : permanent
        case .temporary:
            return temporaryPassword
        case .both:
            return permanent.isEmpty ? temporaryPassword : permanent
        }
    }

    private func startStatusServerIfNeeded() {
        guard statusServer == nil else { return }
        let snapshotBox = StatusSnapshotBox(initial: buildCurrentStatusSnapshot())
        statusServer = LocalHostStatusServer(bundleIDs: profile.bundleIdentifiers) { snapshotBox.snapshot }
        guard statusServer != nil else { return }
        statusTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                snapshotBox.update(self.buildCurrentStatusSnapshot())
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func buildCurrentStatusSnapshot() -> LocalHostStatusSnapshot {
        LocalHostStatusSnapshot(
            bundleIdentifier: profile.effectiveBundleIdentifier,
            channel: profile.product.channel,
            edition: hostRuntime.edition,
            isSharing: isRunning,
            listeningPort: isRunning ? boundPort : nil,
            activeSessionCount: activeSessions.count,
            bonjourAdvertising: isRunning && networkSettings.lanDiscoveryEnabled,
            relayConfigured: !networkSettings.relay.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            deviceID: identity.deviceID,
            capabilities: hostCapabilities,
            awaitingStoreRelease: profile.product.channel == .standaloneHost &&
                preferences.incomingEnabled && networkSettings.directAccessEnabled &&
                (handoff == .waitForViewer || handoff == .waitForRelease)
        )
    }

    private func startPeerMonitor() {
        peerRefreshTask?.cancel()
        guard profile.product.supportsStandaloneHostIntegration else { return }
        peerRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let interval: Duration = self?.handoff != HostHandoff.none ? .milliseconds(400) : .seconds(2)
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                await self.refreshPeerHosts()
            }
        }
    }

    private static func readHostPreferences(defaults: UserDefaults, defaultIncoming: Bool) -> HostPreferences {
        let incoming = defaults.object(forKey: Keys.incomingEnabled) as? Bool ?? defaultIncoming
        let mode = HostPasswordMode(rawValue: defaults.string(forKey: Keys.passwordMode) ?? "") ?? .both
        var perms: [String: Bool] = [:]
        for perm in IncomingPermission.allCases {
            perms[perm.rawValue] = defaults.object(forKey: Keys.permissionPrefix + perm.rawValue) as? Bool ?? true
        }
        return HostPreferences(incomingEnabled: incoming, passwordMode: mode, permissions: perms)
    }

    private static func readNetworkSettings(defaults: UserDefaults) -> NetworkSettings {
        NetworkSettings(
            relay: defaults.string(forKey: Keys.relayServer) ?? "",
            relayToken: defaults.string(forKey: Keys.relayToken) ?? "",
            directAccessEnabled: defaults.object(forKey: Keys.directAccessEnabled) as? Bool ?? true,
            directAccessPort: defaults.string(forKey: Keys.directAccessPort) ?? "",
            lanDiscoveryEnabled: defaults.object(forKey: Keys.lanDiscovery) as? Bool ?? false
        )
    }
}

private final class StatusSnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _snapshot: LocalHostStatusSnapshot

    init(initial: LocalHostStatusSnapshot) {
        self._snapshot = initial
    }

    var snapshot: LocalHostStatusSnapshot {
        lock.withLock { _snapshot }
    }

    func update(_ next: LocalHostStatusSnapshot) {
        lock.withLock { _snapshot = next }
    }
}

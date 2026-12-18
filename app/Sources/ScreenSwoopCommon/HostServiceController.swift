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

public enum NetworkSettingsSaveOutcome: Equatable, Sendable {
    case applied
    /// Another app changed the Relay address/token pair since this form's baseline.
    case conflict
    case unavailable

    public var error: NetworkSettingsSaveError? {
        switch self {
        case .applied: nil
        case .conflict: .conflict
        case .unavailable: .unavailable
        }
    }
}

public enum NetworkSettingsSaveError: LocalizedError, Sendable {
    case conflict
    case unavailable

    public var errorDescription: String? {
        switch self {
        case .conflict:
            "Network settings were changed by another ScreenSwoop app. Review the latest values and apply again."
        case .unavailable:
            "Could not save network settings. Please try again."
        }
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
    @Published public private(set) var managingStore: DiscoveredScreenSwoopApp?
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
    private let sharedDefaults: UserDefaults
    private let networkStore: NetworkSettingsStore
    private var sharedSettingsObservers: [AnyCancellable] = []
    private var hostRuntime: any HostRuntime
    private var hostServer: SwiftDeskHost?
    private var lifecycleActive = false
    private var transition: Task<Void, Never>?
    private var revision: UInt64 = 0
    private var serverID: UUID?
    private var displayLease: AnyObject?
    private var knownPermanentPassword: String
    private var statusTask: Task<Void, Never>?
    private var statusServer: LocalHostStatusServer?
    private var controlServer: LocalHostControlServer?
    private var listenerUsesTemporaryPassword = false
    private var basicSuspended = false
    private var discoverySequence = 0
    private var peerRefreshTask: Task<Void, Never>?
    private let fileHandlersBuilder: ((@escaping @Sendable () -> Bool, @escaping @Sendable () -> Bool) -> FileTransferHandlers?)?
    private let logger: (@Sendable (String) -> Void)?
    private let standaloneLoginItemEnabled: (@MainActor () -> Bool)?
    private let setStandaloneLoginItemEnabled: (@MainActor (Bool) -> Bool)?
    private let quitStandaloneHost: (@MainActor () -> Void)?

    private enum Keys {
        /// Per-app opt-in that drives Store ↔ Host handoff; never shared across apps.
        static let incomingEnabled = "native.host.incomingEnabled"
        /// Host credentials and network settings shared by all macOS apps on this Mac.
        static let passwordMode = "native.host.passwordMode"
        static let permanentPassword = "native.host.permanentPassword"
        static let permissionPrefix = "native.host.perm."
    }

    public init(
        profile: AppDistributionProfile,
        defaults: UserDefaults = .standard,
        sharedDefaults: UserDefaults? = nil,
        fileHandlersBuilder: ((@escaping @Sendable () -> Bool, @escaping @Sendable () -> Bool) -> FileTransferHandlers?)? = nil,
        logger: (@Sendable (String) -> Void)? = nil,
        standaloneLoginItemEnabled: (@MainActor () -> Bool)? = nil,
        setStandaloneLoginItemEnabled: (@MainActor (Bool) -> Bool)? = nil,
        quitStandaloneHost: (@MainActor () -> Void)? = nil
    ) {
        self.profile = profile
        if profile.product.channel == .standaloneHost, CommandLine.arguments.contains("--background") {
            self.showsHostMenu = false
        }
        self.defaults = defaults
        let shared = sharedDefaults ?? profile.sharedDefaults ?? defaults
        self.sharedDefaults = shared
        self.fileHandlersBuilder = fileHandlersBuilder
        self.logger = logger
        self.standaloneLoginItemEnabled = standaloneLoginItemEnabled
        self.setStandaloneLoginItemEnabled = setStandaloneLoginItemEnabled
        self.quitStandaloneHost = quitStandaloneHost
        self.identity = Self.loadIdentity(profile: profile)
        let runtime = profile.makeHostRuntime()
        self.hostRuntime = runtime
        self.permissionState = runtime.permissionState()
        self.hostCapabilities = runtime.currentCapabilities()
        self.temporaryPassword = Self.generateTemporaryPassword()
        let initialPermanentPassword = shared.string(forKey: Keys.permanentPassword) ?? ""
        self.knownPermanentPassword = initialPermanentPassword
        self.permanentPasswordSet = !initialPermanentPassword.isEmpty
        self.preferences = Self.readHostPreferences(
            localDefaults: defaults, sharedDefaults: shared,
            defaultIncoming: profile.product.channel == .direct
        )
        self.networkStore = NetworkSettingsStore(
            defaults: shared,
            directory: profile.sharedIdentityDirectoryURL ?? profile.fallbackIdentityFileURL.deletingLastPathComponent()
        )
        self.networkSettings = networkStore.read()
        observeSharedDefaults()
    }

    /// Observes the shared App Group defaults so credential, permission, and network edits made
    /// by another ScreenSwoop app are applied while this app is running and hosting.
    private func observeSharedDefaults() {
        SharedHostSettingsSignal.startObserving()
        let defaultsChanged = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .map { _ in () }
        let sharedSignal = NotificationCenter.default.publisher(for: .sharedHostSettingsDidChange)
            .map { _ in () }
        Publishers.Merge(defaultsChanged, sharedSignal)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.applySharedSettingsIfNeeded()
                }
            }
            .store(in: &sharedSettingsObservers)
    }

    private func applySharedSettingsIfNeeded() {
        guard reloadSharedState() else { return }
        guard lifecycleActive else { return }
        reconcile()
    }

    /// Loads the single per-Mac identity from the App Group; ad-hoc builds use a per-app fallback file.
    private static func loadIdentity(profile: AppDistributionProfile) -> DeviceIdentity {
        if let directory = profile.sharedIdentityDirectoryURL {
            return SharedDeviceIdentityStore.loadOrCreate(in: directory)
        }
        return (try? DeviceIdentity.loadOrCreate(at: profile.fallbackIdentityFileURL)) ?? DeviceIdentity()
    }

    public static func generateTemporaryPassword() -> String {
        let chars = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
        let bytes = AuthHandshake.randomBytes(6)
        return String(bytes.map { chars[Int($0) % chars.count] })
    }

    public var isHostingPaused: Bool { !preferences.incomingEnabled }

    /// The current authentication policy selects only one password.
    public var usesTemporaryPassword: Bool {
        preferences.passwordMode == .temporary || !permanentPasswordSet
    }

    public var canCopyTemporaryPassword: Bool {
        usesTemporaryPassword && listenerUsesTemporaryPassword && isRunning && !isTransitioning
    }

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
        if profile.product.channel == .standaloneHost, statusServer != nil {
            controlServer = LocalHostControlServer(bundleIDs: profile.bundleIdentifiers, temporaryPassword: { [weak self] in
                guard let self, self.lifecycleActive else { return nil }
                self.applySharedSettingsIfNeeded()
                return self.canCopyTemporaryPassword ? self.temporaryPassword : nil
            }) { [weak self] command in
                self?.handleStandaloneControl(command) ?? false
            }
        }
        startPeerMonitor()
        reconcile()
    }

    public func stopLifecycle() async {
        lifecycleActive = false
        peerRefreshTask?.cancel()
        peerRefreshTask = nil
        statusTask?.cancel()
        statusTask = nil
        controlServer?.stop()
        controlServer = nil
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
        reloadSharedState()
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
        preferences = Self.readHostPreferences(
            localDefaults: defaults, sharedDefaults: sharedDefaults, defaultIncoming: false
        )
        basicSuspended = false
        handoff = .none
        ownershipConflict = nil
        serviceError = nil
    }

    /// Picks up password, permission, and network edits made by another ScreenSwoop app on this Mac.
    /// Returns true when any published setting changed.
    @discardableResult
    private func reloadSharedState() -> Bool {
        var changed = false
        let permanentPassword = sharedDefaults.string(forKey: Keys.permanentPassword) ?? ""
        if permanentPassword != knownPermanentPassword {
            knownPermanentPassword = permanentPassword
            permanentPasswordSet = !permanentPassword.isEmpty
            changed = true
        }
        let network = networkStore.read()
        if network != networkSettings {
            networkSettings = network
            changed = true
        }
        let updated = Self.readHostPreferences(
            localDefaults: defaults, sharedDefaults: sharedDefaults,
            defaultIncoming: profile.product.channel == .direct
        )
        if updated != preferences {
            preferences = updated
            changed = true
        }
        return changed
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
            let manager = controlServer == nil ? nil : peers.first(where: {
                $0.app.channel == .appStore && $0.app.isRunning && $0.app.trust.isTrusted &&
                    $0.status?.controlAvailable == true
            })?.app
            if managingStore != manager { managingStore = manager }
            if showsHostMenu != (manager == nil) { showsHostMenu = manager == nil }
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
                if peer.app.channel == .appStore {
                    serviceError = LocalizedMessage(
                        "ScreenSwoop is already sharing this Mac. Stop sharing there first."
                    )
                } else {
                    serviceError = LocalizedMessage(
                        "Full sharing is already active in %@.",
                        LocalizedMessage(peer.app.channel == .standaloneHost ? "ScreenSwoop Host" : "ScreenSwoop")
                    )
                }
            }
            logger?("host start deferred due to peer ownership conflict: \(reason)")
            return
        }
        ownershipConflict = nil

        let runtime = profile.makeHostRuntime()
        do {
            displayLease = try claimHostLease(runtime: runtime)
        } catch {
            serviceError = LocalizedMessage(error: error)
            return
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

        let permanentPassword = sharedDefaults.string(forKey: Keys.permanentPassword) ?? ""
        let useTemporaryPassword = preferences.passwordMode == .temporary || permanentPassword.isEmpty
        let host = SwiftDeskHost(configuration: SwiftDeskHostConfiguration(
            files: files,
            identity: identity,
            hostName: hostName,
            port: desiredPort,
            password: useTemporaryPassword ? temporaryPassword : permanentPassword,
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
            listenerUsesTemporaryPassword = useTemporaryPassword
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

    /// One exclusive lease per Mac covers all host editions, including the sandboxed Store
    /// Basic host, so concurrent starts cannot both pass peer discovery and bind.
    private func claimHostLease(runtime: any HostRuntime) throws -> AnyObject {
        if let directory = profile.sharedIdentityDirectoryURL {
            return try SharedHostLease(directory: directory)
        }
        if runtime.edition == .full {
            return try FullHostLease()
        }
        let fallbackDirectory = profile.fallbackIdentityFileURL.deletingLastPathComponent()
        return try SharedHostLease(directory: fallbackDirectory, fileName: "basic-host.lock")
    }

    private func stopHost() async {
        serverID = nil
        listenerUsesTemporaryPassword = false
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
        preferences = Self.readHostPreferences(
            localDefaults: defaults, sharedDefaults: sharedDefaults,
            defaultIncoming: profile.product.channel == .direct
        )
        reconcile()
    }

    public func setPasswordMode(_ mode: HostPasswordMode) {
        sharedDefaults.set(mode.rawValue, forKey: Keys.passwordMode)
        reloadPolicy()
        SharedHostSettingsSignal.post()
    }

    public func setPermanentPassword(_ password: String) {
        sharedDefaults.set(password, forKey: Keys.permanentPassword)
        knownPermanentPassword = password
        permanentPasswordSet = !password.isEmpty
        reconcile()
        SharedHostSettingsSignal.post()
    }

    public func regenerateTemporaryPassword() {
        temporaryPassword = Self.generateTemporaryPassword()
        reconcile()
    }

    @discardableResult
    public func copyTemporaryPassword() -> Bool {
        applySharedSettingsIfNeeded()
        guard canCopyTemporaryPassword else { return false }
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(temporaryPassword, forType: .string)
    }

    public func setPermission(_ permission: IncomingPermission, enabled: Bool) {
        sharedDefaults.set(enabled, forKey: Keys.permissionPrefix + permission.rawValue)
        reloadPolicy()
        SharedHostSettingsSignal.post()
    }

    /// Applies a single-field change without touching settings other ScreenSwoop apps may have saved.
    public func setDirectAccessEnabled(_ enabled: Bool) {
        networkStore.setDirectAccessEnabled(enabled)
        reconcile()
        SharedHostSettingsSignal.post()
    }

    /// Writes only fields changed against `baseline`. Relay address and token are treated as one
    /// credential pair: they are written together, and a concurrent edit of either by another app
    /// is reported as `.conflict` instead of producing a mismatched server/token combination.
    @discardableResult
    public func saveNetworkSettings(_ settings: NetworkSettings, changingFrom baseline: NetworkSettings) -> NetworkSettingsSaveOutcome {
        let outcome = networkStore.save(settings, changingFrom: baseline)
        // A conflict may be our first observation of another app's change. Apply it to
        // the listener before a notification or poll can mistake it for an applied value.
        applySharedSettingsIfNeeded()
        if outcome == .applied { SharedHostSettingsSignal.post() }
        return outcome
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

    private func handleStandaloneControl(_ command: HostControlCommand) -> Bool {
        guard profile.product.channel == .standaloneHost, lifecycleActive else { return false }
        switch command {
        case .setIncoming(let enabled):
            guard preferences.incomingEnabled != enabled || (enabled && !isRunning && serviceError != nil) else { return true }
            setIncomingEnabled(enabled)
        case .requestPermission(let kind):
            // The system privacy prompt can outlive the control socket's deadline.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lifecycleActive else { return }
                NSApp.activate()
                _ = self.requestPermission(kind)
            }
        case .copyTemporaryPassword:
            return copyTemporaryPassword()
        case .regenerateTemporaryPassword:
            applySharedSettingsIfNeeded()
            guard usesTemporaryPassword else { return false }
            regenerateTemporaryPassword()
        case .disconnect(let id):
            guard hostServer != nil, activeSessions.contains(where: { $0.id == id }) else { return false }
            disconnectSession(id)
        case .disconnectAll:
            disconnectAllSessions()
        case .quit:
            guard let quitStandaloneHost else { return false }
            quitStandaloneHost()
        case .restart:
            return profile.relaunchApp?() ?? false
        case .setLaunchAtLogin(let enabled):
            return setStandaloneLoginItemEnabled?(enabled) ?? false
        }
        return true
    }

    private func startStatusServerIfNeeded() {
        guard statusServer == nil else { return }
        let snapshotBox = StatusSnapshotBox(initial: buildCurrentStatusSnapshot(), runtime: hostRuntime)
        statusServer = LocalHostStatusServer(bundleIDs: profile.bundleIdentifiers) { snapshotBox.snapshot }
        guard statusServer != nil else { return }
        statusTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                snapshotBox.update(self.buildCurrentStatusSnapshot(), runtime: self.hostRuntime)
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func buildCurrentStatusSnapshot() -> LocalHostStatusSnapshot {
        let isStandalone = profile.product.channel == .standaloneHost
        return LocalHostStatusSnapshot(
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
            allowsInput: preferences.permissions[IncomingPermission.keyboard.rawValue],
            awaitingStoreRelease: isStandalone &&
                preferences.incomingEnabled && networkSettings.directAccessEnabled &&
                (handoff == .waitForViewer || handoff == .waitForRelease),
            incomingEnabled: isStandalone ? preferences.incomingEnabled : nil,
            // Store advertises client support. Standalone advertises its open control socket.
            controlAvailable: isStandalone ? controlServer != nil : (profile.product.channel == .appStore ? true : nil),
            sessions: isStandalone ? activeSessions.prefix(32).map {
                LocalHostSession(
                    id: $0.id,
                    clientName: String(decoding: $0.clientName.utf8.prefix(192), as: UTF8.self),
                    clientDeviceID: String(decoding: $0.clientDeviceID.utf8.prefix(64), as: UTF8.self)
                )
            } : nil,
            launchAtLogin: isStandalone ? standaloneLoginItemEnabled?() : nil,
            relayConnected: isStandalone ? relayConnected : nil,
            hasServiceError: isStandalone ? serviceError != nil : nil,
            isUsingTemporaryPassword: isStandalone ? usesTemporaryPassword : nil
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
                // Fallback for shared-settings changes if the defaults notification was missed.
                if self.reloadSharedState(), self.lifecycleActive {
                    self.reconcile()
                    continue
                }
                await self.refreshPeerHosts()
            }
        }
    }

    private static func readHostPreferences(localDefaults: UserDefaults, sharedDefaults: UserDefaults, defaultIncoming: Bool) -> HostPreferences {
        let incoming = localDefaults.object(forKey: Keys.incomingEnabled) as? Bool ?? defaultIncoming
        let mode = HostPasswordMode(rawValue: sharedDefaults.string(forKey: Keys.passwordMode) ?? "") ?? .both
        var perms: [String: Bool] = [:]
        for perm in IncomingPermission.allCases {
            perms[perm.rawValue] = sharedDefaults.object(forKey: Keys.permissionPrefix + perm.rawValue) as? Bool ?? true
        }
        return HostPreferences(incomingEnabled: incoming, passwordMode: mode, permissions: perms)
    }
}

private final class StatusSnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var source: (LocalHostStatusSnapshot, any HostRuntime)

    init(initial: LocalHostStatusSnapshot, runtime: any HostRuntime) {
        source = (initial, runtime)
    }

    var snapshot: LocalHostStatusSnapshot {
        let (cached, runtime) = lock.withLock { source }
        var result = cached
        // Preflight only on the socket queue, after peer verification. The Host
        // window may be closed for the entire time permissions are changing.
        if result.edition == .full {
            result.permissionState = runtime.permissionState()
        }
        return result
    }

    func update(_ next: LocalHostStatusSnapshot, runtime: any HostRuntime) {
        lock.withLock { source = (next, runtime) }
    }
}

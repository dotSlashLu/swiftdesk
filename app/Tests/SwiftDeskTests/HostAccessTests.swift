import XCTest
import SwiftDeskCore
import SwiftDeskHostIntegration
@testable import SwiftDesk

final class HostAccessTests: XCTestCase {
    func testManagedHostRequiresVerifiedRunningStandaloneButMayBePaused() {
        func managed(channel: DistributionChannel = .standaloneHost, running: Bool = true,
                     trust: AppSignatureTrust = .verified(teamID: "test"), pid: Int32 = 99,
                     controls: Bool? = true, incoming: Bool? = false) -> ManagedHost? {
            let app = DiscoveredScreenSwoopApp(channel: channel, bundleIdentifier: "test.host",
                bundleURL: URL(fileURLWithPath: "/test.app"), isRunning: running, runningPID: pid, trust: trust)
            let status = LocalHostStatusSnapshot(
                bundleIdentifier: app.bundleIdentifier, channel: channel, edition: .full, pid: 99,
                isSharing: incoming == true, listeningPort: nil, activeSessionCount: 0,
                bonjourAdvertising: false, relayConfigured: false, deviceID: "test", capabilities: .fullDefault,
                permissionState: .init(screenRecording: false, accessibility: false, postEvents: false),
                incomingEnabled: incoming, controlAvailable: controls)
            return ManagedHost(PeerHostOverview(app: app, status: status))
        }
        XCTAssertEqual(managed()?.statusTitle, "Hosting paused")
        XCTAssertEqual(managed(incoming: true)?.statusTitle, "Screen sharing needs permission")
        XCTAssertNil(managed(channel: .direct))
        XCTAssertNil(managed(running: false))
        XCTAssertNil(managed(trust: .untrusted(reason: "wrong team")))
        XCTAssertNil(managed(pid: 100))
        XCTAssertNil(managed(controls: nil))
        XCTAssertNil(managed(controls: false))
        XCTAssertNil(managed(incoming: nil))
    }

    @MainActor
    func testManagedPermissionSetupDoesNotChangeStoreGrantsOrFallBackToLocalControl() async throws {
        let suite = "HostAccessTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let core = CoreClient(profile: .syntheticFallback(channel: .appStore), defaults: defaults)
        let local = HostAccess(core: core, defaults: nil)
        let managed = HostAccess(core: core, defaults: nil, hostPID: 99)
        local.applySnapshot(snapshot(screen: false, accessibility: false, input: false))
        managed.applySnapshot(snapshot(screen: true, accessibility: false, input: false))
        XCTAssertEqual(local.supportedPermissions, [.screenRecording])
        XCTAssertEqual(managed.supportedPermissions, [.screenRecording, .accessibility])
        XCTAssertEqual(managed.expanded, .accessibility)
        XCTAssertEqual(local.expanded, .screenRecording)
        XCTAssertFalse(local.isReadyForEmbeddedHost)
        core.connect()
        let accepted = await core.controlHost(.setIncoming(true), pid: 99)
        XCTAssertFalse(accepted)
        XCTAssertEqual(core.status?.hostingPaused, true)
        await core.shutdownCore()
    }

    func testExternalSharingRequiresHostGrantsEvenWithFullCapabilities() {
        func sharing(_ grants: HostPermissionState?, allowsInput: Bool? = true) -> ExternalHostSharing {
            ExternalHostSharing(LocalHostStatusSnapshot(
                bundleIdentifier: "test.host", channel: .standaloneHost, edition: .full,
                isSharing: true, listeningPort: 24800, activeSessionCount: 0,
                bonjourAdvertising: false, relayConfigured: false, deviceID: "test",
                capabilities: .fullDefault, permissionState: grants, allowsInput: allowsInput
            ))
        }

        XCTAssertEqual(sharing(nil), .unknown)
        for screen in [false, true] {
            for accessibility in [false, true] {
                for postEvents in [false, true] {
                    let grants = HostPermissionState(screenRecording: screen, accessibility: accessibility, postEvents: postEvents)
                    switch (screen, accessibility, postEvents) {
                    case (false, _, _): XCTAssertEqual(sharing(grants), .needsScreen)
                    case (true, _, false): XCTAssertEqual(sharing(grants), .needsControl)
                    case (true, false, true): XCTAssertEqual(sharing(grants), .needsAppControl)
                    case (true, true, true): XCTAssertEqual(sharing(grants), .full)
                    }
                    XCTAssertEqual(HostPermissionSnapshot(grants).granted(.accessibility), accessibility && postEvents)
                    XCTAssertEqual(HostPermissionSnapshot(grants).granted(.screenRecording), screen)
                    XCTAssertEqual(sharing(grants, allowsInput: false), screen ? .inputDisabled : .needsScreen)
                }
            }
        }
        let allowed = HostPermissionState(screenRecording: true, accessibility: true, postEvents: true)
        XCTAssertEqual(sharing(allowed, allowsInput: nil), .unknown)
        XCTAssertEqual(sharing(allowed).title, "Full sharing is active.")
        XCTAssertEqual(ExternalHostSharing.needsScreen.title, "Screen sharing needs permission")
        XCTAssertEqual(ExternalHostSharing.needsControl.title, "Ready for view-only sharing")
    }

    private func snapshot(screen: Bool, accessibility: Bool, input: Bool) -> HostPermissionSnapshot {
        HostPermissionSnapshot(screenRecording: screen, accessibility: accessibility, inputControl: input)
    }

    func testNativePermissionsEnableRemoteControl() {
        let status = snapshot(screen: true, accessibility: true, input: true)
        XCTAssertTrue(status.readyForControl)
        XCTAssertEqual(status.summary, "Ready for remote control")
    }

    func testScreenAndControlPermissionsStayIndependent() {
        let viewOnly = snapshot(screen: true, accessibility: false, input: false)
        XCTAssertTrue(viewOnly.granted(.screenRecording))
        XCTAssertFalse(viewOnly.readyForControl)
        XCTAssertEqual(viewOnly.summary, "Ready for view-only sharing")
        let noScreen = snapshot(screen: false, accessibility: true, input: true)
        XCTAssertTrue(noScreen.granted(.accessibility))
        XCTAssertFalse(noScreen.readyForControl)
        XCTAssertEqual(noScreen.summary, "Screen sharing needs permission")
    }

    func testAppControlAloneDoesNotClaimKeyboardReadiness() {
        let status = snapshot(screen: true, accessibility: true, input: false)
        XCTAssertFalse(status.granted(.accessibility))
        XCTAssertFalse(status.readyForControl)
    }

    @MainActor
    func testAppControlWithoutPostEventAccessShowsReopenGuidance() async {
        let access = HostAccess(core: CoreClient(), defaults: nil)

        access.applySnapshot(snapshot(screen: true, accessibility: false, input: false))
        XCTAssertTrue(access.offersPermissionRequest(.accessibility))
        XCTAssertFalse(access.showsReopenGuidance(for: .accessibility))

        access.applySnapshot(snapshot(screen: true, accessibility: true, input: false))
        XCTAssertTrue(access.showsReopenGuidance(for: .accessibility))
        XCTAssertFalse(access.showsReopenGuidance(for: .screenRecording))

        access.applySnapshot(snapshot(screen: true, accessibility: true, input: true))
        XCTAssertFalse(access.offersPermissionRequest(.accessibility))
        XCTAssertFalse(access.showsReopenGuidance(for: .accessibility))
    }

    @MainActor
    func testPendingPermissionOffersSettingsInsteadOfRepeatingPrompt() async throws {
        let suite = "SwiftDeskTests.HostAccess.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.register(defaults: ["hostSetup.pending": HostPermission.accessibility.rawValue])
        let access = HostAccess(core: CoreClient(), defaults: defaults)

        access.applySnapshot(snapshot(screen: false, accessibility: false, input: false))
        XCTAssertFalse(access.offersPermissionRequest(.accessibility))
        XCTAssertTrue(access.showsReopenGuidance(for: .accessibility))
        XCTAssertTrue(access.offersPermissionRequest(.screenRecording))

        access.applySnapshot(snapshot(screen: true, accessibility: false, input: true))
        XCTAssertEqual(access.snapshot?.nextInputRequest, .appControl)
        XCTAssertEqual(access.snapshot?.partialInputStatus, "App control access is missing.")
        XCTAssertTrue(access.offersPermissionRequest(.accessibility))
        XCTAssertFalse(access.snapshot?.readyForControl == true)

        access.applySnapshot(snapshot(screen: true, accessibility: true, input: false))
        XCTAssertEqual(access.snapshot?.nextInputRequest, .postEvents)
        XCTAssertEqual(access.snapshot?.partialInputStatus, "Keyboard and mouse access is missing.")
        XCTAssertTrue(access.offersPermissionRequest(.accessibility))

        access.applySnapshot(snapshot(screen: true, accessibility: true, input: true))
        XCTAssertNil(access.snapshot?.nextInputRequest)
        XCTAssertNil(access.snapshot?.partialInputStatus)
        XCTAssertNil(access.pendingPermission)
    }

    func testIncompletePermissionReplyCannotDecodeAsAllowed() {
        let incomplete = Data(#"{"screen_recording":true,"accessibility":true}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(HostPermissionSnapshot.self, from: incomplete))
    }

    func testOnlyNativePermissionsAreOffered() {
        XCTAssertEqual(HostPermission.allCases, [.screenRecording, .accessibility])
        XCTAssertFalse(NetworkSettings().lanDiscoveryEnabled)
    }

    @MainActor
    func testDisconnectClearsReadinessAndKeepsSetupLocation() async {
        let core = CoreClient()
        core.isPreview = true
        let access = HostAccess(core: core, defaults: nil)
        access.usePreview(snapshot(screen: true, accessibility: true, input: true))
        access.expanded = .accessibility
        access.disconnected()
        XCTAssertNil(access.snapshot)
        XCTAssertNil(access.lastChecked)
        XCTAssertEqual(access.expanded, .accessibility)
        access.request(.screenRecording)
        XCTAssertNil(access.requesting)
        XCTAssertNil(access.pendingPermission)
    }

    @MainActor
    func testGuidedSetupAutoAdvancesToControlAndCollapsesWhenReady() async {
        let core = CoreClient()
        core.isPreview = true
        let access = HostAccess(core: core, defaults: nil)
        XCTAssertEqual(access.expanded, .screenRecording)

        access.applySnapshot(snapshot(screen: false, accessibility: false, input: false))
        XCTAssertEqual(access.expanded, .screenRecording)

        access.applySnapshot(snapshot(screen: true, accessibility: false, input: false))
        XCTAssertEqual(access.expanded, .accessibility)

        access.applySnapshot(snapshot(screen: true, accessibility: true, input: true))
        XCTAssertNil(access.expanded)
    }

    func testOnboardingPolicyOnlyShowsForFreshUsers() {
        XCTAssertTrue(OnboardingPolicy.shouldShow(
            completed: false, hasSavedHosts: false, previousPeerID: "", hostReadyForControl: false
        ))
        XCTAssertFalse(OnboardingPolicy.shouldShow(
            completed: true, hasSavedHosts: false, previousPeerID: "", hostReadyForControl: false
        ))
        XCTAssertFalse(OnboardingPolicy.shouldShow(
            completed: false, hasSavedHosts: true, previousPeerID: "", hostReadyForControl: false
        ))
        XCTAssertFalse(OnboardingPolicy.shouldShow(
            completed: false, hasSavedHosts: false, previousPeerID: "160634991", hostReadyForControl: false
        ))
        XCTAssertFalse(OnboardingPolicy.shouldShow(
            completed: false, hasSavedHosts: false, previousPeerID: "", hostReadyForControl: true
        ))
    }

    @MainActor
    func testPreviewSetIncomingEnabledUpdatesHostStatus() async {
        let core = CoreClient()
        core.isPreview = true
        core.usePreviewStatus(incomingEnabled: true)
        XCTAssertEqual(core.status?.hostingPaused, false)

        core.setIncomingEnabled(false)
        XCTAssertEqual(core.status?.hostingPaused, true)
        XCTAssertEqual(core.status?.hostRunning, false)

        core.setIncomingEnabled(true)
        XCTAssertEqual(core.status?.hostingPaused, false)
        XCTAssertEqual(core.status?.hostRunning, true)
    }
}

import XCTest
@testable import SwiftDesk

final class HostAccessTests: XCTestCase {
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

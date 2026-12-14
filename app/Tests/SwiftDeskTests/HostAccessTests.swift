import XCTest
@testable import SwiftDesk

final class HostAccessTests: XCTestCase {
    private func snapshot(screen: Bool, accessibility: Bool, input: Bool, helper: Bool = false) -> HostPermissionSnapshot {
        HostPermissionSnapshot(screenRecording: screen, accessibility: accessibility, inputControl: input,
                               helperInstalled: helper,
                               keyboard: LoginHelperPermission(helperAvailable: helper, ready: helper, canRequest: false, message: nil))
    }

    func testOptionalHelperNeverBlocksUnlockedRemoteControl() {
        let status = snapshot(screen: true, accessibility: true, input: true)
        XCTAssertTrue(status.readyForControl)
        XCTAssertFalse(status.granted(.loginHelper))
        XCTAssertEqual(status.summary, "Ready for remote control")
    }

    func testScreenAndControlPermissionsStayIndependent() {
        let viewOnly = snapshot(screen: true, accessibility: false, input: false)
        XCTAssertTrue(viewOnly.granted(.screenRecording))
        XCTAssertFalse(viewOnly.readyForControl)
        XCTAssertEqual(viewOnly.summary, "Ready for view-only sharing")
        let noScreen = snapshot(screen: false, accessibility: true, input: true, helper: true)
        XCTAssertTrue(noScreen.granted(.accessibility))
        XCTAssertFalse(noScreen.readyForControl)
        XCTAssertEqual(noScreen.summary, "Screen sharing needs permission")
    }

    func testAppControlAloneDoesNotClaimKeyboardReadiness() {
        let status = snapshot(screen: true, accessibility: true, input: false)
        XCTAssertFalse(status.granted(.accessibility))
        XCTAssertFalse(status.readyForControl)
    }

    func testIncompletePermissionReplyCannotDecodeAsAllowed() {
        let incomplete = Data(#"{"screen_recording":true,"accessibility":true}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(HostPermissionSnapshot.self, from: incomplete))
    }

    func testTemporaryHelperDoesNotClaimInstalledLockScreenAccess() {
        let status = HostPermissionSnapshot(
            screenRecording: true, accessibility: true, inputControl: true, helperInstalled: false,
            keyboard: LoginHelperPermission(helperAvailable: true, ready: true, canRequest: false, message: nil)
        )
        XCTAssertFalse(status.granted(.loginHelper))
        XCTAssertTrue(status.readyForControl)
    }

    @MainActor
    func testDisconnectClearsReadinessAndKeepsSetupLocation() async {
        let core = CoreClient()
        core.isPreview = true
        let access = HostAccess(core: core, defaults: nil)
        access.usePreview(snapshot(screen: true, accessibility: true, input: true))
        access.expanded = .loginHelper
        access.disconnected()
        XCTAssertNil(access.snapshot)
        XCTAssertNil(access.lastChecked)
        XCTAssertEqual(access.expanded, .loginHelper)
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

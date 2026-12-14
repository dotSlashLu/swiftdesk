import XCTest
@testable import SwiftDesk

@MainActor
final class RemoteAudioTests: XCTestCase {
    func testDefaultRemoteAudioPreferenceDefaultsToEnabled() {
        XCTAssertEqual(RemoteAudioPreference.storageKey, "defaultRemoteAudioEnabled")
        XCTAssertTrue(RemoteAudioPreference.defaultValue)
    }

    func testSessionAudioToggleAndResetOnClose() {
        let client = CoreClient()
        client.isPreview = true
        client.usePreviewStatus()
        client.simulatePreviewSessionConnected(session: UUID())

        XCTAssertTrue(client.remoteAudioAllowed)
        XCTAssertTrue(client.sessionAudioEnabled)

        client.setSessionAudioEnabled(false)
        XCTAssertFalse(client.sessionAudioEnabled)

        client.setSessionAudioEnabled(true)
        XCTAssertTrue(client.sessionAudioEnabled)

        client.setSessionAudioEnabled(false)
        client.closeSession()
        XCTAssertTrue(client.remoteAudioAllowed)
        XCTAssertEqual(client.sessionAudioEnabled, RemoteAudioPreference.defaultValue)
    }

    func testAudioStringsAreLocalizedAcrossAllLanguages() {
        let keys = [
            "Audio",
            "Enable remote audio by default",
            "Mute Audio",
            "Unmute Audio",
            "Audio Disabled",
            "Audio is disabled by the remote Mac.",
        ]
        for language in AppLanguage.supported {
            let l10n = Localization(language)
            for key in keys {
                let value = l10n(key)
                XCTAssertFalse(value.isEmpty, "\(language.rawValue) missing \(key)")
                if language == .simplifiedChinese {
                    XCTAssertNotEqual(value, key, "zh-Hans should translate \(key)")
                }
            }
        }
    }
}

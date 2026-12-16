import XCTest
@testable import SwiftDesk

final class LocalizationTests: XCTestCase {
    func testLocalizedProductNameAndLoginItem() {
        for language in AppLanguage.supported {
            let name = language == .simplifiedChinese ? "随屏" : language == .traditionalChinese ? "隨屏" : "ScreenSwoop"
            let l10n = Localization(language)
            XCTAssertEqual(l10n("ScreenSwoop"), name)
            XCTAssertTrue(l10n("Open ScreenSwoop at login").contains(name))
            XCTAssertTrue(l10n("Quit ScreenSwoop").contains(name))
        }
    }

    func testSystemLanguageMatchesRegionalAndScriptVariants() {
        let examples: [(String, AppLanguage)] = [
            ("zh-CN", .simplifiedChinese), ("zh-SG", .simplifiedChinese),
            ("zh-TW", .traditionalChinese), ("zh-HK", .traditionalChinese),
            ("zh-Hant-MO", .traditionalChinese), ("zh-Hans-HK", .simplifiedChinese),
            ("ja-JP", .japanese), ("en-GB", .english), ("de-AT", .german), ("fr-CA", .french),
        ]
        for (identifier, expected) in examples {
            XCTAssertEqual(AppLanguage.system.resolved(for: identifier), expected, identifier)
        }
    }

    func testUnsupportedSystemLanguageFallsBackToEnglishAndPreferenceTakesPrecedence() {
        XCTAssertEqual(Localization(.system, preferredLanguage: "es-MX")("Language"), "Language")
        XCTAssertEqual(Localization(.system, preferredLanguage: nil).language, .english)
        XCTAssertEqual(Localization(.german, preferredLanguage: "ja-JP")("Language"), "Sprache")
    }

    func testEveryLanguageBundleProvidesSettingsAndFormatsSessionLabels() {
        let examples: [(AppLanguage, String, String)] = [
            (.simplifiedChinese, "跟随系统", "显示器 2 · 1920 × 1080"),
            (.traditionalChinese, "跟隨系統", "顯示器 2 · 1920 × 1080"),
            (.japanese, "システム設定に従う", "ディスプレイ 2 · 1920 × 1080"),
            (.english, "Follow System", "Display 2 · 1920 × 1080"),
            (.german, "Systemsprache verwenden", "Bildschirm 2 · 1920 × 1080"),
            (.french, "Suivre le système", "Écran 2 · 1920 × 1080"),
        ]
        for (language, followSystem, display) in examples {
            let l10n = Localization(language)
            XCTAssertEqual(l10n("Follow System"), followSystem)
            XCTAssertEqual(l10n("Display %@ · %@ × %@", "2", "1920", "1080"), display)
        }
    }

    func testExistingErrorCanBeRenderedInAnotherLanguage() {
        let error = LocalizedMessage("Couldn’t check permissions. %@", "Not connected to the ScreenSwoop core")
        XCTAssertEqual(Localization(.english).message(error),
                       "Couldn’t check permissions. Not connected to the ScreenSwoop core")
        XCTAssertEqual(Localization(.simplifiedChinese).message(error),
                       "无法检查权限。尚未连接到随屏连接服务")
        XCTAssertEqual(Localization(.french).message(LocalizedMessage("ID does not exist")), "Cet identifiant n’existe pas")
        XCTAssertEqual(Localization(.french).message(LocalizedMessage("Diagnostic at 45%")), "Diagnostic at 45%")
    }
}

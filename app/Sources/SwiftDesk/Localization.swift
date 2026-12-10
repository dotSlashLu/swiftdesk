import Foundation
import SwiftUI

enum AppLanguage: String, CaseIterable {
    case system
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case japanese = "ja"
    case english = "en"
    case german = "de"
    case french = "fr"

    static let storageKey = "appLanguage"
    static let supported = allCases.filter { $0 != .system }

    var name: String {
        switch self {
        case .system: "Follow System"
        case .simplifiedChinese: "简体中文"
        case .traditionalChinese: "繁體中文"
        case .japanese: "日本語"
        case .english: "English"
        case .german: "Deutsch"
        case .french: "Français"
        }
    }

    func resolved(for preferredLanguage: String?) -> AppLanguage {
        guard self == .system else { return self }
        guard let preferredLanguage else { return .english }
        let language = Locale(identifier: preferredLanguage).language
        switch language.languageCode?.identifier {
        case "zh": return language.script?.identifier == "Hant" ? .traditionalChinese : .simplifiedChinese
        case "ja": return .japanese
        case "de": return .german
        case "fr": return .french
        default: return .english
        }
    }
}

struct Localization {
    let language: AppLanguage
    let locale: Locale
    private let bundle: Bundle?

    private static let bundles: [AppLanguage: Bundle] = {
        // The app bundle ships the same .lproj directories SwiftPM uses in tests and swift run.
        let resources = Bundle.main.url(forResource: "en", withExtension: "lproj") == nil ? Bundle.module : Bundle.main
        return Dictionary(uniqueKeysWithValues: AppLanguage.supported.compactMap { language in
            let url = resources.url(forResource: language.rawValue, withExtension: "lproj")
                ?? resources.url(forResource: language.rawValue.lowercased(), withExtension: "lproj")
            guard let url, let bundle = Bundle(url: url) else { return nil }
            return (language, bundle)
        })
    }()

    init(_ preference: AppLanguage, preferredLanguage: String? = Locale.preferredLanguages.first) {
        language = preference.resolved(for: preferredLanguage)
        locale = Locale(identifier: language.rawValue)
        bundle = Self.bundles[language]
    }

    func callAsFunction(_ key: String, _ arguments: String...) -> String {
        format(key, arguments: arguments)
    }

    func message(_ message: LocalizedMessage) -> String {
        format(message.key, arguments: message.arguments.map(self.message))
    }

    private func format(_ key: String, arguments: [String]) -> String {
        let english = Self.bundles[.english]?.localizedString(forKey: key, value: key, table: nil) ?? key
        let translation = bundle?.localizedString(forKey: key, value: english, table: nil) ?? english
        guard !arguments.isEmpty else { return translation }
        return String(format: translation, locale: locale, arguments: arguments)
    }
}

/// Defers rendering so an existing error can be relocalized when the user changes languages.
struct LocalizedMessage: Equatable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    let key: String
    let arguments: [LocalizedMessage]

    init(_ key: String, _ arguments: LocalizedMessage...) {
        self.key = key
        self.arguments = arguments
    }

    init(stringLiteral value: String) { self.init(value) }

    init(error: Error) {
        self = (error as? CoreError)?.message ?? LocalizedMessage(error.localizedDescription)
    }

    var isEmpty: Bool { key.isEmpty }
    var description: String { Localization(.english).message(self) }
}

private struct LocalizationKey: EnvironmentKey {
    static let defaultValue = Localization(.system)
}

extension EnvironmentValues {
    var l10n: Localization {
        get { self[LocalizationKey.self] }
        set { self[LocalizationKey.self] = newValue }
    }
}

private struct AppLocalization: ViewModifier {
    @AppStorage(AppLanguage.storageKey) private var preference = AppLanguage.system
    @State private var preferredLanguage = Locale.preferredLanguages.first

    func body(content: Content) -> some View {
        let l10n = Localization(preference, preferredLanguage: preferredLanguage)
        content
            .environment(\.l10n, l10n)
            .environment(\.locale, l10n.locale)
            .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
                preferredLanguage = Locale.preferredLanguages.first
            }
    }
}

extension View {
    func appLocalized() -> some View { modifier(AppLocalization()) }
}

import AppKit
import Foundation
import SwiftUI

public enum AppLanguage: String, CaseIterable {
    case system
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case japanese = "ja"
    case english = "en"
    case german = "de"
    case french = "fr"

    public static let storageKey = "appLanguage"
    public static let supported = allCases.filter { $0 != .system }

    public var name: String {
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

    public func resolved(for preferredLanguage: String?) -> AppLanguage {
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

public struct Localization {
    public let language: AppLanguage
    public let locale: Locale
    private let bundle: Bundle?

    private static let bundles: [AppLanguage: Bundle] = {
        #if SWIFT_PACKAGE
        let resources = Bundle.main.url(forResource: "en", withExtension: "lproj") == nil ? Bundle.module : Bundle.main
        #else
        let resources = Bundle.main
        #endif
        return Dictionary(uniqueKeysWithValues: AppLanguage.supported.compactMap { language in
            let url = resources.url(forResource: language.rawValue, withExtension: "lproj")
                ?? resources.url(forResource: language.rawValue.lowercased(), withExtension: "lproj")
            guard let url, let bundle = Bundle(url: url) else { return nil }
            return (language, bundle)
        })
    }()

    public init(_ preference: AppLanguage, preferredLanguage: String? = Locale.preferredLanguages.first) {
        language = preference.resolved(for: preferredLanguage)
        locale = Locale(identifier: language.rawValue)
        bundle = Self.bundles[language]
    }

    public func callAsFunction(_ key: String, _ arguments: String...) -> String {
        format(key, arguments: arguments)
    }

    public func message(_ message: LocalizedMessage) -> String {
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
public struct LocalizedMessage: Equatable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let key: String
    public let arguments: [LocalizedMessage]

    public init(_ key: String, _ arguments: LocalizedMessage...) {
        self.key = key
        self.arguments = arguments
    }

    public init(stringLiteral value: String) { self.init(value) }

    public init(error: Error) {
        if let localizable = error as? LocalizedMessageConvertible {
            self = localizable.localizedMessage
        } else {
            self = LocalizedMessage(error.localizedDescription)
        }
    }

    public var isEmpty: Bool { key.isEmpty }
    public var description: String { Localization(.english).message(self) }
}

public protocol LocalizedMessageConvertible {
    var localizedMessage: LocalizedMessage { get }
}

private struct LocalizationKey: EnvironmentKey {
    static let defaultValue = Localization(.system)
}

public extension EnvironmentValues {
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

public extension View {
    func appLocalized() -> some View { modifier(AppLocalization()) }
}

public enum AppIcons {
    private static let resources: Bundle = {
        #if SWIFT_PACKAGE
        if Bundle.main.bundleURL.pathExtension == "app",
           Bundle.main.url(forResource: "BrandMark", withExtension: "pdf") != nil {
            return Bundle.main
        }
        return Bundle.module
        #else
        return Bundle.main
        #endif
    }()

    public static let brandMark = resources.image(forResource: "BrandMark")
    public static let applicationIcon = resources.image(forResource: "AppIcon")
    public static let menuBarIcon: Image = {
        guard let icon = resources.image(forResource: "MenuBarIcon") else {
            return Image(systemName: "display")
        }
        icon.isTemplate = true
        return Image(nsImage: icon)
    }()
}

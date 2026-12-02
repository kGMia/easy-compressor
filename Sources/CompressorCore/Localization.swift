import Foundation
import os

public enum AppLanguage: String, CaseIterable, Codable, Identifiable, Sendable {
    case system = "system"
    case simplifiedChinese = "zh-Hans"
    case traditionalChineseTaiwan = "zh-Hant"
    case english = "en"

    public var id: Self { self }

    public var locale: Locale {
        switch self {
        case .system: .autoupdatingCurrent
        case .simplifiedChinese: Locale(identifier: "zh-Hans")
        case .traditionalChineseTaiwan: Locale(identifier: "zh-Hant")
        case .english: Locale(identifier: "en")
        }
    }

    public var displayName: String {
        switch self {
        case .system: L10n.tr("跟随系统")
        case .simplifiedChinese: "简体中文"
        case .traditionalChineseTaiwan: "繁體中文（台灣）"
        case .english: "English"
        }
    }
}

public enum L10n {
    public static let defaultsKey = "appLanguage"
    private static let state = OSAllocatedUnfairLock<AppLanguage>(initialState: .system)

    public static var currentLanguage: AppLanguage {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }

    @discardableResult
    public static func loadSavedLanguage() -> AppLanguage {
        let saved = UserDefaults.standard.string(forKey: defaultsKey)
            .flatMap(AppLanguage.init(rawValue:)) ?? .system
        currentLanguage = saved
        return saved
    }

    public static func setLanguage(_ language: AppLanguage) {
        currentLanguage = language
        let defaults = UserDefaults.standard
        defaults.set(language.rawValue, forKey: defaultsKey)
        if language == .system {
            defaults.removeObject(forKey: "AppleLanguages")
        } else {
            defaults.set([language.rawValue], forKey: "AppleLanguages")
        }
    }

    private static var activeBundle: Bundle {
        let lang = currentLanguage
        guard lang != .system else { return .main }
        let candidates: [String] = switch lang {
        case .traditionalChineseTaiwan: ["zh-Hant", "zh-Hant-TW", "zh_TW"]
        case .simplifiedChinese: ["zh-Hans", "zh-Hans-CN", "zh_CN"]
        case .english: ["en", "Base"]
        case .system: []
        }
        for code in candidates {
            if let path = Bundle.main.path(forResource: code, ofType: "lproj"),
               let bundle = Bundle(path: path) {
                return bundle
            }
        }
        return .main
    }

    public static func tr(_ key: String) -> String {
        activeBundle.localizedString(forKey: key, value: key, table: nil)
    }

    public static func fmt(_ key: String, _ args: any CVarArg...) -> String {
        let format = tr(key)
        return String(format: format, locale: currentLanguage.locale, arguments: args)
    }
}

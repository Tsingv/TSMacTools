import Foundation

public enum AppLanguage: String, Codable, Equatable, CaseIterable, Sendable {
    case english = "en"
    case simplifiedChinese = "zh-Hans"

    public static func resolved(from preferredLanguages: [String] = Locale.preferredLanguages) -> AppLanguage {
        for identifier in preferredLanguages {
            let normalized = identifier.lowercased()
            if normalized.hasPrefix("zh") {
                return .simplifiedChinese
            }
            if normalized.hasPrefix("en") {
                return .english
            }
        }
        return .english
    }
}

public enum AppLanguagePreference: String, Codable, Equatable, CaseIterable, Sendable {
    case system = "system"
    case english = "en"
    case simplifiedChinese = "zh-Hans"

    public var displayName: String {
        switch self {
        case .system:
            return L10n.tr("Follow System", zh: "跟随系统")
        case .english:
            return "English"
        case .simplifiedChinese:
            return "简体中文"
        }
    }

    public func resolvedLanguage(preferredLanguages: [String] = Locale.preferredLanguages) -> AppLanguage {
        switch self {
        case .system:
            return AppLanguage.resolved(from: preferredLanguages)
        case .english:
            return .english
        case .simplifiedChinese:
            return .simplifiedChinese
        }
    }
}

public extension Notification.Name {
    static let macToolsLanguageDidChange = Notification.Name("local.clearain.MacTools.languageDidChange")
}

public final class L10n: @unchecked Sendable {
    public static let shared = L10n()

    private let lock = NSLock()
    private var _preference: AppLanguagePreference = .system
    private var _overrideLanguage: AppLanguage?

    private init() {}

    public static var preference: AppLanguagePreference {
        shared.preference
    }

    public static var currentLanguage: AppLanguage {
        shared.currentLanguage
    }

    public static var isSimplifiedChinese: Bool {
        currentLanguage == .simplifiedChinese
    }

    public static var locale: Locale {
        switch currentLanguage {
        case .english:
            return Locale(identifier: "en_US")
        case .simplifiedChinese:
            return Locale(identifier: "zh_Hans_CN")
        }
    }

    public var preference: AppLanguagePreference {
        lock.lock()
        defer { lock.unlock() }
        return _preference
    }

    public var currentLanguage: AppLanguage {
        lock.lock()
        let override = _overrideLanguage
        let pref = _preference
        lock.unlock()
        if let override {
            return override
        }
        return pref.resolvedLanguage()
    }

    @discardableResult
    public static func setPreference(_ preference: AppLanguagePreference) -> Bool {
        shared.setPreference(preference)
    }

    @discardableResult
    public func setPreference(_ preference: AppLanguagePreference) -> Bool {
        lock.lock()
        let previousEffective = _overrideLanguage ?? _preference.resolvedLanguage()
        let changedPreference = _preference != preference
        _preference = preference
        let newEffective = _overrideLanguage ?? _preference.resolvedLanguage()
        lock.unlock()

        if previousEffective != newEffective {
            notifyLanguageChanged()
            return true
        }
        return changedPreference
    }

    /// Forces a specific language regardless of system locale or configuration (useful for previews and tests).
    public static func setOverride(_ language: AppLanguage?) {
        shared.setOverride(language)
    }

    public func setOverride(_ language: AppLanguage?) {
        lock.lock()
        let previousEffective = _overrideLanguage ?? _preference.resolvedLanguage()
        _overrideLanguage = language
        let newEffective = _overrideLanguage ?? _preference.resolvedLanguage()
        lock.unlock()

        if previousEffective != newEffective {
            notifyLanguageChanged()
        }
    }

    private func notifyLanguageChanged() {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: .macToolsLanguageDidChange, object: self)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .macToolsLanguageDidChange, object: self)
            }
        }
    }

    /// Returns the localized string for the active app language.
    public static func tr(_ english: String, zh simplifiedChinese: String) -> String {
        switch currentLanguage {
        case .english:
            return english
        case .simplifiedChinese:
            return simplifiedChinese
        }
    }

    /// Formats a localized string using printf-style placeholders.
    public static func format(_ english: String, zh simplifiedChinese: String, _ arguments: CVarArg...) -> String {
        let template = tr(english, zh: simplifiedChinese)
        return String(format: template, locale: locale, arguments: arguments)
    }
}

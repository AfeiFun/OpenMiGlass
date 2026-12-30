import Foundation

public enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case zhHans = "zh-Hans"
    case en

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: return L("跟随系统", "System Default")
        case .zhHans: return "简体中文"
        case .en: return "English"
        }
    }
}

/// 跨 macOS / iOS 共享的轻量级中英双语引擎（默认跟随系统语言，支持应用内实时切换）
public enum L10n {
    private static let lock = NSLock()
    private static let storageKey = "app_language_override"
    private static var _override: AppLanguage = {
        let raw = UserDefaults.standard.string(forKey: storageKey) ?? AppLanguage.system.rawValue
        return AppLanguage(rawValue: raw) ?? .system
    }()

    public static var language: AppLanguage {
        get { lock.withLock { _override } }
        set {
            lock.withLock { _override = newValue }
            UserDefaults.standard.set(newValue.rawValue, forKey: storageKey)
        }
    }

    public static var isChinese: Bool {
        switch language {
        case .zhHans: return true
        case .en: return false
        case .system:
            let preferred = Locale.preferredLanguages.first ?? Locale.current.identifier
            return preferred.lowercased().hasPrefix("zh")
        }
    }

    public static func text(_ zh: String, _ en: String) -> String {
        isChinese ? zh : en
    }
}

/// 简写辅助函数：L("中文", "English")
public func L(_ zh: String, _ en: String) -> String {
    L10n.text(zh, en)
}

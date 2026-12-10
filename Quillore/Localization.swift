import Foundation

/// Internationalization helpers for Quillore's native macOS shell.
public enum L10n {
    public static let languageDefaultsKey = "appLanguage"
    public static let systemLanguage = "system"
    public static let supportedLanguages = ["system", "zh-Hans", "en"]

    /// `system` follows macOS; otherwise an explicit catalog (`zh-Hans` / `en`).
    public static var languageCode: String {
        get {
            let stored = UserDefaults.standard.string(forKey: languageDefaultsKey) ?? systemLanguage
            return supportedLanguages.contains(stored) ? stored : systemLanguage
        }
        set {
            let code = supportedLanguages.contains(newValue) ? newValue : systemLanguage
            UserDefaults.standard.set(code, forKey: languageDefaultsKey)
        }
    }

    public static var locale: Locale {
        switch languageCode {
        case "en": return Locale(identifier: "en")
        case "zh-Hans": return Locale(identifier: "zh-Hans")
        default: return .autoupdatingCurrent
        }
    }

    public static var resolvedWebLocale: String {
        locale.language.languageCode?.identifier == "zh" ? "zh" : "en"
    }

    private static let table: [String: (zh: String, en: String)] = [
        "settingsMenu": ("设置…", "Settings…"),
        "showMainWindow": ("显示主窗口", "Show Main Window"),
        "chooseBlobDir": ("选择本地附件文件夹", "Choose local attachment folder"),
    ]

    public static func tr(_ key: String) -> String {
        guard let entry = table[key] else { return key }
        return resolvedWebLocale == "zh" ? entry.zh : entry.en
    }
}

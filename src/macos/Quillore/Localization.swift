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
        "pdfHighlight": ("高亮", "Highlight"),
        "pdfUnderline": ("下划线", "Underline"),
        "pdfComment": ("评论", "Comment"),
        "pdfExcerptToNote": ("摘录到手记", "Excerpt to Note"),
        "pdfFormulaToNote": ("引入公式", "To Formula"),
        "pdfCopy": ("复制", "Copy"),
        "pdfCopyScreenshot": ("复制截图", "Copy Image"),
        "pdfPinAsCover": ("设为卡片封面", "Pin as Cover"),
        "pdfWriteComment": ("写一条评论", "Add a comment"),
        "pdfDelete": ("删除", "Delete"),
        "pdfClose": ("关闭", "Close"),
        "pdfDone": ("完成", "Done"),
        "pdfPageN": ("第 %d 页", "Page %d"),
        "pdfUntitled": ("无标题", "Untitled"),
        "cannotOpenPdf": ("无法打开 PDF", "Could not open PDF"),
        "confirmDeepLinkIngestTitle": ("确认从外部链接导入文献？", "Import Paper from External Link?"),
        "confirmDeepLinkIngestSource": ("来源", "Source"),
        "confirmDeepLinkIngestCollection": ("分类", "Collection"),
        "confirmDeepLinkIngestTags": ("标签", "Tags"),
        "confirmDeepLinkIngestConfirm": ("导入", "Import"),
        "confirmDeepLinkIngestCancel": ("取消", "Cancel"),
    ]

    public static func tr(_ key: String) -> String {
        guard let entry = table[key] else { return key }
        return resolvedWebLocale == "zh" ? entry.zh : entry.en
    }

    public static func tr(_ key: String, _ args: CVarArg...) -> String {
        String(format: tr(key), arguments: args)
    }
}

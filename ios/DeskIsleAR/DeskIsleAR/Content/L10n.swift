import Foundation

/// 国际化文案入口。
///
/// 支持跟随系统语言，也支持用户在菜单里手动切换（简体中文 / English / 日本語 / 한국어）。
/// 语言排序：用户手动选择 > 系统首选语言 > 简体中文（Base.lproj）。
/// 只用于「用户可见文案」；调试/自检/无障碍标识符等稳定字符串刻意保持中文不变，
/// 以免破坏截图 UI 测试对状态与调试文本的断言。
enum L10n {
    enum Language: String, CaseIterable {
        case system = ""
        case zhHans = "zh-Hans"
        case en = "en"
        case ja = "ja"
        case ko = "ko"

        var displayName: String {
            switch self {
            case .system: return L10n.tr("lang.system")
            case .zhHans: return L10n.tr("lang.zhHans")
            case .en: return "English"
            case .ja: return "日本語"
            case .ko: return "한국어"
            }
        }
    }

    private static let languageKey = "deskaisle.app.language"
    private static let lock = NSLock()
    private static var cache: [String: [String: String]] = [:]

    static var selected: Language {
        get { Language(rawValue: UserDefaults.standard.string(forKey: languageKey) ?? "") ?? .system }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: languageKey)
            lock.lock()
            cache.removeAll()
            lock.unlock()
            NotificationCenter.default.post(name: .l10nLanguageDidChange, object: nil)
        }
    }

    /// 实际生效的语言代码（zh-Hans / en / ja / ko）。
    /// 截图 UI 测试固定用简体中文基线，保证所有断言（状态/调试/台词）稳定不受模拟器语言影响。
    static var resolved: String {
        if ProcessInfo.processInfo.arguments.contains("--screenshot-test") { return "zh-Hans" }
        if selected != .system { return selected.rawValue }
        for pref in Locale.preferredLanguages {
            let low = pref.lowercased()
            if low.hasPrefix("ja") { return "ja" }
            if low.hasPrefix("ko") { return "ko" }
            if low.hasPrefix("en") { return "en" }
            if low.hasPrefix("zh") { return "zh-Hans" }
        }
        return "zh-Hans"
    }

    static func tr(_ key: String) -> String {
        let lang = resolved
        let table = table(for: lang)
        return table[key] ?? tableBase[key] ?? key
    }

    private static var tableBase: [String: String] { table(for: "zh-Hans") }

    private static func table(for lang: String) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        if let hit = cache[lang] { return hit }
        var result: [String: String] = [:]
        if let path = Bundle.main.path(forResource: "Localizable", ofType: "strings",
                                       inDirectory: "\(lang).lproj"),
           let dict = NSDictionary(contentsOfFile: path) as? [String: String] {
            result = dict
        }
        cache[lang] = result
        return result
    }
}

extension Notification.Name {
    static let l10nLanguageDidChange = Notification.Name("deskaisle.l10n.languageDidChange")
}

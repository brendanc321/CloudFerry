import Foundation

enum Language: String { case en, zh }

/// 轻量本地化：没选过语言时跟随 Mac 的首选语言（中文 → 中文，其余 → 英文）；在「设置 → Language」或首次引导里可以切换。
enum Loc {
    private static let key = "cf.language"
    static var current: Language = {
        if let s = Prefs.string(forKey: key), let l = Language(rawValue: s) { return l }
        return preferred(from: Locale.preferredLanguages)   // not chosen yet: follow the Mac's language
    }()

    /// zh-Hans / zh-Hant / zh-HK … → Chinese; anything else → English (the default UI).
    static func preferred(from languages: [String]) -> Language {
        (languages.first ?? "en").lowercased().hasPrefix("zh") ? .zh : .en
    }
    /// True once the user picked a language (until then the app follows the Mac's language)
    static var isExplicit: Bool { Prefs.string(forKey: key).flatMap(Language.init(rawValue:)) != nil }

    static func set(_ l: Language) {
        guard l != current else { Prefs.set(l.rawValue, forKey: key); return }
        current = l
        Prefs.set(l.rawValue, forKey: key)
        NotificationCenter.default.post(name: .cfLanguageChanged, object: nil)
    }
    static func toggle() { set(current == .zh ? .en : .zh) }

    static var appleLocale: Locale { current == .zh ? Locale(identifier: "zh_CN") : Locale(identifier: "en_US") }
}

extension Notification.Name {
    static let cfLanguageChanged = Notification.Name("cfLanguageChanged")
}

/// L("中文", "English") —— 按当前语言返回。
func L(_ zh: String, _ en: String) -> String { Loc.current == .zh ? zh : en }

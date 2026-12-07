import Foundation

/// UI languages. English and Simplified Chinese are written into the source (`L("中文", "English")`); the others come
/// from translation files `Resources/Localizations/<rawValue>.json` (see Translator below and Scripts/i18n_check.py).
/// Raw values are also what `cf.language` stores, so "zh" / "en" saved by older versions keep working.
enum Language: String, CaseIterable {
    case en, zh, zhHant = "zh-Hant", ja, ko, es, fr, de, ptBR = "pt-BR"

    /// The language's own name, shown in every language picker
    var nativeName: String {
        switch self {
        case .en: return "English"
        case .zh: return "简体中文"
        case .zhHant: return "繁體中文"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .es: return "Español"
        case .fr: return "Français"
        case .de: return "Deutsch"
        case .ptBR: return "Português (Brasil)"
        }
    }

    /// Locale for dates and numbers
    var appleLocale: Locale {
        switch self {
        case .en: return Locale(identifier: "en_US")
        case .zh: return Locale(identifier: "zh_CN")
        case .zhHant: return Locale(identifier: "zh_TW")
        case .ja: return Locale(identifier: "ja_JP")
        case .ko: return Locale(identifier: "ko_KR")
        case .es: return Locale(identifier: "es_ES")
        case .fr: return Locale(identifier: "fr_FR")
        case .de: return Locale(identifier: "de_DE")
        case .ptBR: return Locale(identifier: "pt_BR")
        }
    }

    /// Built into the source (no translation file needed)
    var isBuiltIn: Bool { self == .en || self == .zh }

    /// A stored or env value: exact raw value, or the same code in another case ("pt-br", "zh-hant")
    init?(code: String) {
        if let l = Language(rawValue: code) { self = l; return }
        guard let l = Language.allCases.first(where: { $0.rawValue.lowercased() == code.lowercased() }) else { return nil }
        self = l
    }

    /// Languages offered in pickers: the two built-in ones plus every language whose translation file is installed
    static var available: [Language] { allCases.filter { $0.isBuiltIn || Translator.hasFile(for: $0) } }
}

/// Without a saved choice the app starts in English (and the first launch asks — see WelcomeTour.swift); Settings,
/// onboarding and ⌘K can change it. Saved values: a language code, or "system" for "Follow Mac".
enum Loc {
    private static let key = "cf.language"
    /// Saved when the user picks "Follow Mac": the app then uses the Mac's language
    static let followMacValue = "system"
    static var current: Language = startLanguage() {
        didSet { if !current.isBuiltIn { Translator.shared.preload(current) } }
    }
    /// Set when CLOUDFERRY_LANG chose the language for this run (nothing is saved)
    static var overridden = false

    /// The language to start in: the saved one, the Mac's when "Follow Mac" was chosen, else English
    static func startLanguage() -> Language {
        if let l = stored() { return l }
        return followsSystem ? systemLanguage : .en
    }

    /// One of the Mac's language codes → CloudFerry's language, or nil if CloudFerry doesn't have it.
    /// zh-Hant / zh-TW / zh-HK / zh-MO → Traditional Chinese, other zh → Simplified, pt-* → Brazilian Portuguese.
    static func match(_ raw: String) -> Language? {
        let s = raw.lowercased().replacingOccurrences(of: "_", with: "-")
        let parts = s.split(separator: "-").map(String.init)
        guard let base = parts.first else { return nil }
        switch base {
        case "en": return .en
        case "zh":
            if parts.contains("hant") { return .zhHant }
            if parts.contains("hans") { return .zh }
            if parts.contains(where: { ["tw", "hk", "mo"].contains($0) }) { return .zhHant }
            return .zh
        case "ja": return .ja
        case "ko": return .ko
        case "es": return .es
        case "fr": return .fr
        case "de": return .de
        case "pt": return .ptBR
        default: return nil
        }
    }
    /// The language the Mac asks for: the first of its preferred languages CloudFerry has, else English.
    static func preferred(from languages: [String]) -> Language {
        suggested(from: languages) ?? .en
    }
    /// The first of the Mac's languages CloudFerry has, or nil (the first-run picker marks it "Suggested")
    static func suggested(from languages: [String]) -> Language? {
        for raw in languages { if let l = match(raw) { return l } }
        return nil
    }
    /// The Mac's preferred languages (test runs may pretend with CLOUDFERRY_MAC_LANGUAGES=de-DE,en)
    static var macLanguages: [String] {
        if isTestDataDir, let s = ProcessInfo.processInfo.environment["CLOUDFERRY_MAC_LANGUAGES"] {
            return s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        return Locale.preferredLanguages
    }
    /// What the Mac's own language maps to right now
    static var systemLanguage: Language { preferred(from: macLanguages) }

    /// The saved language, if one was picked (older versions saved "zh" / "en", which still decode; "system" is nil)
    static func stored() -> Language? { Prefs.string(forKey: key).flatMap { Language(code: $0) } }
    /// True once the user picked a specific language
    static var isExplicit: Bool { stored() != nil }
    /// True when the user picked "Follow Mac"
    static var followsSystem: Bool { Prefs.string(forKey: key) == followMacValue }
    /// True once the user chose anything (a language or "Follow Mac"); until then the first launch asks
    static var hasChosen: Bool { isExplicit || followsSystem }

    static func set(_ l: Language) {
        overridden = false
        guard l != current else { Prefs.set(l.rawValue, forKey: key); return }
        current = l
        Prefs.set(l.rawValue, forKey: key)
        NotificationCenter.default.post(name: .cfLanguageChanged, object: nil)
    }
    /// Follow the Mac's language from now on (saved, so the first-launch picker doesn't come back)
    static func followSystem() {
        overridden = false
        Prefs.set(followMacValue, forKey: key)
        let l = systemLanguage
        guard l != current else { return }
        current = l
        NotificationCenter.default.post(name: .cfLanguageChanged, object: nil)
    }
    /// Quick switch: from any language to English; from English to the Mac's language (Chinese when the Mac is English too)
    static func toggle() {
        if current != .en { set(.en); return }
        let sys = systemLanguage
        set(sys == .en ? .zh : sys)
    }

    static var appleLocale: Locale { current.appleLocale }
}

extension Notification.Name {
    static let cfLanguageChanged = Notification.Name("cfLanguageChanged")
}

/// L("中文", "English") — the string in the current language. Languages other than these two look the final
/// English text up in the translation file (falling back to English when there's no match).
func L(_ zh: String, _ en: String) -> String {
    switch Loc.current {
    case .en: return en
    case .zh: return zh
    default: return Translator.shared.translate(en, zh: zh, to: Loc.current)
    }
}

// MARK: - Translation files

/// Loads `<code>.json` ({ "<English template>": "<translated template>" }) and translates finished English strings.
/// Templates come from Scripts/i18n_extract.py: each `\(…)` of the English literal is `{0}`, `{1}`… in order and
/// literal braces are doubled. Strings without placeholders are an exact dictionary lookup; others are matched
/// against the templates (see TranslationTable). Results are cached. Thread-safe; the file is read on first use
/// (or ahead of time on a background queue via `preload`).
final class Translator: @unchecked Sendable {
    static let shared = Translator()

    private let lock = NSLock()
    private var language: Language?
    private var table: TranslationTable?
    private var cache: [String: String] = [:]
    private static let cacheLimit = 4096

    /// Test-only: read translation files from here instead of the app bundle (also CLOUDFERRY_I18N_DIR in test runs)
    nonisolated(unsafe) static var testDirectory: URL?

    static var directory: URL? {
        if let d = testDirectory { return d }
        if isTestDataDir, let d = ProcessInfo.processInfo.environment["CLOUDFERRY_I18N_DIR"], !d.isEmpty {
            return URL(fileURLWithPath: d, isDirectory: true)
        }
        return Bundle.main.resourceURL?.appendingPathComponent("Localizations", isDirectory: true)
    }
    static func fileURL(for lang: Language) -> URL? { directory?.appendingPathComponent(lang.rawValue + ".json") }
    static func hasFile(for lang: Language) -> Bool {
        guard let u = fileURL(for: lang) else { return false }
        return FileManager.default.fileExists(atPath: u.path)
    }

    /// `zh` is the same call's Chinese text: a template match only counts when every captured value also appears
    /// in it (both arguments interpolate the same values), so an untranslated sentence is never mangled by a short,
    /// generic template like "{0} of {1}". Empty `zh` skips that check (tests).
    func translate(_ en: String, zh: String = "", to lang: Language) -> String {
        lock.lock(); defer { lock.unlock() }
        if language != lang { loadLocked(lang) }
        guard let table else { return en }
        if let hit = cache[en] { return hit }
        let out = table.lookup(en, zh: zh) ?? en
        if cache.count >= Self.cacheLimit { cache.removeAll(keepingCapacity: true) }
        cache[en] = out
        return out
    }

    /// Read the file on a background queue so the first screen doesn't wait for it
    func preload(_ lang: Language) {
        guard !lang.isBuiltIn else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            self.lock.lock(); defer { self.lock.unlock() }
            if self.language != lang { self.loadLocked(lang) }
        }
    }

    /// Drop the loaded file and cache (tests swap files)
    func reset() {
        lock.lock(); defer { lock.unlock() }
        language = nil; table = nil; cache.removeAll()
    }

    /// (exact strings, templates, entries skipped as invalid) of the loaded file — diagnostics and tests
    var stats: (exact: Int, templates: Int, invalid: Int) {
        lock.lock(); defer { lock.unlock() }
        return (table?.exactCount ?? 0, table?.templateCount ?? 0, table?.invalid ?? 0)
    }
    /// English templates with placeholders in the loaded file (self-test speed check)
    var dynamicTemplates: [String] {
        lock.lock(); defer { lock.unlock() }
        return table?.dynamicKeys ?? []
    }

    private func loadLocked(_ lang: Language) {
        language = lang
        table = nil
        cache.removeAll()
        guard !lang.isBuiltIn, let url = Self.fileURL(for: lang), let data = try? Data(contentsOf: url) else { return }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            FileHandle.standardError.write(Data("CloudFerry: unreadable translation file \(url.lastPathComponent)\n".utf8))
            return
        }
        var pairs: [String: String] = [:]
        pairs.reserveCapacity(obj.count)
        for (k, v) in obj { if let s = v as? String, !s.isEmpty { pairs[k] = s } }
        table = TranslationTable(pairs)
    }
}

/// Lookup structure for one language.
/// - Templates without placeholders: `exact[English] = translation` (braces un-doubled).
/// - Templates with placeholders: the English string is matched literal by literal (placeholders capture whatever is
///   between, leftmost match), and the captures are put into the translated template (placeholders may be reordered).
///   A run of adjacent placeholders like `{0}{1}` can't be split, so it's captured as one slot and must appear as the
///   same run in the translation. Candidates are indexed by up to 8 leading bytes of the first literal (or trailing
///   bytes of the last literal when the template starts with a placeholder); the few templates that start and end
///   with a placeholder are scanned. The match with the most literal text wins.
struct TranslationTable {
    private enum Piece { case text(String), slot(Int) }
    private struct Template {
        let lits: [[UInt8]]       // slots + 1 literals (first / last may be empty)
        let pieces: [Piece]       // translated output
        let weight: Int           // total literal bytes (specificity)
        let english: String
    }

    private var exact: [String: String] = [:]
    private var templates: [Template] = []
    private var prefixIndex: [[UInt64: [Int32]]] = Array(repeating: [:], count: 9)   // [key length][packed bytes]
    private var suffixIndex: [[UInt64: [Int32]]] = Array(repeating: [:], count: 9)
    private var prefixLengths: [Int] = []
    private var suffixLengths: [Int] = []
    private var floating: [Int32] = []
    private(set) var invalid = 0

    var exactCount: Int { exact.count }
    var templateCount: Int { templates.count }
    var dynamicKeys: [String] { templates.map(\.english) }

    init(_ pairs: [String: String]) {
        exact.reserveCapacity(pairs.count)
        // Sorted for a deterministic order among equally specific templates
        for (en, tr) in pairs.sorted(by: { $0.key < $1.key }) {
            guard let eSegs = Self.parse(en), let tSegs = Self.parse(tr) else { invalid += 1; continue }
            let args = eSegs.compactMap { if case .arg(let i) = $0 { return i } else { return nil } }
            if args.isEmpty {
                // Static string: the translation must not invent placeholders
                if tSegs.contains(where: { if case .arg = $0 { return true } else { return false } }) { invalid += 1; continue }
                exact[Self.joinText(eSegs)] = Self.joinText(tSegs)
                continue
            }
            guard let t = Self.makeTemplate(english: en, eSegs, tSegs) else { invalid += 1; continue }
            if t.weight == 0 { continue }   // nothing but placeholders: the English is already the final text
            templates.append(t)
        }
        for (i, t) in templates.enumerated() {
            let first = t.lits[0], last = t.lits[t.lits.count - 1]
            if !first.isEmpty {
                let k = min(first.count, 8)
                prefixIndex[k][Self.pack(first, 0, k), default: []].append(Int32(i))
            } else if !last.isEmpty {
                let k = min(last.count, 8)
                suffixIndex[k][Self.pack(last, last.count - k, k), default: []].append(Int32(i))
            } else {
                floating.append(Int32(i))
            }
        }
        let byWeight: (Int32, Int32) -> Bool = { [templates] a, b in templates[Int(a)].weight > templates[Int(b)].weight }
        for k in 1...8 {
            for key in prefixIndex[k].keys { prefixIndex[k][key]!.sort(by: byWeight) }
            for key in suffixIndex[k].keys { suffixIndex[k][key]!.sort(by: byWeight) }
            if !prefixIndex[k].isEmpty { prefixLengths.append(k) }
            if !suffixIndex[k].isEmpty { suffixLengths.append(k) }
        }
        floating.sort(by: byWeight)
    }

    func lookup(_ s: String, zh: String = "") -> String? {
        if let e = exact[s] { return e }
        guard !templates.isEmpty else { return nil }
        let b = Array(s.utf8)
        var bestIndex = -1, bestWeight = -1
        var bestCaps: [Range<Int>] = []
        func consider(_ list: [Int32]) {
            for ti in list {
                let t = templates[Int(ti)]
                if t.weight <= bestWeight { return }   // lists are sorted by weight
                if let caps = Self.match(t.lits, b), Self.capturesAppear(caps, b, in: zh) {
                    bestIndex = Int(ti); bestWeight = t.weight; bestCaps = caps; return
                }
            }
        }
        for k in prefixLengths where k <= b.count {
            if let list = prefixIndex[k][Self.pack(b, 0, k)] { consider(list) }
        }
        for k in suffixLengths where k <= b.count {
            if let list = suffixIndex[k][Self.pack(b, b.count - k, k)] { consider(list) }
        }
        if !floating.isEmpty { consider(floating) }
        guard bestIndex >= 0 else { return nil }
        var out = ""
        for p in templates[bestIndex].pieces {
            switch p {
            case .text(let t): out += t
            case .slot(let i): out += String(decoding: b[bestCaps[i]], as: UTF8.self)
            }
        }
        return out
    }

    // MARK: Matching

    @inline(__always) private static func pack(_ b: [UInt8], _ from: Int, _ n: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in from..<(from + n) { v = (v << 8) | UInt64(b[i]) }
        return v
    }

    /// Captures (byte ranges) for each slot, or nil
    private static func match(_ lits: [[UInt8]], _ b: [UInt8]) -> [Range<Int>]? {
        let first = lits[0], last = lits[lits.count - 1]
        guard b.count >= first.count + last.count else { return nil }
        for i in 0..<first.count where b[i] != first[i] { return nil }
        let end = b.count - last.count
        for i in 0..<last.count where b[end + i] != last[i] { return nil }
        var pos = first.count
        var caps: [Range<Int>] = []
        caps.reserveCapacity(lits.count - 1)
        if lits.count > 2 {
            for li in 1..<(lits.count - 1) {
                let lit = lits[li]
                guard let at = find(lit, in: b, from: pos, to: end) else { return nil }
                caps.append(pos..<at)
                pos = at + lit.count
            }
        }
        caps.append(pos..<end)
        return caps
    }

    /// Every non-empty captured value appears in the Chinese text of the same call (case-insensitively: some English
    /// arguments capitalise a value). True when there's no Chinese text to compare with.
    private static func capturesAppear(_ caps: [Range<Int>], _ b: [UInt8], in zh: String) -> Bool {
        guard !zh.isEmpty else { return true }
        for r in caps where !r.isEmpty {
            let v = String(decoding: b[r], as: UTF8.self)
            if zh.range(of: v, options: [.literal]) == nil && zh.range(of: v, options: [.caseInsensitive]) == nil { return false }
        }
        return true
    }

    /// First occurrence of `lit` in b[from..<to]
    private static func find(_ lit: [UInt8], in b: [UInt8], from: Int, to: Int) -> Int? {
        let n = lit.count
        guard n > 0, to - from >= n else { return nil }
        let c0 = lit[0]
        var i = from
        let lastStart = to - n
        while i <= lastStart {
            if b[i] == c0 {
                var j = 1
                while j < n && b[i + j] == lit[j] { j += 1 }
                if j == n { return i }
            }
            i += 1
        }
        return nil
    }

    // MARK: Parsing

    private enum Seg { case text(String), arg(Int) }

    /// "{{" / "}}" → literal braces, "{n}" → placeholder; any other brace is kept as text. Nil if a placeholder index is absurd.
    private static func parse(_ t: String) -> [Seg]? {
        var segs: [Seg] = []
        var buf = ""
        let cs = Array(t.unicodeScalars)
        var i = 0
        func flush() { if !buf.isEmpty { segs.append(.text(buf)); buf = "" } }
        while i < cs.count {
            let c = cs[i]
            if c == "{" {
                if i + 1 < cs.count, cs[i + 1] == "{" { buf.unicodeScalars.append("{"); i += 2; continue }
                var j = i + 1, n = 0, digits = 0
                while j < cs.count, let d = Int(String(cs[j])), cs[j].isASCII { n = n * 10 + d; digits += 1; j += 1 }
                if digits > 0, j < cs.count, cs[j] == "}" {
                    guard digits <= 2 else { return nil }
                    flush(); segs.append(.arg(n)); i = j + 1; continue
                }
            } else if c == "}", i + 1 < cs.count, cs[i + 1] == "}" {
                buf.unicodeScalars.append("}"); i += 2; continue
            }
            buf.unicodeScalars.append(c); i += 1
        }
        flush()
        return segs
    }

    private static func joinText(_ segs: [Seg]) -> String {
        segs.map { if case .text(let t) = $0 { return t } else { return "" } }.joined()
    }

    private static func makeTemplate(english: String, _ e: [Seg], _ t: [Seg]) -> Template? {
        // English → literals around slots; adjacent placeholders form one slot
        var lits: [[UInt8]] = [[]]
        var slots: [[Int]] = []
        var lastWasArg = false
        for s in e {
            switch s {
            case .text(let x):
                lits[lits.count - 1] += Array(x.utf8); lastWasArg = false
            case .arg(let n):
                if lastWasArg { slots[slots.count - 1].append(n) } else { slots.append([n]); lits.append([]) }
                lastWasArg = true
            }
        }
        var slotOf: [Int: Int] = [:]
        for (si, run) in slots.enumerated() { for a in run { guard slotOf[a] == nil else { return nil }; slotOf[a] = si } }
        // Translation → pieces; a multi-placeholder slot must appear as the same contiguous run
        var pieces: [Piece] = []
        var i = 0
        while i < t.count {
            switch t[i] {
            case .text(let x):
                pieces.append(.text(x)); i += 1
            case .arg(let n):
                guard let si = slotOf[n] else { return nil }
                let run = slots[si]
                guard n == run[0], i + run.count <= t.count else { return nil }
                for (k, a) in run.enumerated() {
                    guard case .arg(let m) = t[i + k], m == a else { return nil }
                }
                pieces.append(.slot(si)); i += run.count
            }
        }
        return Template(lits: lits, pieces: pieces, weight: lits.reduce(0) { $0 + $1.count }, english: english)
    }
}

import AppKit

// CLOUDFERRY_SELFTEST_I18N=1 (test data directory only) → I18N_OK / I18N_FAIL:
//   translation lookups from a small test file it writes (exact, placeholders, reordering, braces, invalid entries,
//   English fallback), language persistence (incl. "zh" / "en" saved by older versions, "Follow Mac", English when
//   nothing is saved), preferred(from:) mapping,
//   lookup speed, and the Settings page's Simple / Geek visibility and persistence.
// With CLOUDFERRY_I18N_DIR pointing at a folder with de.json (e.g. a pseudo-translation of the real catalog) the
// speed check also runs over every real template in it.

@MainActor
enum I18nSelfTest {
    static func run(engine: QueueEngine) {
        Task { @MainActor in await body(engine) }
    }

    /// Calls L without a literal English argument, so Scripts/i18n_extract.py doesn't pick test strings up
    private static func T(_ en: String) -> String { L("", en) }

    private static func body(_ engine: QueueEngine) async {
        var fails: [String] = []
        var log: [String] = []
        func check(_ ok: Bool, _ what: String) { if !ok { fails.append(what) } }
        func finish() -> Never {
            let ok = fails.isEmpty
            FileHandle.standardError.write(Data(((ok ? "I18N_OK " : "I18N_FAIL ") + log.joined(separator: " ")
                + (ok ? "" : " failures=[" + fails.joined(separator: "; ") + "]") + "\n").utf8))
            engine.shutdown()
            exit(ok ? 0 : 1)
        }
        guard isTestDataDir, let dataDir = ProcessInfo.processInfo.environment["CLOUDFERRY_DATA_DIR"] else {
            fails.append("needs CLOUDFERRY_DATA_DIR"); finish()
        }
        let realDir = Translator.directory   // CLOUDFERRY_I18N_DIR (speed check over a real-size file), if any

        // 1) Lookups from a small test file (test values, not translations)
        let dir = URL(fileURLWithPath: dataDir).appendingPathComponent("i18n-test", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let entries: [String: String] = [
            "Settings": "fr:Settings",
            "Use {{date}} for {0}": "fr:{0} uses {{date}}",
            "Uploading {0} of {1}": "fr:{1} <- {0}",
            "{0} files": "fr:{0} F",
            "{0} files left": "fr:{0} FL",
            "Copied {0}": "fr:C {0}",
            "{0} of {1}": "fr:{0}/{1}",
            "Total {0}{1} ({2}) · done": "fr:{2} = {0}{1}",
            "Total {0}{1} split": "fr:{1} {0}",          // a placeholder run split up → rejected
            "Static {{braces}}": "fr:{{ok}}",
            "Bad {0}": "fr:{5}",                          // unknown placeholder → rejected
            "Static bad": "fr:{0}",                       // placeholder in a static string → rejected
            "Empty": "",                                  // untranslated
            "Twice {0}": "fr:{0}+{0}",
            "Dropped {0} of {1}": "fr:dropped {1}",       // a translation may leave a placeholder out
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: entries),
              (try? data.write(to: dir.appendingPathComponent("fr.json"))) != nil else { fails.append("write test file"); finish() }
        Translator.testDirectory = dir
        Translator.shared.reset()
        Loc.set(.fr)
        check(Language.available.contains(.fr) && !Language.available.contains(.ja), "available languages follow installed files")
        let cases: [(String, String)] = [
            ("Settings", "fr:Settings"),
            ("Use {date} for X", "fr:X uses {date}"),
            ("Uploading 3 of 7", "fr:7 <- 3"),
            ("Uploading “Café 日本 ✓” of 7", "fr:7 <- “Café 日本 ✓”"),
            ("12 files", "fr:12 F"),
            ("12 files left", "fr:12 FL"),
            ("Copied 12 files", "fr:C 12 files"),
            ("3 of 9", "fr:3/9"),
            ("Total ≈ 5 GB (12) · done", "fr:12 = ≈ 5 GB"),
            ("Total ≈5 split", "Total ≈5 split"),
            ("Static {braces}", "fr:{ok}"),
            ("Bad 1", "Bad 1"),
            ("Static bad", "Static bad"),
            ("Empty", "Empty"),
            ("Twice a", "fr:a+a"),
            ("Dropped 3 of 7", "fr:dropped 7"),
            ("Something nobody translated", "Something nobody translated"),
            ("", ""),
        ]
        for (en, want) in cases {
            let got = T(en)
            check(got == want, "lookup “\(en)” → “\(got)” (want “\(want)”)")
            check(T(en) == want, "cached “\(en)”")
        }
        // A generic template only counts when the captured values also appear in the call's Chinese text, so an
        // untranslated sentence isn't mangled ("…Presets take care of the tuning." must not become "…care/the tuning.")
        let tr = Translator.shared
        check(tr.translate("Presets take care of the tuning.", zh: "调优交给上面的预设。", to: .fr) == "Presets take care of the tuning.", "zh guard rejects")
        check(tr.translate("4 of 10", zh: "4 / 10", to: .fr) == "fr:4/10", "zh guard accepts")
        check(tr.translate("Copy of 11", zh: "copy：11", to: .fr) == "fr:Copy/11", "zh guard is case-insensitive")
        check(tr.translate("Uploading 5 of 8", zh: "上传 8 个中的 5", to: .fr) == "fr:8 <- 5", "zh guard, reordered")
        let st = Translator.shared.stats
        check(st.invalid == 3, "invalid entries \(st.invalid)")
        log.append("lookups=\(cases.count)")
        // Built-in languages never touch the file
        Loc.set(.zh); check(L("设置", "Settings") == "设置", "zh built in")
        Loc.set(.en); check(L("设置", "Settings") == "Settings", "en built in")

        // 2) Persistence: what's saved, older values, follow the Mac
        Loc.set(.fr)
        check(Prefs.string(forKey: "cf.language") == "fr" && Loc.stored() == .fr && Loc.isExplicit, "saves fr")
        for (saved, want) in [("zh", Language.zh), ("en", .en), ("zh-Hant", .zhHant), ("pt-BR", .ptBR), ("pt-br", .ptBR), ("ja", .ja)] {
            Prefs.set(saved, forKey: "cf.language")
            check(Loc.stored() == want, "stored \(saved)")
        }
        Prefs.set("xx", forKey: "cf.language"); check(Loc.stored() == nil, "unknown stored value ignored")
        Loc.set(.de)
        Loc.followSystem()
        check(Prefs.string(forKey: "cf.language") == Loc.followMacValue && Loc.followsSystem && !Loc.isExplicit
              && Loc.current == Loc.systemLanguage, "follow system (saved, so the first-launch picker doesn't return)")
        Prefs.removeObject(forKey: "cf.language")
        check(Loc.startLanguage() == .en && !Loc.hasChosen, "nothing saved → English")

        // 3) The Mac's languages
        let mapping: [([String], Language)] = [
            (["zh-Hans-CN", "en-CA"], .zh), (["zh-Hant-TW"], .zhHant), (["zh-Hant-HK"], .zhHant), (["zh-HK"], .zhHant),
            (["zh-TW"], .zhHant), (["zh-MO"], .zhHant), (["zh-CN"], .zh), (["zh-Hans-HK"], .zh), (["zh"], .zh),
            (["ja-JP"], .ja), (["ko-KR"], .ko), (["es-419"], .es), (["es-MX"], .es), (["fr-CA"], .fr), (["de-AT"], .de),
            (["pt-PT"], .ptBR), (["pt-BR"], .ptBR), (["en-GB", "de"], .en), (["nl-NL", "de-DE"], .de), (["nl", "ru"], .en),
            ([], .en),
        ]
        for (langs, want) in mapping { check(Loc.preferred(from: langs) == want, "preferred \(langs) → \(Loc.preferred(from: langs))") }
        check(Language(code: "zh-hant") == .zhHant && Language(code: "PT-BR") == .ptBR && Language(code: "it") == nil, "Language(code:)")
        check(Language.allCases.allSatisfy { !$0.nativeName.isEmpty && !$0.appleLocale.identifier.isEmpty }, "names / locales")
        check(Language.ja.appleLocale.identifier == "ja_JP" && Language.zhHant.appleLocale.identifier == "zh_TW", "apple locales")

        // 4) Speed: dynamic strings (50,000 distinct, so nearly every one misses the cache)
        func speed(_ lang: Language, label: String) {
            Translator.shared.reset()
            Loc.current = lang
            _ = T("warm up")
            let templates = Translator.shared.dynamicTemplates
            guard !templates.isEmpty else { fails.append("\(label): no templates"); return }
            var inputs: [String] = []
            inputs.reserveCapacity(50_000)
            var i = 0
            while inputs.count < 50_000 {
                let t = templates[i % templates.count]
                var s = t.replacingOccurrences(of: "{{", with: "\u{1}").replacingOccurrences(of: "}}", with: "\u{2}")
                for n in 0..<10 { s = s.replacingOccurrences(of: "{\(n)}", with: n % 2 == 0 ? "\(i % 9973 + n)" : "C\(i)_\(n).MOV") }
                inputs.append(s.replacingOccurrences(of: "\u{1}", with: "{").replacingOccurrences(of: "\u{2}", with: "}"))
                i += 1
            }
            let t0 = Date()
            var translated = 0
            for s in inputs where L(s, s) != s { translated += 1 }   // zh = the same text: the capture check runs and passes
            let dt = Date().timeIntervalSince(t0)
            for s in inputs.prefix(2000) { _ = L(s, s) }      // fill the cache…
            let t1 = Date()
            for s in inputs.prefix(2000) { _ = L(s, s) }      // …and read it back
            let dtCached = Date().timeIntervalSince(t1) * 50_000 / 2000
            var misses: [String] = []
            for s in inputs.prefix(templates.count) where T(s) == s && misses.count < 5 { misses.append(s) }
            if !misses.isEmpty { log.append("\(label)-unmatched=[" + misses.joined(separator: " | ") + "]") }
            log.append("\(label)=\(templates.count)tpl:\(Int(dt * 1000))ms/50k(cached \(Int(dtCached * 1000))ms) matched=\(translated * 100 / inputs.count)%")
            check(dt < 0.5, "\(label) speed \(dt)s")
            check(translated * 100 / inputs.count >= 95, "\(label) matched only \(translated)/\(inputs.count)")
        }
        // Synthetic table about the size of the real one: 1,700 static strings, 330 templates sharing common prefixes
        let synth = URL(fileURLWithPath: dataDir).appendingPathComponent("i18n-synth", isDirectory: true)
        try? FileManager.default.createDirectory(at: synth, withIntermediateDirectories: true)
        var big: [String: String] = [:]
        let words = ["Upload", "Download", "Checking", "Card", "Drive", "Copied", "Waiting", "Paused", "Done", "Shared", "Folder", "Retry"]
        for n in 0..<1700 { big["\(words[n % words.count]) static string number \(n)"] = "x\(n)" }
        for n in 0..<330 {
            let w = words[n % words.count]
            switch n % 4 {
            case 0: big["\(w) {0} of {1} · step \(n)"] = "s\(n) {1}/{0}"
            case 1: big["{0} \(w.lowercased()) items \(n)"] = "s\(n) {0}"
            case 2: big["\(w) “{0}” to {1} ({2}) #\(n)"] = "s\(n) {2} {1} {0}"
            default: big["{0} · \(w) {1} · \(n)"] = "s\(n) {0} {1}"
            }
        }
        if let d = try? JSONSerialization.data(withJSONObject: big) { try? d.write(to: synth.appendingPathComponent("de.json")) }
        Translator.testDirectory = synth
        speed(.de, label: "synthetic")
        if let realDir, FileManager.default.fileExists(atPath: realDir.appendingPathComponent("de.json").path) {
            Translator.testDirectory = realDir
            speed(.de, label: "real")
        }
        Translator.testDirectory = dir
        Translator.shared.reset()
        Loc.set(.en)

        // 5) Settings: Simple / Geek
        check(SettingsMode.defaultMode(settings: Preset.default.settings, presetID: Preset.default.id) == .simple, "preset settings → simple")
        var tuned = Preset.default.settings; tuned.transfers = 3
        check(SettingsMode.defaultMode(settings: tuned, presetID: Preset.default.id) == .geek, "tuned settings → geek")
        check(SettingsMode.defaultMode(settings: Preset.all[2].settings, presetID: Preset.all[2].id) == .simple, "other preset → simple")
        check(SettingsMode.defaultMode(settings: Preset.default.settings, presetID: "custom") == .geek, "unknown preset → geek")
        Prefs.removeObject(forKey: SettingsMode.key)
        let settingsBefore = engine.settings
        let fresh = SettingsMode.current(for: engine)
        check(fresh == (settingsBefore == Preset.all.first { $0.id == engine.selectedPresetID }?.settings ? .simple : .geek), "first-run mode")
        check(SettingsMode.stored() == fresh, "first-run mode saved")
        SettingsMode.set(.simple)

        func host(_ vc: NSViewController) -> NSWindow {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            w.contentViewController = vc
            w.setContentSize(NSSize(width: 900, height: 700))
            w.orderBack(nil)
            return w
        }
        Loc.followSystem()
        let vc1 = SettingsVC(engine: engine)
        let w1 = host(vc1)
        try? await Task.sleep(nanoseconds: 300_000_000)
        check(!vc1.advancedVisible && vc1.geekHintVisible, "simple hides advanced")
        let pop = vc1.languagePopUp
        check(pop?.titleOfSelectedItem?.hasPrefix(L("跟随系统", "Follow Mac")) == true, "language pop-up follows Mac")
        check(pop.map { p in Language.available.allSatisfy { p.indexOfItem(withTitle: $0.nativeName) >= 0 } } == true, "pop-up lists languages")
        vc1.selectMode(.geek, animated: false)
        check(vc1.advancedVisible && !vc1.geekHintVisible && SettingsMode.stored() == .geek, "geek shows advanced + saved")
        w1.close()
        let vc2 = SettingsVC(engine: engine)
        let w2 = host(vc2)
        try? await Task.sleep(nanoseconds: 300_000_000)
        check(vc2.advancedVisible, "geek persists")
        // Animated switches (Reduce Motion makes them instant; either way the end state must be right)
        vc2.selectMode(.simple, animated: true)
        try? await Task.sleep(nanoseconds: 700_000_000)
        check(!vc2.advancedVisible && vc2.geekHintVisible && SettingsMode.stored() == .simple, "animated → simple")
        vc2.selectMode(.geek, animated: true)
        vc2.selectMode(.simple, animated: true)
        vc2.selectMode(.geek, animated: true)   // quick toggles: the last one wins
        try? await Task.sleep(nanoseconds: 800_000_000)
        check(vc2.advancedVisible && !vc2.geekHintVisible, "quick toggles end in geek")
        check(engine.settings == settingsBefore, "switching modes doesn't change settings")
        // Explicit language shows in the pop-up
        Loc.set(.fr)
        let vc3 = SettingsVC(engine: engine)
        let w3 = host(vc3)
        try? await Task.sleep(nanoseconds: 200_000_000)
        check(vc3.languagePopUp?.titleOfSelectedItem == Language.fr.nativeName, "pop-up shows chosen language")
        w2.close(); w3.close()
        Loc.set(.en)
        log.append("settings=ok")
        finish()
    }
}

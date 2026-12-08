import AppKit

// First-run language picker + welcome tour (WelcomeTour.swift). Test data directory only; nothing touches Google.
//   GIGAFERRY_SELFTEST_TOUR=1         default language, saved choices, when the picker / tour show, choosing a
//                                      language, keyboard, Skip, once per version, last card → onboarding,
//                                      Help menu / Help page / ⌘K entries → TOUR_OK / TOUR_FAIL
//                                      (+ GIGAFERRY_FIRSTRUN=1: the real launch path instead — sheet at launch,
//                                      Set Up Google Drive only after it)
//   GIGAFERRY_SNAPSHOT_TOUR=<dir>     renders the language page and every card (GIGAFERRY_SNAPSHOT_TOUR_LANGS,
//                                      default en,zh,de; theme from GIGAFERRY_THEME; "Suggested" follows
//                                      GIGAFERRY_MAC_LANGUAGES) → TOUR_SNAPSHOTS_DONE

@MainActor
enum WelcomeTourSelfTest {
    static func runIfRequested(engine: QueueEngine, root: RootSplitVC) {
        let env = ProcessInfo.processInfo.environment
        if env["GIGAFERRY_SELFTEST_TOUR"] != nil { Task { @MainActor in await run(engine: engine, root: root) } }
        if let dir = env["GIGAFERRY_SNAPSHOT_TOUR"], !dir.isEmpty { Task { @MainActor in await snapshots(engine: engine, dir: dir) } }
    }

    private static func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }

    private static func run(engine: QueueEngine, root: RootSplitVC) async {
        var fails: [String] = []
        var log: [String] = []
        func check(_ ok: Bool, _ what: String) { if !ok { fails.append(what) } }
        func finish() -> Never {
            let ok = fails.isEmpty
            FileHandle.standardError.write(Data(((ok ? "TOUR_OK " : "TOUR_FAIL ") + log.joined(separator: " ")
                + (ok ? "" : " failures=[" + fails.joined(separator: "; ") + "]") + "\n").utf8))
            engine.shutdown()
            exit(ok ? 0 : 1)
        }
        guard isTestDataDir else { fails.append("needs GIGAFERRY_DATA_DIR"); finish() }
        var waited = 0.0
        while !engine.ready && waited < 40 { await sleep(0.2); waited += 0.2 }
        check(engine.ready, "engine ready")
        func waitTour() async -> WelcomeTourVC? {
            for _ in 0..<30 {
                if let t = root.tourSheet, t.isViewLoaded, t.view.window != nil { return t }
                await sleep(0.1)
            }
            return nil
        }
        func waitGone(_ vc: NSViewController) async -> Bool {
            for _ in 0..<40 {
                if vc.presentingViewController == nil && !(root.presentedViewControllers ?? []).contains(vc) { return true }
                await sleep(0.1)
            }
            return false
        }
        func primaryTitle(_ t: WelcomeTourVC) -> String { t.primaryButton?.attributedTitle.string.trimmingCharacters(in: .whitespaces) ?? "" }
        let langKey = "cf.language"

        // With GIGAFERRY_FIRSTRUN=1: the real launch path (applicationDidFinishLaunching showed the sheet)
        if ProcessInfo.processInfo.environment["GIGAFERRY_FIRSTRUN"] != nil {
            guard let t = await waitTour() else { fails.append("launch: no sheet"); finish() }
            check(t.includesLanguage && t.page == .language && Loc.current == .en, "launch: English language page first")
            await sleep(1.0)
            check(!(root.presentedViewControllers ?? []).contains { $0 is OnboardingVC }, "launch: Set Up Google Drive waits for the tour")
            t.choose(.zh)
            t.next()
            check(t.page == .card(0) && Loc.current == .zh && Prefs.string(forKey: langKey) == "zh", "launch: continues in the chosen language")
            t.skip()
            check(await waitGone(t), "launch: Skip closes")
            var onb: OnboardingVC?
            for _ in 0..<30 {
                if let o = root.presentedViewControllers?.first(where: { $0 is OnboardingVC }) as? OnboardingVC { onb = o; break }
                await sleep(0.1)
            }
            check(onb?.step == .welcome, "launch: no Drive yet → Set Up Google Drive after the tour")
            check(!root.startFirstRunIfNeeded(), "launch: nothing more to show")
            log.append("launch=ok")
            finish()
        }


        // 1) Start language: English unless something was chosen; older saved values still work
        Prefs.removeObject(forKey: langKey)
        check(Loc.startLanguage() == .en, "default English when unset")
        check(!Loc.hasChosen && FirstRun.needsLanguage, "unset → picker needed")
        for (saved, want) in [("zh", Language.zh), ("en", .en), ("de", .de), ("pt-br", .ptBR), ("zh-Hant", .zhHant)] {
            Prefs.set(saved, forKey: langKey)
            check(Loc.startLanguage() == want && Loc.hasChosen && !FirstRun.needsLanguage, "saved \(saved) respected")
        }
        Prefs.set(Loc.followMacValue, forKey: langKey)
        check(Loc.startLanguage() == Loc.systemLanguage && Loc.followsSystem && !FirstRun.needsLanguage, "saved Follow Mac")
        Prefs.set("xx", forKey: langKey)
        check(Loc.startLanguage() == .en && !Loc.hasChosen, "unknown saved value → English + ask")
        check(Loc.suggested(from: ["it-IT", "de-AT"]) == .de && Loc.suggested(from: ["it", "nl"]) == nil
              && Loc.preferred(from: ["it"]) == .en && Loc.suggested(from: ["zh-Hant-TW"]) == .zhHant, "suggested language")


        // 2) Self-test runs never get first-run sheets by themselves
        Prefs.removeObject(forKey: langKey)
        Prefs.removeObject(forKey: FirstRun.tourKey)
        check(FirstRun.needsTour, "tour unseen on a fresh install")
        check(!FirstRun.allowedInThisRun && !root.startFirstRunIfNeeded() && (root.presentedViewControllers ?? []).isEmpty, "no sheets in self-test runs")


        // 3) First launch: language page first
        check(root.startFirstRunIfNeeded(force: true), "first launch shows the sheet")
        guard let tour = await waitTour() else { fails.append("tour sheet not shown"); finish() }
        check(tour.includesLanguage && tour.page == .language, "language page first")
        check(tour.tiles.map(\.language) == Language.allCases.filter { Language.available.contains($0) }, "all installed languages listed")
        check(tour.tiles.count == 9, "nine languages (\(tour.tiles.count))")
        check(tour.tiles.filter(\.isSelected).map(\.language) == [.en], "English preselected")
        let mac = Loc.suggested(from: Loc.macLanguages)
        check(tour.tiles.filter(\.suggested).map(\.language) == (mac.map { [$0] } ?? []), "Mac language marked Suggested")
        check(tour.skipButton == nil, "no Skip on the language page")
        tour.debugKey(53)
        check(tour.page == .language && tour.view.window != nil, "Esc doesn't close the language page")
        let enTitle = tour.titleLabel?.stringValue ?? ""
        tour.choose(.de)
        check(Prefs.string(forKey: langKey) == "de" && Loc.current == .de, "choice saved at once")
        let deTitle = tour.titleLabel?.stringValue ?? ""
        check(deTitle != enTitle && deTitle == L("选择语言", "Choose your language"), "sheet re-rendered (\(deTitle))")
        check(tour.tiles.filter(\.isSelected).map(\.language) == [.de], "German tile selected")
        let helpItem = { NSApp.helpMenu?.items.first { $0.identifier?.rawValue == "cf.showTutorial" } }
        check(helpItem()?.title == L("查看教程…", "Show Tutorial…") && helpItem()?.title != "Show Tutorial…", "menus re-rendered (\(helpItem()?.title ?? "nil"))")
        tour.debugKey(124); check(Loc.current == .ptBR, "→ picks the next language")
        tour.debugKey(123); check(Loc.current == .de, "← picks the previous language")
        tour.debugKey(126); check(Loc.current == .ko, "↑ moves a row up")
        tour.choose(.en)
        check(Loc.current == .en && primaryTitle(tour) == "Continue", "back to English (\(primaryTitle(tour)))")
        tour.next()
        check(tour.page == .card(0) && Prefs.string(forKey: langKey) == "en", "Continue saves and opens card 1")
        check(tour.skipButton != nil && tour.art?.kind == .speed, "card 1: Skip + speed art")
        tour.debugKey(124); check(tour.page == .card(1), "→ next card")
        tour.debugKey(123); check(tour.page == .card(0), "← previous card")
        tour.debugKey(123); check(tour.page == .language, "← from card 1 returns to the language page")
        tour.next()
        let cards = WelcomeTourVC.cards()
        check(cards.count == 6, "six cards")
        for (i, kind) in TourArtView.Kind.allCases.enumerated() {
            tour.go(.card(i))
            check(tour.art?.kind == kind && tour.titleLabel?.stringValue == cards[i].title, "card \(i + 1) renders")
        }
        check(tour.art?.running == !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "art animates unless Reduce Motion")
        tour.go(.card(2))
        tour.debugKey(53)   // Esc = Skip
        check(await waitGone(tour), "Skip closes the sheet")
        check(tour.outcome == .skipped && !FirstRun.needsTour, "Skip marks the tour seen")
        await sleep(0.3)
        check((root.presentedViewControllers ?? []).isEmpty, "nothing else opens after Skip in a test run")


        // 4) Once per version
        check(!root.startFirstRunIfNeeded(force: true), "not shown again once seen")
        Prefs.set("0", forKey: FirstRun.tourKey)
        check(FirstRun.needsTour, "older tour revision → shown again")
        Prefs.set(String(FirstRun.tourRevision), forKey: FirstRun.tourKey)
        check(!FirstRun.needsTour, "current revision → not shown")


        // 5) Updating from an older version: the language page first, on the saved language (Continue keeps it),
        //    then the tour; not connected → Set Up Google Drive (choose step)
        Loc.set(.zh)
        Prefs.removeObject(forKey: FirstRun.tourKey)
        check(root.startFirstRunIfNeeded(force: true), "update shows the tour")
        if let t2 = await waitTour() {
            check(t2.includesLanguage && t2.page == .language && Loc.current == .zh, "update: language page first")
            check(t2.tiles.filter(\.isSelected).map(\.language) == [.zh], "update: saved language preselected")
            t2.next()
            check(t2.page == .card(0) && Loc.current == .zh && Prefs.string(forKey: langKey) == "zh", "update: Continue keeps the language, opens the tour")
            t2.debugKey(123); check(t2.page == .language, "update: ← from card 1 returns to the language page")
            t2.next()
            t2.connectedOverride = false
            t2.go(.card(5))
            check(primaryTitle(t2) == L("连接 Google Drive", "Connect Google Drive"), "last card: Connect Google Drive (\(primaryTitle(t2)))")
            t2.debugKey(124)   // → on the last card = the primary button
            check(await waitGone(t2) && t2.outcome == .connect, "last card closes the tour")
            var onb: OnboardingVC?
            for _ in 0..<30 {
                if let o = root.presentedViewControllers?.first(where: { $0 is OnboardingVC }) as? OnboardingVC { onb = o; break }
                await sleep(0.1)
            }
            check(onb?.step == .choose, "routes to Quick start / own key (\(String(describing: onb?.step)))")
            if let onb { root.dismiss(onb); check(await waitGone(onb), "onboarding closes") }
        } else { fails.append("update: tour not shown") }

        // 5b) Updating with "Follow Mac" saved: same order; Continue without a click keeps Follow Mac (not a fixed language)
        Loc.followSystem()
        Prefs.removeObject(forKey: FirstRun.tourKey)
        check(root.startFirstRunIfNeeded(force: true), "update (Follow Mac) shows the tour")
        if let t5 = await waitTour() {
            check(t5.includesLanguage && t5.page == .language, "update (Follow Mac): language page first")
            check(t5.tiles.filter(\.isSelected).map(\.language) == [Loc.current], "update (Follow Mac): current language preselected")
            t5.next()
            check(t5.page == .card(0) && Loc.followsSystem && Prefs.string(forKey: langKey) == Loc.followMacValue, "update (Follow Mac): kept")
            t5.skip(); check(await waitGone(t5), "update (Follow Mac): Skip closes")
        } else { fails.append("update (Follow Mac): tour not shown") }
        // A saved language and the tour already seen: nothing at launch
        check(!FirstRun.needsLanguage && !FirstRun.needsTour && !root.startFirstRunIfNeeded(force: true), "update seen: nothing at launch")
        Loc.set(.en)


        // 6) Connected: the last button just starts the app
        root.showTour()
        if let t3 = await waitTour() {
            check(!t3.includesLanguage, "Show Tutorial has no language page")
            t3.connectedOverride = true
            t3.go(.card(5))
            check(primaryTitle(t3) == "Start using Gigaferry" && t3.skipButton == nil, "connected: Start using Gigaferry")
            t3.next()
            check(await waitGone(t3) && t3.outcome == .done, "Start closes the tour")
            await sleep(0.3)
            check(!(root.presentedViewControllers ?? []).contains { $0 is OnboardingVC }, "connected: no onboarding")
        } else { fails.append("Show Tutorial: tour not shown") }


        // 7) Entry points: Help menu, ⌘K, Help page
        if let item = helpItem(), let action = item.action {
            NSApp.sendAction(action, to: item.target, from: item)
            if let t4 = await waitTour() {
                check(!t4.includesLanguage && t4.page == .card(0), "Help menu opens the tour")
                t4.skip(); _ = await waitGone(t4)
            } else { fails.append("Help menu: tour not shown") }
        } else { fails.append("Help menu item missing") }
        check(NSApp.helpMenu != nil, "Help menu registered")
        check(CommandPalette.commands(root: root, engine: engine).contains { $0.title == "Show Tutorial…" }, "⌘K entry")
        root.selectSection(.help)
        check((root.currentVC as? HelpVC)?.tutorialButton != nil, "Help page button")


        // 8) "Follow Mac" is a choice too (saved; the picker doesn't come back)
        Loc.followSystem()
        check(Loc.followsSystem && Prefs.string(forKey: langKey) == Loc.followMacValue && !FirstRun.needsLanguage, "Follow Mac saved")
        Loc.set(.en)
        log.append("cards=\(cards.count) languages=\(Language.available.count) suggested=\(mac?.rawValue ?? "none")")
        finish()
    }

    // MARK: Snapshots

    private static func render(_ v: NSView, to url: URL) {
        v.layoutSubtreeIfNeeded()
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds),
              let out = v.bitmapImageRepForCachingDisplay(in: v.bounds),
              let ctx = NSGraphicsContext(bitmapImageRep: out) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        v.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            NSRect(origin: .zero, size: v.bounds.size).fill()
        }
        rep.draw(in: NSRect(origin: .zero, size: v.bounds.size), from: .zero, operation: .sourceOver,
                 fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
        try? out.representation(using: .png, properties: [:])?.write(to: url)
    }

    private static func snapshots(engine: QueueEngine, dir: String) async {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        await sleep(1.5)
        let langs = (ProcessInfo.processInfo.environment["GIGAFERRY_SNAPSHOT_TOUR_LANGS"] ?? "en,zh,de")
            .split(separator: ",").compactMap { Language(code: String($0)) }
        func shoot(_ vc: WelcomeTourVC, _ name: String, setup: (() -> Void)? = nil) async {
            vc.animationsEnabled = false
            let w = NSWindow(contentViewController: vc)
            w.isReleasedWhenClosed = false   // Swift owns it; closing must not release it a second time
            w.appearance = NSApp.appearance
            w.setContentSize(WelcomeTourVC.size)
            setup?()
            await sleep(0.35)
            if let v = w.contentView { render(v, to: URL(fileURLWithPath: "\(dir)/\(name).png")) }
            w.close()
        }
        for lang in langs {
            Loc.set(lang)
            let tag = "\(lang.rawValue)-\(AppTheme.current.rawValue)"
            await shoot(WelcomeTourVC(engine: engine, includeLanguage: true), "tour0-language-\(tag)")
            for (i, kind) in TourArtView.Kind.allCases.enumerated() {
                let vc = WelcomeTourVC(engine: engine, includeLanguage: false)
                vc.connectedOverride = false
                await shoot(vc, "tour\(i + 1)-\(kind)-\(tag)") { vc.go(.card(i)) }
            }
            let vc = WelcomeTourVC(engine: engine, includeLanguage: false)
            vc.connectedOverride = true
            await shoot(vc, "tour6b-connected-\(tag)") { vc.go(.card(5)) }
        }
        FileHandle.standardError.write(Data("TOUR_SNAPSHOTS_DONE\n".utf8))
        engine.shutdown()
        exit(0)
    }
}

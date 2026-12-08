import AppKit
import Combine

// First launch: pick a language, then a short tour of what Gigaferry does, then — when no Google Drive is
// connected yet — the Set Up Google Drive flow (OnboardingVC). People updating from an older version see the
// language page (on the language they use) and then the tour, once (cf.tour.seenVersion). Help menu, Help page
// and ⌘K show the tour again (without the language page).
//   FirstRun        what to show at launch (never in self-test / snapshot runs unless a test asks)
//   WelcomeTourVC   the sheet: optional language page + six feature cards (page dots, Back / Continue, Skip, ← →)
//   LanguageTile    one language in the picker grid
//   PageDots        the page indicator (click a dot to jump)
//   TourArtView     the small illustration on each card, drawn with plain views; animated unless Reduce Motion

extension Notification.Name {
    /// Post from anywhere to show the tour again (Help menu, Help page, ⌘K)
    static let cfShowTour = Notification.Name("cfShowTour")
}

@MainActor private var tourReduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

enum FirstRun {
    /// Bump when the tour changes enough that everyone should see it again
    static let tourRevision = 1
    static let tourKey = "cf.tour.seenVersion"

    /// No language chosen yet (and none forced with GIGAFERRY_LANG for this run)
    static var needsLanguage: Bool { !Loc.hasChosen && !Loc.overridden }
    /// The current tour hasn't been seen (first launch, or the first launch after updating)
    static var needsTour: Bool { (Prefs.string(forKey: tourKey).flatMap { Int($0) } ?? 0) < tourRevision }
    static func markTourSeen() { Prefs.set(String(tourRevision), forKey: tourKey) }

    /// Self-test and snapshot runs never get first-run sheets (other features' suites included);
    /// GIGAFERRY_FIRSTRUN=1 asks for them in a test run (test data directory only).
    static var allowedInThisRun: Bool {
        let env = ProcessInfo.processInfo.environment
        if env["GIGAFERRY_FIRSTRUN"] != nil { return isTestDataDir }
        return !env.keys.contains(where: { $0.hasPrefix("GIGAFERRY_SELFTEST") || $0.hasPrefix("GIGAFERRY_SNAPSHOT") })
            && env["GIGAFERRY_DEMO"] == nil
    }
}

// MARK: - The sheet

@MainActor
final class WelcomeTourVC: NSViewController {
    enum Outcome { case skipped, done, connect }
    enum Page: Equatable { case language, card(Int) }

    struct Card {
        let kicker: String, title: String, body: String, facts: [String]
        let art: TourArtView.Kind
    }

    /// The six cards, in the current language
    static func cards() -> [Card] {
        [
            Card(kicker: L("速度", "Speed"),
                 title: L("全速上传和下载", "Upload and download at full speed"),
                 body: L("Gigaferry 同时传很多个文件，把你的宽带跑满。不用先同步到 Mac，也不会像网页那样把下载打包成 zip。",
                         "Gigaferry moves many files at once, so your connection runs flat out. Nothing syncs to your Mac first, and downloads never arrive as zip files."),
                 facts: [L("最多 32 个文件同时传", "Up to 32 files at once"),
                         L("断网自动重试，传完之前 Mac 不会睡着", "Retries when the network drops and keeps your Mac awake")],
                 art: .speed),
            Card(kicker: L("浏览", "Browse"),
                 title: L("像访达一样浏览 Google Drive", "Browse Drive like Finder"),
                 body: L("文件夹、缩略图、拖进拖出，都在一个窗口里。选中照片或视频按空格键就能预览，不用开浏览器。",
                         "Folders, thumbnails and drag and drop, all in one window. Select a photo or video and press Space to preview it — no browser tab needed."),
                 facts: [L("空格键预览照片和视频", "Space to preview photos and videos"),
                         L("拖进来上传，拖出去下载", "Drag in to upload, drag out to download")],
                 art: .browse),
            Card(kicker: L("共享", "Sharing"),
                 title: L("共享出去，也能打开别人共享的", "Share, and open what's shared with you"),
                 body: L("在 App 里直接用链接或指定的人共享文件和文件夹。别人共享给你的都在「与我共享」里，可以直接下载。",
                         "Share files and folders with a link or with people, right from the app. Everything others share with you is in Shared with me, ready to download."),
                 facts: [L("一键拷贝共享链接", "Copy a share link in one click"),
                         L("打开朋友发来的 Drive 链接，直接下载或上传", "Open a friend's Drive link to download or upload")],
                 art: .share),
            Card(kicker: L("账号", "Accounts"),
                 title: L("多个 Google 账号和共享云端硬盘", "Several Google accounts and Shared drives"),
                 body: L("个人和工作账号可以一起加，一键切换。Google Workspace 的共享云端硬盘就在「我的云端硬盘」旁边，每个账号都有自己的 750 GB/天额度。",
                         "Add your personal and work accounts side by side and switch in one click. Shared drives from Google Workspace sit right next to My Drive, and every account has its own 750 GB a day."),
                 facts: [L("个人和工作账号一起用", "Personal and work accounts together"),
                         L("共享云端硬盘和「我的云端硬盘」并排显示", "Shared drives right next to My Drive")],
                 art: .accounts),
            Card(kicker: L("整理", "Organize"),
                 title: L("给网盘做个大扫除", "Clean up your Drive"),
                 body: L("几秒钟找出重复文件、大文件和 .DS_Store 这类系统杂项，再移到网盘的回收站。不会永久删除，随时可以恢复。",
                         "Find duplicates, big files and junk like .DS_Store in seconds, then move them to Drive's Trash. Nothing is deleted for good, so you can always restore."),
                 facts: [L("重复文件和大文件一目了然", "Duplicates and big files at a glance"),
                         L("只移到回收站，30 天内可以恢复", "Only moved to the Trash — restore within 30 days")],
                 art: .organize),
            Card(kicker: L("储存卡", "Cards"),
                 title: L("备份相机储存卡和硬盘", "Back up camera cards and drives"),
                 body: L("插上储存卡，Gigaferry 会问要不要备份，并按拍摄整理好文件夹。每次传完都会核对一遍，什么时候可以放心格式化，一看就知道。",
                         "Plug in a card and Gigaferry offers to back it up into tidy shoot folders. Every backup is checked when it finishes, so you know when it's safe to format."),
                 facts: [L("直接从卡传到网盘，不占 Mac 的空间", "Straight from the card — no space used on your Mac"),
                         L("核对通过才显示「可放心格式化」", "“Safe to format” only after the check passes")],
                 art: .cards),
        ]
    }

    private let engine: QueueEngine
    /// The first page is the language picker (first launch only)
    let includesLanguage: Bool
    private(set) var page: Page
    private(set) var outcome: Outcome?
    var onFinish: ((Outcome) -> Void)?
    /// Tests: pretend Google Drive is / isn't connected
    var connectedOverride: Bool? { didSet { if isViewLoaded { renderFooter() } } }
    /// Snapshots: no motion at all
    var animationsEnabled = true

    private let headerTitle = makeLabel("Gigaferry")
    private let headerTagline = makeLabel("", color: .secondaryLabelColor)
    private let counter = NSTextField(labelWithString: "")
    private let pageHost = TourKeyView()
    private var pageView: NSView?
    private(set) var art: TourArtView?
    private let footer = NSView()
    private let dots = PageDots()
    private(set) var tiles: [LanguageTile] = []
    /// A language tile was clicked on the language page (Continue then saves the shown language)
    private var languageTouched = false
    private(set) var titleLabel: NSTextField?
    private(set) var primaryButton: CFButton?
    private(set) var skipButton: CFButton?
    private var langObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()
    private var lastConnected: Bool?

    init(engine: QueueEngine, includeLanguage: Bool) {
        self.engine = engine
        self.includesLanguage = includeLanguage
        self.page = includeLanguage ? .language : .card(0)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    static let size = NSSize(width: 720, height: 620)
    private var cardCount: Int { Self.cards().count }
    var isConnected: Bool { connectedOverride ?? engine.remotes.contains { $0.isDrive } }

    override func loadView() {
        let root = BackdropView(frame: NSRect(origin: .zero, size: Self.size))
        view = root
        preferredContentSize = Self.size
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Header: logo + name + tagline, page counter on the right
        let logo = NSImageView(image: makeLogoImage(size: 28))
        logo.translatesAutoresizingMaskIntoConstraints = false
        logo.widthAnchor.constraint(equalToConstant: 28).isActive = true
        logo.heightAnchor.constraint(equalToConstant: 28).isActive = true
        headerTitle.font = .systemFont(ofSize: 13.5, weight: .bold)
        headerTagline.font = Typo.caption
        headerTagline.lineBreakMode = .byTruncatingTail
        headerTagline.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        counter.setContentHuggingPriority(.required, for: .horizontal)
        counter.setContentCompressionResistancePriority(.required, for: .horizontal)
        let names = vstack([headerTitle, headerTagline], spacing: 1)
        names.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = hstack([logo, names, flexibleSpacer(), counter], spacing: 10, alignment: .centerY)
        header.translatesAutoresizingMaskIntoConstraints = false
        let line = HairlineView()
        pageHost.translatesAutoresizingMaskIntoConstraints = false
        pageHost.wantsLayer = true
        pageHost.onKey = { [weak self] code in self?.handleKey(code) ?? false }
        footer.translatesAutoresizingMaskIntoConstraints = false
        for v in [header, line, pageHost, footer] { view.addSubview(v) }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.topAnchor, constant: 16),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28),
            line.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 14),
            line.leadingAnchor.constraint(equalTo: view.leadingAnchor), line.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pageHost.topAnchor.constraint(equalTo: line.bottomAnchor),
            pageHost.leadingAnchor.constraint(equalTo: view.leadingAnchor), pageHost.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pageHost.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: view.leadingAnchor), footer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 64),
        ])
        dots.onSelect = { [weak self] i in self?.go(.card(i)) }
        langObserver = NotificationCenter.default.addObserver(forName: .cfLanguageChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.render(direction: 0) }
        }
        // The last card says "Connect Google Drive" or "Start using Gigaferry": follow the connection
        engine.uiChange.sink { [weak self] in
            guard let self, self.lastConnected != self.isConnected else { return }
            self.renderFooter()
        }.store(in: &cancellables)
        render(direction: 0)
    }

    deinit { if let o = langObserver { NotificationCenter.default.removeObserver(o) } }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(pageHost)
    }

    // MARK: Navigation

    func go(_ p: Page) {
        guard p != page else { return }
        let dir: CGFloat = order(p) > order(page) ? 1 : -1
        page = p
        render(direction: dir)
    }
    private func order(_ p: Page) -> Int { if case .card(let i) = p { return i + 1 } else { return 0 } }

    func next() {
        switch page {
        case .language:
            // Saves the choice (English when nothing was clicked). Someone updating who already chose a language
            // (or Follow Mac) and just clicks Continue keeps that saved choice exactly as it was.
            if languageTouched || !Loc.hasChosen { Loc.set(Loc.current) }
            go(.card(0))
        case .card(let i):
            if i + 1 < cardCount { go(.card(i + 1)) } else { finish(isConnected ? .done : .connect) }
        }
    }
    func back() {
        switch page {
        case .language: break
        case .card(let i):
            if i > 0 { go(.card(i - 1)) } else if includesLanguage { go(.language) }
        }
    }
    func skip() {
        guard case .card = page else { return }   // the language page has no Skip: a language is always chosen
        finish(.skipped)
    }
    func choose(_ lang: Language) {
        languageTouched = true
        Loc.set(lang)   // relocalizes the whole app (and this sheet, through cfLanguageChanged)
        for t in tiles { t.isSelected = t.language == lang }
    }

    private func finish(_ o: Outcome) {
        guard outcome == nil else { return }
        outcome = o
        FirstRun.markTourSeen()
        art?.stop()
        // Ask the presenter: dismiss(self) from the sheet itself closes it but can leave it listed in the
        // presenter's presentedViewControllers, and later sheets would then stack on a closed one
        if let p = presentingViewController { p.dismiss(self) } else { dismiss(self) }
        onFinish?(o)
    }

    /// ← → between cards (↑ ↓ too in the language grid), Esc skips; Return is the primary button's key equivalent
    private func handleKey(_ code: UInt16) -> Bool {
        switch (page, code) {
        case (.language, 123): moveLanguage(-1); return true
        case (.language, 124): moveLanguage(1); return true
        case (.language, 125): moveLanguage(3); return true
        case (.language, 126): moveLanguage(-3); return true
        case (.card, 123): back(); return true
        case (.card, 124): next(); return true
        case (.card, 53): skip(); return true
        default: return false
        }
    }
    private func moveLanguage(_ delta: Int) {
        let langs = tiles.map(\.language)
        guard let i = langs.firstIndex(of: Loc.current) else { if let f = langs.first { choose(f) }; return }
        let j = i + delta
        guard j >= 0, j < langs.count else { return }
        choose(langs[j])
    }

    // MARK: Rendering

    private func render(direction: CGFloat) {
        headerTagline.stringValue = L("Mac 上最好用的 Google Drive 客户端", "The Google Drive app your Mac deserves")
        let old = pageView
        let v: NSView
        switch page {
        case .language: v = buildLanguagePage()
        case .card(let i): v = buildCard(i)
        }
        v.translatesAutoresizingMaskIntoConstraints = false
        pageHost.addSubview(v)
        NSLayoutConstraint.activate([
            v.topAnchor.constraint(equalTo: pageHost.topAnchor), v.bottomAnchor.constraint(equalTo: pageHost.bottomAnchor),
            v.leadingAnchor.constraint(equalTo: pageHost.leadingAnchor), v.trailingAnchor.constraint(equalTo: pageHost.trailingAnchor),
        ])
        pageView = v
        renderFooter()
        pageHost.layoutSubtreeIfNeeded()
        let motion = animationsEnabled && !tourReduceMotion
        if let old {
            if direction == 0 || !animationsEnabled {
                old.removeFromSuperview()
            } else {
                // Out: fade (and slide when motion is on), then remove
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = motion ? 0.2 : 0.14
                    old.animator().alphaValue = 0
                }, completionHandler: { old.removeFromSuperview() })
                if motion { slide(old, from: 0, to: -direction * 26, duration: 0.24) }
            }
        }
        if direction != 0 && animationsEnabled {
            v.alphaValue = 0
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = motion ? 0.32 : 0.16
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
                v.animator().alphaValue = 1
            }
            if motion { slide(v, from: direction * 30, to: 0, duration: 0.38) }
        }
        art?.start(animated: motion)
        if view.window != nil { view.window?.makeFirstResponder(pageHost) }
    }

    private func slide(_ v: NSView, from: CGFloat, to: CGFloat, duration: CFTimeInterval) {
        v.wantsLayer = true
        guard let l = v.layer else { return }
        let a = CABasicAnimation(keyPath: "transform.translation.x")
        a.fromValue = from; a.toValue = to
        a.duration = duration
        a.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
        a.fillMode = .forwards; a.isRemovedOnCompletion = to == 0
        l.add(a, forKey: "cf.slide")
    }

    private func renderFooter() {
        footer.subviews.forEach { $0.removeFromSuperview() }
        let hair = HairlineView()
        footer.addSubview(hair)
        var left: [NSView] = [], right: [NSView] = []
        skipButton = nil
        switch page {
        case .language:
            counter.attributedStringValue = osdString("", size: 10.5)
            let cont = CFButton(L("继续", "Continue"), style: .primary, size: .large, symbol: "arrow.right") { [weak self] in self?.next() }
            cont.keyEquivalent = "\r"
            right = [cont]
            primaryButton = cont
            dots.isHidden = true
        case .card(let i):
            let n = cardCount
            counter.attributedStringValue = osdString(String(format: "%02d / %02d", i + 1, n), color: Theme.accent, size: 10.5)
            let last = i == n - 1
            let connected = isConnected
            lastConnected = connected
            if !(last && connected) {
                let s = CFButton(L("跳过", "Skip"), style: .plain) { [weak self] in self?.skip() }
                s.toolTip = L("关闭教程（以后可在「帮助」里再看）", "Close the tour (Help shows it again any time)")
                left = [s]; skipButton = s
            }
            if i > 0 || includesLanguage {
                right.append(CFButton(L("返回", "Back"), style: .secondary, size: .large) { [weak self] in self?.back() })
            }
            let title = !last ? L("继续", "Continue")
                : connected ? L("开始使用 Gigaferry", "Start using Gigaferry") : L("连接 Google Drive", "Connect Google Drive")
            let primary = CFButton(title, style: .primary, size: .large, symbol: last && connected ? "checkmark" : "arrow.right") { [weak self] in self?.next() }
            primary.keyEquivalent = "\r"
            right.append(primary)
            primaryButton = primary
            dots.isHidden = false
            dots.count = n
            dots.current = i
        }
        let l = hstack(left, spacing: 8), r = hstack(right, spacing: 8)
        for v in [l, r, dots] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; footer.addSubview(v) }
        NSLayoutConstraint.activate([
            hair.topAnchor.constraint(equalTo: footer.topAnchor),
            hair.leadingAnchor.constraint(equalTo: footer.leadingAnchor), hair.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            l.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 22), l.centerYAnchor.constraint(equalTo: footer.centerYAnchor, constant: 1),
            r.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -24), r.centerYAnchor.constraint(equalTo: footer.centerYAnchor, constant: 1),
            dots.centerYAnchor.constraint(equalTo: footer.centerYAnchor, constant: 1),
            // Centred, but moves aside for long button titles (German, French…) instead of running under them
            dots.trailingAnchor.constraint(lessThanOrEqualTo: r.leadingAnchor, constant: -18),
            dots.leadingAnchor.constraint(greaterThanOrEqualTo: l.trailingAnchor, constant: 18),
        ])
        let centre = dots.centerXAnchor.constraint(equalTo: footer.centerXAnchor)
        centre.priority = .init(450)   // below the window's own size (500): never widens the sheet
        centre.isActive = true
    }

    // MARK: Language page

    private func buildLanguagePage() -> NSView {
        art?.stop(); art = nil
        let v = NSView()
        let kicker = NSTextField(labelWithString: "")
        // In every language at once, so anyone can tell what this page is about
        kicker.attributedStringValue = osdString("Language · 语言 · 語言 · 言語 · 언어 · Idioma · Langue · Sprache", color: Theme.accent, size: 10.5)
        let title = makeLabel(L("选择语言", "Choose your language"), multiline: true)
        title.font = .systemFont(ofSize: 25, weight: .heavy)
        titleLabel = title
        let sub = wrapLabel(L("点一下马上生效。以后随时可以在「设置」里更改。", "Your choice applies right away. You can change it any time in Settings."),
                            font: Typo.body, color: .secondaryLabelColor)
        let suggested = Loc.suggested(from: Loc.macLanguages)
        var langs = Language.available
        if !langs.contains(Loc.current) { langs.append(Loc.current) }
        tiles = Language.allCases.filter { langs.contains($0) }.map { lang in
            let t = LanguageTile(lang, suggested: lang == suggested)
            t.isSelected = lang == Loc.current
            t.onSelect = { [weak self] in self?.choose(lang) }
            return t
        }
        var rows: [NSView] = []
        stride(from: 0, to: tiles.count, by: 3).forEach { start in
            var row = Array(tiles[start..<min(start + 3, tiles.count)]) as [NSView]
            while row.count < 3 { let pad = NSView(); pad.translatesAutoresizingMaskIntoConstraints = false; row.append(pad) }
            let h = NSStackView(views: row)
            h.orientation = .horizontal; h.distribution = .fillEqually; h.spacing = 12
            rows.append(h)
        }
        let grid = vstack(rows, spacing: 12)
        for r in rows { r.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true }
        let col = vstack([kicker, title, sub, grid], spacing: 6)
        col.setCustomSpacing(10, after: kicker)
        col.setCustomSpacing(22, after: sub)
        for x in [title, sub, grid] { x.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true }
        col.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(col)
        // Vertically centred in the sheet (it's shorter than a card)
        let mid = col.centerYAnchor.constraint(equalTo: v.centerYAnchor, constant: -6)
        mid.priority = .init(450)
        NSLayoutConstraint.activate([
            mid,
            col.topAnchor.constraint(greaterThanOrEqualTo: v.topAnchor, constant: 24),
            col.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 36),
            col.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -36),
        ])
        return v
    }

    // MARK: Cards

    private func buildCard(_ i: Int) -> NSView {
        let all = Self.cards()
        let c = all[max(0, min(i, all.count - 1))]
        art?.stop()
        let v = NSView()
        let stage = ThemedBox(); stage.translatesAutoresizingMaskIntoConstraints = false
        stage.fillColor = Theme.card; stage.chamfer = 14; stage.boxRadius = Theme.Radius.card
        let grid = DotGridView(); grid.translatesAutoresizingMaskIntoConstraints = false
        let a = TourArtView(kind: c.art)
        a.translatesAutoresizingMaskIntoConstraints = false
        art = a
        stage.addSubview(grid); stage.addSubview(a)
        let corners = ViewfinderCorners(); corners.radius = 3; corners.length = 12; corners.lineWidth = 1.25
        corners.color = Theme.accent.withAlphaComponent(0.7)
        stage.addSubview(corners)
        NSLayoutConstraint.activate([
            stage.heightAnchor.constraint(equalToConstant: 222),
            grid.topAnchor.constraint(equalTo: stage.topAnchor), grid.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            grid.leadingAnchor.constraint(equalTo: stage.leadingAnchor), grid.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            a.topAnchor.constraint(equalTo: stage.topAnchor), a.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            a.leadingAnchor.constraint(equalTo: stage.leadingAnchor), a.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            corners.topAnchor.constraint(equalTo: stage.topAnchor, constant: 9), corners.bottomAnchor.constraint(equalTo: stage.bottomAnchor, constant: -9),
            corners.leadingAnchor.constraint(equalTo: stage.leadingAnchor, constant: 9), corners.trailingAnchor.constraint(equalTo: stage.trailingAnchor, constant: -9),
        ])
        let kicker = NSTextField(labelWithString: "")
        let k = NSMutableAttributedString(attributedString: osdString(String(format: "%02d", i + 1), color: Theme.accent, size: 11))
        k.append(NSAttributedString(string: "  "))
        k.append(osdString(c.kicker, color: Theme.accent, size: 11))
        kicker.attributedStringValue = k
        let title = makeLabel(c.title, multiline: true)
        title.font = .systemFont(ofSize: 24, weight: .heavy)
        titleLabel = title
        let body = makeLabel("", multiline: true)
        let ps = NSMutableParagraphStyle(); ps.lineSpacing = 2.5
        body.attributedStringValue = NSAttributedString(string: c.body, attributes: [
            .font: NSFont.systemFont(ofSize: 13.5), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: ps])
        var factViews: [NSView] = []
        for f in c.facts {
            let ic = symbolView("checkmark", color: Theme.accent, size: 10.5)!
            let l = wrapLabel(f, font: .systemFont(ofSize: 12.5, weight: .medium), color: .labelColor)
            let row = hstack([ic, l], spacing: 7, alignment: .firstBaseline)
            factViews.append(row)
        }
        let facts = vstack(factViews, spacing: 5)
        let col = vstack([stage, kicker, title, body, facts], spacing: 6)
        col.setCustomSpacing(20, after: stage)
        col.setCustomSpacing(8, after: kicker)
        col.setCustomSpacing(8, after: title)
        col.setCustomSpacing(14, after: body)
        for x in [stage, title, body, facts] { x.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true }
        col.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(col)
        NSLayoutConstraint.activate([
            col.topAnchor.constraint(equalTo: v.topAnchor, constant: 22),
            col.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 36),
            col.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -36),
        ])
        return v
    }

    // MARK: Test hooks

    func debugKey(_ code: UInt16) { _ = handleKey(code) }
}

/// Takes keyboard focus for the sheet: arrow keys and Esc go to the tour
final class TourKeyView: NSView {
    var onKey: ((UInt16) -> Bool)?
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.intersection([.command, .option, .control]).isEmpty, onKey?(event.keyCode) == true { return }
        super.keyDown(with: event)
    }
    override func cancelOperation(_ sender: Any?) { _ = onKey?(53) }
}

/// The stage's faint dot grid (drawn, so snapshots show it too)
final class DotGridView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        (dark ? NSColor.white : NSColor.black).withAlphaComponent(dark ? 0.07 : 0.08).setFill()
        let step: CGFloat = 16
        var y = step / 2
        while y < bounds.height {
            var x = step / 2
            while x < bounds.width {
                NSRect(x: x - 0.75, y: y - 0.75, width: 1.5, height: 1.5).fill()
                x += step
            }
            y += step
        }
    }
}

// MARK: - Language tile

@MainActor
final class LanguageTile: ThemedBox {
    let language: Language
    var isSelected = false { didSet { restyle() } }
    var onSelect: (() -> Void)?
    let suggested: Bool
    private let radio = ThemedBox()
    private let dot = ThemedBox()
    private let code = NSTextField(labelWithString: "")
    private var hovering = false { didSet { restyle() } }

    init(_ language: Language, suggested: Bool) {
        self.language = language
        self.suggested = suggested
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        chamfer = 10; boxRadius = 10
        let name = makeLabel(language.nativeName)
        name.font = .systemFont(ofSize: 15.5, weight: .semibold)
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var meta: [NSView] = [code]
        if suggested { meta.append(Pill(L("推荐", "Suggested"), tint: Theme.accent, symbol: "sparkles")) }
        let metaRow = hstack(meta, spacing: 8, alignment: .centerY)
        metaRow.heightAnchor.constraint(equalToConstant: 20).isActive = true   // same height with or without the badge
        let col = vstack([name, metaRow], spacing: 4)
        col.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        radio.translatesAutoresizingMaskIntoConstraints = false
        radio.boxRadius = 9; radio.boxBorderWidth = 1.5
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.boxRadius = 4.5
        radio.addSubview(dot)
        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col); addSubview(radio)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 66),
            col.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            col.centerYAnchor.constraint(equalTo: centerYAnchor),
            col.trailingAnchor.constraint(lessThanOrEqualTo: radio.leadingAnchor, constant: -8),
            radio.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            radio.centerYAnchor.constraint(equalTo: centerYAnchor),
            radio.widthAnchor.constraint(equalToConstant: 18), radio.heightAnchor.constraint(equalToConstant: 18),
            dot.widthAnchor.constraint(equalToConstant: 9), dot.heightAnchor.constraint(equalToConstant: 9),
            dot.centerXAnchor.constraint(equalTo: radio.centerXAnchor), dot.centerYAnchor.constraint(equalTo: radio.centerYAnchor),
        ])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil))
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(language.nativeName)
        restyle()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onSelect?() }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func accessibilityValue() -> Any? { isSelected ? 1 : 0 }
    override func accessibilityPerformPress() -> Bool { onSelect?(); return true }

    private func restyle() {
        fillColor = isSelected ? Theme.accent.withAlphaComponent(0.13) : (hovering ? Theme.controlFillHover : Theme.card)
        radio.strokeColor = isSelected ? Theme.accent : NSColor.tertiaryLabelColor
        radio.fillColor = .clear
        dot.fillColor = isSelected ? Theme.accent : .clear
        code.attributedStringValue = osdString(language.rawValue, color: isSelected ? Theme.accent : .tertiaryLabelColor, size: 10)
    }
}

// MARK: - Page dots

final class PageDots: NSView {
    var count = 0 { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    var current = 0 { didSet { needsDisplay = true } }
    var onSelect: ((Int) -> Void)?
    private let pitch: CGFloat = 14, active: CGFloat = 20

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: count > 0 ? CGFloat(count - 1) * pitch + active : 0, height: 14)
    }
    private func rect(_ i: Int) -> NSRect {
        let x = CGFloat(i) * pitch + (i > current ? active - 6 : 0)
        return NSRect(x: x, y: 4, width: i == current ? active : 6, height: 6)
    }
    override func draw(_ dirtyRect: NSRect) {
        for i in 0..<count {
            let r = rect(i)
            (i == current ? Theme.accent : NSColor.tertiaryLabelColor.withAlphaComponent(0.55)).setFill()
            NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3).fill()
        }
    }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        for i in 0..<count where rect(i).insetBy(dx: -4, dy: -6).contains(p) { onSelect?(i); return }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .valueIndicator }
    override func accessibilityValue() -> Any? { "\(current + 1) / \(count)" }
}

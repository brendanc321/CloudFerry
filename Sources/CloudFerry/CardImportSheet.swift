import AppKit
import Combine

// The card import sheet: every way of backing up a camera card ends here (insert banner, drive rows, Back up all,
// drop zone, Dock / Open With, ⌘K, New Transfer). It asks for the shoot date, project, sub-shoot and camera, shows the
// exact cloud folder each card will land in, and lets each card go whole or partly.

/// Non-modal panel that hosts the sheet (one at a time; inserting another card adds it to the open sheet).
@MainActor
final class CardImportPanel: NSObject, NSWindowDelegate {
    private(set) static var shared: CardImportPanel?
    let panel: KeyPanel
    let vc: CardImportVC

    /// - focus: false when a card was just inserted: the sheet appears without taking the keyboard (Return keeps going to
    ///   whatever the user is typing in); clicking it, or the notification, makes it active.
    /// - remote / root: a destination chosen elsewhere (New Transfer, Browse); nil = the card's last place or the default.
    static func open(engine: QueueEngine, cards: [CardSource], focus: Bool = true,
                     settings: TransferSettings? = nil, presetName: String? = nil,
                     remote: String? = nil, root: String? = nil) {
        guard !cards.isEmpty else { return }
        if let s = shared {
            if let settings { s.vc.settingsOverride = settings; s.vc.presetName = presetName }
            s.vc.add(cards)
            // remote is a location spec (My Drive "gdrive" or a Shared drive "gdrive,team_drive=…"): look up its account
            if let remote, engine.remote(named: remote) != nil { s.vc.setDestination(remote: remote, root: root ?? "") }
            s.show(focus: focus)
            return
        }
        let p = CardImportPanel(engine: engine, cards: cards, remote: remote, root: root)
        p.vc.settingsOverride = settings
        p.vc.presetName = presetName
        shared = p
        p.show(focus: focus)
    }

    private init(engine: QueueEngine, cards: [CardSource], remote: String?, root: String?) {
        vc = CardImportVC(engine: engine, cards: cards, remote: remote, root: root)
        panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 780, height: 640),
                         styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.title = L("备份储存卡", "Back up cards")
        panel.isFloatingPanel = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.minSize = NSSize(width: 700, height: 440)
        panel.contentViewController = vc
        panel.delegate = self
        vc.onClose = { [weak self] in self?.close() }
        vc.onWantsResize = { [weak self] in self?.fit() }
    }

    func show(focus: Bool) {
        fit()
        if !panel.isVisible { panel.center() }
        if focus {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        } else if isTestDataDir {
            panel.orderBack(nil)   // test runs: never jump in front of the owner's windows
        } else {
            // Visible, but the keyboard stays where it is; the Dock icon bounces once
            panel.orderFrontRegardless()
            if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        }
    }

    /// Grow / shrink to the content, within the screen
    func fit() {
        let want = vc.preferredHeight()
        let screenH = (panel.screen ?? NSScreen.main)?.visibleFrame.height ?? 900
        let cap = ProcessInfo.processInfo.environment["CLOUDFERRY_SNAPSHOT_CARDSHEET"] != nil ? 1600 : screenH - 60
        let h = min(max(want, 440), cap)
        var f = panel.frame
        let content = panel.contentRect(forFrameRect: f)
        guard abs(content.height - h) > 1 else { return }
        let dh = h - content.height
        f.size.height += dh
        f.origin.y -= dh
        panel.setFrame(f, display: true, animate: panel.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    func close() {
        vc.teardown()
        panel.delegate = nil
        panel.orderOut(nil)
        if Self.shared === self { Self.shared = nil }
    }
    func windowWillClose(_ notification: Notification) {
        vc.teardown()
        if Self.shared === self { Self.shared = nil }
    }
}

/// Cancellation flag shared with background scans
final class ScanFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    var canceled: Bool { lock.lock(); defer { lock.unlock() }; return v }
    func cancel() { lock.lock(); v = true; lock.unlock() }
}

// MARK: - Sheet

@MainActor
final class CardImportVC: NSViewController, NSComboBoxDelegate, NSTextFieldDelegate {
    let engine: QueueEngine
    var onClose: (() -> Void)?
    var onWantsResize: (() -> Void)?
    /// Preset chosen in New Transfer (this backup only); nil = current settings
    var settingsOverride: TransferSettings?
    var presetName: String?
    private(set) var rows: [CardRowView] = []
    private var bag = Set<AnyCancellable>()

    // Shared fields
    private let datePicker = NSDatePicker()
    private let dateCaption = makeLabel("", size: 11.5, color: .secondaryLabelColor)
    private let projectCombo = NSComboBox()
    private let shootCombo = NSComboBox()
    private let layoutPopup = NSPopUpButton()
    private let remotePopup = NSPopUpButton()
    private var rootButton: CFButton!
    private let layoutCaption = makeLabel("", size: 11, color: .tertiaryLabelColor, mono: true)

    private let titleLabel = makeLabel("", size: 20, weight: .bold)
    private let subtitleLabel = makeLabel("", size: 12.5, color: .secondaryLabelColor)
    private let bannerHolder = NSStackView()
    private let cardsHeader = makeLabel("", size: 13, weight: .semibold)
    private let cardsStack = NSStackView()
    private let summaryLabel = makeLabel("", size: 13, weight: .semibold, mono: true)
    private let capLabel = makeLabel("", size: 11.5, color: .secondaryLabelColor)
    private var startButton: CFButton!
    private let scroll = NSScrollView()
    private let doc = FlippedView()
    private let content = NSStackView()
    private var headerHeight: CGFloat = 0
    private var footerHeight: CGFloat = 0

    private(set) var remote: String = ""
    private(set) var rootPath: String = ""
    private var dateEdited = false
    private var dateFromMemory = false
    private var lastRemotesSig = ""
    private var listing: [String: [String]] = [:]     // "remote|path" → folder names (missing = not loaded)
    private var listingPending = Set<String>()
    private var listingMissing = Set<String>()        // "remote|path" that doesn't exist yet
    private var refreshTask: Task<Void, Never>?
    private var namingObserver: NSObjectProtocol?
    /// What's already in candidate card folders (folderKey(fs) → nil while loading), to spot another card's clips
    private var cloudFolders: [String: QueueEngine.CloudFolderState?] = [:]
    /// Return was pressed while cloud checks / card scans were still running: start as soon as they finish
    private var startRequested = false
    private var startWait: Task<Void, Never>?
    private var started = false
    /// Test hook: the later recording day offered for a re-inserted card
    private(set) var newerDayOffered: String?
    private let useDayButton = CFButton("", style: .plain, size: .small, symbol: "calendar.badge.clock")

    init(engine: QueueEngine, cards: [CardSource], remote explicitRemote: String? = nil, root explicitRoot: String? = nil) {
        self.engine = engine
        super.init(nibName: nil, bundle: nil)
        let firstMem = cards.lazy.compactMap { $0.uuid.flatMap { IngestPrefs.cardMemory[$0] } }.first
        // remote: a location spec — an account's My Drive ("gdrive") or a Shared drive ("gdrive,team_drive=…")
        if let r = explicitRemote, engine.remote(named: r) != nil {
            remote = r; rootPath = (explicitRoot ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        } else if let m = firstMem, engine.remote(named: m.remote) != nil {
            remote = m.remote; rootPath = m.root
        } else {
            remote = engine.defaultDestRemote ?? engine.remotes.first(where: { $0.isDrive })?.name ?? engine.remotes.first?.name ?? ""
            rootPath = engine.defaultDestPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        }
        pendingCards = cards
    }
    required init?(coder: NSCoder) { fatalError() }
    private var pendingCards: [CardSource] = []

    // MARK: Build

    override func loadView() {
        let root = themedBox(fill: Theme.contentBackground, radius: 0, border: 0)
        root.frame = NSRect(x: 0, y: 0, width: 780, height: 640)

        // Header (clears the traffic lights)
        let icon = iconTile("sdcard.fill", tint: Theme.accent, size: 40)
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.stringValue = L("给这次拍摄起名，文件夹就按你的习惯排好：日期、项目、机位。",
                                      "Name the shoot and the folders follow how you organise footage: date, project, camera.")
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = hstack([icon, vstack([titleLabel, subtitleLabel], spacing: 3)], spacing: 14)
        header.translatesAutoresizingMaskIntoConstraints = false

        // Scrolling body
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay   // no reserved scroller gutter: cards line up with the footer
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        doc.translatesAutoresizingMaskIntoConstraints = false
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 14
        content.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(content)
        scroll.documentView = doc
        NSLayoutConstraint.activate([
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            content.topAnchor.constraint(equalTo: doc.topAnchor, constant: 4),
            content.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -16),
            content.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 24),
            content.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -24),
        ])

        bannerHolder.orientation = .vertical
        bannerHolder.alignment = .leading
        bannerHolder.spacing = 8
        content.addArrangedSubview(bannerHolder)
        pinWidth(bannerHolder, to: content)

        let shoot = buildShootCard()
        content.addArrangedSubview(shoot)
        pinWidth(shoot, to: content)

        let cardsHead = hstack([osdLabel(L("储存卡", "CARDS"), color: Theme.accent), cardsHeader, flexibleSpacer()], spacing: 8)
        content.setCustomSpacing(20, after: shoot)
        content.addArrangedSubview(cardsHead)
        pinWidth(cardsHead, to: content)
        cardsStack.orientation = .vertical
        cardsStack.alignment = .leading
        cardsStack.spacing = 10
        content.addArrangedSubview(cardsStack)
        pinWidth(cardsStack, to: content)

        // Footer
        let footerBar = NSView()
        footerBar.translatesAutoresizingMaskIntoConstraints = false
        let line = HairlineView()
        // Up to two lines so the longer notes (750 GB allowance, Chinese) are never cut off.
        capLabel.lineBreakMode = .byWordWrapping
        capLabel.maximumNumberOfLines = 2
        capLabel.cell?.truncatesLastVisibleLine = true
        capLabel.preferredMaxLayoutWidth = 420
        capLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let cancel = CFButton(L("取消", "Cancel"), style: .secondary, size: .large) { [weak self] in self?.onClose?() }
        cancel.keyEquivalent = "\u{1b}"
        startButton = CFButton(L("开始备份", "Start backup"), style: .primary, size: .large, symbol: "arrow.up.circle.fill") { [weak self] in self?.start() }
        startButton.keyEquivalent = "\r"
        startButton.toolTip = L("回车开始 · Esc 取消", "Return to start · Esc to cancel")
        let left = vstack([summaryLabel, capLabel], spacing: 3)
        left.setContentHuggingPriority(.defaultLow, for: .horizontal)
        left.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let fRow = hstack([left, flexibleSpacer(), cancel, startButton], spacing: 10)
        fRow.translatesAutoresizingMaskIntoConstraints = false
        footerBar.addSubview(line); footerBar.addSubview(fRow)
        NSLayoutConstraint.activate([
            line.topAnchor.constraint(equalTo: footerBar.topAnchor),
            line.leadingAnchor.constraint(equalTo: footerBar.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: footerBar.trailingAnchor),
            fRow.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 14),
            fRow.bottomAnchor.constraint(equalTo: footerBar.bottomAnchor, constant: -16),
            fRow.leadingAnchor.constraint(equalTo: footerBar.leadingAnchor, constant: 24),
            fRow.trailingAnchor.constraint(equalTo: footerBar.trailingAnchor, constant: -24),
        ])

        root.addSubview(header); root.addSubview(scroll); root.addSubview(footerBar)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 38),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            header.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -24),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 16),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footerBar.topAnchor),
            footerBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footerBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footerBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        headerHeight = 38 + 44 + 16
        footerHeight = 1 + 14 + 34 + 16
        view = root

        add(pendingCards)
        pendingCards = []
        rebuildRemotes()
        refreshBanner()
        engine.uiChange.sink { [weak self] in self?.engineChanged() }.store(in: &bag)
        namingObserver = NotificationCenter.default.addObserver(forName: .cfNamingChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncLayoutPopup(); self?.recompute() }
        }
        syncLayoutPopup()
        loadListing(rootPath)
        recompute()
    }

    private func fieldLabel(_ s: String) -> NSTextField {
        let l = makeLabel(s, size: 13, weight: .medium)
        l.alignment = .right
        return l
    }

    private func buildShootCard() -> NSView {
        let card = CardBox(title: nil)
        card.showsCorners = false

        datePicker.datePickerStyle = .textFieldAndStepper
        datePicker.datePickerElements = .yearMonthDay
        datePicker.dateValue = Date()
        datePicker.font = Typo.number(13)
        datePicker.onAction { [weak self] in
            self?.dateEdited = true; self?.dateCaption.stringValue = L("手动设置", "Set by you")
            self?.useDayButton.isHidden = true; self?.scheduleRefresh()
        }
        useDayButton.isHidden = true
        dateCaption.lineBreakMode = .byTruncatingTail
        dateCaption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for (c, ph) in [(projectCombo, L("例如：Brand Film", "e.g. Brand Film")),
                        (shootCombo, L("可选，例如：采访、空镜", "Optional, e.g. Interview, B-roll"))] {
            c.placeholderString = ph
            c.completes = true
            c.numberOfVisibleItems = 12
            c.delegate = self
            c.font = .systemFont(ofSize: 13)
            c.translatesAutoresizingMaskIntoConstraints = false
            c.widthAnchor.constraint(equalToConstant: 330).isActive = true
        }
        let projectCaption = makeLabel(L("下拉里有网盘已有的文件夹", "Suggests existing cloud folders"), size: 11.5, color: .secondaryLabelColor)
        projectCaption.lineBreakMode = .byTruncatingTail
        projectCaption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        remotePopup.onAction { [weak self] in
            guard let self, let t = self.remotePopup.selectedSpec else { return }
            self.remote = t
            self.loadListing(self.rootPath)
            self.recompute()
        }
        remotePopup.translatesAutoresizingMaskIntoConstraints = false
        remotePopup.widthAnchor.constraint(equalToConstant: 190).isActive = true
        rootButton = CFButton("", style: .secondary, symbol: "folder") { [weak self] in self?.chooseRoot() }
        rootButton.lineBreakMode = .byTruncatingMiddle
        rootButton.widthAnchor.constraint(lessThanOrEqualToConstant: 300).isActive = true
        rootButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        rootButton.toolTip = L("选择备份放在网盘的哪个文件夹下", "Choose the cloud folder your shoots go in")

        layoutPopup.translatesAutoresizingMaskIntoConstraints = false
        layoutPopup.widthAnchor.constraint(equalToConstant: 330).isActive = true
        layoutPopup.onAction { [weak self] in self?.layoutChosen() }
        layoutCaption.lineBreakMode = .byTruncatingTail
        layoutCaption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let rows: [[NSView]] = [
            [fieldLabel(L("拍摄日期", "Shoot date")), hstack([datePicker, dateCaption, useDayButton], spacing: 10)],
            [fieldLabel(L("项目 / 主题", "Project")), hstack([projectCombo, projectCaption], spacing: 10)],
            [fieldLabel(L("子场次", "Sub-shoot")), shootCombo],
            [fieldLabel(L("保存到", "Save to")), hstack([remotePopup, rootButton], spacing: 8)],
            [fieldLabel(L("文件夹结构", "Folder layout")), hstack([layoutPopup, layoutCaption], spacing: 10)],
        ]
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 10
        grid.columnSpacing = 14
        grid.column(at: 0).xPlacement = .trailing
        // Label column: as wide as the longest label in this language (German / French labels run long)
        let labelWidth = rows.map { ceil($0[0].fittingSize.width) }.max() ?? 0
        grid.column(at: 0).width = min(max(Loc.current == .zh ? 84 : 104, labelWidth), 170)
        for i in 0..<grid.numberOfRows { grid.row(at: i).yPlacement = .center }
        grid.translatesAutoresizingMaskIntoConstraints = false
        card.addRow(grid)
        return card
    }

    // MARK: Cards

    func add(_ cards: [CardSource]) {
        var added = false
        for c in cards {
            if let i = rows.firstIndex(where: { $0.source.identity == c.identity }) {
                let existing = rows[i]
                if c.items == nil, existing.source.items != nil {
                    // Dropping the whole card again replaces a partial drop
                    existing.teardown(); existing.removeFromSuperview(); rows.remove(at: i)
                } else {
                    // More clips from a card that's already in the sheet: add them to its row
                    if let more = c.items, !more.isEmpty, existing.source.items != nil { existing.addItems(more); added = true }
                    continue
                }
            }
            let row = CardRowView(source: c, engine: engine)
            row.onChange = { [weak self] in self?.scheduleRefresh() }
            row.onLayout = { [weak self] in self?.onWantsResize?() }
            row.onFacts = { [weak self] in self?.factsArrived() }
            row.onRemove = { [weak self, weak row] in
                guard let self, let row else { return }
                row.teardown()
                row.removeFromSuperview()
                self.rows.removeAll { $0 === row }
                if self.rows.isEmpty { self.onClose?(); return }
                self.recompute()
                self.onWantsResize?()
            }
            row.onSameAsLast = { [weak self, weak row] in
                guard let self, let row, let v = self.sameAsLastValue(for: row) else { return }
                row.setCamera(v, edited: true)
                self.recompute()
            }
            rows.append(row)
            if isViewLoaded {
                cardsStack.addArrangedSubview(row)
                pinWidth(row, to: cardsStack)
            }
            prefillCamera(row)
            row.startScan()
            added = true
        }
        guard isViewLoaded else { return }
        if added { prefillShared(); recompute(); onWantsResize?() }
    }

    /// Re-inserted card: same date / project / sub-shoot / place as last time (so the backup is incremental)
    private func prefillShared() {
        if let m = rows.lazy.compactMap({ $0.memory }).first {
            if !dateEdited, let d = QueueEngine.dayDate(m.day) {
                datePicker.dateValue = d
                dateFromMemory = true
                dateCaption.stringValue = L("和这张卡上次备份时相同", "Same as this card's last backup")
            }
            if projectCombo.stringValue.isEmpty { projectCombo.stringValue = m.project }
            if shootCombo.stringValue.isEmpty { shootCombo.stringValue = m.shoot }
            return
        }
        // A new card shortly after another backup of the same day: same project / sub-shoot
        if projectCombo.stringValue.isEmpty, shootCombo.stringValue.isEmpty,
           let recent = IngestPrefs.cardMemory.values.max(by: { $0.at < $1.at }),
           Date().timeIntervalSince(recent.at) < 12 * 3600,
           recent.day == QueueEngine.dayKey(datePicker.dateValue) {
            projectCombo.stringValue = recent.project
            shootCombo.stringValue = recent.shoot
        }
        if !dateEdited && !dateFromMemory { dateCaption.stringValue = L("正在读取片段的拍摄日期…", "Reading the clips' recording date…") }
    }

    private func prefillCamera(_ row: CardRowView) {
        if let m = row.memory, !m.camera.isEmpty { row.setCamera(m.camera, edited: false); return }
        if let u = row.source.uuid, let c = IngestPrefs.cameraNames["card:" + u] { row.setCamera(c, edited: false); return }
        row.setCamera(nextFreeCamera(excluding: row), edited: false)
    }

    private func nextFreeCamera(excluding row: CardRowView) -> String {
        let used = Set(rows.filter { $0 !== row }.map { $0.camera.lowercased() })
        for ch in "ABCDEFGHJKLMNPQRSTUVWXYZ" {
            let n = "Cam \(ch)"
            if !used.contains(n.lowercased()) { return n }
        }
        return "Cam"
    }

    private func sameAsLastValue(for row: CardRowView) -> String? {
        if let i = rows.firstIndex(where: { $0 === row }), i > 0 {
            let v = rows[i - 1].camera
            return v.isEmpty ? nil : v
        }
        return IngestPrefs.recents(.camera).first
    }

    /// Background scans finished: recording date, camera body → remembered camera name
    private func factsArrived() {
        for r in rows where !r.cameraEdited && r.memory == nil {
            if let k = r.facts?.cameraKey, let name = IngestPrefs.cameraNames[k] { r.setCamera(name, edited: false) }
        }
        if !dateEdited && !dateFromMemory {
            var days: [String: Int] = [:]
            var fromXML = false
            for r in rows { for (d, c) in r.facts?.dayCounts ?? [:] { days[d, default: 0] += c }; fromXML = fromXML || (r.facts?.fromXML ?? false) }
            let scanning = rows.contains { $0.facts == nil }
            if let best = days.max(by: { a, b in a.value != b.value ? a.value < b.value : a.key > b.key })?.key,
               let d = QueueEngine.dayDate(best) {
                datePicker.dateValue = d
                var cap = fromXML ? L("来自片段元数据里的拍摄日期", "From the clips' recording date") : L("来自文件日期", "From the files' dates")
                if days.count > 1 {
                    let sorted = days.keys.sorted()
                    cap = L("卡里有 \(days.count) 天的素材（\(sorted.first!) – \(sorted.last!)），已选最多的一天",
                            "Footage spans \(days.count) days (\(sorted.first!) – \(sorted.last!)); using the busiest")
                }
                dateCaption.stringValue = cap
            } else if !scanning {
                dateCaption.stringValue = L("没找到片段，先用今天", "No clips found — using today")
            }
        } else if dateFromMemory && !dateEdited {
            // Re-inserted card that was reused on a later day without formatting: say so, offer the newer day
            let remembered = QueueEngine.dayKey(datePicker.dateValue)
            let newer = rows.filter { $0.memory != nil }.flatMap { Array($0.facts?.dayCounts.keys ?? [:].keys) }.filter { $0 > remembered }
            if let latest = newer.max(), let d = QueueEngine.dayDate(latest) {
                newerDayOffered = latest
                dateCaption.stringValue = L("和上次备份相同 · 卡里有更新的素材", "Same as last backup · card has newer footage")
                dateCaption.toolTip = L("卡里还有 \(latest) 拍的素材", "The card also has footage shot on \(latest)")
                useDayButton.setTitle(L("改用 \(latest)", "Use \(latest)"))
                useDayButton.toolTip = L("这是新的一次拍摄的话，改用这一天（会放进新的日期文件夹）",
                                         "If this is a new shoot, use that day (it goes into a new dated folder)")
                useDayButton.onAction { [weak self] in
                    guard let self else { return }
                    self.datePicker.dateValue = d
                    self.dateEdited = true
                    self.dateCaption.stringValue = L("手动设置", "Set by you")
                    self.dateCaption.toolTip = nil
                    self.useDayButton.isHidden = true
                    self.scheduleRefresh()
                }
                useDayButton.isHidden = false
            }
        }
        recompute()
    }

    // MARK: Remotes / banner

    private func rebuildRemotes() {
        let names = engine.remotes.map { $0.name }
        lastRemotesSig = names.joined(separator: "|") + "|" + engine.accountsSignature
        if remote.isEmpty || engine.remote(named: remote) == nil {
            remote = engine.defaultDestRemote.flatMap { engine.remote(named: $0) != nil ? $0 : nil } ?? engine.remotes.first(where: { $0.isDrive })?.name ?? names.first ?? ""
        }
        fillLocationPopup(remotePopup, engine: engine, selected: remote.isEmpty ? nil : remote)
        remotePopup.toolTip = remote.isEmpty ? nil : engine.locationName(spec: remote)
        remotePopup.isEnabled = !names.isEmpty
        updateRootButton()
    }

    private func refreshBanner() {
        bannerHolder.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if !engine.remotes.contains(where: { $0.isDrive }) {
            let none = engine.remotes.isEmpty
            let b = BannerView(kind: none ? .warning : .info,
                               title: L("请先连接 Google Drive", "Connect Google Drive first"),
                               message: none ? L("连上之后这里会自动更新，不用关掉这个窗口。", "This sheet updates as soon as it's connected — no need to close it.")
                                             : L("现在会备份到「\(engine.locationName(spec: remote))」。", "Backups will go to “\(engine.locationName(spec: remote))” for now."),
                               actionTitle: L("连接 Google Drive", "Connect Google Drive")) {
                NotificationCenter.default.post(name: .cfShowOnboarding, object: nil)
            }
            bannerHolder.addArrangedSubview(b)
            pinWidth(b, to: bannerHolder)
        }
        bannerHolder.isHidden = bannerHolder.arrangedSubviews.isEmpty
    }

    private func engineChanged() {
        let sig = engine.remotes.map { $0.name }.joined(separator: "|") + "|" + engine.accountsSignature
        if sig != lastRemotesSig {
            rebuildRemotes()
            refreshBanner()
            loadListing(rootPath)
            recompute()
            onWantsResize?()
        }
        // Cards unplugged while the sheet is open
        var changed = false
        for r in rows {
            let gone = !FileManager.default.fileExists(atPath: r.source.root.path)
            if gone != r.isGone { r.isGone = gone; changed = true }
        }
        // A picker that's still reading the card gates Start; refresh when it's done
        if changed || rows.contains(where: { $0.isAwaitingChoice }) || startRequested { recompute() }
    }

    // MARK: Destination

    private func updateRootButton() {
        rootButton?.setTitle(rootPath.isEmpty ? L("根目录", "Root") : rootPath)
    }

    private func chooseRoot() {
        guard !remote.isEmpty else { return }
        DriveFolderPicker.present(from: self, engine: engine, remote: remote, initialPath: rootPath) { [weak self] path in
            guard let self, let path else { return }
            self.rootPath = path
            self.updateRootButton()
            self.loadListing(path)
            self.recompute()
        }
    }

    // MARK: Folder layout

    private func syncLayoutPopup() {
        layoutPopup.removeAllItems()
        let current = IngestPrefs.pattern
        for p in NamingTemplate.presets { layoutPopup.addItem(withTitle: p.title); layoutPopup.lastItem?.representedObject = p.id }
        if let i = NamingTemplate.presets.firstIndex(where: { $0.pattern == current }) {
            layoutPopup.selectItem(at: i)
        } else {
            layoutPopup.addItem(withTitle: L("自定义：", "Custom: ") + current)
            layoutPopup.lastItem?.representedObject = "custom"
            layoutPopup.selectItem(at: layoutPopup.numberOfItems - 1)
        }
        layoutCaption.stringValue = current
    }

    private func layoutChosen() {
        guard let id = layoutPopup.selectedItem?.representedObject as? String,
              let p = NamingTemplate.presets.first(where: { $0.id == id }) else { return }
        IngestPrefs.pattern = p.pattern
        if let ds = p.dateStyle { IngestPrefs.dateStyle = ds }
    }

    // MARK: Cloud folder listing (for suggestions and "existing folder" matching)

    private func listKey(_ path: String) -> String { remote + "|" + path }

    private func loadListing(_ path: String) {
        let key = listKey(path)
        guard !remote.isEmpty, listing[key] == nil, !listingPending.contains(key), !listingMissing.contains(key) else { return }
        listingPending.insert(key)
        let r = remote
        Task { [weak self] in
            guard let self else { return }
            let entries = await self.engine.listPath(remote: r, path: path)
            self.listingPending.remove(key)
            if let entries { self.listing[key] = entries.filter { $0.isDir }.map { $0.name } }
            else { self.listingMissing.insert(key) }
            self.recompute()
        }
    }

    private static func same(_ a: String, _ b: String) -> Bool {
        a.precomposedStringWithCanonicalMapping.compare(b.precomposedStringWithCanonicalMapping, options: [.caseInsensitive]) == .orderedSame
    }

    /// Use the spelling of folders that already exist ("brand film" → "Brand Film"), and report whether
    /// the last level already exists. Levels below a missing folder are new by definition.
    private func reconcile(_ rel: String) -> (rel: String, existing: Bool?, pending: Bool) {
        var out: [String] = []
        var parent = rootPath
        var existing: Bool? = true
        var pending = false
        for part in rel.split(separator: "/").map(String.init) {
            guard existing == true else { out.append(part); continue }
            let key = listKey(parent)
            if let names = listing[key] {
                if let hit = names.first(where: { Self.same($0, part) }) { out.append(hit) }
                else { out.append(part); existing = false }
            } else if listingMissing.contains(key) {
                out.append(part); existing = false
            } else {
                loadListing(parent); out.append(part); existing = nil; pending = true
            }
            parent = QueueEngine.join(parent, out.last!)
        }
        return (out.joined(separator: "/"), existing, pending)
    }

    // MARK: Live preview

    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            self?.recompute()
        }
    }

    func controlTextDidChange(_ obj: Notification) { scheduleRefresh() }
    func comboBoxSelectionDidChange(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.recompute() } }
    }

    var naming: ShootNaming {
        ShootNaming(date: datePicker.dateValue, project: projectCombo.stringValue, shoot: shootCombo.stringValue)
    }

    /// Recompute every card's destination, the suggestions, the summary and the Start button.
    func recompute() {
        guard isViewLoaded else { return }
        let tpl = IngestPrefs.template
        let base = rootPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        titleLabel.stringValue = rows.count == 1 ? L("备份储存卡「\(rows[0].source.name)」", "Back up “\(rows[0].source.name)”")
                                                 : L("备份 \(rows.count) 张储存卡", "Back up \(rows.count) cards")
        cardsHeader.stringValue = ""
        layoutCaption.stringValue = tpl.pattern

        // Suggestions: recents + folders already under the root
        let rootNames = listing[listKey(base)] ?? []
        refill(projectCombo, IngestPrefs.recents(.project) + rootNames.filter { !$0.hasPrefix("_") })
        var pending: [(fs: String, uuid: String?)] = []
        var totalBytes: Int64 = 0
        var included = 0
        var shootLevelNames: [String] = []
        for (i, row) in rows.enumerated() {
            var n = naming
            n.camera = row.camera
            n.card = row.source.name
            var rel = tpl.render(n)
            if rel.isEmpty { rel = NamingTemplate(pattern: NamingTemplate.classicPattern, dateStyle: .dash).render(n) }
            let rec = reconcile(rel)
            if i == 0, let first = rec.rel.split(separator: "/").first {
                shootLevelNames = listing[listKey(QueueEngine.join(base, String(first)))] ?? []
            }
            let cameraLeaf = tpl.cameraIsLeaf && !n.camera.trimmingCharacters(in: .whitespaces).isEmpty
            // A folder CloudFerry has no record of may still hold another card's clips (another Mac, cleared history,
            // copied by hand): compare it with this card before merging into it.
            var clashes: [String] = []
            var checking = false
            let resolved = engine.resolveCardFolder(remote: remote, base: QueueEngine.join(base, rec.rel), uuid: row.source.uuid,
                                                    cameraLeaf: cameraLeaf, pending: pending, isForeign: { fs in
                switch rec.existing {
                case .some(false): return false                 // a level above doesn't exist: nothing there yet
                case .none: checking = true; return false       // still listing the parent folders
                case .some(true): break
                }
                switch self.cloudClash(fs, row: row) {
                case .clash: clashes.append(fs); return true
                case .pending: checking = true; return false
                case .clear: return false
                }
            })
            let fs = "\(remote):" + resolved.path
            row.plannedRel = rec.rel
            row.foreignFolders = Set(clashes)
            row.checking = checking
            row.update(remote: remote, path: resolved.path, index: resolved.index, existing: rec.existing,
                       sameAsMemory: row.memory?.folder.map(QueueEngine.folderKey) == QueueEngine.folderKey(fs), sameAsLast: sameAsLastValue(for: row))
            if row.isIncluded {
                pending.append((fs, row.source.uuid))
                totalBytes += row.plannedBytes
                included += 1
            }
        }
        refill(shootCombo, IngestPrefs.recents(.shoot) + shootLevelNames.filter { !$0.hasPrefix("_") })
        for r in rows { r.refillCameras(IngestPrefs.recents(.camera) + ["Cam A", "Cam B", "Cam C", "Cam D"]) }

        // Summary · ETA · daily allowance
        var parts = [(included == 1 ? L("1 张卡", "1 card") : L("\(included) 张卡", "\(included) cards")), Format.bytes(totalBytes)]
        if let speed = engine.recentUploadSpeed, speed > 0, totalBytes > 0 {
            parts.append(L("约 ", "about ") + Format.duration(Double(totalBytes) / speed) + L("（按最近 \(Format.speed(speed))）", " at \(Format.speed(speed))"))
        }
        summaryLabel.stringValue = parts.joined(separator: " · ")
        let cap: Int64 = 750_000_000_000
        let today = engine.capUsed24h(RemoteSpec.base(remote))   // the cap is per Google account (Shared drives included)
        if engine.remote(named: remote)?.isDrive == true, today + totalBytes > cap {
            capLabel.stringValue = L("超过 Google 每天约 750 GB 的上传额度（今天已传 \(Format.bytes(today))）：到上限会自动暂停，第二天接着传。",
                                     "Over Google's ~750 GB/day upload allowance (\(Format.bytes(today)) used today): it pauses at the limit and resumes tomorrow.")
            capLabel.textColor = Theme.warning
        } else {
            // Honest about what happens to a different file already at the same cloud path:
            // --immutable leaves it untouched; otherwise the old copy is moved aside (BackupDir), never deleted.
            if (settingsOverride ?? engine.settings).immutable {
                capLabel.stringValue = L("已传过的文件会自动跳过；云端已有的文件绝不会被覆盖。", "Files already in the cloud are skipped and never overwritten.")
                capLabel.toolTip = nil
            } else {
                capLabel.stringValue = L("已传过的文件会自动跳过；云端同名的旧文件会先挪开，不会丢。",
                                         "Files already in the cloud are skipped; a different older copy is moved aside, never lost.")
                capLabel.toolTip = L("被替换的旧文件会放到网盘根目录的「\(QueueEngine.replacedFolder)」里，按时间分文件夹。",
                                     "Replaced files go to “\(QueueEngine.replacedFolder)” at the top of the drive, in a folder per run.")
            }
            capLabel.textColor = .secondaryLabelColor
        }
        let awaiting = rows.filter { !$0.isGone && $0.isAwaitingChoice }
        if let r = awaiting.first {
            capLabel.stringValue = L("正在读取「\(r.source.name)」里的内容，读完再挑选要备份的片段。", "Still reading “\(r.source.name)” — choose what to back up once it's done.")
            capLabel.textColor = .secondaryLabelColor
            capLabel.toolTip = nil
        }
        let waiting = startRequested && isBusyChecking
        startButton.isEnabled = !remote.isEmpty && included > 0 && awaiting.isEmpty && !waiting
        startButton.setTitle(waiting ? L("正在核对网盘…", "Checking the cloud…")
                             : included > 1 ? L("开始备份 \(included) 张卡", "Back up \(included) cards") : L("开始备份", "Start backup"))
        if startRequested && !isBusyChecking {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { if self?.startRequested == true { self?.start() } }
            }
        }
    }

    /// Cloud folder checks (or the card scans they need) still running for a card that will be backed up
    private var isBusyChecking: Bool { rows.contains { $0.isIncluded && $0.checking } }

    private enum ClashResult { case clear, clash, pending }

    /// Does this candidate cloud folder already hold a different file at the same path as one on this card?
    private func cloudClash(_ fs: String, row: CardRowView) -> ClashResult {
        let key = QueueEngine.folderKey(fs)
        guard let entry = cloudFolders[key] else {
            cloudFolders[key] = .some(nil)
            let r = remote
            let path = fs.hasPrefix(r + ":") ? String(fs.dropFirst(r.count + 1)) : fs
            Task { [weak self] in
                guard let self else { return }
                let state = await self.engine.listCardFolder(remote: r, path: path)
                self.cloudFolders[key] = .some(state)
                self.recompute()
            }
            return .pending
        }
        guard let state = entry else { return .pending }
        switch state {
        case .missing, .failed: return .clear          // nothing there, or unknown: the job's safety net still applies
        case .files(let cloud):
            if cloud.isEmpty { return .clear }
            guard let card = row.facts?.files else { return .pending }   // card not read yet
            return QueueEngine.cloudClashes(cloud: cloud, card: card).isEmpty ? .clear : .clash
        }
    }

    private func refill(_ combo: NSComboBox, _ values: [String]) {
        var seen = Set<String>()
        let list = values.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        let current = combo.objectValues.compactMap { $0 as? String }
        guard current != list else { return }
        combo.removeAllItems()
        combo.addItems(withObjectValues: list)
    }

    // MARK: Start

    func start(force: Bool = false) {
        guard !started else { return }
        view.window?.makeFirstResponder(nil)
        if isBusyChecking && !force {
            // Return pressed while the cloud is still being checked: start by itself as soon as it's done (at most ~15 s)
            if !startRequested {
                startRequested = true
                startWait = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    guard !Task.isCancelled, let self, self.startRequested else { return }
                    self.start(force: true)
                }
            }
            recompute()
            return
        }
        startRequested = false
        startWait?.cancel()
        recompute()
        let awaiting = rows.contains { !$0.isGone && $0.isAwaitingChoice }
        guard !remote.isEmpty, !awaiting, rows.contains(where: { $0.isIncluded }) else { NSSound.beep(); return }
        started = true
        var specs: [CardJobSpec] = []
        let base = naming
        for r in rows where r.isIncluded {
            var n = base
            n.camera = r.camera
            n.card = r.source.name
            var spec = CardJobSpec(root: r.source.root, name: r.source.name, uuid: r.source.uuid, naming: n)
            spec.items = (r.source.items?.isEmpty ?? true) ? nil : r.source.items
            spec.selection = r.effectiveSelection
            spec.relativeFolder = r.plannedRel.isEmpty ? nil : r.plannedRel
            spec.cameraKey = r.facts?.cameraKey
            spec.foreignFolders = r.foreignFolders
            specs.append(spec)
        }
        let ids = engine.addCardJobs(specs, remote: remote, root: rootPath, settings: settingsOverride, presetName: presetName)
        if !ids.isEmpty {
            engine.defaultDestRemote = remote
            engine.defaultDestPath = rootPath
            DriveFolderPicker.remember(rootPath, remote: remote)
            engine.scheduleSave()
        }
        onClose?()
    }

    func teardown() {
        refreshTask?.cancel()
        startWait?.cancel()
        startRequested = false
        bag.removeAll()
        if let o = namingObserver { NotificationCenter.default.removeObserver(o); namingObserver = nil }
        rows.forEach { $0.teardown() }
    }

    /// Content height the panel would like (header + body + footer)
    func preferredHeight() -> CGFloat {
        view.layoutSubtreeIfNeeded()
        return headerHeight + content.fittingSize.height + 20 + footerHeight
    }

    // MARK: Test / snapshot hooks

    func setMode(row: Int, choose: Bool) { rows[safe: row]?.setMode(choose: choose) }
    func setFields(date: Date? = nil, project: String? = nil, shoot: String? = nil, cameras: [String]? = nil) {
        if let date { datePicker.dateValue = date; dateEdited = true }
        if let project { projectCombo.stringValue = project }
        if let shoot { shootCombo.stringValue = shoot }
        if let cameras { for (r, c) in zip(rows, cameras) { r.setCamera(c, edited: true) } }
        recompute()
    }
    func setDestination(remote r: String, root: String) {
        remote = r; rootPath = root
        fillLocationPopup(remotePopup, engine: engine, selected: r)
        updateRootButton()
        loadListing(root)
        recompute()
    }
    var previewPaths: [String] { rows.map { $0.previewPath } }
    var isPreviewSettled: Bool { listingPending.isEmpty && rows.allSatisfy { $0.facts != nil } && !isBusyChecking }
    var isStartPending: Bool { startRequested }
    var isStartEnabled: Bool { startButton.isEnabled }
}

// MARK: - One card in the sheet

@MainActor
final class CardRowView: ThemedBox, NSComboBoxDelegate {
    private(set) var source: CardSource
    private unowned let engine: QueueEngine
    private(set) var facts: CardFacts?
    private(set) var itemsBytes: Int64? = nil
    private(set) var memory: CardMemory?
    private(set) var cameraEdited = false
    var plannedRel = ""
    var isGone = false
    /// Cloud folders skipped because they already hold another card's same-named clips (set by the sheet)
    var foreignFolders: Set<String> = []
    /// The sheet is still checking this card's cloud folder
    var checking = false
    private(set) var previewPath = ""

    var onChange: (() -> Void)?
    var onLayout: (() -> Void)?
    var onFacts: (() -> Void)?
    var onRemove: (() -> Void)?
    var onSameAsLast: (() -> Void)?

    private let flag = ScanFlag()
    private let nameLabel = makeLabel("", size: 14, weight: .semibold)
    private let factsLabel = makeLabel("", size: 11.5, color: .secondaryLabelColor, mono: true)
    private let modeControl = NSSegmentedControl(labels: [L("整张卡", "Whole card"), L("挑选…", "Choose…")], trackingMode: .selectOne, target: nil, action: nil)
    private let cameraCombo = NSComboBox()
    private var sameButton: CFButton!
    private let detectedLabel = makeLabel("", size: 11.5, color: .tertiaryLabelColor)
    private let pathLabel = makeLabel("", size: 12, color: .labelColor, mono: true)
    private let statePill = Pill("", tint: Theme.accent)
    private let pickerHolder = NSStackView()
    private var picker: CardContentPickerView?
    private var pickerSelection: CardSelection?
    private var formatPill: Pill?
    private var droppedPill: Pill?
    private var lastPill = ""

    init(source: CardSource, engine: QueueEngine) {
        self.source = source
        self.engine = engine
        if let u = source.uuid { memory = IngestPrefs.cardMemory[u] }
        super.init(frame: .zero)
        fillColor = Theme.card
        strokeColor = Theme.hairline
        chamfer = 10
        boxRadius = Theme.Radius.card
        glassCapable = true
        translatesAutoresizingMaskIntoConstraints = false
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    var camera: String { cameraCombo.stringValue.trimmingCharacters(in: .whitespaces) }
    var isChoosing: Bool { modeControl.selectedSegment == 1 && source.items == nil }
    private var currentPick: CardSelection? { pickerSelection ?? picker?.selection }
    /// "Choose…" is on but the picker is still reading the card and nothing has been picked yet. Never treated as
    /// "everything": the row waits (Start stays off) until the picker has a real answer.
    var isAwaitingChoice: Bool {
        guard isChoosing else { return false }
        if let s = currentPick, !s.wholeCard { return false }     // explicit picks count even while still scanning
        return picker?.isScanning ?? true
    }
    var effectiveSelection: CardSelection {
        guard isChoosing, let s = currentPick, !s.wholeCard else { return .everything }   // picker done with everything ticked
        return s
    }
    /// Will this card be backed up when Start is pressed?
    var isIncluded: Bool {
        guard !isGone, !isAwaitingChoice else { return false }
        if isChoosing, let s = currentPick, !s.wholeCard { return !s.relativePaths.isEmpty }
        return true
    }
    var plannedBytes: Int64 {
        if source.items != nil { return itemsBytes ?? 0 }
        if isChoosing, let s = currentPick, !s.wholeCard { return s.totalBytes }
        if isChoosing, let s = currentPick, s.totalBytes > 0 { return s.totalBytes }
        return facts?.totalBytes ?? source.used
    }

    private func build() {
        let icon = iconTile(source.items != nil ? "doc.on.doc.fill" : "sdcard.fill", tint: Theme.accent, size: 36)
        nameLabel.stringValue = source.name
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var titleViews: [NSView] = [nameLabel]
        if let f = source.format { let p = Pill(f.label, tint: .systemGray); formatPill = p; titleViews.append(p) }
        factsLabel.stringValue = L("正在读取卡里的内容…", "Reading the card…")
        factsLabel.lineBreakMode = .byTruncatingTail
        factsLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let titleCol = vstack([hstack(titleViews, spacing: 8), factsLabel], spacing: 4)
        titleCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleCol.setContentHuggingPriority(.defaultLow, for: .horizontal)

        var trailing: [NSView] = []
        if let items = source.items, !items.isEmpty {
            let p = Pill(Self.droppedText(items.count), tint: Theme.accent, symbol: "hand.draw")
            droppedPill = p
            trailing.append(p)
        } else {
            modeControl.selectedSegment = 0
            modeControl.segmentStyle = .rounded
            modeControl.controlSize = .regular
            modeControl.onAction { [weak self] in self?.modeChanged() }
            modeControl.setContentHuggingPriority(.required, for: .horizontal)
            trailing.append(modeControl)
        }
        let remove = CFButton("", style: .icon, symbol: "xmark") { [weak self] in self?.onRemove?() }
        remove.toolTip = L("这次不备份这张卡", "Don't back up this card now")
        trailing.append(remove)
        let top = hstack([icon, titleCol, flexibleSpacer()] + trailing, spacing: 12)

        // Camera row
        cameraCombo.placeholderString = L("机位，例如 Cam A", "Camera, e.g. Cam A")
        cameraCombo.completes = true
        cameraCombo.numberOfVisibleItems = 10
        cameraCombo.delegate = self
        cameraCombo.translatesAutoresizingMaskIntoConstraints = false
        cameraCombo.widthAnchor.constraint(equalToConstant: 170).isActive = true
        sameButton = CFButton(L("同上一张卡", "Same as last card"), style: .plain, size: .small, symbol: "arrow.turn.left.up") { [weak self] in self?.onSameAsLast?() }
        detectedLabel.lineBreakMode = .byTruncatingTail
        detectedLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let camLabel = makeLabel(L("机位", "Camera"), size: 13, weight: .medium)
        camLabel.alignment = .right
        camLabel.widthAnchor.constraint(equalToConstant: 56).isActive = true
        let camRow = hstack([spacerOf(36), camLabel, cameraCombo, sameButton, detectedLabel, flexibleSpacer()], spacing: 10)

        // Destination preview
        let arrow = symbolView("arrow.turn.down.right", color: Theme.accent, size: 12)!
        pathLabel.lineBreakMode = .byTruncatingHead
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathLabel.isSelectable = true
        let well = themedBox(fill: Theme.controlFill, radius: Theme.Radius.small, border: 0)
        let pathRow = hstack([arrow, pathLabel, flexibleSpacer(), statePill], spacing: 8)
        pathRow.translatesAutoresizingMaskIntoConstraints = false
        well.addSubview(pathRow)
        NSLayoutConstraint.activate([
            pathRow.topAnchor.constraint(equalTo: well.topAnchor, constant: 7),
            pathRow.bottomAnchor.constraint(equalTo: well.bottomAnchor, constant: -7),
            pathRow.leadingAnchor.constraint(equalTo: well.leadingAnchor, constant: 10),
            pathRow.trailingAnchor.constraint(equalTo: well.trailingAnchor, constant: -8),
        ])

        pickerHolder.orientation = .vertical
        pickerHolder.alignment = .leading
        pickerHolder.isHidden = true

        let stack = vstack([top, camRow, well, pickerHolder], spacing: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            top.widthAnchor.constraint(equalTo: stack.widthAnchor),
            camRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            well.widthAnchor.constraint(equalTo: stack.widthAnchor),
            pickerHolder.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    private static func droppedText(_ n: Int) -> String {
        (n == 1 ? L("拖入的 1 项", "1 dropped item") : L("拖入的 \(n) 项", "\(n) dropped items"))
    }

    /// More clips dropped from this card while the sheet is open: add them (no duplicates) and re-measure
    func addItems(_ more: [URL]) {
        guard var items = source.items else { return }
        let have = Set(items.map { $0.standardizedFileURL.path })
        let fresh = more.filter { !have.contains($0.standardizedFileURL.path) }
        guard !fresh.isEmpty else { return }
        items += fresh
        source.items = items
        droppedPill?.setText(Self.droppedText(items.count))
        itemsBytes = nil
        let flag = self.flag
        Task { [weak self] in
            let b = await Task.detached(priority: .utility) { CardScanner.size(of: items, isCancelled: { flag.canceled }) }.value
            guard !flag.canceled, let self, self.source.items?.count == items.count else { return }
            self.itemsBytes = b
            self.renderFacts()
            self.onChange?()
        }
        onChange?()
    }

    private func spacerOf(_ w: CGFloat) -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: w).isActive = true
        return v
    }

    // MARK: State

    func setCamera(_ v: String, edited: Bool) {
        cameraCombo.stringValue = v
        if edited { cameraEdited = true }
    }

    func refillCameras(_ values: [String]) {
        var seen = Set<String>()
        let list = values.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        if cameraCombo.objectValues.compactMap({ $0 as? String }) != list {
            cameraCombo.removeAllItems()
            cameraCombo.addItems(withObjectValues: list)
        }
    }

    func controlTextDidChange(_ obj: Notification) { cameraEdited = true; onChange?() }
    func comboBoxSelectionDidChange(_ notification: Notification) {
        cameraEdited = true
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.onChange?() } }
    }

    func setMode(choose: Bool) {
        guard source.items == nil else { return }
        modeControl.selectedSegment = choose ? 1 : 0
        modeChanged()
    }

    private func modeChanged() {
        if isChoosing {
            if picker == nil {
                // The picker branch's real clip picker (contract K1), embedded in the row
                let p = CardContentPickerView(root: source.root)
                p.onChange = { [weak self] sel in self?.pickerSelection = sel; self?.onChange?() }
                p.onScanStateChange = { [weak self] _ in self?.onChange?() }   // "Reading card…" gate ends with the scan
                picker = p
                pickerHolder.addArrangedSubview(p)
                p.leadingAnchor.constraint(equalTo: pickerHolder.leadingAnchor).isActive = true
                p.trailingAnchor.constraint(equalTo: pickerHolder.trailingAnchor).isActive = true
                let h = p.heightAnchor.constraint(equalToConstant: 360)   // the picker only sets a minimum
                h.priority = .defaultHigh
                h.isActive = true
            }
            pickerHolder.isHidden = false
        } else {
            pickerHolder.isHidden = true
        }
        onChange?()
        onLayout?()
    }

    func startScan() {
        let root = source.root
        let items = source.items
        let flag = self.flag
        Task { [weak self] in
            let (f, itemBytes) = await Task.detached(priority: .utility) { () -> (CardFacts, Int64?) in
                let f = CardScanner.scan(root: root, isCancelled: { flag.canceled })
                var b: Int64? = nil
                if let items, !items.isEmpty { b = CardScanner.size(of: items, isCancelled: { flag.canceled }) }
                return (f, b)
            }.value
            guard !flag.canceled, let self else { return }
            self.facts = f
            self.itemsBytes = itemBytes
            self.renderFacts()
            self.onFacts?()
        }
    }

    private func renderFacts() {
        guard let f = facts else { return }
        var parts = [f.summary()]
        if let m = memory {
            parts.append(L("\(Format.relative(m.at))备份过", "backed up \(Format.relative(m.at))"))
        } else if let last = engine.lastPartialBackup(of: VolumeInfo(url: source.root, name: source.name, isRemovable: true, total: 0, free: 0, uuid: source.uuid)),
                  engine.lastBackup(of: VolumeInfo(url: source.root, name: source.name, isRemovable: true, total: 0, free: 0, uuid: source.uuid)) == nil {
            parts.append(L("上次只备份了一部分（\(Format.relative(last.finishedAt))）", "partly backed up \(Format.relative(last.finishedAt))"))
        }
        if let b = itemsBytes { parts = [L("已选 ", "selected ") + Format.bytes(b)] + parts }
        factsLabel.stringValue = parts.joined(separator: " · ")
        detectedLabel.stringValue = f.cameraLabel.map { L("识别到 ", "Detected ") + $0 } ?? ""
    }

    func update(remote: String, path: String, index: Int, existing: Bool?, sameAsMemory: Bool, sameAsLast: String?) {
        previewPath = remote + ":" + path + "/"
        pathLabel.stringValue = previewPath
        pathLabel.toolTip = previewPath
        if let s = sameAsLast, !s.isEmpty, s.caseInsensitiveCompare(camera) != .orderedSame {
            sameButton.isHidden = false
            sameButton.toolTip = L("机位用「\(s)」", "Use “\(s)”")
        } else {
            sameButton.isHidden = true
        }
        let pill: (String, NSColor, String?)
        if isGone {
            pill = (L("卡已拔出", "Card removed"), Theme.danger, "eject")
        } else if isAwaitingChoice {
            pill = (L("正在读卡…", "Reading card…"), .tertiaryLabelColor, nil)
        } else if checking {
            pill = (L("核对网盘中…", "Checking cloud…"), .tertiaryLabelColor, nil)
        } else if sameAsMemory {
            pill = (L("同一张卡 · 只传新片段", "Same card · new clips only"), Theme.accent, "arrow.triangle.2.circlepath")
        } else if index > 1 {
            pill = (L("第 \(index) 张卡", "Card \(index)"), Theme.warning, "square.on.square")
        } else if existing == true {
            pill = (L("已有文件夹", "Existing folder"), .secondaryLabelColor, "folder")
        } else if existing == false {
            pill = (L("新文件夹", "New folder"), Theme.accent, "folder.badge.plus")
        } else {
            pill = (L("检查中…", "Checking…"), .tertiaryLabelColor, nil)
        }
        if lastPill != pill.0 {
            lastPill = pill.0
            statePill.setText(pill.0)
            statePill.tint = pill.1
        }
        if index > 1 && !foreignFolders.isEmpty {
            statePill.toolTip = L("网盘里这个机位文件夹已经有同名但不同的片段（来自另一张卡或另一台电脑），这张卡放进「Card \(index)」，不会覆盖它们。",
                                  "This camera folder in the cloud already has different clips with the same names (from another card or computer), so this card goes in “Card \(index)” and nothing is overwritten.")
        } else if index > 1 {
            statePill.toolTip = L("另一张卡已经用了这个机位文件夹，这张卡放进「Card \(index)」，同名片段（如 C0001.MP4）不会互相覆盖。",
                                  "Another card already uses this camera folder, so this one goes in “Card \(index)” and same-named clips (like C0001.MP4) never overwrite each other.")
        } else {
            statePill.toolTip = nil
        }
        alphaValue = isGone ? 0.55 : 1
    }

    func teardown() {
        flag.cancel()
        picker?.cancelScan()
    }
}

extension CardScanner {
    /// Total bytes of some dropped files / folders (metadata only)
    static func size(of urls: [URL], isCancelled: @Sendable () -> Bool) -> Int64 {
        var total: Int64 = 0
        for u in urls {
            var d: ObjCBool = false
            guard FileManager.default.fileExists(atPath: u.path, isDirectory: &d) else { continue }
            if !d.boolValue { total += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0); continue }
            guard let e = FileManager.default.enumerator(at: u, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { continue }
            var n = 0
            for case let f as URL in e {
                n += 1
                if n % 512 == 0 && isCancelled() { return total }
                guard let rv = try? f.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), rv.isRegularFile == true,
                      !JunkFiles.isJunkName(f.lastPathComponent) else { continue }
                total += Int64(rv.fileSize ?? 0)
            }
        }
        return total
    }
}

// MARK: - Snapshots (CLOUDFERRY_SNAPSHOT_CARDSHEET=1 with CLOUDFERRY_FAKE_CARDS; test data dir only)

extension CardImportPanel {
    static func runSnapshots(engine: QueueEngine, dir: String, render: (NSView, String) -> Void) async {
        let env = ProcessInfo.processInfo.environment
        guard isTestDataDir, env["CLOUDFERRY_SNAPSHOT_CARDSHEET"] != nil else { return }
        for _ in 0..<40 where engine.externalVolumes.filter({ $0.isCameraCard }).count < FakeCards.roots.count {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        let cards = engine.externalVolumes.filter { $0.isCameraCard }.map { CardSource($0) }
        guard !cards.isEmpty else { FileHandle.standardError.write(Data("CARDSHEET_NO_CARDS\n".utf8)); return }
        let remote = env["CLOUDFERRY_SELFTEST_REMOTE"]
        func settle(_ p: CardImportPanel) async {
            for _ in 0..<40 where !p.vc.isPreviewSettled { try? await Task.sleep(nanoseconds: 200_000_000) }
            try? await Task.sleep(nanoseconds: 500_000_000)
            p.fit()
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        func setup(_ p: CardImportPanel, cams: [String]) {
            if let remote { p.vc.setDestination(remote: remote, root: "拍摄") }
            p.vc.setFields(project: "Brand Film", shoot: "", cameras: cams)
        }
        // One card: whole, then choose
        open(engine: engine, cards: [cards[0]], focus: false)
        if let p = shared {
            setup(p, cams: ["Cam A"])
            await settle(p)
            if let v = p.panel.contentView { render(v, "cardsheet-1-whole") }
            p.vc.setMode(row: 0, choose: true)
            await settle(p)
            if let v = p.panel.contentView { render(v, "cardsheet-1-choose") }
            // Folder picker over the sheet
            if let remote {
                DriveFolderPicker.present(from: p.vc, engine: engine, remote: remote, initialPath: "拍摄") { _ in }
                try? await Task.sleep(nanoseconds: 1_800_000_000)
                if let picker = p.vc.presentedViewControllers?.first {
                    render(picker.view, "folderpicker")
                    p.vc.dismiss(picker)
                }
            }
            p.close()
        }
        // Three cards (same camera twice → Card 2), whole and one choosing
        if cards.count >= 2 {
            open(engine: engine, cards: Array(cards.prefix(3)), focus: false)
            if let p = shared {
                setup(p, cams: ["Cam A", "Cam B", "Cam A"])
                await settle(p)
                if let v = p.panel.contentView { render(v, "cardsheet-\(min(3, cards.count))-whole") }
                p.vc.setMode(row: 1, choose: true)
                await settle(p)
                if let v = p.panel.contentView { render(v, "cardsheet-\(min(3, cards.count))-choose") }
                FileHandle.standardError.write(Data(("CARDSHEET_PATHS " + p.vc.previewPaths.joined(separator: " | ") + "\n").utf8))
                p.close()
            }
        }
        // Re-inserted card with newer footage + a card whose camera folder already holds someone else's clips
        if cards.count >= 2, let remote, let dir = env["CLOUDFERRY_SELFTEST_REMOTE_DIR"], let u0 = cards[0].uuid {
            var mem = IngestPrefs.cardMemory
            mem[u0] = CardMemory(day: "2026-11-24", project: "Brand Film", shoot: "", camera: "Cam A", remote: remote, root: "拍摄",
                                 folder: nil, at: Date().addingTimeInterval(-86_400))
            IngestPrefs.cardMemory = mem
            let clash = dir + "/拍摄/2026.11.24 Brand Film/Cam B/PRIVATE/M4ROOT/CLIP"
            try? FileManager.default.createDirectory(atPath: clash, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: clash + "/C0001.MP4", contents: Data("someone else's clip".utf8))
            open(engine: engine, cards: Array(cards.prefix(2)), focus: false)
            if let p = shared {
                p.vc.setFields(cameras: ["Cam A", "Cam B"])
                await settle(p)
                if let v = p.panel.contentView { render(v, "cardsheet-reinsert") }
                FileHandle.standardError.write(Data(("CARDSHEET_REINSERT " + p.vc.previewPaths.joined(separator: " | ")
                                                     + " newer=\(p.vc.newerDayOffered ?? "-")\n").utf8))
                p.close()
            }
        }
    }
}

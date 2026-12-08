import AppKit
import Combine

// Organize page (v1.5): pick an account + whole drive / one folder, scan once, then a storage overview and one
// card per tool, each showing its headline number. The tools open as sheets (OrganizerSheets.swift,
// OrganizerRename.swift); every change asks first and goes to the trash.

// MARK: - Small drawing pieces

/// Teal family for the storage bars (resolved at draw time, so light / dark switch cleanly)
enum OrgPalette {
    static func color(_ i: Int) -> NSColor {
        let a = Theme.accent
        switch i {
        case 0: return a
        case 1: return a.blended(withFraction: 0.45, of: .systemBlue) ?? a
        case 2: return a.blended(withFraction: 0.5, of: .systemGreen) ?? a
        case 3: return a.withAlphaComponent(0.5)
        case 4: return a.blended(withFraction: 0.55, of: .systemIndigo) ?? a
        case 5: return NSColor.tertiaryLabelColor
        case 10: return a                                   // storage: used
        case 11: return NSColor.systemOrange.withAlphaComponent(0.85)   // storage: in trash
        default: return NSColor.quaternaryLabelColor
        }
    }
}

/// Horizontal bar made of segments (fraction of the width, palette index), chamfered like the rest of the app
final class OrgBar: NSView {
    var segments: [(Double, Int)] = [] { didSet { needsDisplay = true } }
    init(height: CGFloat = 8) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: height).isActive = true
        setContentHuggingPriority(.defaultLow, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let path = chamferPath(bounds, cut: min(3, bounds.height / 2))
            Theme.hairline.setFill(); path.fill()
            NSGraphicsContext.saveGraphicsState()
            path.addClip()
            var x: CGFloat = 0
            for (f, c) in segments where f > 0 {
                let w = max(1.5, bounds.width * CGFloat(min(1, f)))
                OrgPalette.color(c).setFill()
                NSRect(x: x, y: 0, width: w, height: bounds.height).fill()
                x += w
            }
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}

/// A small coloured square for legends
final class OrgSwatch: NSView {
    let index: Int
    init(_ index: Int, size: CGFloat = 9) {
        self.index = index
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: size).isActive = true
        heightAnchor.constraint(equalToConstant: size).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            OrgPalette.color(self.index).setFill()
            chamferPath(self.bounds, cut: 2).fill()
        }
    }
}

/// A row that highlights on hover and runs `onClick` (largest folders → open that folder in Organize)
final class OrgClickRow: NSView {
    var onClick: (() -> Void)?
    private var hovering = false { didSet { needsDisplay = true } }
    private var area: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let a = area { removeTrackingArea(a) }
        let a = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(a); area = a
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() } }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func draw(_ dirtyRect: NSRect) {
        guard hovering else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            Theme.controlFill.setFill()
            chamferPath(self.bounds, cut: 5).fill()
        }
    }
}

/// One tool on the dashboard: icon, title, headline number, one line of explanation, buttons
final class OrgToolCard: CardBox {
    let metric = makeLabel("—")
    let detail = makeLabel("", size: 12, color: .secondaryLabelColor)
    private let buttons = NSStackView()
    let pillHolder = NSStackView()

    init(symbol: String, title: String, caption: String) {
        super.init(title: nil)
        let t = makeLabel(title); t.font = .systemFont(ofSize: 14, weight: .semibold)
        pillHolder.orientation = .horizontal; pillHolder.spacing = 6
        addRow(hstack([iconTile(symbol, size: 30), t, flexibleSpacer(), pillHolder], spacing: 10))
        metric.font = Typo.metric(22)
        metric.lineBreakMode = .byTruncatingTail
        detail.font = Typo.number(12)
        detail.lineBreakMode = .byTruncatingTail
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addRow(vstack([metric, detail], spacing: 2))
        let c = captionLabel(caption, maxWidth: nil); c.textColor = .tertiaryLabelColor
        addRow(c)
        buttons.orientation = .horizontal; buttons.spacing = 8
        addRow(buttons)
    }
    required init?(coder: NSCoder) { fatalError() }

    func setButtons(_ list: [CFButton]) {
        buttons.arrangedSubviews.forEach { $0.removeFromSuperview() }
        list.forEach { buttons.addArrangedSubview($0) }
        buttons.addArrangedSubview(flexibleSpacer())
    }
    func set(_ m: String, _ d: String) {
        if metric.stringValue != m { metric.stringValue = m }
        if detail.stringValue != d { detail.stringValue = d }
    }
    func setPill(_ text: String?, tint: NSColor = Theme.accent) {
        pillHolder.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if let text { pillHolder.addArrangedSubview(Pill(text, tint: tint)) }
    }
}

// MARK: - The page

@MainActor
final class OrganizerVC: NSViewController, Refreshable {
    let engine: QueueEngine
    let store = OrganizerStore.shared
    private var content: NSStackView!
    private var subs = Set<AnyCancellable>()

    // scope
    private let accountPopup = NSPopUpButton()
    private let scopeSeg = NSSegmentedControl(labels: [L("整个网盘", "Whole drive"), L("一个文件夹", "One folder")],
                                              trackingMode: .selectOne, target: nil, action: nil)
    private let folderButton = CFButton(L("选择文件夹…", "Choose folder…"), style: .secondary, size: .small, symbol: "folder")
    private let upButton = CFButton("", style: .icon, symbol: "arrow.up")
    private let scanButton = CFButton(L("扫描", "Scan"), style: .primary, symbol: "magnifyingglass")
    private let cancelButton = CFButton(L("取消", "Cancel"), style: .secondary)
    private let statusLabel = makeLabel("", size: 12, color: .secondaryLabelColor)
    private let progress = GradientProgressBar()
    private let bannerBox = NSStackView()
    private var noRemoteCard: NSView?
    private var mainBox = NSStackView()

    // overview
    private let usedMetric = makeLabel("—")
    private let usedDetail = makeLabel("", size: 12, color: .secondaryLabelColor)
    private let storageBar = OrgBar(height: 10)
    private let storageLegend = NSStackView()
    private let scopeTitle = makeLabel("", size: 12.5, weight: .semibold)
    private let kindBar = OrgBar(height: 10)
    private let kindLegend = NSStackView()
    private let foldersBox = NSStackView()
    private let foldersTitle = makeLabel("", size: 12.5, weight: .semibold)

    // tools
    private var dupCard: OrgToolCard!
    private var largeCard: OrgToolCard!
    private var junkCard: OrgToolCard!
    private var emptyCard: OrgToolCard!
    private var dateCard: OrgToolCard!
    private var renameCard: OrgToolCard!
    private var trashCard: OrgToolCard!
    private var reviewButtons: [CFButton] = []

    private var shownResults = -1
    private var usageFor: String?
    private var lastStorageSig = ""
    private var lastRemotesSig = ""

    init(engine: QueueEngine) { self.engine = engine; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let (scroll, stack) = makeVScroll(maxWidth: 980)
        content = stack
        view = scroll
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        store.engine = engine
        add(pageHeader(L("整理网盘", "Organize"),
                       subtitleText: L("找出重复文件、大文件和杂项，一键整理。删掉的都先进回收站，可以恢复。",
                                       "Find duplicates, big files and clutter. Anything removed goes to the trash first.")))
        add(buildScopeCard())
        bannerBox.orientation = .vertical; bannerBox.alignment = .leading; bannerBox.spacing = 8
        bannerBox.isHidden = true
        add(bannerBox)
        mainBox.orientation = .vertical; mainBox.alignment = .leading; mainBox.spacing = 16
        add(mainBox)
        mainBox.addArrangedSubview(buildOverview()); pinWidth(mainBox.arrangedSubviews[0], to: mainBox)
        let grid = buildTools()
        mainBox.addArrangedSubview(grid); pinWidth(grid, to: mainBox)

        store.changed.throttle(for: .milliseconds(120), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] in self?.update() }.store(in: &subs)
        engine.uiChange.sink { [weak self] in self?.engineTick() }.store(in: &subs)
        ensureRemote()
        rebuildAccounts()
        update()
        OrganizerSelfTest.startIfRequested(self)
    }

    func refreshOnShow() {
        store.engine = engine
        ensureRemote()
        rebuildAccounts()
        store.refreshCurrent()
        refreshUsage()
        if store.autoScan {
            store.autoScan = false
            if store.current == nil && store.scanning == nil { store.startScan() }
        }
        update()
    }

    /// Account usage (total / used / in trash) for the overview and the Trash card
    private func refreshUsage() {
        guard let r = store.remote else { return }
        store.refreshTrash(r)
        if !store.isDrive(r), let rem = engine.remote(named: r) { Task { await engine.refreshQuota(for: rem) } }
    }

    private func add(_ v: NSView) { content.addArrangedSubview(v); pinWidth(v, to: content) }

    private func ensureRemote() {
        let list = store.eligibleRemotes(engine)
        // a Shared drive scope ("gdrive,team_drive=…") belongs to its account
        if let r = store.remote, list.contains(where: { $0.name == RemoteSpec.base(r) }) { return }
        guard !list.isEmpty else { return }
        let pick = list.first { $0.name == engine.defaultDestRemote.map(RemoteSpec.base) } ?? list[0]
        store.setScope(remote: pick.name, path: "")
    }

    private func engineTick() {
        let sig = store.eligibleRemotes(engine).map(\.name).joined(separator: ",") + "|" + engine.accountsSignature
        if sig != lastRemotesSig { ensureRemote(); rebuildAccounts(); store.refreshCurrent() }
        // usage numbers arrive through engine.quotas
        if view.window != nil { updateStorage() }
    }

    // MARK: Scope card

    private func buildScopeCard() -> NSView {
        let card = CardBox(title: nil)
        accountPopup.onAction { [weak self] in
            guard let self, let name = self.accountPopup.selectedItem?.representedObject as? String else { return }
            self.store.setScope(remote: name, path: "")
            self.refreshUsage()
            self.update()
        }
        accountPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        scopeSeg.onAction { [weak self] in self?.scopeModeChanged() }
        folderButton.onAction { [weak self] in self?.chooseFolder() }
        folderButton.lineBreakMode = .byTruncatingHead
        folderButton.widthAnchor.constraint(lessThanOrEqualToConstant: 280).isActive = true
        upButton.toolTip = L("上一层文件夹", "Up one folder")
        upButton.onAction { [weak self] in
            guard let self, let r = self.store.remote, !self.store.scope.isEmpty else { return }
            self.store.setScope(remote: r, path: (self.store.scope as NSString).deletingLastPathComponent)
            self.update()
        }
        scanButton.onAction { [weak self] in self?.store.startScan() }
        cancelButton.onAction { [weak self] in self?.store.cancelScan() }
        cancelButton.isHidden = true
        let row1 = hstack([osdLabel(L("账号", "ACCOUNT")), accountPopup, NSView(), osdLabel(L("范围", "SCOPE")), scopeSeg, folderButton, upButton,
                           flexibleSpacer(), cancelButton, scanButton], spacing: 8)
        row1.setCustomSpacing(4, after: row1.arrangedSubviews[0])
        row1.setCustomSpacing(4, after: row1.arrangedSubviews[3])
        card.addRow(row1)
        progress.barHeight = 5
        progress.segmented = true
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.isHidden = true
        statusLabel.font = Typo.number(12)
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        card.addRow(progress)
        card.addRow(statusLabel)
        card.addRow(captionLabel(L("扫描只读取文件清单（名字、大小、校验码），不下载、不改动任何文件。文件很多的网盘要几分钟，期间可以照常使用。",
                                   "A scan only reads the file list (names, sizes, checksums): nothing is downloaded or changed. Big drives take a few minutes; keep using the app meanwhile."),
                                 maxWidth: nil))   // a capped caption pinned to the card would cap the whole column
        return card
    }

    private func rebuildAccounts() {
        let list = store.eligibleRemotes(engine)
        lastRemotesSig = list.map(\.name).joined(separator: ",") + "|" + engine.accountsSignature
        accountPopup.removeAllItems()
        guard let menu = accountPopup.menu else { return }
        for r in list {
            var title = r.isDrive ? engine.displayName(forRemote: r.name) : r.name
            if r.isDrive, let email = engine.accountEmail(for: r.name), email != title { title += "  ·  " + email }
            if r.isDrive { title += "  ·  " + L("我的云端硬盘", "My Drive") }
            // menu.addItem keeps items whose titles repeat (addItem(withTitle:) would drop them)
            let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            it.representedObject = r.name
            menu.addItem(it)
            // v1.5: an account's Shared drives can be organized too (indented under the account)
            if r.isDrive {
                for d in engine.sharedDrives(for: r.name).sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
                    let sd = NSMenuItem(title: d.name, action: nil, keyEquivalent: "")
                    sd.representedObject = RemoteSpec.sharedDrive(remote: r.name, id: d.id)
                    sd.indentationLevel = 1
                    sd.image = NSImage(systemSymbolName: "person.3", accessibilityDescription: nil)
                    menu.addItem(sd)
                }
            }
        }
        if let r = store.remote, let i = accountPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == r }) {
            accountPopup.selectItem(at: i)
        }
        let none = list.isEmpty
        if none && noRemoteCard == nil {
            let card = CardBox(title: nil)
            let t = makeLabel(L("还没有连接 Google Drive", "Google Drive isn't connected yet")); t.font = .systemFont(ofSize: 15, weight: .semibold)
            let setUp = CFButton(L("设置 Google Drive…", "Set Up Google Drive…"), style: .primary, symbol: "arrow.right") {
                NotificationCenter.default.post(name: .cfShowOnboarding, object: nil)
            }
            card.addRow(vstack([iconTile("wand.and.stars", size: 40), t,
                                captionLabel(L("连上以后，这里可以帮你找出重复文件、大文件和杂项，整理网盘。",
                                               "Once connected, this page finds duplicates, big files and clutter in your Drive.")), setUp], spacing: 10))
            noRemoteCard = card
            content.insertArrangedSubview(card, at: 1); pinWidth(card, to: content)
        } else if !none, let c = noRemoteCard {
            c.removeFromSuperview(); noRemoteCard = nil
        }
        for v in content.arrangedSubviews.dropFirst() where v !== noRemoteCard { v.isHidden = none }
    }

    private func scopeModeChanged() {
        guard let r = store.remote else { return }
        if scopeSeg.selectedSegment == 0 { store.setScope(remote: r, path: ""); update() } else { chooseFolder() }
    }

    func chooseFolder() {
        guard let r = store.remote else { return }
        DriveFolderPicker.present(from: self, engine: engine, remote: r, initialPath: store.scope) { [weak self] p in
            guard let self else { return }
            if let p { DriveFolderPicker.remember(p, remote: r); self.store.setScope(remote: r, path: p) }
            self.update()
        }
    }

    // MARK: Overview card

    private func buildOverview() -> NSView {
        let card = CardBox(title: nil)
        let title = makeLabel(L("空间概览", "Storage overview")); title.font = .systemFont(ofSize: 14, weight: .semibold)
        card.addRow(title)
        usedMetric.font = Typo.metric(22)
        usedDetail.font = Typo.number(12)
        storageLegend.orientation = .horizontal; storageLegend.spacing = 14
        kindLegend.orientation = .vertical; kindLegend.alignment = .leading; kindLegend.spacing = 5
        // the column may be stretched to the height of the folder list: the spacer at the end takes the extra room
        let tail = NSView()
        tail.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        for v in [storageLegend, kindLegend] { v.setHuggingPriority(.required, for: .vertical) }
        let left = vstack([osdLabel(L("账号空间", "ACCOUNT STORAGE")), hstack([usedMetric, usedDetail], spacing: 8, alignment: .firstBaseline),
                           storageBar, storageLegend, scopeTitle, kindBar, kindLegend, tail], spacing: 8)
        left.setCustomSpacing(22, after: storageLegend)
        for v in [storageBar, kindBar] { v.widthAnchor.constraint(equalTo: left.widthAnchor).isActive = true }
        foldersBox.orientation = .vertical; foldersBox.alignment = .leading; foldersBox.spacing = 2
        let rtail = NSView()
        rtail.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        foldersBox.setHuggingPriority(.required, for: .vertical)
        let right = vstack([foldersTitle, foldersBox, rtail], spacing: 8)
        foldersBox.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true
        let cols = NSStackView(views: [left, right])
        cols.orientation = .horizontal; cols.alignment = .top; cols.spacing = 28; cols.distribution = .fillEqually
        card.addRow(cols)
        return card
    }

    private func updateStorage() {
        guard let r = store.remote else { return }
        let q = engine.quotas[RemoteSpec.base(r)]
        let sig = "\(r)|\(String(describing: q))|\(store.trashBytes[r] ?? -1)|\(store.busy)"
        guard sig != lastStorageSig else { return }
        lastStorageSig = sig
        storageLegend.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if let total = q?.total, let used = q?.used, total > 0 {
            let trash = q?.trashed ?? 0
            usedMetric.stringValue = Format.bytes(used)
            usedDetail.stringValue = L("已用 / 共 ", "used of ") + Format.bytes(total)
            storageBar.segments = [(Double(max(0, used - trash)) / Double(total), 10), (Double(trash) / Double(total), 11)]
            for (t, i) in [(L("文件 ", "Files ") + Format.bytes(max(0, used - trash)), 10), (L("回收站 ", "Trash ") + Format.bytes(trash), 11),
                           (L("剩余 ", "Free ") + Format.bytes(q?.free ?? max(0, total - used)), 99)] {
                let l = makeLabel(t, size: 11.5, color: .secondaryLabelColor); l.font = Typo.number(11.5)
                storageLegend.addArrangedSubview(hstack([OrgSwatch(i), l], spacing: 5))
            }
        } else if let used = q?.used {
            usedMetric.stringValue = Format.bytes(used)
            usedDetail.stringValue = L("已用", "used")
            storageBar.segments = []
        } else {
            usedMetric.stringValue = "—"
            usedDetail.stringValue = L("正在读取…", "Reading…")
            storageBar.segments = []
        }
        if let t = store.trashBytes[r] ?? q?.trashed { updateTrashCard(t) }
    }

    private func rebuildOverview() {
        let a = store.analysis
        let scopeName = store.scope.isEmpty ? L("整个网盘", "the whole drive") : "“" + (store.scope as NSString).lastPathComponent + "”"
        kindLegend.arrangedSubviews.forEach { $0.removeFromSuperview() }
        foldersBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
        foldersTitle.stringValue = L("最大的文件夹", "Largest folders")
        guard let a else {
            scopeTitle.stringValue = L("\(scopeName)里有什么", "What's in \(scopeName)")
            kindBar.segments = []
            kindLegend.addArrangedSubview(captionLabel(store.scanning != nil ? L("正在扫描…", "Scanning…") : L("扫描以后显示：视频、照片、文档各占多少。", "Scan to see how much is video, photos, documents…"),
                                                       maxWidth: 380, color: .tertiaryLabelColor))
            foldersBox.addArrangedSubview(captionLabel(L("扫描以后显示", "Shown after a scan"), maxWidth: 380, color: .tertiaryLabelColor))
            return
        }
        scopeTitle.stringValue = L("\(scopeName)：\(Format.bytes(a.totalBytes))，\(a.fileCount) 个文件", "\(scopeName.prefix(1).uppercased() + scopeName.dropFirst()): \(Format.bytes(a.totalBytes)) in \(a.fileCount) files")
        let total = max(1, a.totalBytes)
        kindBar.segments = a.kinds.filter { $0.bytes > 0 }.map { (Double($0.bytes) / Double(total), $0.kind.rawValue) }
        // legend: two columns
        let rows = a.kinds.filter { $0.count > 0 }
        var pairs: [NSView] = []
        for k in rows {
            let name = makeLabel(k.kind.title, size: 12)
            name.widthAnchor.constraint(equalToConstant: 76).isActive = true
            let val = makeLabel(Format.bytes(k.bytes), size: 12, weight: .medium); val.font = Typo.number(12, .medium)
            val.alignment = .right; val.widthAnchor.constraint(equalToConstant: 72).isActive = true
            let cnt = makeLabel(L("\(k.count) 个", "\(k.count)"), size: 11.5, color: .tertiaryLabelColor); cnt.font = Typo.number(11.5)
            pairs.append(hstack([OrgSwatch(k.kind.rawValue), name, val, cnt], spacing: 6))
        }
        if pairs.isEmpty { kindLegend.addArrangedSubview(captionLabel(L("这里没有文件", "No files here"), maxWidth: 380, color: .tertiaryLabelColor)) }
        var i = 0
        while i < pairs.count {
            let line = hstack([pairs[i]] + (i + 1 < pairs.count ? [pairs[i + 1]] : []), spacing: 18)
            kindLegend.addArrangedSubview(line)
            i += 2
        }
        // largest folders
        let maxB = max(1, a.topFolders.first?.bytes ?? 1)
        if a.topFolders.isEmpty {
            foldersBox.addArrangedSubview(captionLabel(L("这里没有子文件夹", "No subfolders here"), maxWidth: 380, color: .tertiaryLabelColor))
        }
        for f in a.topFolders {
            let row = OrgClickRow()
            row.translatesAutoresizingMaskIntoConstraints = false
            let name = makeLabel((f.path as NSString).lastPathComponent, size: 12)
            name.lineBreakMode = .byTruncatingMiddle
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            name.widthAnchor.constraint(equalToConstant: 150).isActive = true
            let bar = OrgBar(height: 6)
            bar.segments = [(Double(f.bytes) / Double(maxB), 0)]
            let size = makeLabel(Format.bytes(f.bytes), size: 12); size.font = Typo.number(12)
            size.alignment = .right
            size.widthAnchor.constraint(equalToConstant: 70).isActive = true
            let h = hstack([name, bar, size], spacing: 10)
            h.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(h)
            NSLayoutConstraint.activate([
                h.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 6), h.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -6),
                h.topAnchor.constraint(equalTo: row.topAnchor, constant: 4), h.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -4),
            ])
            row.toolTip = f.path + "\n" + L("点击：只整理这个文件夹", "Click: organize just this folder")
            let p = f.path
            row.onClick = { [weak self] in
                guard let self, let r = self.store.remote else { return }
                self.store.setScope(remote: r, path: p); self.update()
            }
            foldersBox.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: foldersBox.widthAnchor).isActive = true
        }
    }

    // MARK: Tool cards

    private func buildTools() -> NSView {
        dupCard = OrgToolCard(symbol: "doc.on.doc", title: L("重复文件", "Duplicates"),
                              caption: L("内容完全相同的文件（按校验码比对）。每组留一份，其余移到回收站。", "Files with identical content (compared by checksum). Keep one per group, trash the rest."))
        largeCard = OrgToolCard(symbol: "arrow.up.right.and.arrow.down.left.rectangle", title: L("大文件", "Large files"),
                                caption: L("最占空间的 100 个文件，可以在浏览页里查看或移到回收站。", "The 100 biggest files: reveal them in Browse or move them to the trash."))
        junkCard = OrgToolCard(symbol: "sparkles", title: L("系统杂项", "Junk files"),
                               caption: L(".DS_Store、._ 开头的文件、Thumbs.db、.Spotlight-V100 等系统自动生成、没用的东西。", ".DS_Store, ._ files, Thumbs.db, .Spotlight-V100 and other system leftovers nobody needs."))
        emptyCard = OrgToolCard(symbol: "folder", title: L("空文件夹", "Empty folders"),
                                caption: L("里面（包括子文件夹）一个文件都没有的文件夹。", "Folders with no file anywhere inside (subfolders included)."))
        dateCard = OrgToolCard(symbol: "calendar", title: L("按日期归类", "Sort by date"),
                               caption: L("把一个文件夹里散放的照片和视频，按拍摄日期放进「2026.12.05」这样的子文件夹。", "Move loose photos and videos of a folder into date folders like “2026.12.05”."))
        renameCard = OrgToolCard(symbol: "character.cursor.ibeam", title: L("批量重命名", "Batch rename"),
                                 caption: L("查找替换、加前后缀、编号、加日期，改之前先看预览。", "Find & replace, prefix / suffix, numbering, dates — with a live preview first."))
        trashCard = OrgToolCard(symbol: "trash", title: L("回收站", "Trash"),
                                caption: L("Google Drive 回收站里的东西也占你的空间，30 天后自动永久删除。", "Items in the Google Drive Trash still use your storage; Google deletes them for good after 30 days."))

        func review(_ action: @escaping () -> Void) -> CFButton {
            let b = CFButton(L("查看…", "Review…"), style: .secondary, size: .small, action: action)
            reviewButtons.append(b)
            return b
        }
        dupCard.setButtons([review { [weak self] in self?.openDuplicates() }])
        largeCard.setButtons([review { [weak self] in self?.openList(.large) }])
        junkCard.setButtons([review { [weak self] in self?.openList(.junk) }])
        emptyCard.setButtons([review { [weak self] in self?.openList(.empty) }])
        dateCard.setButtons([CFButton(L("选择文件夹…", "Choose a folder…"), style: .secondary, size: .small) { [weak self] in self?.openSortByDate() }])
        renameCard.setButtons([CFButton(L("选择文件夹…", "Choose a folder…"), style: .secondary, size: .small) { [weak self] in self?.openRename() }])
        trashCard.setButtons([])

        let cards: [NSView] = [dupCard, largeCard, junkCard, emptyCard, dateCard, renameCard, trashCard, NSView()]
        let grid = NSStackView()
        grid.orientation = .vertical; grid.alignment = .leading; grid.spacing = 14
        var i = 0
        while i < cards.count {
            let row = NSStackView(views: [cards[i], cards[i + 1]])
            row.orientation = .horizontal; row.distribution = .fillEqually; row.spacing = 14; row.alignment = .top
            grid.addArrangedSubview(row); pinWidth(row, to: grid)
            // equal heights inside a row
            if cards[i + 1] is OrgToolCard { cards[i].heightAnchor.constraint(equalTo: cards[i + 1].heightAnchor).isActive = true }
            i += 2
        }
        return grid
    }

    private func updateTrashCard(_ bytes: Int64) {
        guard let r = store.remote else { return }
        let drive = store.isDrive(r)
        // A Shared drive keeps its own Trash (Google doesn't report its size here): just open it on the web
        if let driveID = RemoteSpec.teamDrive(r) {
            trashCard.set("—", L("共享云端硬盘有自己的回收站，在 Google Drive 网页里管理", "A Shared drive has its own Trash; manage it on the Google Drive website"))
            let sig = "\(r)|shared"
            if sig != lastTrashSig {
                lastTrashSig = sig
                trashCard.setButtons([CFButton(L("在浏览器中打开", "Open in browser"), style: .secondary, size: .small, symbol: "safari") {
                    NSWorkspace.shared.open(URL(string: "https://drive.google.com/drive/folders/" + driveID)!)
                }])
            }
            return
        }
        trashCard.set(Format.bytes(bytes), drive ? L("在 Google Drive 回收站里", "in the Google Drive Trash") : L("在 \(OrgPath.localTrash) 里", "in \(OrgPath.localTrash)"))
        var buttons: [CFButton] = []
        if drive {
            buttons.append(CFButton(L("在浏览器中打开", "Open in browser"), style: .secondary, size: .small, symbol: "safari") {
                NSWorkspace.shared.open(URL(string: "https://drive.google.com/drive/trash")!)
            })
        }
        let empty = CFButton(L("清空回收站…", "Empty Trash…"), style: .danger, size: .small) { [weak self] in self?.confirmEmptyTrash() }
        empty.isEnabled = bytes > 0 && !store.busy
        buttons.append(empty)
        let sig = "\(r)|\(drive)|\(empty.isEnabled)"
        if sig != lastTrashSig { lastTrashSig = sig; trashCard.setButtons(buttons) }
    }
    private var lastTrashSig = ""

    // MARK: Updating

    private func update() {
        guard isViewLoaded else { return }
        let r = store.remote
        scopeSeg.selectedSegment = store.scope.isEmpty ? 0 : 1
        folderButton.setTitle(store.scope.isEmpty ? L("选择文件夹…", "Choose folder…") : "/" + store.scope)
        folderButton.isHidden = store.scope.isEmpty
        upButton.isHidden = store.scope.isEmpty
        if let r, let i = accountPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == r }), accountPopup.indexOfSelectedItem != i {
            accountPopup.selectItem(at: i)
        }
        let scanning = store.scanning
        let busy = store.busy
        scanButton.isHidden = scanning != nil
        cancelButton.isHidden = scanning == nil
        scanButton.isEnabled = r != nil && !busy
        scanButton.setTitle(store.current == nil ? L("扫描", "Scan") : L("重新扫描", "Rescan"))
        accountPopup.isEnabled = scanning == nil
        scopeSeg.isEnabled = scanning == nil
        folderButton.isEnabled = scanning == nil
        upButton.isEnabled = scanning == nil
        progress.isHidden = scanning == nil
        if let s = scanning {
            progress.progress = max(0.03, s.fraction)
            var t = L("正在扫描… 已读取 \(s.listed) 项", "Scanning… \(s.listed) items listed")
            if s.bytes > 0 { t += " · " + Format.bytes(s.bytes) }
            if s.foldersTotal > 1 { t += L(" · 文件夹 \(s.foldersDone)/\(s.foldersTotal)", " · folder \(s.foldersDone)/\(s.foldersTotal)") }
            if !s.current.isEmpty { t += L(" · 正在读「\(s.current)」", " · reading “\(s.current)”") }
            statusLabel.stringValue = t
            statusLabel.textColor = .secondaryLabelColor
        } else if let c = store.current {
            let a = store.analysis
            let age = Date().timeIntervalSince(c.scannedAt)
            var t = L("扫描于 ", "Scanned ") + (age < 60 ? L("刚刚", "just now") : Format.relative(c.scannedAt))
            if let a { t += L(" · \(a.fileCount) 个文件 · \(a.folderCount) 个文件夹 · ", " · \(a.fileCount) files · \(a.folderCount) folders · ") + Format.bytes(a.totalBytes) }
            statusLabel.stringValue = t
            statusLabel.textColor = .secondaryLabelColor
        } else {
            statusLabel.stringValue = r == nil ? "" : L("还没扫描。点「扫描」看看这里有什么。", "Not scanned yet. Click Scan to see what's here.")
            statusLabel.textColor = .tertiaryLabelColor
        }
        updateBanner()
        // (only once the engine knows the cloud: a remembered choice is there before the engine is up)
        if r != usageFor, let r, engine.remote(named: r) != nil { usageFor = r; refreshUsage() }
        // results
        let version = store.resultsVersion
        if version != shownResults || (store.analysis == nil && (scanning != nil) != overviewSaidScanning) {
            shownResults = version
            overviewSaidScanning = scanning != nil
            rebuildOverview()
        }
        updateToolCards()
        updateStorage()
    }

    private var overviewSaidScanning = false
    private var lastBanner = ""
    /// For the self-test: what the page offers right now
    var testReviewEnabled: Bool { reviewButtons.contains { $0.isEnabled } }
    var testStaleBanner: Bool { !bannerBox.isHidden && lastBanner.hasSuffix("\u{1}stale") }
    private func updateBanner() {
        let text = store.scanError ?? ""
        let stale = store.scanning == nil && store.current?.isStale == true
        let key = text + (stale ? "\u{1}stale" : "")
        guard key != lastBanner else { return }
        lastBanner = key
        bannerBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var banners: [NSView] = []
        if stale {
            banners.append(BannerView(kind: .warning, title: L("扫描以后网盘有变化", "The drive changed since this scan"),
                                      message: L("有上传完成了，或者有文件被改过（在浏览页里，或者整理时发现的）。下面的结果可能已经不准，重新扫描以后才能整理。",
                                                 "An upload finished or files changed (in Browse, or found while tidying up), so these results may be out of date. Rescan before tidying up."),
                                      actionTitle: L("重新扫描", "Rescan")) { [weak self] in
                guard let self, !self.store.busy else { return }
                self.store.startScan()
            })
        }
        if !text.isEmpty { banners.append(BannerView(kind: .warning, title: text)) }
        bannerBox.isHidden = banners.isEmpty
        for b in banners { bannerBox.addArrangedSubview(b); pinWidth(b, to: bannerBox) }
    }

    private func updateToolCards() {
        let a = store.analysis
        // a stale scan can't be acted on: Review waits for a rescan (the banner says so)
        let enabled = a != nil && store.scanning == nil && store.current?.isStale != true
        for b in reviewButtons { b.isEnabled = enabled && !store.busy }
        let scopeName = store.scope.isEmpty ? L("网盘根目录", "the top of the drive") : "“" + (store.scope as NSString).lastPathComponent + "”"
        guard let a else {
            let hint = store.scanning != nil ? L("正在扫描…", "Scanning…") : L("扫描后显示", "Scan to see")
            for c in [dupCard, largeCard, junkCard, emptyCard] { c?.set("—", hint); c?.setPill(nil) }
            dateCard.set("—", L("选一个文件夹开始", "Pick a folder to start"))
            renameCard.set(L("任意文件夹", "Any folder"), L("也可以在浏览页多选后右键", "Also from a multi-selection in Browse"))
            return
        }
        let groups = a.dups.count, extra = a.dups.reduce(0) { $0 + $1.files.count - 1 }
        dupCard.set(groups == 0 ? L("没有", "None") : Format.bytes(a.allDupReclaim),
                    groups == 0 ? L("没有发现重复文件", "No duplicates found")
                                : L("可以腾出 · \(groups) 组 · 多出 \(extra) 份", "to reclaim · \(groups) groups · \(extra) extra copies"))
        let probable = a.dups.filter(\.probable).count
        dupCard.setPill(probable > 0 ? L("\(probable) 组「可能」", "\(probable) “probably”") : nil, tint: .systemOrange)
        let largeTotal = a.large.reduce(Int64(0)) { $0 + $1.size }
        largeCard.set(a.large.isEmpty ? L("没有", "None") : Format.bytes(largeTotal),
                      a.large.isEmpty ? L("这里没有文件", "No files here")
                                      : L("最大的 \(a.large.count) 个文件 · 最大 \(Format.bytes(a.large[0].size))", "in the top \(a.large.count) files · biggest \(Format.bytes(a.large[0].size))"))
        junkCard.set("\(a.junk.count)", a.junk.isEmpty ? L("很干净，没有系统杂项", "Clean — no junk files") : L("项 · 共 \(Format.bytes(a.junkBytes))", "items · \(Format.bytes(a.junkBytes)) in total"))
        if store.current?.truncated == true {
            emptyCard.set("—", L("扫描不完整，无法判断", "Scan incomplete — can't tell"))
        } else {
            emptyCard.set("\(a.emptyTop)", a.empty.isEmpty ? L("没有空文件夹", "No empty folders")
                          : L("个 · 连同里面的空子文件夹共 \(a.empty.count) 个", "folders · \(a.empty.count) counting empty subfolders"))
        }
        dateCard.set("\(a.looseMedia)", L("张照片 / 段视频散放在\(scopeName)", "loose photos & videos at \(scopeName)"))
        renameCard.set(L("任意文件夹", "Any folder"), L("也可以在浏览页多选后右键", "Also from a multi-selection in Browse"))
    }

    // MARK: Opening tools

    enum ListTool { case large, junk, empty }

    func openDuplicates() {
        guard let r = store.remote, store.analysis != nil else { return }
        presentAsSheet(OrgDuplicatesSheet(engine: engine, remote: r))
    }
    func openList(_ t: ListTool) {
        guard let r = store.remote, store.analysis != nil else { return }
        presentAsSheet(OrgListSheet(engine: engine, remote: r, tool: t))
    }
    func openSortByDate(folder: String? = nil) {
        guard let r = store.remote else { return }
        presentAsSheet(OrgSortByDateSheet(engine: engine, remote: r, folder: folder ?? store.scope))
    }
    func openRename() {
        guard let r = store.remote else { return }
        DriveFolderPicker.present(from: self, engine: engine, remote: r, initialPath: store.scope) { [weak self] p in
            guard let self, let p else { return }
            Task {
                guard let list = await self.engine.listPath(remote: r, path: p) else {
                    let a = NSAlert(); a.messageText = L("读取文件夹失败", "Couldn't read the folder"); a.runModal(); return
                }
                let files = list.filter { !$0.isDir }
                BatchRenameVC.present(from: self, engine: self.engine, spec: r, entries: files.isEmpty ? list : files, siblings: list.map(\.name))
            }
        }
    }

    enum PaletteTool { case duplicates, large, sortByDate }
    /// ⌘K entries: open the tool, or scan first when there are no results yet
    func paletteOpen(_ t: PaletteTool) {
        if t == .sortByDate { openSortByDate(); return }
        guard store.analysis != nil else { if store.scanning == nil { store.startScan() }; return }
        if t == .duplicates { openDuplicates() } else { openList(.large) }
    }

    private func confirmEmptyTrash() {
        guard let r = store.remote else { return }
        let drive = store.isDrive(r)
        let bytes = store.trashBytes[r] ?? engine.quotas[RemoteSpec.base(r)]?.trashed ?? 0
        let a = NSAlert()
        a.alertStyle = .critical
        a.messageText = L("永久清空回收站？", "Empty the trash for good?")
        a.informativeText = drive
            ? L("会永久删除「\(r)」这个 Google 账号回收站里的全部内容（约 \(Format.bytes(bytes))），包括在网页或其他设备上删掉的东西。清空后无法恢复。",
                "This permanently deletes everything in the Google Drive Trash of “\(r)” (about \(Format.bytes(bytes))), including things you deleted on the web or other devices. It can't be undone.")
            : L("会永久删除「\(OrgPath.localTrash)」文件夹（约 \(Format.bytes(bytes))）。无法恢复。", "This permanently deletes the “\(OrgPath.localTrash)” folder (about \(Format.bytes(bytes))). It can't be undone.")
        a.addButton(withTitle: L("取消", "Cancel"))
        a.addButton(withTitle: L("继续…", "Continue…"))
        a.buttons[1].keyEquivalent = ""
        guard a.runModal() == .alertSecondButtonReturn else { return }
        let b = NSAlert()
        b.alertStyle = .critical
        b.messageText = L("最后确认：永久删除 \(Format.bytes(bytes))？", "Last check: permanently delete \(Format.bytes(bytes))?")
        b.informativeText = L("这一步不能撤销。只想腾空间又想保险的话，可以先在浏览器里打开回收站看看。", "This step can't be undone. To be safe, open the trash in your browser and look first.")
        b.addButton(withTitle: L("取消", "Cancel"))
        b.addButton(withTitle: L("永久清空", "Empty Trash"))
        b.buttons[1].hasDestructiveAction = true
        b.buttons[1].keyEquivalent = ""
        guard b.runModal() == .alertSecondButtonReturn else { return }
        Task { _ = await store.emptyTrash(r); update() }
    }
}

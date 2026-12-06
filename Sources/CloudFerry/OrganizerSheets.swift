import AppKit
import Combine

// Organize tool sheets (v1.5): Duplicates, Large files / Junk / Empty folders, Sort by date.
// Every sheet: a virtualised table of what would change, a footer with the action (count + size), progress and
// Stop while it runs. Each action asks first, logs every item and goes to the trash (OrganizerStore).

// MARK: - Shared pieces

/// Table inside a quiet well, configured like the rest of the app (clean header, no grid)
@MainActor
func makeOrgTable(_ table: NSTableView, columns: [(id: String, title: String, width: CGFloat, right: Bool)]) -> NSView {
    table.style = .plain
    table.backgroundColor = .clear
    table.usesAlternatingRowBackgroundColors = false
    table.gridStyleMask = []
    table.intercellSpacing = NSSize(width: 10, height: 0)
    table.rowHeight = 28
    table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
    for c in columns {
        let col = NSTableColumn(identifier: .init(c.id))
        col.title = c.title; col.width = c.width; col.minWidth = min(40, c.width)
        if c.right { col.headerCell.alignment = .right }
        table.addTableColumn(col)
    }
    applyCleanHeader(table)
    let scroll = NSScrollView()
    scroll.documentView = table
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.drawsBackground = false
    scroll.borderType = .noBorder
    scroll.translatesAutoresizingMaskIntoConstraints = false
    let well = themedBox(fill: Theme.controlFill, radius: Theme.Radius.small, border: 0)
    well.chamfer = 8
    well.addSubview(scroll)
    NSLayoutConstraint.activate([
        scroll.topAnchor.constraint(equalTo: well.topAnchor, constant: 2), scroll.bottomAnchor.constraint(equalTo: well.bottomAnchor, constant: -2),
        scroll.leadingAnchor.constraint(equalTo: well.leadingAnchor, constant: 2), scroll.trailingAnchor.constraint(equalTo: well.trailingAnchor, constant: -2),
    ])
    return well
}

/// A reusable text cell (label + optional icon)
@MainActor
func orgCell(_ table: NSTableView, _ id: String, text: String, color: NSColor = .labelColor, mono: Bool = false,
             right: Bool = false, symbol: String? = nil, tint: NSColor? = nil, tip: String? = nil) -> NSTableCellView {
    let ident = NSUserInterfaceItemIdentifier("org." + id + (symbol == nil ? "" : ".i"))
    let cell: NSTableCellView
    if let c = table.makeView(withIdentifier: ident, owner: nil) as? NSTableCellView {
        cell = c
    } else {
        cell = NSTableCellView()
        cell.identifier = ident
        let tf = makeLabel("", size: 12.5)
        tf.lineBreakMode = .byTruncatingMiddle
        tf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tf.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(tf); cell.textField = tf
        var lead = tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2)
        if symbol != nil {
            let iv = NSImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.symbolConfiguration = .init(pointSize: 12, weight: .regular)
            cell.addSubview(iv); cell.imageView = iv
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2), iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 16),
            ])
            lead = tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6)
        }
        NSLayoutConstraint.activate([lead, tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                                     tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
    }
    cell.textField?.stringValue = text
    cell.textField?.textColor = color
    cell.textField?.font = mono ? Typo.number(12) : .systemFont(ofSize: 12.5)
    cell.textField?.alignment = right ? .right : .left
    cell.toolTip = tip
    if let symbol {
        cell.imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        cell.imageView?.contentTintColor = tint ?? .secondaryLabelColor
    }
    return cell
}

private let orgDateFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; return f }()
func orgDate(_ d: Date?) -> String { d.map { orgDateFmt.string(from: $0) } ?? "—" }
func orgFolderLabel(_ p: String) -> String { p.isEmpty ? "/" : "/" + p }

/// Base sheet: title + explanation, a toolbar row, the table (fills), and a footer with progress / Stop / Close /
/// the main action. Subclasses fill `toolbar`, `tableHolder` and set up `primary`.
@MainActor
class OrgSheet: NSViewController {
    let engine: QueueEngine
    let remote: String
    let store = OrganizerStore.shared
    var subs = Set<AnyCancellable>()
    let toolbar = NSStackView()
    let tableHolder = NSView()
    let footerLabel = makeLabel("", size: 12, color: .secondaryLabelColor)
    let progress = GradientProgressBar()
    let stopButton = CFButton(L("停止", "Stop"), style: .secondary)
    let closeButton = CFButton(L("关闭", "Close"), style: .secondary)
    let primary = CFButton("", style: .primary)
    private let titleText: String
    private let captionText: String
    /// Grey "remote:/folder" at the top right
    let scopeText = makeLabel("", size: 11.5, color: .tertiaryLabelColor, mono: true)
    /// What the sheet works on, shown top right (subclasses with their own folder override)
    func scopeLine() -> String { remote + ":" + orgFolderLabel(store.scope) }
    var drive: Bool { store.isDrive(remote) }
    /// Where trashed items go, in words (for buttons and confirmations)
    var trashName: String { drive ? L("Google Drive 回收站", "Google Drive Trash") : OrgPath.localTrash }

    init(engine: QueueEngine, remote: String, title: String, caption: String) {
        self.engine = engine; self.remote = remote; self.titleText = title; self.captionText = caption
        super.init(nibName: nil, bundle: nil)
        store.engine = engine   // batch rename can open from Browse before the Organize page ever loaded
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let t = makeLabel(titleText); t.font = .systemFont(ofSize: 17, weight: .semibold)
        scopeText.stringValue = scopeLine()
        scopeText.lineBreakMode = .byTruncatingHead
        scopeText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = vstack([hstack([t, flexibleSpacer(), scopeText], spacing: 10), captionLabel(captionText, maxWidth: 760)], spacing: 4)
        toolbar.orientation = .horizontal; toolbar.spacing = 8; toolbar.alignment = .centerY
        progress.barHeight = 5; progress.segmented = true
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.widthAnchor.constraint(equalToConstant: 160).isActive = true
        footerLabel.font = Typo.number(12)
        footerLabel.lineBreakMode = .byTruncatingTail
        footerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stopButton.onAction { [weak self] in self?.store.stopAction() }
        closeButton.onAction { [weak self] in guard let self else { return }; self.dismiss(self) }
        closeButton.keyEquivalent = "\u{1b}"
        let footer = hstack([footerLabel, flexibleSpacer(), progress, stopButton, closeButton, primary], spacing: 8)
        tableHolder.translatesAutoresizingMaskIntoConstraints = false
        for x in [header, toolbar, tableHolder, footer] as [NSView] { x.translatesAutoresizingMaskIntoConstraints = false; v.addSubview(x) }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: v.topAnchor, constant: 20),
            toolbar.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 14),
            tableHolder.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 12),
            footer.topAnchor.constraint(equalTo: tableHolder.bottomAnchor, constant: 14),
            footer.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -18),
        ])
        for x in [header, toolbar, tableHolder, footer] as [NSView] {
            x.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 22).isActive = true
            x.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -22).isActive = true
        }
        tableHolder.setContentHuggingPriority(.defaultLow, for: .vertical)
        view = v
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        scopeText.stringValue = scopeLine()
        store.changed.throttle(for: .milliseconds(100), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] in self?.storeChanged() }.store(in: &subs)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.styleMask.insert(.resizable)
        view.window?.minSize = NSSize(width: 720, height: 460)
    }

    func setTable(_ well: NSView) {
        well.translatesAutoresizingMaskIntoConstraints = false
        tableHolder.addSubview(well)
        NSLayoutConstraint.activate([
            well.topAnchor.constraint(equalTo: tableHolder.topAnchor), well.bottomAnchor.constraint(equalTo: tableHolder.bottomAnchor),
            well.leadingAnchor.constraint(equalTo: tableHolder.leadingAnchor), well.trailingAnchor.constraint(equalTo: tableHolder.trailingAnchor),
        ])
    }

    /// Override to refresh data; call super for the footer
    func storeChanged() { updateFooter() }

    /// What the footer says when nothing is running
    func idleFooter() -> String { "" }
    /// Whether the main action can run now
    func canAct() -> Bool { true }

    func updateFooter() {
        if let a = store.action {
            progress.isHidden = false
            stopButton.isHidden = false
            stopButton.isEnabled = !a.stopping
            progress.progress = a.total == 0 ? 0 : Double(a.done) / Double(a.total)
            footerLabel.stringValue = a.title + " · " + L("\(a.done) / \(a.total)", "\(a.done) of \(a.total)")
                + (a.failed > 0 ? L(" · \(a.failed) 失败", " · \(a.failed) failed") : "") + (a.stopping ? L(" · 正在停止…", " · stopping…") : "")
            primary.isEnabled = false
            closeButton.isEnabled = false
        } else {
            progress.isHidden = true
            stopButton.isHidden = true
            footerLabel.stringValue = idleFooter()
            primary.isEnabled = canAct()
            closeButton.isEnabled = true
        }
    }

    /// Ask before changing anything: what, how many, how big, where it goes
    func confirm(title: String, items: [String], count: Int, bytes: Int64?, trash: Bool, button: String) -> Bool {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = title
        var names = items.prefix(6).map { "· " + $0 }
        if count > 6 { names.append(L("……还有 \(count - 6) 项", "…and \(count - 6) more")) }
        var body = names.joined(separator: "\n")
        if let bytes { body += "\n\n" + L("合计 \(Format.bytes(bytes))", "\(Format.bytes(bytes)) in total") }
        if trash {
            body += "\n\n" + (drive
                ? L("会移到 Google Drive 回收站，30 天内可以在 drive.google.com 的「回收站」里恢复。",
                    "They go to the Google Drive Trash and can be restored from drive.google.com for 30 days.")
                : L("会移到这个网盘里的「\(OrgPath.localTrash)」文件夹，可以随时移回来。", "They go to the “\(OrgPath.localTrash)” folder of this cloud and can be moved back any time."))
        }
        a.informativeText = body
        a.addButton(withTitle: button)
        a.addButton(withTitle: L("取消", "Cancel"))
        return a.runModal() == .alertFirstButtonReturn
    }

    func reveal(_ it: OrgItem) {
        NotificationCenter.default.post(name: .cfRevealInBrowse, object: nil, userInfo: ["remote": remote, "path": it.parent, "select": it.path])
        dismiss(self)
    }

    /// The drive changed since the scan behind this list (Browse, a finished upload, a check before trashing):
    /// nothing is acted on until a rescan
    var scanStale: Bool { store.current?.isStale == true }
    var staleFooter: String { L("网盘在扫描后有变化，请关闭后重新扫描再整理", "The drive changed since the scan — close this and rescan first") }

    /// After an action: say what was left alone and why (changed since the scan / in use by a transfer)
    func reportSkipped(_ r: OrganizerStore.ActionResult) {
        guard !r.changed.isEmpty || !r.busy.isEmpty else { return }
        let a = NSAlert()
        a.alertStyle = .informational
        a.messageText = L("有 \(r.changed.count + r.busy.count) 项没有动", "\(r.changed.count + r.busy.count) item(s) were left alone")
        var parts: [String] = []
        if !r.changed.isEmpty {
            var names = r.changed.prefix(5).map { "· " + $0 }
            if r.changed.count > 5 { names.append(L("……还有 \(r.changed.count - 5) 项", "…and \(r.changed.count - 5) more")) }
            parts.append(L("扫描以后有变化（被改过、移走，或者要保留的那份已经不在了）。请重新扫描后再看：",
                           "They changed since the scan (edited, moved, or the copy that should stay is gone). Rescan and look again:")
                         + "\n" + names.joined(separator: "\n"))
        }
        if !r.busy.isEmpty {
            var names = r.busy.prefix(5).map { "· " + $0 }
            if r.busy.count > 5 { names.append(L("……还有 \(r.busy.count - 5) 项", "…and \(r.busy.count - 5) more")) }
            parts.append(L("传输队列里还有任务在读写它们。等传输完成后再整理：", "A transfer in the queue still reads or writes them. Tidy them up once it's done:")
                         + "\n" + names.joined(separator: "\n"))
        }
        a.informativeText = parts.joined(separator: "\n\n")
        a.addButton(withTitle: L("好", "OK"))
        a.runModal()
    }
}

// MARK: - Duplicates

@MainActor
final class OrgDuplicatesSheet: OrgSheet, NSTableViewDataSource, NSTableViewDelegate {
    private enum Row { case group(Int), file(Int, Int) }
    private var rows: [Row] = []
    /// The groups `rows` index into, taken together with them (the store's analysis can be replaced with fewer
    /// groups before the throttled refresh comes round)
    private var shownGroups: [DupGroup] = []
    private let table = NSTableView()
    private let rulePopup = NSPopUpButton()
    private var lastVersion = -1

    init(engine: QueueEngine, remote: String) {
        super.init(engine: engine, remote: remote, title: L("重复文件", "Duplicates"),
                   caption: L("每组里的文件内容完全一样（校验码相同）。默认保留一份，其余移到回收站；点圆圈可以换成保留另一份，取消勾选的组不会动。「可能」表示没有校验码，只是名字和大小相同，请自己确认。",
                              "Every file in a group has identical content (same checksum). One copy stays, the others go to the trash; click a circle to keep a different copy, untick a group to leave it alone. “Probably” means there is no checksum — same name and size only, so check those yourself."))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        for r in KeepRule.allCases { rulePopup.addItem(withTitle: r.title) }
        rulePopup.selectItem(at: store.keepRule.rawValue)
        rulePopup.onAction { [weak self] in self?.store.keepRule = KeepRule(rawValue: self?.rulePopup.indexOfSelectedItem ?? 0) ?? .oldest }
        let all = CFButton(L("全选", "Select all"), style: .secondary, size: .small) { [weak self] in self?.store.setAllDupsIncluded(true) }
        let none = CFButton(L("全不选", "Select none"), style: .secondary, size: .small) { [weak self] in self?.store.setAllDupsIncluded(false) }
        toolbar.setViews([rulePopup, all, none, flexibleSpacer()], in: .leading)
        table.floatsGroupRows = false
        setTable(makeOrgTable(table, columns: [("keep", L("保留", "Keep"), 44, false), ("name", L("名称", "Name"), 250, false),
                                               ("folder", L("位置", "Folder"), 280, false), ("date", L("修改时间", "Modified"), 120, false),
                                               ("size", L("大小", "Size"), 80, true)]))
        table.dataSource = self; table.delegate = self
        table.target = self; table.doubleAction = #selector(doubleClicked)
        table.menu = NSMenu(); table.menu?.addItem(withTitle: L("在浏览页中显示", "Reveal in Browse"), action: #selector(revealClicked), keyEquivalent: "").target = self
        primary.onAction { [weak self] in self?.run() }
        storeChanged()
    }

    override func storeChanged() {
        rebuildRows()
        super.storeChanged()
        primary.setTitle(L("把 \(store.analysis?.dupTrashCount ?? 0) 份移到回收站", "Move \(store.analysis?.dupTrashCount ?? 0) duplicates to Trash"))
    }

    private func rebuildRows() {
        let groups = store.analysis?.dups ?? []
        var r: [Row] = []
        for (g, grp) in groups.enumerated() {
            r.append(.group(g))
            for f in grp.files.indices { r.append(.file(g, f)) }
        }
        let scroll = table.enclosingScrollView?.contentView.bounds.origin
        rows = r
        shownGroups = groups
        table.reloadData()
        if let scroll { table.enclosingScrollView?.contentView.scroll(to: scroll) }
    }

    override func idleFooter() -> String {
        guard let a = store.analysis else { return "" }
        if scanStale { return staleFooter }
        let inc = a.dups.filter(\.included).count
        return L("已选 \(inc) / \(a.dups.count) 组 · 可腾出 \(Format.bytes(a.dupReclaim))", "\(inc) of \(a.dups.count) groups selected · frees \(Format.bytes(a.dupReclaim))")
    }
    override func canAct() -> Bool { !scanStale && (store.analysis?.dupTrashCount ?? 0) > 0 }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        guard rows.indices.contains(row), case .group = rows[row] else { return false }
        return true
    }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard rows.indices.contains(row), case .group = rows[row] else { return 26 }
        return 34
    }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        guard rows.indices.contains(row), case .file = rows[row] else { return false }
        return true
    }

    func tableView(_ tv: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        switch rows[row] {
        case .group(let g):
            guard shownGroups.indices.contains(g), let key = shownGroups[g].files.first?.path else { return nil }
            let grp = shownGroups[g]
            let v = NSTableCellView()
            let check = NSButton(checkboxWithTitle: "", target: nil, action: nil)
            check.state = grp.included ? .on : .off
            check.onAction { [weak self, weak check] in self?.store.setDupIncluded(groupKey: key, check?.state == .on) }
            let text = makeLabel(L("\(grp.files.count) 份 · 每份 \(Format.bytes(grp.size)) · 可腾出 \(Format.bytes(grp.reclaim))",
                                   "\(grp.files.count) copies · \(Format.bytes(grp.size)) each · \(Format.bytes(grp.reclaim)) to reclaim"), size: 12, weight: .semibold)
            text.font = Typo.number(12, .semibold)
            var views: [NSView] = [check, text]
            if grp.probable { views.append(Pill(L("可能相同", "Probably"), tint: .systemOrange)) }
            let h = hstack(views + [flexibleSpacer()], spacing: 8)
            h.translatesAutoresizingMaskIntoConstraints = false
            v.addSubview(h)
            NSLayoutConstraint.activate([h.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 6), h.trailingAnchor.constraint(equalTo: v.trailingAnchor),
                                         h.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -4)])
            return v
        case .file(let g, let f):
            guard shownGroups.indices.contains(g), shownGroups[g].files.indices.contains(f), let key = shownGroups[g].files.first?.path else { return nil }
            let grp = shownGroups[g]
            let it = grp.files[f]
            let keep = grp.keep == f
            let goes = grp.included && !keep
            switch column?.identifier.rawValue {
            case "keep":
                let v = NSTableCellView()
                let b = NSButton(radioButtonWithTitle: "", target: nil, action: nil)
                b.state = keep ? .on : .off
                b.toolTip = L("保留这一份", "Keep this copy")
                b.onAction { [weak self] in self?.store.setDupKeep(groupKey: key, filePath: it.path) }
                b.translatesAutoresizingMaskIntoConstraints = false
                v.addSubview(b)
                NSLayoutConstraint.activate([b.centerXAnchor.constraint(equalTo: v.centerXAnchor), b.centerYAnchor.constraint(equalTo: v.centerYAnchor)])
                return v
            case "name":
                return orgCell(tv, "name", text: it.name, color: goes ? .secondaryLabelColor : .labelColor,
                               symbol: goes ? "trash" : (keep ? "checkmark.circle.fill" : "minus.circle"),
                               tint: goes ? .systemOrange : (keep ? Theme.accent : .tertiaryLabelColor),
                               tip: goes ? L("会移到回收站", "Goes to the trash") : (keep ? L("保留", "Stays") : L("这组不处理", "Group left alone")))
            case "folder": return orgCell(tv, "folder", text: orgFolderLabel(it.parent), color: .secondaryLabelColor, tip: it.path)
            case "date": return orgCell(tv, "date", text: orgDate(it.modTime), color: .secondaryLabelColor, mono: true)
            default: return orgCell(tv, "size", text: Format.bytes(it.size), color: .secondaryLabelColor, mono: true, right: true)
            }
        }
    }

    private func item(at row: Int) -> OrgItem? {
        guard row >= 0, row < rows.count, case .file(let g, let f) = rows[row],
              shownGroups.indices.contains(g), shownGroups[g].files.indices.contains(f) else { return nil }
        return shownGroups[g].files[f]
    }
    @objc private func doubleClicked() { if let it = item(at: table.clickedRow) { reveal(it) } }
    @objc private func revealClicked() { if let it = item(at: table.clickedRow >= 0 ? table.clickedRow : table.selectedRow) { reveal(it) } }

    private func run() {
        guard let a = store.analysis, !scanStale else { return }
        let groups = a.dups.filter(\.included)
        let items = groups.flatMap(\.toTrash)
        // Each copy that goes is checked again right before, together with the copy of its group that stays
        var kept: [String: OrgItem] = [:]
        for g in groups { for it in g.toTrash { kept[it.path] = g.files[g.keep] } }
        guard !items.isEmpty, confirm(title: L("把 \(items.count) 份重复文件移到回收站？", "Move \(items.count) duplicates to the trash?"),
                                      items: items.map { $0.path }, count: items.count, bytes: a.dupReclaim, trash: true,
                                      button: L("移到回收站", "Move to Trash")) else { return }
        Task {
            let r = await store.trash(items, remote: remote, what: L("重复文件", "Duplicates"), check: .duplicates(kept: kept))
            reportSkipped(r)
        }
    }
}

// MARK: - Large files / Junk / Empty folders

@MainActor
final class OrgListSheet: OrgSheet, NSTableViewDataSource, NSTableViewDelegate {
    let tool: OrganizerVC.ListTool
    private let table = NSTableView()
    private var items: [OrgItem] = []
    private var dirBytes: [String: Int64] = [:]
    private let revealButton = CFButton(L("在浏览页中显示", "Reveal in Browse"), style: .secondary, size: .small, symbol: "folder")
    private let hint = makeLabel("", size: 11.5, color: .tertiaryLabelColor)

    init(engine: QueueEngine, remote: String, tool: OrganizerVC.ListTool) {
        self.tool = tool
        let (title, caption): (String, String)
        switch tool {
        case .large:
            title = L("大文件", "Large files")
            caption = L("当前范围里最大的 100 个文件。选中要处理的文件，再移到回收站；或者先在浏览页里看看。", "The 100 biggest files in this scope. Select the ones you no longer need and move them to the trash, or reveal them in Browse first.")
        case .junk:
            title = L("系统杂项", "Junk files")
            caption = L("Mac / Windows 自动生成的系统文件（.DS_Store、._ 文件、Thumbs.db、desktop.ini、.Spotlight-V100 等），对你没有用，删掉也不影响任何照片和视频。",
                        "System files made by macOS / Windows (.DS_Store, ._ files, Thumbs.db, desktop.ini, .Spotlight-V100…). They're useless to you; removing them never affects your photos or videos.")
        case .empty:
            title = L("空文件夹", "Empty folders")
            caption = L("这些文件夹（包括子文件夹）里一个文件都没有。从最里层开始移到回收站；如果文件夹里刚放了新东西，它会被跳过。",
                        "These folders hold no file at all (subfolders included). They go to the trash innermost first; a folder that has gained something since the scan is skipped.")
        }
        super.init(engine: engine, remote: remote, title: title, caption: caption)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        revealButton.onAction { [weak self] in
            guard let self, let it = self.selectedItems().first else { return }
            self.reveal(it)
        }
        hint.stringValue = tool == .large ? L("按住 ⌘ 或 ⇧ 可以多选", "Hold ⌘ or ⇧ to select several")
                                          : L("不选 = 全部处理；也可以只选一部分", "No selection = all of them; or select just some")
        toolbar.setViews([revealButton, hint, flexibleSpacer()], in: .leading)
        var cols: [(id: String, title: String, width: CGFloat, right: Bool)] = [("name", L("名称", "Name"), 280, false), ("folder", L("位置", "Folder"), 300, false)]
        if tool != .empty { cols.append(("size", L("大小", "Size"), 90, true)) }
        cols.append(("date", L("修改时间", "Modified"), 130, false))
        setTable(makeOrgTable(table, columns: cols))
        table.allowsMultipleSelection = true
        table.dataSource = self; table.delegate = self
        table.target = self; table.doubleAction = #selector(doubleClicked)
        primary.onAction { [weak self] in self?.run() }
        storeChanged()
    }

    override func storeChanged() {
        guard let a = store.analysis else { super.storeChanged(); return }
        let new: [OrgItem]
        switch tool {
        case .large: new = a.large
        case .junk: new = a.junk
        case .empty:
            // a folder a queued / running transfer writes into is only empty until that upload lands
            let busy = store.busyPaths(remote)
            new = a.empty.filter { it in !busy.contains { OrgPath.isAncestorOrSelf(it.path, of: $0) || OrgPath.isAncestorOrSelf($0, of: it.path) } }
                .sorted { $0.path < $1.path }
        }
        if new.map(\.path) != items.map(\.path) {
            items = new
            if tool == .junk, let all = store.current?.items {
                let dirs = items.filter(\.isDir).map(\.path)
                dirBytes = [:]
                for it in all where !it.isDir { if let d = dirs.first(where: { it.path.hasPrefix($0 + "/") }) { dirBytes[d, default: 0] += max(0, it.size) } }
            }
            table.reloadData()
        }
        super.storeChanged()
        revealButton.isEnabled = table.selectedRowIndexes.count == 1
        let target = targets()
        let n = tool == .empty ? OrgAnalysis.topmostEmpty(target).count : target.count
        primary.setTitle(tool == .large && table.selectedRowIndexes.isEmpty ? L("先选中文件", "Select files first")
                         : L("把 \(n) 项移到回收站", "Move \(n) to Trash"))
    }

    private func size(_ it: OrgItem) -> Int64 { it.isDir ? (dirBytes[it.path] ?? 0) : max(0, it.size) }
    /// For the self-test: the paths the list shows
    var shownPaths: [String] { items.map(\.path) }

    override func idleFooter() -> String {
        if scanStale { return staleFooter }
        let sel = table.selectedRowIndexes.count
        let total = items.reduce(Int64(0)) { $0 + size($1) }
        switch tool {
        case .empty: return L("\(items.count) 个空文件夹", "\(items.count) empty folders") + (sel > 0 ? L(" · 已选 \(sel)", " · \(sel) selected") : "")
        default:
            let s = selectedItems().reduce(Int64(0)) { $0 + size($1) }
            return L("\(items.count) 项 · \(Format.bytes(total))", "\(items.count) items · \(Format.bytes(total))")
                + (sel > 0 ? L(" · 已选 \(sel) 项（\(Format.bytes(s))）", " · \(sel) selected (\(Format.bytes(s)))") : "")
        }
    }
    override func canAct() -> Bool { !scanStale && !targets().isEmpty }

    private func selectedItems() -> [OrgItem] { table.selectedRowIndexes.compactMap { $0 < items.count ? items[$0] : nil } }

    /// What the button acts on: the selection; with nothing selected, everything (junk / empty folders only).
    /// Empty folders bring their empty subfolders along.
    private func targets() -> [OrgItem] {
        let sel = selectedItems()
        switch tool {
        case .large: return sel
        case .junk: return sel.isEmpty ? items : sel
        case .empty:
            guard !sel.isEmpty else { return items }
            let roots = sel.map(\.path)
            return items.filter { it in roots.contains { OrgPath.isAncestorOrSelf($0, of: it.path) } }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }
    func tableViewSelectionDidChange(_ notification: Notification) { storeChanged() }

    func tableView(_ tv: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let it = items[row]
        switch column?.identifier.rawValue {
        case "name":
            let sym = it.isDir ? "folder" : it.kind.symbol
            let indent = tool == .empty ? String(repeating: "   ", count: max(0, OrgPath.depth(it.path) - OrgPath.depth(store.scope) - 1)) : ""
            return orgCell(tv, "name", text: indent + it.name, symbol: sym, tint: it.isDir ? Theme.accent : .secondaryLabelColor, tip: it.path)
        case "folder": return orgCell(tv, "folder", text: orgFolderLabel(it.parent), color: .secondaryLabelColor, tip: it.path)
        case "size": return orgCell(tv, "size", text: Format.bytes(size(it)), color: .secondaryLabelColor, mono: true, right: true)
        default: return orgCell(tv, "date", text: orgDate(it.modTime), color: .secondaryLabelColor, mono: true)
        }
    }

    @objc private func doubleClicked() { if table.clickedRow >= 0, table.clickedRow < items.count { reveal(items[table.clickedRow]) } }

    private func run() {
        let t = targets()
        guard !t.isEmpty, !scanStale else { return }
        let bytes = t.reduce(Int64(0)) { $0 + size($1) }
        let what: String
        switch tool {
        case .large: what = L("大文件", "Large files")
        case .junk: what = L("系统杂项", "Junk files")
        case .empty: what = L("空文件夹", "Empty folders")
        }
        let shown = tool == .empty ? OrgAnalysis.topmostEmpty(t) : t
        guard confirm(title: L("把 \(shown.count) 项移到回收站？", "Move \(shown.count) item(s) to the trash?"),
                      items: shown.map { $0.path + ($0.isDir ? "/" : "") }, count: shown.count,
                      bytes: tool == .empty ? nil : bytes, trash: true, button: L("移到回收站", "Move to Trash")) else { return }
        let empty = tool == .empty
        // Large files are checked again right before they go (the scan can be days old)
        let check: OrganizerStore.TrashCheck = tool == .large ? .unchanged : .none
        Task {
            let r = await store.trash(t, remote: remote, what: what, emptyFolders: empty, check: check)
            table.deselectAll(nil)
            reportSkipped(r)
        }
    }
}

// MARK: - Sort by date

@MainActor
final class OrgSortByDateSheet: OrgSheet, NSTableViewDataSource, NSTableViewDelegate {
    private(set) var folder: String
    private let table = NSTableView()
    private let folderLabel = makeLabel("", size: 12.5, mono: true)
    private let formatPopup = NSPopUpButton()
    private let filesPopup = NSPopUpButton()
    private let spinner = NSProgressIndicator()
    private(set) var plan: [OrgAnalysis.DateMove] = []
    private var captured: [String: Date] = [:]
    private var capturedFor: String?
    private(set) var loading = false
    private var loadToken = 0
    private var loadError: String?

    static let formatKey = "cf.organize.dateFormat"
    static let allFilesKey = "cf.organize.dateAllFiles"

    init(engine: QueueEngine, remote: String, folder: String) {
        self.folder = folder
        super.init(engine: engine, remote: remote, title: L("按日期归类", "Sort by date"),
                   caption: L("只处理这个文件夹第一层里散放的文件，子文件夹不动。日期优先用照片里记录的拍摄时间（Google Drive 提供），没有的话用文件的修改时间。同名的不会覆盖，会跳过。同名的附属文件（XMP、XML、THM、LRV、SRT）跟着一起走。",
                              "Only the loose files directly in this folder move; subfolders stay as they are. The date is the photo's capture time when Google Drive knows it, otherwise the file's modification time. Nothing is overwritten (name clashes are skipped). Sidecars with the same name (XMP, XML, THM, LRV, SRT) travel along."))
    }
    required init?(coder: NSCoder) { fatalError() }

    var format: OrgAnalysis.DateFolderFormat {
        get { OrgAnalysis.DateFolderFormat(rawValue: Prefs.integer(forKey: Self.formatKey)) ?? .dots }
        set { Prefs.set(newValue.rawValue, forKey: Self.formatKey) }
    }
    var allFiles: Bool {
        get { Prefs.bool(forKey: Self.allFilesKey) }
        set { Prefs.set(newValue, forKey: Self.allFilesKey) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        folderLabel.lineBreakMode = .byTruncatingHead
        folderLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let choose = CFButton(L("换一个文件夹…", "Choose…"), style: .secondary, size: .small, symbol: "folder") { [weak self] in self?.chooseFolder() }
        for f in OrgAnalysis.DateFolderFormat.allCases { formatPopup.addItem(withTitle: f.example) }
        formatPopup.selectItem(at: format.rawValue)
        formatPopup.toolTip = L("日期文件夹的名字格式。「2026/12」会建年、月两层。", "How date folders are named. “2026/12” makes a year folder with month folders inside.")
        formatPopup.onAction { [weak self] in
            guard let self else { return }
            self.format = OrgAnalysis.DateFolderFormat(rawValue: self.formatPopup.indexOfSelectedItem) ?? .dots
            self.replan()
        }
        filesPopup.addItems(withTitles: [L("只有照片和视频", "Photos & videos only"), L("所有文件", "All files")])
        filesPopup.selectItem(at: allFiles ? 1 : 0)
        filesPopup.toolTip = L("「所有文件」也会把文档等其他文件按修改日期归类。", "“All files” also sorts documents and everything else by modification date.")
        filesPopup.onAction { [weak self] in
            guard let self else { return }
            self.allFiles = self.filesPopup.indexOfSelectedItem == 1
            self.replan()
        }
        spinner.style = .spinning; spinner.controlSize = .small; spinner.isDisplayedWhenStopped = false
        let row = hstack([osdLabel(L("文件夹", "FOLDER")), folderLabel, choose, NSView(), osdLabel(L("命名", "NAMES")), formatPopup,
                          osdLabel(L("文件", "FILES")), filesPopup, spinner, flexibleSpacer()], spacing: 8)
        let help = captionLabel(L("命名：日期文件夹叫什么，「2026/12」会建年、月两层。文件：只归类照片和视频，或者所有文件（按修改日期）。",
                                  "Names: how date folders are called (“2026/12” makes year and month folders). Files: photos & videos only, or every file (by modification date)."),
                                maxWidth: 760, color: .tertiaryLabelColor)
        toolbar.orientation = .vertical
        toolbar.alignment = .leading
        toolbar.spacing = 6
        toolbar.setViews([row, help], in: .top)
        row.widthAnchor.constraint(equalTo: toolbar.widthAnchor).isActive = true
        setTable(makeOrgTable(table, columns: [("name", L("文件", "File"), 250, false), ("date", L("日期", "Date"), 130, false),
                                               ("source", L("来源", "From"), 90, false), ("dest", L("放进", "Moves into"), 150, false),
                                               ("note", L("说明", "Note"), 200, false)]))
        table.dataSource = self; table.delegate = self
        primary.onAction { [weak self] in self?.run() }
        replan()
    }

    private func chooseFolder() {
        DriveFolderPicker.present(from: self, engine: engine, remote: remote, initialPath: folder) { [weak self] p in
            guard let self, let p else { return }
            self.folder = p
            self.replan()
        }
    }

    /// List the folder (and its subfolders, to spot clashes) and rebuild the preview
    override func scopeLine() -> String { remote + ":" + orgFolderLabel(folder) }

    func replan() {
        folderLabel.stringValue = orgFolderLabel(folder)
        scopeText.stringValue = scopeLine()
        loadToken += 1
        let token = loadToken
        loading = true
        loadError = nil
        spinner.startAnimation(nil)
        updateFooter()
        let f = folder, fmt = format, all = allFiles
        Task { [weak self] in
            guard let self else { return }
            let list = await self.store.listFolder(self.remote, f, depth: fmt == .yearMonth ? 3 : 2)
            if self.capturedFor != f { self.captured = await self.store.captureDates(self.remote, f); self.capturedFor = f }
            guard token == self.loadToken else { return }
            self.loading = false
            self.spinner.stopAnimation(nil)
            if let list {
                self.plan = OrgAnalysis.datePlan(list, folder: f, format: fmt, allFiles: all, existing: Set(list.map(\.path)), captured: self.captured)
            } else {
                self.plan = []
                self.loadError = L("读取文件夹失败", "Couldn't read the folder")
            }
            self.table.reloadData()
            self.storeChanged()
        }
    }

    private var ready: [OrgAnalysis.DateMove] { plan.filter { $0.conflict == nil } }

    override func storeChanged() {
        super.storeChanged()
        primary.setTitle(L("移动 \(ready.count) 个文件", "Move \(ready.count) files"))
    }
    override func idleFooter() -> String {
        if loading { return L("正在读取文件夹…", "Reading the folder…") }
        if let e = loadError { return e }
        if plan.isEmpty { return L("这个文件夹第一层没有可以归类的文件", "Nothing to sort directly in this folder") }
        let folders = Set(ready.map(\.folder)).count
        let clashes = plan.count - ready.count
        return L("\(ready.count) 个文件 → \(folders) 个日期文件夹", "\(ready.count) files → \(folders) date folders")
            + (clashes > 0 ? L(" · \(clashes) 个同名跳过", " · \(clashes) skipped (name clash)") : "")
    }
    override func canAct() -> Bool { !loading && !ready.isEmpty }

    func numberOfRows(in tableView: NSTableView) -> Int { plan.count }
    func tableView(_ tv: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let m = plan[row]
        switch column?.identifier.rawValue {
        case "name": return orgCell(tv, "name", text: m.item.name, color: m.conflict == nil ? .labelColor : .secondaryLabelColor,
                                    symbol: m.item.kind.symbol, tint: m.conflict == nil ? Theme.accent : .tertiaryLabelColor, tip: m.item.path)
        case "date": return orgCell(tv, "date", text: orgDate(m.date), color: .secondaryLabelColor, mono: true)
        case "source": return orgCell(tv, "source", text: m.source == .captured ? L("拍摄时间", "Captured") : L("修改时间", "Modified"), color: .secondaryLabelColor)
        case "dest": return orgCell(tv, "dest", text: m.folder + "/", color: m.conflict == nil ? Theme.accent : .tertiaryLabelColor, mono: true)
        default:
            if let c = m.conflict { return orgCell(tv, "note", text: c, color: .systemOrange, tip: c) }
            if let s = m.sidecarOf { return orgCell(tv, "note", text: L("跟着 \(s)", "travels with \(s)"), color: .tertiaryLabelColor) }
            return orgCell(tv, "note", text: "", color: .tertiaryLabelColor)
        }
    }

    private func run() {
        let moves = ready
        guard !moves.isEmpty else { return }
        let folders = Set(moves.map(\.folder)).sorted()
        guard confirm(title: L("把 \(moves.count) 个文件按日期放进 \(folders.count) 个文件夹？", "Move \(moves.count) files into \(folders.count) date folders?"),
                      items: folders.map { f in
                          let n = moves.filter { $0.folder == f }.count
                          return orgFolderLabel(OrgPath.join(folder, f)) + "/  (" + L("\(n) 个", "\(n)") + ")"
                      },
                      count: folders.count, bytes: moves.reduce(Int64(0)) { $0 + max(0, $1.item.size) }, trash: false,
                      button: L("移动", "Move")) else { return }
        Task {
            let r = await execute()
            reportSkipped(r)
        }
    }

    /// The move itself (also used by the self-test)
    @discardableResult
    func execute() async -> OrganizerStore.ActionResult {
        let r = await store.move(ready.map { ($0.item, $0.dest) }, remote: remote, what: L("按日期归类", "Sort by date"))
        replan()
        return r
    }
}

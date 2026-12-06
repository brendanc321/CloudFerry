import AppKit
import Combine

// Batch rename (v1.5): from Organize ("Choose a folder…") or Browse (multi-selection → "Rename N Items…").
// Find & replace, add before / after, numbering, insert date — the extension never changes. Live preview with
// conflict detection (RenamePlanner); renames run one by one with the existing renameEntry, swaps go through a
// temporary name. Nothing is deleted.

@MainActor
final class BatchRenameVC: OrgSheet, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    let spec: String
    private(set) var entries: [RemoteEntry]
    private let siblings: [String]
    private var include: [Bool]
    private(set) var options = RenameOptions()
    private(set) var rows: [RenamePlanner.Row] = []
    private let table = NSTableView()

    private let findField = NSTextField()
    private let replaceField = NSTextField()
    private let caseBox = NSButton(checkboxWithTitle: L("不区分大小写", "Ignore case"), target: nil, action: nil)
    private let prefixField = NSTextField()
    private let suffixField = NSTextField()
    private let numberPopup = NSPopUpButton()
    private let startField = NSTextField()
    private let padPopup = NSPopUpButton()
    private let sepField = NSTextField()
    private let baseField = NSTextField()
    private let datePopup = NSPopUpButton()
    private let dateFormatPopup = NSPopUpButton()

    static func present(from parent: NSViewController, engine: QueueEngine, spec: String, entries: [RemoteEntry], siblings: [String]) {
        let sorted = entries.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        parent.presentAsSheet(BatchRenameVC(engine: engine, spec: spec, entries: sorted, siblings: siblings))
    }

    init(engine: QueueEngine, spec: String, entries: [RemoteEntry], siblings: [String]) {
        self.spec = spec; self.entries = entries; self.siblings = siblings
        self.include = Array(repeating: true, count: entries.count)
        let remote = String(spec.split(separator: ",", maxSplits: 1).first ?? Substring(spec))
        super.init(engine: engine, remote: remote, title: L("批量重命名 \(entries.count) 项", "Rename \(entries.count) items"),
                   caption: L("右边实时显示新名字。扩展名不会变；有冲突的（重名、名字为空）会标出来，不会改。只改名字，不会删除任何东西。",
                              "The new names update live on the right. Extensions never change; anything with a clash (duplicate or empty name) is flagged and left as it is. Only names change — nothing is deleted."))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func scopeLine() -> String {
        let parent = entries.first.map { ($0.path as NSString).deletingLastPathComponent } ?? ""
        return remote + ":" + orgFolderLabel(parent)
    }

    override func loadView() {
        super.loadView()
        view.setFrameSize(NSSize(width: 900, height: 640))
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        func field(_ f: NSTextField, _ placeholder: String, _ w: CGFloat) {
            f.placeholderString = placeholder
            f.delegate = self
            f.translatesAutoresizingMaskIntoConstraints = false
            f.widthAnchor.constraint(equalToConstant: w).isActive = true
        }
        field(findField, L("查找", "Find"), 150)
        field(replaceField, L("替换成", "Replace with"), 150)
        field(prefixField, L("加在前面", "Add before"), 120)
        field(suffixField, L("加在后面", "Add after"), 120)
        field(startField, "1", 46); startField.stringValue = "1"
        field(sepField, "_", 30); sepField.stringValue = "_"
        field(baseField, L("新名字", "New name"), 120)
        caseBox.state = .on
        caseBox.onAction { [weak self] in self?.optionsChanged() }
        numberPopup.addItems(withTitles: [L("不编号", "No numbers"), L("编号加在后面", "Number after name"), L("编号加在前面", "Number before name"), L("名字换成 名字+编号", "Replace with name + number")])
        numberPopup.onAction { [weak self] in self?.optionsChanged() }
        padPopup.addItems(withTitles: ["1", "01", "001", "0001"])
        padPopup.selectItem(at: 2)
        padPopup.onAction { [weak self] in self?.optionsChanged() }
        datePopup.addItems(withTitles: [L("不加日期", "No date"), L("日期加在前面", "Date before name"), L("日期加在后面", "Date after name")])
        datePopup.onAction { [weak self] in self?.optionsChanged() }
        for f in OrgAnalysis.DateFolderFormat.allCases where f != .yearMonth { dateFormatPopup.addItem(withTitle: f.example) }
        dateFormatPopup.addItem(withTitle: "20261205")
        dateFormatPopup.onAction { [weak self] in self?.optionsChanged() }

        let line1 = hstack([osdLabel(L("查找替换", "REPLACE")), findField, symbolView("arrow.right", color: .tertiaryLabelColor, size: 11)!, replaceField, caseBox,
                            NSView(), osdLabel(L("前后缀", "ADD")), prefixField, suffixField, flexibleSpacer()], spacing: 8)
        let line2 = hstack([osdLabel(L("编号", "NUMBERS")), numberPopup, baseField, osdLabel(L("从", "START")), startField, osdLabel(L("位数", "DIGITS")), padPopup,
                            osdLabel(L("分隔", "SEP")), sepField, NSView(), osdLabel(L("日期", "DATE")), datePopup, dateFormatPopup, flexibleSpacer()], spacing: 8)
        let help = captionLabel(L("日期用每个文件的修改时间。编号按下面列表的顺序，只算勾选的项。", "Dates use each item's modification time. Numbers follow the list order below and count ticked items only."),
                                maxWidth: 700, color: .tertiaryLabelColor)
        toolbar.orientation = .vertical
        toolbar.alignment = .leading
        toolbar.setViews([line1, line2, help], in: .top)

        setTable(makeOrgTable(table, columns: [("inc", "", 30, false), ("old", L("现在的名字", "Current name"), 280, false),
                                               ("new", L("新名字", "New name"), 300, false), ("note", L("说明", "Note"), 160, false)]))
        table.dataSource = self; table.delegate = self
        primary.onAction { [weak self] in self?.run() }
        optionsChanged()
    }

    func controlTextDidChange(_ obj: Notification) { optionsChanged() }

    private func readOptions() -> RenameOptions {
        var o = RenameOptions()
        o.find = findField.stringValue
        o.replace = replaceField.stringValue
        o.ignoreCase = caseBox.state == .on
        o.prefix = prefixField.stringValue
        o.suffix = suffixField.stringValue
        o.numbering = RenameOptions.Numbering(rawValue: numberPopup.indexOfSelectedItem) ?? .none
        o.start = Int(startField.stringValue) ?? 1
        o.padding = padPopup.indexOfSelectedItem + 1
        o.separator = sepField.stringValue
        o.baseName = baseField.stringValue
        o.datePosition = RenameOptions.DatePosition(rawValue: datePopup.indexOfSelectedItem) ?? .none
        o.dateFormat = dateFormatPopup.indexOfSelectedItem == 2 ? .dots : (OrgAnalysis.DateFolderFormat(rawValue: dateFormatPopup.indexOfSelectedItem) ?? .dots)
        o.compactDate = dateFormatPopup.indexOfSelectedItem == 2
        return o
    }

    private func optionsChanged() {
        let numbering = RenameOptions.Numbering(rawValue: numberPopup.indexOfSelectedItem) ?? .none
        for v in [startField, sepField, padPopup] as [NSView] { v.isHidden = numbering == .none }
        baseField.isHidden = numbering != .replace
        dateFormatPopup.isHidden = datePopup.indexOfSelectedItem == 0
        setOptions(readOptions())
    }

    /// Set the options and rebuild the preview (the self-test drives it this way)
    func setOptions(_ o: RenameOptions) {
        options = o
        rows = RenamePlanner.plan(entries, include: include, siblings: siblings, options: o)
        table.reloadData()
        storeChanged()
    }

    private var ready: [RenamePlanner.Row] { rows.filter { $0.include && $0.changed && $0.conflict == nil } }

    override func storeChanged() {
        super.storeChanged()
        primary.setTitle(L("重命名 \(ready.count) 项", "Rename \(ready.count) items"))
    }
    override func idleFooter() -> String {
        let clashes = rows.filter { $0.include && $0.conflict != nil }.count
        let same = rows.filter { $0.include && !$0.changed }.count
        return L("\(ready.count) 项会改名", "\(ready.count) will be renamed") + (clashes > 0 ? L(" · \(clashes) 个有冲突", " · \(clashes) with a clash") : "")
            + (same > 0 ? L(" · \(same) 个不变", " · \(same) unchanged") : "")
    }
    override func canAct() -> Bool { !ready.isEmpty }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tv: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let r = rows[row]
        switch column?.identifier.rawValue {
        case "inc":
            let v = NSTableCellView()
            let b = NSButton(checkboxWithTitle: "", target: nil, action: nil)
            b.state = r.include ? .on : .off
            b.onAction { [weak self, weak b] in
                guard let self else { return }
                self.include[row] = b?.state == .on
                self.setOptions(self.options)
            }
            b.translatesAutoresizingMaskIntoConstraints = false
            v.addSubview(b)
            NSLayoutConstraint.activate([b.centerXAnchor.constraint(equalTo: v.centerXAnchor), b.centerYAnchor.constraint(equalTo: v.centerYAnchor)])
            return v
        case "old": return orgCell(tv, "old", text: r.entry.name, color: r.include ? .labelColor : .tertiaryLabelColor,
                                   symbol: r.entry.isDir ? "folder" : OrgKind.of(name: r.entry.name, mime: r.entry.mimeType).symbol, tint: .secondaryLabelColor)
        case "new":
            let color: NSColor = !r.include ? .tertiaryLabelColor : (r.conflict != nil ? .systemOrange : (r.changed ? Theme.accent : .secondaryLabelColor))
            return orgCell(tv, "new", text: r.newName, color: color)
        default:
            return orgCell(tv, "note", text: r.include ? (r.conflict ?? (r.changed ? "" : L("不变", "unchanged"))) : L("不改", "skipped"),
                           color: r.conflict != nil ? .systemOrange : .tertiaryLabelColor, tip: r.conflict)
        }
    }

    private func run() {
        let go = ready
        guard !go.isEmpty, confirm(title: L("重命名 \(go.count) 项？", "Rename \(go.count) items?"),
                                   items: go.map { "\($0.entry.name)  →  \($0.newName)" }, count: go.count, bytes: nil, trash: false,
                                   button: L("重命名", "Rename")) else { return }
        Task { await execute() }
    }

    /// Run the renames (also used by the self-test); afterwards the list shows the new names
    @discardableResult
    func execute() async -> OrganizerStore.ActionResult {
        let go = ready
        let res = await store.rename(RenamePlanner.steps(rows), spec: spec)
        // The renamed items take their new names; options reset so the preview shows "nothing to do".
        // (failed / not tried name the original paths, swaps included)
        let failed = Set(res.failed).union(res.notTried)
        for r in go where !failed.contains(r.entry.path) {
            guard let i = entries.firstIndex(where: { $0.path == r.entry.path }) else { continue }
            let e = entries[i]
            let parent = (e.path as NSString).deletingLastPathComponent
            entries[i] = RemoteEntry(name: r.newName, path: OrgPath.join(parent, r.newName), size: e.size, isDir: e.isDir, modTime: e.modTime,
                                     fileID: e.fileID, mimeType: e.mimeType)
        }
        for f in [findField, replaceField, prefixField, suffixField, baseField] { f.stringValue = "" }
        numberPopup.selectItem(at: 0); datePopup.selectItem(at: 0)
        optionsChanged()
        if !res.failed.isEmpty {
            footerLabel.stringValue = L("\(res.failed.count) 项没有改名，详情见运行日志", "\(res.failed.count) item(s) weren't renamed — see Logs")
        } else if !res.notTried.isEmpty {
            footerLabel.stringValue = L("已停止：\(res.notTried.count) 项没有改名", "Stopped: \(res.notTried.count) item(s) not renamed")
        }
        return res
    }
}

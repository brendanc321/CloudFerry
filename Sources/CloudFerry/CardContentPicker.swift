import AppKit

// MARK: - Contract K1: choose what to back up from one card
//
// CardContentPickerView scans a card in the background and lets the user pick by type, by shooting day or by
// folder. Sidecars (Sony M01.XML, THMBNL thumbnails, same-stem XML/XMP/THM/LRF/SRT) always travel with their
// media, multi-file recordings are one choice (P2 clip + audio tracks, GoPro chapters, Insta360 lenses, RED /
// Canon XF / XDCAM EX clip folders, CinemaDNG / ARRIRAW frame folders), card index files (MEDIAPRO.XML, AVF_INFO,
// CANONMSC...) are added whenever anything is chosen, and system junk is never shown. Everything stays selected
// until the user unticks something (wholeCard = true).

/// What to back up from one card. relativePaths are card-root-relative ("PRIVATE/M4ROOT/CLIP/C0001.MP4").
struct CardSelection: Equatable {
    var wholeCard: Bool            // true = everything on the card except junk
    var relativePaths: [String]    // when !wholeCard: every chosen file incl. its sidecars; empty when wholeCard
    var fileCount: Int
    var totalBytes: Int64
    var summary: String            // short localized label, e.g. "142 clips · 2 days · 318 GB"
    /// Extra (not part of K1): number of chosen items (clips, photos...) and their shooting days ("yyyy-MM-dd",
    /// camera clock when the clip XML has it, else file date), useful as the default date of a backup folder.
    var itemCount: Int = 0
    var days: [String] = []
    /// Extra: the same partial choice written compactly, for storing (state.json / history.json): a folder whose every
    /// file is chosen appears once as "FOLDER/" (trailing slash = every non-junk file inside it), other files as
    /// paths. Sorted like relativePaths; empty when wholeCard. restore(relativePaths:) accepts this form too.
    /// Not usable as an rclone file list (FilesFromRaw does not recurse into folders): run jobs with relativePaths.
    var compactPaths: [String] = []

    static let everything = CardSelection(wholeCard: true, relativePaths: [], fileCount: 0, totalBytes: 0,
                                          summary: L("整张卡", "Whole card"))

    /// True when nothing is chosen at all (the Back up button should be disabled).
    var isEmpty: Bool { !wholeCard && relativePaths.isEmpty }
}

// MARK: - Selection model (pure; also driven by the self-test)

@MainActor
final class CardPickerModel {
    let scan: CardScan
    private(set) var isOn: [Bool]
    private(set) var onCount: Int

    init(scan: CardScan) {
        self.scan = scan
        isOn = Array(repeating: true, count: scan.items.count)
        onCount = scan.items.count
    }

    var isEverything: Bool { onCount == scan.items.count }

    func count(in items: [Int]) -> Int {
        var n = 0
        for i in items where isOn[i] { n += 1 }
        return n
    }
    func set(_ items: [Int], on: Bool) {
        for i in items where isOn[i] != on { isOn[i] = on; onCount += on ? 1 : -1 }
    }
    func setAll(_ on: Bool) {
        isOn = Array(repeating: on, count: scan.items.count)
        onCount = on ? scan.items.count : 0
    }
    /// Re-applies an earlier choice: ticks exactly the items owning any of these card-relative paths. An entry
    /// ending in "/" means every file in that folder (CardSelection.compactPaths). Returns how many items matched.
    /// An empty list, or a list that matches nothing on this card (different card, files deleted), means the
    /// whole card: backing up too much is safer than silently backing up nothing.
    @discardableResult
    func restore(paths: [String]) -> Int {
        var want = Set<String>()
        var wantDirs = [Bool](repeating: false, count: scan.dirs.count)
        var anyDir = false
        for p in paths {
            if p.hasSuffix("/") {
                if let d = scan.dirIndex[String(p.dropLast())] { wantDirs[d] = true; anyDir = true }
            } else {
                want.insert(p)
            }
        }
        func wanted(_ f: Int) -> Bool {
            if want.contains(scan.files[f].path) { return true }
            guard anyDir else { return false }
            var d = scan.fileDir[f]
            while d >= 0 { if wantDirs[d] { return true }; d = scan.dirParent[d] }
            return false
        }
        setAll(false)
        for (i, it) in scan.items.enumerated() where it.files.contains(where: wanted) { isOn[i] = true; onCount += 1 }
        let matched = onCount
        if matched == 0 { setAll(true) }
        return matched
    }

    func selection() -> CardSelection {
        var kindCounts = [Int](repeating: 0, count: CardMediaKind.allCases.count)
        var days = Set<String>()
        for (i, it) in scan.items.enumerated() where isOn[i] {
            kindCounts[it.kind.rawValue] += 1
            days.insert(it.dayKey)
        }
        let dayList = days.sorted()
        if isEverything {
            let body = Self.describe(kindCounts, days: dayList.count, bytes: scan.totalBytes)
            return CardSelection(wholeCard: true, relativePaths: [], fileCount: scan.files.count, totalBytes: scan.totalBytes,
                                 summary: L("整张卡", "Whole card") + (body.isEmpty ? "" : " · " + body),
                                 itemCount: onCount, days: dayList)
        }
        guard onCount > 0 else {
            return CardSelection(wholeCard: false, relativePaths: [], fileCount: 0, totalBytes: 0,
                                 summary: L("未选择任何内容", "Nothing selected"))
        }
        var include = [Bool](repeating: false, count: scan.files.count)
        for (i, it) in scan.items.enumerated() where isOn[i] { for f in it.files { include[f] = true } }
        for f in scan.indexFiles { include[f] = true }
        // Folders whose every file is included collapse to "FOLDER/" in the compact form (outermost one wins).
        var inc = [Int](repeating: 0, count: scan.dirs.count)
        for f in scan.files.indices where include[f] {
            var d = scan.fileDir[f]
            while d >= 0 { inc[d] += 1; d = scan.dirParent[d] }
        }
        var top = [Int](repeating: -1, count: scan.dirs.count)   // root (0) never collapses: that would be wholeCard
        for d in scan.dirs.indices.dropFirst() {
            let p = scan.dirParent[d]
            top[d] = top[p] >= 0 ? top[p] : (inc[d] == scan.dirTotal[d] ? d : -1)
        }
        var emitted = [Bool](repeating: false, count: scan.dirs.count)
        var paths: [String] = []
        var compact: [String] = []
        paths.reserveCapacity(onCount * 2 + scan.indexFiles.count)
        var bytes: Int64 = 0
        for f in scan.fileOrder where include[f] {   // fileOrder is pre-sorted and every file has one owner: no dupes
            let path = scan.files[f].path
            paths.append(path)
            bytes += scan.files[f].size
            let t = top[scan.fileDir[f]]
            if t > 0 {
                if !emitted[t] { emitted[t] = true; compact.append(scan.dirs[t] + "/") }
            } else {
                compact.append(path)
            }
        }
        return CardSelection(wholeCard: false, relativePaths: paths, fileCount: paths.count, totalBytes: bytes,
                             summary: Self.describe(kindCounts, days: dayList.count, bytes: bytes),
                             itemCount: onCount, days: dayList, compactPaths: compact)
    }

    /// "142 clips, 380 photos · 2 days · 318 GB"
    static func describe(_ kc: [Int], days: Int, bytes: Int64) -> String {
        var what: [String] = []
        if kc[CardMediaKind.video.rawValue] > 0 { what.append(CardMediaKind.video.count(kc[CardMediaKind.video.rawValue])) }
        let photos = kc[CardMediaKind.raw.rawValue] + kc[CardMediaKind.photo.rawValue]
        if photos > 0 { what.append(CardMediaKind.photo.count(photos)) }
        if kc[CardMediaKind.audio.rawValue] > 0 { what.append(CardMediaKind.audio.count(kc[CardMediaKind.audio.rawValue])) }
        if what.isEmpty, kc[CardMediaKind.proxy.rawValue] > 0 { what.append(CardMediaKind.proxy.count(kc[CardMediaKind.proxy.rawValue])) }
        if what.isEmpty, kc[CardMediaKind.other.rawValue] > 0 { what.append(CardMediaKind.other.count(kc[CardMediaKind.other.rawValue])) }
        var parts: [String] = []
        if !what.isEmpty { parts.append(what.joined(separator: L("、", ", "))) }
        if days > 0 { parts.append((days == 1 ? L("1 天", "1 day") : L("\(days) 天", "\(days) days"))) }
        if bytes > 0 { parts.append(CardPickerFormat.bytes(bytes)) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Outline nodes

final class CardPickerNode: NSObject {
    enum Kind { case kind(CardMediaKind), day(String), folder, item(Int) }
    let kind: Kind
    let title: String
    var detail = ""                 // extensions / time span (groups)
    var children: [CardPickerNode] = []
    var items: [Int] = []           // every item in this subtree (after filtering)
    var bytes: Int64 = 0
    var isItem: Bool { if case .item = kind { return true }; return false }

    init(_ kind: Kind, title: String) { self.kind = kind; self.title = title }
}

extension CardScan {
    /// Builds the outline for one mode. O(items), no sorting (orders are pre-computed during the scan).
    @MainActor func nodes(mode: CardContentPickerView.Mode, filter: String) -> [CardPickerNode] {
        let q = filter.trimmingCharacters(in: .whitespaces)
        func matches(_ i: Int) -> Bool {
            q.isEmpty || items[i].primaryPath.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                || items[i].name.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        func leaf(_ i: Int) -> CardPickerNode {
            let n = CardPickerNode(.item(i), title: items[i].name)
            n.items = [i]; n.bytes = items[i].bytes
            return n
        }
        func finish(_ g: CardPickerNode) {
            g.items = g.children.flatMap(\.items)
            g.bytes = g.children.reduce(0) { $0 + $1.bytes }
        }
        switch mode {
        case .type:
            var buckets = [[Int]](repeating: [], count: CardMediaKind.allCases.count)
            for i in itemsByPath where matches(i) { buckets[items[i].kind.rawValue].append(i) }
            return CardMediaKind.allCases.compactMap { k in
                let list = buckets[k.rawValue]
                guard !list.isEmpty else { return nil }
                let g = CardPickerNode(.kind(k), title: k.title)
                g.children = list.map(leaf)
                finish(g)
                var exts: [String] = []
                for i in list where !exts.contains(items[i].ext) { exts.append(items[i].ext); if exts.count > 4 { break } }
                g.detail = exts.prefix(4).joined(separator: " ") + (exts.count > 4 ? " …" : "")
                return g
            }
        case .day:
            var order: [String] = []
            var buckets: [String: [Int]] = [:]
            for i in itemsByDate where matches(i) {
                let k = items[i].dayKey
                if buckets[k] == nil { order.append(k) }
                buckets[k, default: []].append(i)
            }
            // Within a day: clips first, then photos, audio, other files, proxies last (each in shooting order),
            // so a clip and its proxy don't alternate row by row.
            let rank: [CardMediaKind: Int] = [.video: 0, .raw: 1, .photo: 2, .audio: 3, .other: 4, .proxy: 5]
            return order.sorted().map { key in
                let list = buckets[key] ?? []
                var byRank = [[Int]](repeating: [], count: 6)
                for i in list { byRank[rank[items[i].kind] ?? 4].append(i) }
                let g = CardPickerNode(.day(key), title: CardPickerFormat.day(key))
                g.children = byRank.joined().map(leaf)
                finish(g)
                if let a = list.first, let b = list.last {   // list is in shooting order
                    let t0 = CardPickerFormat.time(items[a].date), t1 = CardPickerFormat.time(items[b].date)
                    g.detail = t0 == t1 ? t0 : "\(t0) – \(t1)"
                }
                return g
            }
        case .folder:
            final class Dir { var name: String; var sub: [String: Dir] = [:]; var items: [Int] = []; init(_ n: String) { name = n } }
            let top = Dir("")
            for i in itemsByPath where matches(i) {
                var d = top
                if !items[i].folder.isEmpty {
                    for c in items[i].folder.split(separator: "/") {
                        let k = String(c)
                        if let e = d.sub[k] { d = e } else { let e = Dir(k); d.sub[k] = e; d = e }
                    }
                }
                d.items.append(i)
            }
            func convert(_ d: Dir) -> CardPickerNode {
                let subs = d.sub.values.sorted { CardClassifier.naturalKey($0.name).lexicographicallyPrecedes(CardClassifier.naturalKey($1.name)) }
                let folders = subs.map(convert)
                // A folder that only holds one folder reads as one row: "PRIVATE › M4ROOT"
                if folders.count == 1, d.items.isEmpty, let only = folders.first, case .folder = only.kind {
                    let n = CardPickerNode(.folder, title: d.name + "  ›  " + only.title)
                    n.children = only.children; n.items = only.items; n.bytes = only.bytes
                    return n
                }
                let n = CardPickerNode(.folder, title: d.name)
                n.children = folders + d.items.map(leaf)
                finish(n)
                return n
            }
            let subs = top.sub.values.sorted { CardClassifier.naturalKey($0.name).lexicographicallyPrecedes(CardClassifier.naturalKey($1.name)) }
            return subs.map(convert) + top.items.map(leaf)
        }
    }
}

// MARK: - The picker view

@MainActor
final class CardContentPickerView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    enum Mode: Int, CaseIterable {
        case type, day, folder
        var title: String {
            switch self {
            case .type: return L("按类型", "By type")
            case .day: return L("按拍摄日", "By shooting day")
            case .folder: return L("按文件夹", "By folder")
            }
        }
    }

    let root: URL
    var onChange: ((CardSelection) -> Void)?
    /// Extra: called when a scan starts or ends (true = scanning).
    var onScanStateChange: ((Bool) -> Void)?
    private(set) var selection: CardSelection = .everything
    var isScanning: Bool { scanning }
    /// Extra: the finished scan (nil while scanning / after a failure).
    private(set) var scan: CardScan?
    private(set) var mode: Mode
    private(set) var filterText = ""
    private(set) var model: CardPickerModel?
    private(set) var roots: [CardPickerNode] = []
    private(set) var lastError: String?

    private var scanning = false
    private let handle = ScanHandle()
    /// A choice to re-apply when the scan finishes (set by restore(...) before the scan is done, or by rescan()).
    private enum PendingRestore { case paths([String]), nothing }
    private var pendingRestore: PendingRestore?
    /// Items in the current outline (after the filter): what Select all / none act on while filtering.
    private var shownItems: [Int] = []

    // UI
    private let modeSeg = NSSegmentedControl()
    private let filterField = NSSearchField()
    private let box = ThemedBox()
    let outline = CardPickerOutlineView()
    private let scroll = NSScrollView()
    private let status = NSStackView()
    private let statePill = Pill(L("整张卡", "Whole card"), tint: Theme.accent)
    private let summaryLabel = makeLabel("")
    private let noteLabel = makeLabel("", color: .secondaryLabelColor)
    private let allBtn = CFButton(L("全选", "Select all"), style: .secondary, size: .small)
    private let noneBtn = CFButton(L("全不选", "Select none"), style: .secondary, size: .small)
    private var buttonsSayShown = false
    // scanning overlay
    private let scanCount = makeLabel("")
    private let scanBar = GradientProgressBar()

    init(root: URL) {
        self.root = root
        self.mode = Mode(rawValue: Prefs.integer(forKey: "cf.pickerMode")) ?? .type
        super.init(frame: NSRect(x: 0, y: 0, width: 680, height: 460))
        translatesAutoresizingMaskIntoConstraints = false
        buildUI()
        startScan()
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { handle.cancel() }

    /// Stops the scan; the whole card stays selected.
    func cancelScan() {
        guard scanning else { return }
        handle.cancel()
    }

    /// Extra: scan the card again (e.g. after "Stop" or an error). A partial choice made before is re-applied
    /// once the new scan finishes; until then the selection is the whole card, as during any scan.
    func rescan() {
        guard !scanning else { return }
        if let model, !model.isEverything, pendingRestore == nil {
            pendingRestore = model.onCount == 0 ? .nothing : .paths(model.selection().compactPaths)
        }
        startScan()
        onChange?(selection)
    }

    /// Extra: re-applies an earlier choice (now, or as soon as the scan finishes). Ticks the items owning these
    /// card-relative paths; "FOLDER/" entries (CardSelection.compactPaths) mean everything in that folder. An empty
    /// list means the whole card, and so does a list that matches nothing on this card.
    func restore(relativePaths: [String]) {
        if let model { model.restore(paths: relativePaths); refreshRows(); publish() }
        else { pendingRestore = .paths(relativePaths) }
    }

    /// Extra: re-applies an earlier CardSelection, honouring wholeCard (prefer this over restore(relativePaths:)).
    func restore(_ s: CardSelection) {
        if s.wholeCard { restore(relativePaths: []); return }
        if s.isEmpty {
            if let model { model.setAll(false); refreshRows(); publish() } else { pendingRestore = .nothing }
            return
        }
        restore(relativePaths: s.compactPaths.isEmpty ? s.relativePaths : s.compactPaths)
    }

    /// Ticks everything, or, while a filter is active, everything the filter shows (hidden items keep their state).
    func selectAll() { setShown(true) }
    /// Unticks everything, or, while a filter is active, everything the filter shows (hidden items keep their state).
    func selectNone() { setShown(false) }

    private var isFiltering: Bool { !filterText.trimmingCharacters(in: .whitespaces).isEmpty }

    private func setShown(_ on: Bool) {
        guard let model else { return }
        if isFiltering { model.set(shownItems, on: on) } else { model.setAll(on) }
        refreshRows()
        publish()
    }

    func setMode(_ m: Mode) {
        mode = m
        Prefs.set(m.rawValue, forKey: "cf.pickerMode")
        if modeSeg.selectedSegment != m.rawValue { modeSeg.selectedSegment = m.rawValue }
        rebuild()
    }

    func setFilter(_ s: String) {
        filterText = s
        if filterField.stringValue != s { filterField.stringValue = s }
        rebuild()
    }

    /// Tick or untick a node (a whole group when it's a group). Partly ticked groups become fully ticked.
    func toggle(_ node: CardPickerNode) {
        guard let model else { return }
        let on = model.count(in: node.items) < node.items.count
        model.set(node.items, on: on)
        refreshRows()
        publish()
    }

    func checkState(_ node: CardPickerNode) -> CardPickerCheckbox.Mark {
        guard let model else { return .on }
        let n = model.count(in: node.items)
        return n == 0 ? .off : (n == node.items.count ? .on : .mixed)
    }

    // MARK: scan

    private func startScan() {
        scanning = true
        lastError = nil
        scan = nil; model = nil; roots = []
        outline.reloadData()
        selection = .everything
        let scanner = CardContentScanner()
        handle.set(scanner)
        showScanning()
        updateFooter()
        onScanStateChange?(true)
        scanner.start(root: root, progress: { [weak self] p in
            MainActor.assumeIsolated { self?.scanProgress(p) }
        }, completion: { [weak self] outcome in
            MainActor.assumeIsolated { self?.scanFinished(outcome) }
        })
    }

    private func scanProgress(_ p: CardContentScanner.Progress) {
        guard scanning else { return }
        scanCount.stringValue = L("已找到 \(CardPickerFormat.int(p.files)) 个文件 · \(CardPickerFormat.bytes(p.bytes))",
                                  "\(CardPickerFormat.int(p.files)) files · \(CardPickerFormat.bytes(p.bytes)) found")
        if let f = p.fraction { scanBar.isHidden = false; scanBar.setIndeterminate(false); scanBar.progress = f }
    }

    private func scanFinished(_ outcome: CardContentScanner.Outcome) {
        scanning = false
        handle.set(nil)
        switch outcome {
        case .done(let s):
            scan = s
            model = CardPickerModel(scan: s)
            switch pendingRestore {
            case .paths(let p): model?.restore(paths: p)
            case .nothing: model?.setAll(false)
            case nil: break
            }
            pendingRestore = nil
            rebuild()
            if !Self.reduceMotion { fadeIn(box, duration: 0.2) }
        case .cancelled:
            showMessage(symbol: "stop.circle", title: L("已停止读取", "Scan stopped"),
                        text: L("将备份整张卡。想挑选内容，可以重新读取。", "The whole card will be backed up. To choose, scan again."),
                        button: L("重新读取", "Scan again"))
        case .failed(let msg):
            lastError = msg
            showMessage(symbol: "exclamationmark.triangle", title: L("读不了这张卡", "Couldn't read this card"),
                        text: msg, button: L("重试", "Try again"))
        }
        modeSeg.isEnabled = model != nil
        filterField.isEnabled = model != nil
        publish()
        onScanStateChange?(false)
    }

    // MARK: outline

    private func rebuild() {
        guard let scan else { return }
        roots = scan.nodes(mode: mode, filter: filterText)
        shownItems = roots.flatMap(\.items)
        outline.reloadData()
        if !filterText.isEmpty {
            outline.expandItem(nil, expandChildren: true)
        } else if mode == .folder {
            for r in roots where !r.children.isEmpty { outline.expandItem(r) }
        } else if roots.count == 1 {
            outline.expandItem(roots[0])
        }
        outline.scrollRowToVisible(0)
        if roots.isEmpty {
            if filterText.isEmpty {
                showMessage(symbol: "sdcard", title: L("这张卡上没有文件", "Nothing on this card"),
                            text: L("只找到系统文件，没有可以挑选的内容。", "Only system files were found — nothing to choose from."), button: nil)
            } else {
                showMessage(symbol: "magnifyingglass", title: L("没有匹配的文件", "No matching files"),
                            text: L("没有文件名包含「\(filterText)」。", "No file names contain “\(filterText)”."), button: nil)
            }
        } else {
            hideStatus()
        }
        updateFooter()
    }

    /// Re-configures only the rows that currently exist (the outline is virtualized; nothing else is built).
    private func refreshRows() {
        outline.enumerateAvailableRowViews { rv, row in
            guard let cell = rv.view(atColumn: 0) as? CardPickerCell, let node = outline.item(atRow: row) as? CardPickerNode else { return }
            configure(cell, node)
        }
    }

    func outlineView(_ ov: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? CardPickerNode)?.children.count ?? roots.count
    }
    func outlineView(_ ov: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? CardPickerNode)?.children[index] ?? roots[index]
    }
    func outlineView(_ ov: NSOutlineView, isItemExpandable item: Any) -> Bool {
        !((item as? CardPickerNode)?.children.isEmpty ?? true)
    }
    func outlineView(_ ov: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        (item as? CardPickerNode)?.isItem == true ? 26 : 32
    }
    func outlineView(_ ov: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { CardPickerRowView() }
    func outlineView(_ ov: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? CardPickerNode else { return nil }
        let cell = (ov.makeView(withIdentifier: CardPickerCell.reuseID, owner: nil) as? CardPickerCell) ?? CardPickerCell()
        configure(cell, node)
        return cell
    }

    private func configure(_ cell: CardPickerCell, _ node: CardPickerNode) {
        guard let scan else { return }
        let mark = checkState(node)
        cell.check.mark = mark
        cell.onToggle = { [weak self, weak node] in if let self, let node { self.toggle(node) } }
        switch node.kind {
        case .item(let i):
            let it = scan.items[i]
            cell.setStyle(group: false)
            cell.icon.image = NSImage(systemSymbolName: it.kind.symbol, accessibilityDescription: nil)
            cell.title.stringValue = it.name
            var badge: [String] = []
            if it.parts > 1 {
                let n = CardPickerFormat.int(it.parts)
                badge.append(CardClassifier.frameExts.contains(it.ext) ? L("\(n) 帧", "\(n) frames") : L("\(n) 段", "\(n) parts"))
            }
            if !it.sidecarExts.isEmpty { badge.append("+ " + it.sidecarExts.joined(separator: " ")) }
            cell.badge.stringValue = badge.joined(separator: "  ")
            cell.meta.stringValue = mode == .day ? CardPickerFormat.time(it.date, seconds: true) : CardPickerFormat.dayTime(it.date)
            cell.size.stringValue = CardPickerFormat.bytes(it.bytes)
            var tip = it.primaryPath
            let others = it.files.dropFirst()
            if !others.isEmpty {
                let shown = others.prefix(12).map { scan.files[$0].path }
                tip += "\n" + L("一起备份：", "Comes along: ") + shown.joined(separator: ", ")
                if others.count > 12 { let rest = CardPickerFormat.int(others.count - 12); tip += L(" 等，另有 \(rest) 个文件", " and \(rest) more") }
            }
            cell.toolTip = tip
        case .kind(let k):
            cell.setStyle(group: true)
            cell.icon.image = NSImage(systemSymbolName: k.symbol, accessibilityDescription: nil)
            cell.title.stringValue = node.title
            cell.badge.stringValue = node.detail
            cell.meta.stringValue = groupCount(node, mark: mark, noun: { k.count($0) })
            cell.size.stringValue = CardPickerFormat.bytes(node.bytes)
            cell.toolTip = nil
        case .day:
            cell.setStyle(group: true)
            cell.icon.image = NSImage(systemSymbolName: "calendar", accessibilityDescription: nil)
            cell.title.stringValue = node.title
            cell.badge.stringValue = node.detail
            cell.meta.stringValue = groupCount(node, mark: mark, noun: nil)
            cell.size.stringValue = CardPickerFormat.bytes(node.bytes)
            cell.toolTip = nil
        case .folder:
            cell.setStyle(group: true, weight: .medium)
            cell.icon.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            cell.title.stringValue = node.title
            cell.badge.stringValue = ""
            cell.meta.stringValue = groupCount(node, mark: mark, noun: nil)
            cell.size.stringValue = CardPickerFormat.bytes(node.bytes)
            cell.toolTip = nil
        }
        cell.check.setAccessibilityLabel(cell.title.stringValue)
    }

    /// "40 clips" or, when partly ticked, "12 of 40 clips".
    private func groupCount(_ node: CardPickerNode, mark: CardPickerCheckbox.Mark, noun: ((Int) -> String)?) -> String {
        let total = node.items.count
        let label: String
        if let noun { label = noun(total) } else { label = mixedNoun(node.items) }
        guard mark == .mixed, let model else { return label }
        let n = model.count(in: node.items)
        return L("已选 \(CardPickerFormat.int(n)) / ", "\(CardPickerFormat.int(n)) of ") + label
    }

    /// Count label for a mixed group (day / folder): one noun when all items are one kind, else "items".
    private func mixedNoun(_ items: [Int]) -> String {
        guard let scan, let first = items.first else { return "" }
        let k = scan.items[first].kind
        if items.allSatisfy({ scan.items[$0].kind == k || (k == .raw && scan.items[$0].kind == .photo) || (k == .photo && scan.items[$0].kind == .raw) }) {
            return k.count(items.count)
        }
        let n = items.count
        return (n == 1 ? L("1 项", "1 item") : L("\(CardPickerFormat.int(n)) 项", "\(CardPickerFormat.int(n)) items"))
    }

    private func toggleSelectedRows() {
        let nodes = outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? CardPickerNode }
        guard let model, !nodes.isEmpty else { return }
        let all = nodes.flatMap(\.items)
        let on = model.count(in: all) < all.count
        model.set(all, on: on)
        refreshRows()
        publish()
    }

    // MARK: footer / state

    private func publish() {
        if let model { selection = model.selection() } else { selection = .everything }
        updateFooter()
        onChange?(selection)
    }

    private func updateFooter() {
        if let model, isFiltering {
            let on = model.count(in: shownItems)
            allBtn.isEnabled = on < shownItems.count
            noneBtn.isEnabled = on > 0
        } else {
            allBtn.isEnabled = !(model?.isEverything ?? true)
            noneBtn.isEnabled = (model?.onCount ?? 0) > 0
        }
        let filtering = model != nil && isFiltering
        if filtering != buttonsSayShown {
            buttonsSayShown = filtering
            allBtn.setTitle(filtering ? L("全选结果", "Select shown") : L("全选", "Select all"))
            noneBtn.setTitle(filtering ? L("全不选结果", "Deselect shown") : L("全不选", "Select none"))
            allBtn.toolTip = filtering ? L("只勾选筛选出来的内容，其他保持不变", "Ticks only what the filter shows; everything else stays as it is") : nil
            noneBtn.toolTip = filtering ? L("只取消筛选出来的内容，其他保持不变", "Unticks only what the filter shows; everything else stays as it is") : nil
        }
        if scanning {
            statePill.tint = Theme.accent
            statePill.setText(L("整张卡", "Whole card"))
            summaryLabel.stringValue = L("正在读取卡里的内容…", "Reading what's on the card…")
        } else if selection.wholeCard {
            statePill.tint = Theme.accent
            statePill.setText(L("整张卡", "Whole card"))
            let body = model.map { CardPickerModel.describe(kindCounts($0), days: selection.days.count, bytes: selection.totalBytes) } ?? ""
            summaryLabel.stringValue = body.isEmpty ? L("卡上的全部内容", "Everything on the card") : body
        } else if selection.isEmpty {
            statePill.tint = .secondaryLabelColor
            statePill.setText(L("未选择", "None"))
            summaryLabel.stringValue = L("勾选要备份的内容", "Tick what you want to back up")
        } else {
            statePill.tint = Theme.warning
            statePill.setText(L("部分", "Partial"))
            summaryLabel.stringValue = selection.summary
        }
        var tip = L("附属文件（片段 XML、缩略图、XMP 等）跟着各自的素材走；卡的索引文件（如 MEDIAPRO.XML）只要选了内容就会一起备份，剪辑软件才能按卡的结构读取。",
                    "Sidecars (clip XML, thumbnails, XMP…) travel with their media, and the card's index files (MEDIAPRO.XML etc.) are included whenever anything is chosen, so editing apps can still read the card.")
        if let scan {
            let n = scan.files.count, j = scan.junkCount, x = scan.indexFiles.count
            let total = CardPickerFormat.bytes(scan.totalBytes)
            tip += "\n\n" + (n == 1 ? L("共 1 个文件，\(total)", "1 file, \(total) in total")
                                    : L("共 \(CardPickerFormat.int(n)) 个文件，\(total)", "\(CardPickerFormat.int(n)) files, \(total) in total"))
            if j > 0 { tip += (j == 1 ? L("；已跳过 1 个系统垃圾文件", "; 1 system junk item skipped") : L("；已跳过 \(j) 个系统垃圾文件", "; \(j) system junk items skipped")) }
            if x > 0 { tip += (x == 1 ? L("；1 个卡索引文件", "; 1 card index file") : L("；\(x) 个卡索引文件", "; \(x) card index files")) }
        }
        if let scan, !scan.unreadable.isEmpty {
            let n = scan.unreadable.count
            noteLabel.textColor = Theme.warning
            noteLabel.stringValue = (n == 1 ? L("有 1 个文件夹读不了，建议备份整张卡。", "1 folder can't be read — back up the whole card to be safe.") : L("有 \(n) 个文件夹读不了，建议备份整张卡。", "\(n) folders can't be read — back up the whole card to be safe."))
            let list = scan.unreadable.prefix(8).map { $0.isEmpty ? "/" : $0 }.joined(separator: "\n")
            noteLabel.toolTip = L("这些文件夹读不了，里面的文件没法挑选；备份整张卡时 rclone 会再试一次：",
                                  "These folders couldn't be read, so nothing inside them can be chosen. Backing up the whole card lets rclone try them again:")
                + "\n" + list + (n > 8 ? "\n…" : "") + "\n\n" + tip
        } else {
            noteLabel.textColor = .secondaryLabelColor
            noteLabel.stringValue = L("附属文件和卡的索引文件会自动一起备份。", "Sidecars and card index files always come along.")
            noteLabel.toolTip = tip
        }
    }

    private func kindCounts(_ m: CardPickerModel) -> [Int] {
        var kc = [Int](repeating: 0, count: CardMediaKind.allCases.count)
        for (i, it) in m.scan.items.enumerated() where m.isOn[i] { kc[it.kind.rawValue] += 1 }
        return kc
    }

    // MARK: status overlay (scanning / stopped / error / empty)

    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private static let listFill = NSColor(name: NSColor.Name("cfPickerList")) { ap in
        ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.045)   // = Theme.card
            : NSColor(white: 0, alpha: 0.025)
    }

    private func showScanning() {
        let title = osdLabel(L("正在读取卡", "Scanning card"), color: Theme.accent, size: 10.5)
        scanCount.font = Typo.number(15, .semibold)
        scanCount.stringValue = L("正在打开…", "Opening…")
        scanBar.segmented = true
        scanBar.barHeight = 6
        scanBar.progress = 0
        scanBar.isHidden = Self.reduceMotion   // no moving bar under Reduce Motion; a real percentage still shows (scanProgress)
        let note = captionLabel(L("读完之前默认备份整张卡。", "Until it's done, the whole card stays selected."), maxWidth: 320,
                                color: .tertiaryLabelColor)
        note.alignment = .center
        let stop = CFButton(L("停止", "Stop"), style: .secondary, size: .small) { [weak self] in self?.cancelScan() }
        setStatus([title, scanCount, scanBar, note, stop])
        status.setCustomSpacing(12, after: scanCount)
        status.setCustomSpacing(12, after: scanBar)
        status.setCustomSpacing(14, after: note)
        if !Self.reduceMotion {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.scanning, self.scanBar.progress == 0 else { return }
                self.scanBar.layoutSubtreeIfNeeded()
                self.scanBar.setIndeterminate(true)
            }
        }
        modeSeg.isEnabled = false
        filterField.isEnabled = false
    }

    private func showMessage(symbol: String, title: String, text: String, button: String?) {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 26, weight: .light)
        icon.contentTintColor = .tertiaryLabelColor
        let t = makeLabel(title, size: 14, weight: .semibold, color: .secondaryLabelColor)
        let s = captionLabel(text, maxWidth: 340, color: .tertiaryLabelColor)
        s.alignment = .center
        var views: [NSView] = [icon, t, s]
        if let button { views.append(CFButton(button, style: .secondary, size: .small) { [weak self] in self?.rescan() }) }
        setStatus(views)
        if button != nil, let last = views.dropLast().last { status.setCustomSpacing(14, after: last) }
        scanBar.setIndeterminate(false)
    }

    private func setStatus(_ views: [NSView]) {
        status.arrangedSubviews.forEach { $0.removeFromSuperview() }
        views.forEach { status.addArrangedSubview($0) }
        status.isHidden = false
        scroll.isHidden = true
    }
    private func hideStatus() {
        status.isHidden = true
        scroll.isHidden = false
        scanBar.setIndeterminate(false)
    }

    // MARK: layout

    private func buildUI() {
        // toolbar: mode + filter
        modeSeg.segmentCount = Mode.allCases.count
        for m in Mode.allCases { modeSeg.setLabel(m.title, forSegment: m.rawValue) }
        modeSeg.trackingMode = .selectOne
        modeSeg.selectedSegment = mode.rawValue
        modeSeg.segmentStyle = .rounded
        modeSeg.selectedSegmentBezelColor = Theme.accent.withAlphaComponent(0.85)
        modeSeg.onAction { [weak self] in
            guard let self, let m = Mode(rawValue: self.modeSeg.selectedSegment) else { return }
            self.setMode(m)
        }
        filterField.placeholderString = L("筛选文件名", "Filter by name")
        (filterField.cell as? NSSearchFieldCell)?.sendsWholeSearchString = false
        filterField.sendsSearchStringImmediately = false
        filterField.onAction { [weak self] in
            guard let self else { return }
            self.setFilter(self.filterField.stringValue)
        }
        filterField.translatesAutoresizingMaskIntoConstraints = false
        filterField.widthAnchor.constraint(equalToConstant: 190).isActive = true
        let toolbar = hstack([modeSeg, flexibleSpacer(), filterField], spacing: 12)

        // list
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        col.resizingMask = .autoresizingMask
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.style = .plain
        outline.backgroundColor = .clear
        outline.intercellSpacing = NSSize(width: 0, height: 0)
        outline.indentationPerLevel = 16
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.usesAlternatingRowBackgroundColors = false
        outline.allowsMultipleSelection = true
        outline.focusRingType = .none
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(doubleClicked)
        outline.onSpace = { [weak self] in self?.toggleSelectedRows() }
        outline.setAccessibilityLabel(L("卡上的内容", "Card contents"))
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)

        // Theme.card is pure white in light mode, like a sheet's background: the list gets a faint tint and a
        // hairline edge so it still reads as a container wherever it is embedded.
        box.fillColor = Self.listFill
        box.chamfer = 10
        box.boxRadius = Theme.Radius.card
        box.translatesAutoresizingMaskIntoConstraints = false
        status.orientation = .vertical
        status.alignment = .centerX
        status.spacing = 8
        let edge = CardPickerListEdge()
        for v in [scroll, status, edge] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; box.addSubview(v) }
        NSLayoutConstraint.activate([
            edge.topAnchor.constraint(equalTo: box.topAnchor), edge.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            edge.leadingAnchor.constraint(equalTo: box.leadingAnchor), edge.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: box.topAnchor, constant: 2),
            scroll.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -2),
            scroll.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -6),
            status.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            status.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            status.leadingAnchor.constraint(greaterThanOrEqualTo: box.leadingAnchor, constant: 20),
            status.topAnchor.constraint(greaterThanOrEqualTo: box.topAnchor, constant: 16),
        ])

        // footer: state + summary on the left, Select all / none on the right
        summaryLabel.font = Typo.number(13, .medium)
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        noteLabel.font = Typo.caption
        noteLabel.lineBreakMode = .byTruncatingTail
        noteLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        allBtn.onAction { [weak self] in self?.selectAll() }
        noneBtn.onAction { [weak self] in self?.selectNone() }
        let line1 = hstack([statePill, summaryLabel], spacing: 8, alignment: .centerY)
        let text = vstack([line1, noteLabel], spacing: 4)
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footer = hstack([text, flexibleSpacer(), allBtn, noneBtn], spacing: 8, alignment: .centerY)
        footer.setCustomSpacing(16, after: text)

        for v in [toolbar, box, footer] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: trailingAnchor),
            box.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 10),
            box.leadingAnchor.constraint(equalTo: leadingAnchor),
            box.trailingAnchor.constraint(equalTo: trailingAnchor),
            footer.topAnchor.constraint(equalTo: box.bottomAnchor, constant: 12),
            footer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            footer.trailingAnchor.constraint(equalTo: trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor),
            box.heightAnchor.constraint(greaterThanOrEqualToConstant: 200),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 520),
        ])
        scanBar.translatesAutoresizingMaskIntoConstraints = false
        scanBar.widthAnchor.constraint(equalToConstant: 240).isActive = true
        modeSeg.isEnabled = false
        filterField.isEnabled = false
    }

    @objc private func doubleClicked() {
        let row = outline.clickedRow
        guard row >= 0, let node = outline.item(atRow: row) as? CardPickerNode else { return }
        if node.isItem { toggle(node); return }
        let ov: NSOutlineView = Self.reduceMotion ? outline : outline.animator()
        if outline.isItemExpanded(node) { ov.collapseItem(node) } else { ov.expandItem(node) }
    }

    override func layout() {
        super.layout()
        outline.sizeLastColumnToFit()
    }
}

/// Hairline chamfered edge drawn over the list box (the box's own border is off when it is chamfered).
private final class CardPickerListEdge: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        let p = chamferPath(bounds.insetBy(dx: 0.5, dy: 0.5), cut: 10)
        p.lineWidth = 1
        Theme.hairline.setStroke()
        p.stroke()
    }
}

/// Keeps the running scanner reachable from the (nonisolated) deinit so closing the sheet stops the scan.
private final class ScanHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var scanner: CardContentScanner?
    func set(_ s: CardContentScanner?) { lock.lock(); scanner = s; lock.unlock() }
    func cancel() { lock.lock(); let s = scanner; lock.unlock(); s?.cancel() }
}

// MARK: - Outline, rows, cells

final class CardPickerOutlineView: NSOutlineView {
    var onSpace: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " ", event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
            onSpace?(); return
        }
        super.keyDown(with: event)
    }
    // Let the checkbox take the click even though it sits inside a selectable row.
    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool {
        if responder is CardPickerCheckbox { return true }
        return super.validateProposedFirstResponder(responder, for: event)
    }
}

final class CardPickerRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        Theme.accent.withAlphaComponent(isEmphasized ? 0.16 : 0.10).setFill()
        chamferPath(bounds.insetBy(dx: 2, dy: 1), cut: 5).fill()
    }
}

final class CardPickerCell: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("cardPickerCell")
    let check = CardPickerCheckbox()
    let icon = NSImageView()
    let title = NSTextField(labelWithString: "")
    let badge = NSTextField(labelWithString: "")
    let meta = NSTextField(labelWithString: "")
    let size = NSTextField(labelWithString: "")
    var onToggle: (() -> Void)?
    private var isGroup: Bool?
    private var weight: NSFont.Weight = .regular

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseID
        check.onToggle = { [weak self] in self?.onToggle?() }
        icon.imageScaling = .scaleProportionallyDown
        icon.symbolConfiguration = .init(pointSize: 12.5, weight: .regular)
        title.lineBreakMode = .byTruncatingMiddle
        badge.lineBreakMode = .byTruncatingTail
        badge.font = Typo.osd(10, .medium)
        badge.textColor = .tertiaryLabelColor
        meta.font = Typo.number(12)
        meta.textColor = .secondaryLabelColor
        meta.alignment = .right
        size.alignment = .right
        for v in [check, icon, title, badge, meta, size] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        textField = title
        imageView = icon
        title.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(240), for: .horizontal)
        title.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        badge.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(200), for: .horizontal)
        badge.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        meta.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(760), for: .horizontal)
        meta.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            check.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            check.centerYAnchor.constraint(equalTo: centerYAnchor),
            check.widthAnchor.constraint(equalToConstant: 18), check.heightAnchor.constraint(equalToConstant: 18),
            icon.leadingAnchor.constraint(equalTo: check.trailingAnchor, constant: 6),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18), icon.heightAnchor.constraint(equalToConstant: 16),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 10),
            badge.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            badge.trailingAnchor.constraint(lessThanOrEqualTo: meta.leadingAnchor, constant: -12),
            meta.trailingAnchor.constraint(equalTo: size.leadingAnchor, constant: -14),
            meta.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            size.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            size.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            size.widthAnchor.constraint(equalToConstant: 74),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func setStyle(group: Bool, weight w: NSFont.Weight = .semibold) {
        guard isGroup != group || (group && weight != w) else { return }
        isGroup = group; weight = group ? w : .regular
        title.font = .systemFont(ofSize: 13, weight: weight)
        title.textColor = .labelColor
        icon.contentTintColor = group ? .secondaryLabelColor : .tertiaryLabelColor
        icon.symbolConfiguration = .init(pointSize: group ? 13 : 12, weight: group ? .medium : .regular)
        size.font = Typo.number(12, group ? .medium : .regular)
        size.textColor = group ? .labelColor : .secondaryLabelColor
    }
}

/// Tri-state checkbox in the app's chamfered style (teal when ticked, dash when partly ticked).
final class CardPickerCheckbox: NSControl {
    enum Mark { case off, on, mixed }
    var mark: Mark = .off { didSet { if mark != oldValue { needsDisplay = true } } }
    var onToggle: (() -> Void)?
    private var pressed = false { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityRole(.checkBox)
        setAccessibilityElement(true)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 18, height: 18) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) {
        pressed = false
        if bounds.insetBy(dx: -4, dy: -4).contains(convert(event.locationInWindow, from: nil)) { onToggle?() }
    }
    override func accessibilityValue() -> Any? { mark == .off ? 0 : (mark == .on ? 1 : 2) }
    override func accessibilityPerformPress() -> Bool { onToggle?(); return true }

    override func draw(_ dirtyRect: NSRect) {
        let s: CGFloat = 14
        let r = NSRect(x: ((bounds.width - s) / 2).rounded(), y: ((bounds.height - s) / 2).rounded(), width: s, height: s)
        let shape = chamferPath(r, cut: 3)
        switch mark {
        case .off:
            Theme.controlFill.setFill(); shape.fill()
            let ring = chamferPath(r.insetBy(dx: 0.6, dy: 0.6), cut: 2.6)
            ring.lineWidth = 1.2
            (pressed ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor).setStroke()
            ring.stroke()
        case .on, .mixed:
            Theme.accent.withAlphaComponent(pressed ? 0.75 : 1).setFill(); shape.fill()
            let g = NSBezierPath()
            g.lineWidth = 1.9
            g.lineCapStyle = .round; g.lineJoinStyle = .round
            if mark == .on {
                // drawn in a non-flipped space: y grows upward
                g.move(to: NSPoint(x: r.minX + 3.4, y: r.minY + 7.2))
                g.line(to: NSPoint(x: r.minX + 6.0, y: r.minY + 4.5))
                g.line(to: NSPoint(x: r.minX + 10.8, y: r.minY + 9.8))
            } else {
                g.move(to: NSPoint(x: r.minX + 3.8, y: r.midY))
                g.line(to: NSPoint(x: r.maxX - 3.8, y: r.midY))
            }
            Theme.onAccent.setStroke(); g.stroke()
        }
    }
    override var isFlipped: Bool { false }
}

// MARK: - Ready-made sheet (optional): title, picker, Cancel / Back up

@MainActor
final class CardPickerSheetVC: NSViewController {
    let root: URL
    let cardName: String
    let picker: CardContentPickerView
    var onDone: ((CardSelection?) -> Void)?
    private let primary = CFButton(L("备份整张卡", "Back up whole card"), style: .primary)

    /// initial: an earlier choice to start from (e.g. this card's last backup); nil = whole card.
    /// initialPaths (older form): card-relative paths or compactPaths; ignored when nil or empty.
    init(root: URL, cardName: String? = nil, initial: CardSelection? = nil, initialPaths: [String]? = nil) {
        self.root = root
        self.cardName = cardName ?? root.lastPathComponent
        self.picker = CardContentPickerView(root: root)
        super.init(nibName: nil, bundle: nil)
        if let initial { picker.restore(initial) }
        else if let initialPaths, !initialPaths.isEmpty { picker.restore(relativePaths: initialPaths) }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() { view = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 580)) }

    override func viewDidLoad() {
        super.viewDidLoad()
        let title = makeLabel(L("选择要备份的内容", "Choose what to back up"), size: 18, weight: .bold)
        let card = makeLabel(cardName, size: 12.5, weight: .medium, color: .secondaryLabelColor)
        card.lineBreakMode = .byTruncatingMiddle
        let icon = symbolView("sdcard", color: .secondaryLabelColor, size: 12)!
        let sub = hstack([icon, card], spacing: 5)
        let head = vstack([title, sub], spacing: 4)

        let cancel = CFButton(L("取消", "Cancel"), style: .secondary)
        cancel.keyEquivalent = "\u{1b}"
        cancel.onAction { [weak self] in self?.finish(nil) }
        primary.keyEquivalent = "\r"
        primary.onAction { [weak self] in guard let self else { return }; self.finish(self.picker.selection) }
        let buttons = hstack([flexibleSpacer(), cancel, primary], spacing: 8)

        picker.onChange = { [weak self] _ in self?.updatePrimary() }
        picker.onScanStateChange = { [weak self] _ in self?.updatePrimary() }
        for v in [head, picker, buttons] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(v) }
        NSLayoutConstraint.activate([
            head.topAnchor.constraint(equalTo: view.topAnchor, constant: 22),
            head.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            head.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
            picker.topAnchor.constraint(equalTo: head.bottomAnchor, constant: 18),
            picker.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            picker.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            buttons.topAnchor.constraint(equalTo: picker.bottomAnchor, constant: 18),
            buttons.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            buttons.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            buttons.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -20),
            view.widthAnchor.constraint(greaterThanOrEqualToConstant: 620),
            view.heightAnchor.constraint(greaterThanOrEqualToConstant: 460),
        ])
        updatePrimary()
    }

    private func updatePrimary() {
        let s = picker.selection
        if s.wholeCard {
            primary.setTitle(L("备份整张卡", "Back up whole card"))
            primary.isEnabled = true
        } else if s.isEmpty {
            primary.setTitle(L("备份所选", "Back up selection"))
            primary.isEnabled = false
        } else {
            primary.setTitle(L("备份所选 · \(CardPickerFormat.bytes(s.totalBytes))", "Back up selection · \(CardPickerFormat.bytes(s.totalBytes))"))
            primary.isEnabled = true
        }
    }

    private func finish(_ s: CardSelection?) {
        picker.cancelScan()
        onDone?(s)
        if presentingViewController != nil { dismiss(self) } else { view.window?.close() }
    }
}

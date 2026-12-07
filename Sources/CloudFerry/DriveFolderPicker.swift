import AppKit

/// Shared cloud folder picker: folders only, loaded lazily level by level, New Folder, last 5 picks.
/// `DriveFolderPicker.present(from:engine:remote:initialPath:completion:)` shows it as a sheet; completion gets the
/// chosen path ("" = remote root) or nil when canceled.
@MainActor
final class DriveFolderPicker: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {

    static func present(from parent: NSViewController, engine: QueueEngine, remote: String, initialPath: String,
                        options: Options = Options(), completion: @escaping (String?) -> Void) {
        let vc = DriveFolderPicker(engine: engine, remote: remote, initialPath: initialPath, options: options, completion: completion)
        parent.presentAsSheet(vc)
    }

    /// What the sheet is for. The defaults: "Choose a cloud folder" (backup destinations, card roots).
    struct Options {
        var title: String? = nil          // nil: "Choose a cloud folder"
        var subtitle: String? = nil       // a line under the title, e.g. what is being moved
        var chooseTitle: String? = nil    // nil: "Choose"
        var recentsKey = "cf.recentRoots."
        /// Why a folder can't be chosen (nil: it can). The Choose button is off for it and the reason shows below.
        var refusal: (@MainActor (String) -> String?)? = nil
        /// Marked "current" in the tree (where the person is in Browse)
        var currentPath: String? = nil
        /// Name of the top of the tree (nil: the account / Shared drive name). An opened link starts at its folder.
        var rootTitle: String? = nil
        /// Listings the caller already has (Browse's cache), so a deep folder opens without reading every level again
        var cached: (@MainActor (String) -> [RemoteEntry]?)? = nil
    }

    // Recently chosen folders per remote (newest first, max 5)
    static func recents(remote: String, key: String = "cf.recentRoots.") -> [String] { Prefs.stringArray(forKey: key + remote) ?? [] }
    static func remember(_ path: String, remote: String, key: String = "cf.recentRoots.") {
        var list = recents(remote: remote, key: key).filter { $0 != path }
        list.insert(path, at: 0)
        Prefs.set(Array(list.prefix(5)), forKey: key + remote)
    }

    final class Node {
        let name: String
        let path: String
        var children: [Node]? = nil      // nil = not loaded yet
        var loading = false
        var failed = false
        weak var parent: Node?
        init(name: String, path: String, parent: Node?) { self.name = name; self.path = path; self.parent = parent }
    }

    private let engine: QueueEngine
    private let remote: String
    private let initialPath: String
    private let options: Options
    private var completion: ((String?) -> Void)?
    private let root: Node
    private let outline = NSOutlineView()
    private let pathLabel = makeLabel("", size: 12, color: .secondaryLabelColor, mono: true)
    private let statusLabel = makeLabel("", size: 11.5, color: .tertiaryLabelColor)
    private let refusalLabel = makeLabel("", size: 11.5, color: .systemOrange)
    private var chooseButton: CFButton!

    init(engine: QueueEngine, remote: String, initialPath: String, options: Options = Options(), completion: @escaping (String?) -> Void) {
        self.engine = engine; self.remote = remote; self.completion = completion; self.options = options
        self.initialPath = initialPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        root = Node(name: remote, path: "", parent: nil)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    var selectedPath: String { (outline.item(atRow: outline.selectedRow) as? Node)?.path ?? root.path }
    /// What the top of the tree is called (see QueueEngine.locationName)
    private var rootName: String { options.rootTitle ?? engine.locationName(spec: remote) }

    override func loadView() {
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 470))
        v.wantsLayer = true

        let title = makeLabel(options.title ?? L("选择网盘文件夹", "Choose a cloud folder"), size: 15, weight: .semibold)
        title.lineBreakMode = .byTruncatingMiddle
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let subtitle = makeLabel(options.subtitle ?? "", size: 12, color: .secondaryLabelColor)
        subtitle.lineBreakMode = .byTruncatingTail
        subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitle.isHidden = options.subtitle == nil
        // The account's display name (nickname / email) or "Shared drive · account", not "gdrive2,team_drive=…:"
        let remotePill = Pill(rootName, tint: Theme.accent, symbol: RemoteSpec.teamDrive(remote) != nil ? "person.3" : "externaldrive.connected.to.line.below")
        remotePill.toolTip = remote + ":"
        let header = hstack([title, flexibleSpacer(), remotePill], spacing: 8)

        // Recent picks as chips
        var recentViews: [NSView] = [osdLabel(L("最近", "RECENT"))]
        for p in Self.recents(remote: remote, key: options.recentsKey).prefix(5) {
            let b = CFButton(p.isEmpty ? L("根目录", "Root") : p, style: .secondary, size: .small, symbol: "clock.arrow.circlepath") { [weak self] in
                self?.reveal(path: p)
            }
            b.lineBreakMode = .byTruncatingMiddle
            b.widthAnchor.constraint(lessThanOrEqualToConstant: 180).isActive = true
            b.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            recentViews.append(b)
        }
        let recentRow = hstack(recentViews, spacing: 6)
        recentRow.isHidden = recentViews.count == 1
        recentRow.setClippingResistancePriority(.defaultLow, for: .horizontal)

        let col = NSTableColumn(identifier: .init("name"))
        col.resizingMask = .autoresizingMask
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.rowHeight = 26
        outline.style = .plain
        outline.selectionHighlightStyle = .regular
        outline.indentationPerLevel = 14
        outline.backgroundColor = .clear
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(doubleClicked)
        outline.focusRingType = .none
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let well = themedBox(fill: Theme.controlFill, radius: Theme.Radius.small, border: 0)
        well.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: well.topAnchor, constant: 4),
            scroll.bottomAnchor.constraint(equalTo: well.bottomAnchor, constant: -4),
            scroll.leadingAnchor.constraint(equalTo: well.leadingAnchor, constant: 2),
            scroll.trailingAnchor.constraint(equalTo: well.trailingAnchor, constant: -2),
        ])

        pathLabel.lineBreakMode = .byTruncatingHead
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let newFolder = CFButton(L("新建文件夹", "New Folder"), style: .secondary, symbol: "folder.badge.plus") { [weak self] in self?.newFolder() }
        let cancel = CFButton(L("取消", "Cancel"), style: .secondary) { [weak self] in self?.finish(nil) }
        cancel.keyEquivalent = "\u{1b}"
        chooseButton = CFButton(options.chooseTitle ?? L("选择", "Choose"), style: .primary) { [weak self] in
            guard let self, self.refusal(self.selectedPath) == nil else { return }
            self.finish(self.selectedPath)
        }
        chooseButton.keyEquivalent = "\r"
        let footer = hstack([newFolder, flexibleSpacer(), cancel, chooseButton], spacing: 8)

        refusalLabel.isHidden = true
        let stack = vstack([vstack([header, subtitle], spacing: 4), recentRow, well, vstack([pathLabel, refusalLabel, statusLabel], spacing: 2), footer], spacing: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: v.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -16),
            header.widthAnchor.constraint(equalTo: stack.widthAnchor),
            subtitle.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
            well.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor),
            recentRow.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
            pathLabel.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
            well.heightAnchor.constraint(greaterThanOrEqualToConstant: 250),
        ])
        view = v
        outline.reloadData()
        updatePath()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(outline)
        reveal(path: initialPath)
    }

    // MARK: Loading

    private func load(_ node: Node, fresh: Bool = false) async {
        guard node.children == nil, !node.loading else { return }
        if !fresh, let known = options.cached?(node.path) {
            node.children = known.filter { $0.isDir }.map { Node(name: $0.name, path: $0.path, parent: node) }
            outline.reloadItem(node, reloadChildren: true)
            return
        }
        node.loading = true
        statusLabel.stringValue = L("正在读取…", "Loading…")
        let entries = await engine.listPath(remote: remote, path: node.path)
        node.loading = false
        if let entries {
            node.children = entries.filter { $0.isDir }.map { Node(name: $0.name, path: $0.path, parent: node) }
            statusLabel.stringValue = ""
        } else {
            node.children = []
            node.failed = true
            statusLabel.stringValue = L("读取失败：", "Couldn't load: ") + (engine.lastListError ?? "")
        }
        outline.reloadItem(node, reloadChildren: true)
    }

    /// Expand the tree down to `path` (loading each level) and select it.
    func reveal(path: String) {
        Task { [weak self] in
            guard let self else { return }
            await self.load(self.root)
            self.outline.expandItem(self.root)
            var node = self.root
            for p in path.split(separator: "/").map(String.init) {
                await self.load(node)
                guard let next = node.children?.first(where: { $0.name == p })
                        ?? node.children?.first(where: { $0.name.caseInsensitiveCompare(p) == .orderedSame }) else { break }
                node = next
            }
            var chain: [Node] = []
            var a = node.parent
            while let x = a { chain.insert(x, at: 0); a = x.parent }
            for x in chain { self.outline.expandItem(x) }
            let row = self.outline.row(forItem: node)
            if row >= 0 {
                self.outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                self.outline.scrollRowToVisible(row)
            }
            self.updatePath()
        }
    }

    private func updatePath() {
        let p = selectedPath
        pathLabel.stringValue = "\(rootName):" + (p.isEmpty ? "" : p + "/")
        let why = refusal(p)
        refusalLabel.stringValue = why ?? ""
        refusalLabel.isHidden = why == nil
        chooseButton?.isEnabled = why == nil
    }
    private func refusal(_ p: String) -> String? { options.refusal?(p) }

    // MARK: Actions

    @objc private func doubleClicked() {
        guard let n = outline.item(atRow: outline.clickedRow) as? Node else { return }
        if outline.isItemExpanded(n) { outline.collapseItem(n) } else { outline.expandItem(n) }
    }

    private func newFolder() {
        let parentPath = selectedPath
        let a = NSAlert()
        a.messageText = L("新建文件夹", "New Folder")
        a.informativeText = L("新建在：", "Inside: ") + "\(rootName):" + parentPath
        let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        tf.placeholderString = L("文件夹名称", "Folder name")
        a.accessoryView = tf
        a.addButton(withTitle: L("新建", "Create"))
        a.addButton(withTitle: L("取消", "Cancel"))
        a.window.initialFirstResponder = tf
        guard let w = view.window else { return }
        a.beginSheetModal(for: w) { [weak self] resp in
            MainActor.assumeIsolated {
                guard resp == .alertFirstButtonReturn, let self else { return }
                let name = NamingTemplate.sanitize(tf.stringValue)
                guard !name.isEmpty else { return }
                let path = QueueEngine.join(parentPath, name)
                Task {
                    guard await self.engine.makeFolder(remote: self.remote, path: path) else {
                        self.statusLabel.stringValue = L("新建失败", "Couldn't create the folder")
                        return
                    }
                    // Reload the parent level, then select the new folder
                    var parent = self.root
                    for p in parentPath.split(separator: "/").map(String.init) {
                        if let n = parent.children?.first(where: { $0.name == p }) { parent = n }
                    }
                    parent.children = nil
                    await self.load(parent, fresh: true)
                    self.reveal(path: path)
                }
            }
        }
    }

    private func finish(_ path: String?) {
        if let path { Self.remember(path, remote: remote, key: options.recentsKey) }
        let c = completion
        completion = nil
        if presentingViewController != nil { dismiss(nil) } else { view.window?.close() }
        c?(path)
    }

    // MARK: Self-test hooks

    var testSelectedPath: String { selectedPath }
    var testChooseEnabled: Bool { chooseButton?.isEnabled ?? false }
    var testRefusal: String { refusalLabel.isHidden ? "" : refusalLabel.stringValue }
    var testTitle: String { options.title ?? "" }
    func testReveal(_ p: String) { reveal(path: p) }
    /// Like clicking Choose (refused while the button is off)
    @discardableResult func testChoose() -> Bool {
        guard chooseButton.isEnabled, refusal(selectedPath) == nil else { return false }
        finish(selectedPath); return true
    }

    // MARK: Outline data source / delegate

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let n = item as? Node else { return 1 }   // the remote root is the single top item
        return n.children?.count ?? 0
    }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let n = item as? Node, let kids = n.children, index < kids.count else { return root }
        return kids[index]
    }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let n = item as? Node else { return false }
        return n.children == nil || !(n.children?.isEmpty ?? true)
    }
    func outlineViewItemWillExpand(_ notification: Notification) {
        guard let n = notification.userInfo?["NSObject"] as? Node, n.children == nil else { return }
        Task { await load(n) }
    }
    func outlineViewSelectionDidChange(_ notification: Notification) { updatePath() }
    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { AccentRowView() }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? Node else { return nil }
        let id = NSUserInterfaceItemIdentifier("folderCell")
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
            let c = NSTableCellView()
            c.identifier = id
            let iv = NSImageView()
            iv.symbolConfiguration = .init(pointSize: 13, weight: .regular)
            iv.translatesAutoresizingMaskIntoConstraints = false
            let tf = NSTextField(labelWithString: "")
            tf.lineBreakMode = .byTruncatingMiddle
            tf.font = .systemFont(ofSize: 13)
            tf.translatesAutoresizingMaskIntoConstraints = false
            c.addSubview(iv); c.addSubview(tf)
            c.imageView = iv; c.textField = tf
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 2),
                iv.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 18),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                tf.trailingAnchor.constraint(lessThanOrEqualTo: c.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: c.centerYAnchor),
            ])
            return c
        }()
        let isRoot = n === root
        let refused = refusal(n.path) != nil
        cell.imageView?.image = NSImage(systemSymbolName: isRoot ? "externaldrive.fill" : "folder.fill", accessibilityDescription: nil)
        cell.imageView?.contentTintColor = isRoot ? .secondaryLabelColor : refused ? .tertiaryLabelColor : Theme.accent
        cell.textField?.stringValue = isRoot ? rootName : n.name
        cell.textField?.textColor = refused ? .tertiaryLabelColor : .labelColor
        if n.loading { cell.textField?.stringValue += "  …" }
        if let cur = options.currentPath, n.path == cur, !n.loading {
            // "where you are now" tag after the name
            let s = NSMutableAttributedString(string: cell.textField?.stringValue ?? "",
                                              attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: cell.textField?.textColor ?? .labelColor])
            s.append(NSAttributedString(string: "   " + L("当前位置", "You're here"),
                                        attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: Theme.accent]))
            cell.textField?.attributedStringValue = s
        }
        return cell
    }
}

/// Selection in the brand teal instead of the system blue
final class AccentRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let r = bounds.insetBy(dx: 4, dy: 1)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            Theme.accent.withAlphaComponent(isEmphasized ? 0.24 : 0.14).setFill()
            NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
        }
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

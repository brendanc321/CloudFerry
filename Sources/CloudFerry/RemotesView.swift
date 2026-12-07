import AppKit
import Combine

@MainActor
final class RemotesVC: NSViewController, Refreshable {
    let engine: QueueEngine
    private var content: NSStackView!
    private let listBox = NSStackView()
    private let bannerBox = NSStackView()
    private var lastBannerSig = ""
    private var cancellables = Set<AnyCancellable>()

    init(engine: QueueEngine) { self.engine = engine; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let (scroll, stack) = makeVScroll(); content = stack; view = scroll
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        buildHeader()
        bannerBox.orientation = .vertical; bannerBox.alignment = .leading; bannerBox.spacing = 8
        add(bannerBox)
        listBox.orientation = .vertical; listBox.alignment = .leading; listBox.spacing = 14
        add(listBox)
        engine.uiChange.sink { [weak self] in self?.rebuildList() }.store(in: &cancellables)
        rebuildList()
        if ProcessInfo.processInfo.environment["CLOUDFERRY_OPENADD"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.openAdd() }
        }
    }
    func refreshOnShow() {
        Task { await engine.refreshRemotes(); engine.refreshAccountEmails(); engine.refreshAllSharedDrives() }
        lastListSig = ""; lastBannerSig = ""; rebuildList()
    }
    private func add(_ v: NSView) { content.addArrangedSubview(v); pinWidth(v, to: content) }

    private func buildHeader() {
        let refresh = CFButton(L("刷新", "Refresh"), style: .secondary, symbol: "arrow.clockwise") { [weak self] in
            Task { await self?.engine.refreshRemotes(); self?.engine.refreshAccountEmails(force: true); self?.engine.refreshAllSharedDrives(force: true) }
        }
        let addBtn = CFButton(L("添加云盘", "Add a cloud"), style: .primary, symbol: "plus") { [weak self] in self?.openAdd() }
        addBtn.toolTip = L("再连接一个 Google 账号（比如公司的 Google Workspace），或者 Dropbox、OneDrive、S3 等",
                           "Connect another Google account (for example your company's Google Workspace), or Dropbox, OneDrive, S3 and more")
        add(pageHeader(L("我的网盘", "Remotes"),
                       subtitleText: L("已连接的云盘 · 支持 Google Drive、Dropbox、OneDrive、S3 等 70+ 种", "Connected clouds · Google Drive, Dropbox, OneDrive, S3 and 70+ more"),
                       actions: [refresh, addBtn]))
    }

    private func rebuildBanner() {
        let shared = engine.remotes.filter { $0.isDrive && !$0.usesOwnClient }.map { $0.name }
        let hasDrive = engine.remotes.contains { $0.isDrive }
        let sig = shared.joined(separator: ",") + "|\(hasDrive)|\(engine.remotes.isEmpty)|\(Loc.current)"
        guard sig != lastBannerSig else { return }
        lastBannerSig = sig
        bannerBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if let first = shared.first {
            let names = shared.map { "“\($0)”" }.joined(separator: L("、", ", "))
            let b = BannerView(kind: .warning,
                               title: shared.count > 1 ? L("\(names) 用的是 rclone 公用通道", "\(names) use rclone's shared key")
                                                       : L("\(names) 用的是 rclone 公用通道", "\(names) uses rclone's shared key"),
                               message: SharedKeyCopy.note + L(" 换成你自己的 Google 通道：免费，约 5 分钟，网盘里的文件和备份文件夹都不变。",
                                                               " Your own Google key is free and takes about 5 minutes; your files and backup folders stay as they are."),
                               actionTitle: L("用我自己的通道…", "Use my own key…")) { [weak self] in self?.openClientSetup(first) }
            bannerBox.addArrangedSubview(b); pinWidth(b, to: bannerBox)
        } else if !hasDrive && !engine.remotes.isEmpty {
            let b = BannerView(kind: .info, title: L("还没有连接 Google Drive", "Google Drive isn't connected yet"),
                               message: L("大约一分钟：在浏览器里登录 Google 就好。", "About a minute: just sign in to Google in your browser."),
                               actionTitle: L("设置 Google Drive…", "Set Up Google Drive…")) {
                NotificationCenter.default.post(name: .cfShowOnboarding, object: nil)
            }
            bannerBox.addArrangedSubview(b); pinWidth(b, to: bannerBox)
        }
    }

    private func openClientSetup(_ name: String?) { presentAsSheet(ClientSetupVC(engine: engine, preselect: name)) }
    private func openReauthorize(_ name: String) { presentAsSheet(ReauthorizeVC(engine: engine, remote: name)) }

    private var lastListSig = ""
    private func rebuildList() {
        // Rebuild only while this page is on screen and the remotes / usage / default / accounts actually changed
        guard isViewLoaded, view.window != nil else { return }
        let sig = String(describing: engine.remotes) + "|" + (engine.defaultDestRemote ?? "") + "|"
            + engine.quotas.sorted { $0.key < $1.key }.map { "\($0.key)=\(String(describing: $0.value))" }.joined(separator: ",")
            + "|" + engine.accountEmails.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
            + "|" + engine.accountsSignature + "|\(Loc.current)"
        guard sig != lastListSig else { return }
        lastListSig = sig
        rebuildBanner()
        listBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if engine.remotes.isEmpty {
            let card = CardBox(title: nil)
            let setUp = CFButton(L("设置 Google Drive…", "Set Up Google Drive…"), style: .primary, size: .large, symbol: "arrow.right") {
                NotificationCenter.default.post(name: .cfShowOnboarding, object: nil)
            }
            let other = CFButton(L("其他云盘…", "Other clouds…"), style: .secondary) { [weak self] in self?.openAdd() }
            let t = makeLabel(L("还没有连接任何网盘", "No cloud connected yet")); t.font = .systemFont(ofSize: 16, weight: .semibold)
            let s = captionLabel(L("连上 Google Drive 就能开始备份储存卡和文件夹，大约一分钟。", "Connect Google Drive to start backing up cards and folders — it takes about a minute."))
            let col = vstack([iconTile("externaldrive.badge.icloud", size: 44), t, s, hstack([setUp, other], spacing: 8)], spacing: 10)
            col.setCustomSpacing(16, after: s)
            card.addRow(col)
            listBox.addArrangedSubview(card); pinWidth(card, to: listBox)
            return
        }
        for r in engine.remotes {
            let card = remoteCard(r)
            listBox.addArrangedSubview(card); pinWidth(card, to: listBox)
        }
        // Another Google account (personal + company Workspace…): one clear button under the list
        let more = CFButton(!engine.googleAccounts.isEmpty ? L("添加另一个 Google 账号…", "Add another Google account…")
                                                                           : L("连接 Google Drive…", "Connect Google Drive…"),
                            style: .plain, symbol: "plus.circle") { [weak self] in self?.openAdd() }
        let note = captionLabel(L("比如公司的 Google Workspace：每个账号单独登录，浏览页里分开显示，各自有 750 GB/天的上传额度。",
                                  "For example your company's Google Workspace: each account signs in separately, shows up separately in Browse and has its own 750 GB/day upload allowance."),
                                color: .tertiaryLabelColor)
        let row = vstack([more, note], spacing: 2)
        listBox.addArrangedSubview(row)
    }

    private func remoteCard(_ r: Remote) -> NSView {
        let card = CardBox(title: nil)
        // Display name (nickname / account email) as the title; the connection name stays visible next to it
        let shown = engine.displayName(forRemote: r.name)
        let name = makeLabel(shown); name.font = .systemFont(ofSize: 15, weight: .semibold)
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var titleRow: [NSView] = [name, Pill(r.typeLabel, tint: .secondaryLabelColor)]
        if let d = engine.defaultDestRemote, RemoteSpec.base(d) == r.name {
            let onDrive = RemoteSpec.teamDrive(d).map { engine.sharedDriveName(remote: r.name, id: $0) ?? L("共享云端硬盘", "Shared drive") }
            titleRow.append(Pill(L("默认目的地", "Default") + (onDrive.map { " · " + $0 } ?? ""), tint: Theme.accent, symbol: "star.fill"))
        }
        var infoViews: [NSView] = [hstack(titleRow, spacing: 8)]
        var facts: [NSView] = []
        if r.isDrive, let email = engine.accountEmail(for: r.name), email != shown {
            let e = makeLabel(email, color: .secondaryLabelColor); e.font = .systemFont(ofSize: 12.5)
            e.toolTip = L("这个连接登录的 Google 账号", "The Google account this connection is signed in to")
            facts.append(hstack([symbolView("person.crop.circle", color: .secondaryLabelColor, size: 12)!, e], spacing: 5))
        }
        if shown != r.name {
            let c = makeLabel(r.name, color: .tertiaryLabelColor, mono: true); c.font = Theme.mono(11.5)
            c.toolTip = L("连接名称（rclone 里的名字）", "Connection name (its name in rclone)")
            facts.append(hstack([symbolView("link", color: .tertiaryLabelColor, size: 11)!, c], spacing: 5))
        }
        if engine.isGoogleAccount(r) {
            let n = engine.sharedDrives(for: r.name).count
            let t = makeLabel(n == 0 ? L("没有共享云端硬盘", "No Shared drives") : (n == 1 ? L("1 个共享云端硬盘", "1 Shared drive") : L("\(n) 个共享云端硬盘", "\(n) Shared drives")),
                              color: .secondaryLabelColor)
            t.font = Typo.number(12)
            t.toolTip = L("公司 / 团队的共享云端硬盘（Google Workspace）。在「浏览网盘」里这个账号下面打开，也可以选作备份目的地。",
                          "Your company / team Shared drives (Google Workspace). Open them under this account in Browse, or pick one as a backup destination.")
            facts.append(hstack([symbolView("person.3", color: .secondaryLabelColor, size: 11)!, t], spacing: 5))
        }
        if !facts.isEmpty { infoViews.append(hstack(facts, spacing: 14)) }

        // Usage
        if let q = engine.quotas[r.name], let total = q.total, let used = q.used, total > 0 {
            let bar = GradientProgressBar(); bar.barHeight = 5
            bar.progress = Double(used) / Double(total)
            bar.translatesAutoresizingMaskIntoConstraints = false
            bar.widthAnchor.constraint(equalToConstant: 300).isActive = true
            let txt = makeLabel(L("已用 ", "Used ") + Format.bytes(used) + L(" / 共 ", " of ") + Format.bytes(total)
                                + L(" · 剩余 ", " · free ") + Format.bytes(q.free ?? (total - used)), color: .secondaryLabelColor)
            txt.font = Typo.number(11.5)
            infoViews.append(vstack([bar, txt], spacing: 6))
        } else {
            infoViews.append(captionLabel(L("点「查询容量」查看已用 / 剩余空间", "Click “Check usage” to see used / free space"), color: .tertiaryLabelColor))
        }
        let infoCol = vstack(infoViews, spacing: 8)
        infoCol.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let quotaBtn = CFButton(L("查询容量", "Check usage"), style: .secondary, size: .small) { [weak self] in Task { await self?.engine.refreshQuota(for: r) } }
        let more = CFButton("", style: .icon, symbol: "ellipsis")
        more.toolTip = L("更多", "More")
        more.onAction { [weak self, weak more] in
            guard let self, let more else { return }
            let m = NSMenu()
            func item(_ t: String, _ sym: String, _ act: @escaping () -> Void) {
                let it = NSMenuItem(title: t, action: #selector(MenuAction.fire), keyEquivalent: "")
                let a = MenuAction(act); it.target = a; it.representedObject = a
                it.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil); m.addItem(it)
            }
            item(L("重命名显示名称…", "Rename display name…"), "pencil") { [weak self] in
                guard let self else { return }
                promptAccountNickname(engine: self.engine, remote: r.name, window: self.view.window)
            }
            if r.isDrive {
                item(L("刷新共享云端硬盘", "Refresh shared drives"), "person.3") { [weak self] in
                    Task { await self?.engine.refreshSharedDrives(remote: r.name, force: true) }
                }
                item(L("重新登录…", "Sign in again…"), "arrow.triangle.2.circlepath") { [weak self] in self?.openReauthorize(r.name) }
                if r.usesOwnClient {
                    item(L("换一个通道…", "Use a different key…"), "key") { [weak self] in self?.openClientSetup(r.name) }
                }
            }
            if self.engine.defaultDestRemote != r.name {   // (a Shared drive of it may be the default: this picks My Drive)
                item(L("设为默认备份目的地", "Set as default destination"), "star") { [weak self] in self?.engine.defaultDestRemote = r.name; self?.engine.scheduleSave(); self?.rebuildList() }
            }
            m.addItem(.separator())
            item(L("删除这个网盘的登录配置…", "Remove this remote's login…"), "trash") { [weak self] in self?.confirmDelete(r) }
            m.popUp(positioning: nil, at: NSPoint(x: 0, y: more.bounds.height + 4), in: more)
        }
        var btns: [NSView] = [quotaBtn]
        if r.isDrive {
            if r.usesOwnClient {
                btns.append(CFButton(L("重新授权…", "Re-authorize…"), style: .secondary, size: .small) { [weak self] in self?.openReauthorize(r.name) })
            } else {
                btns.append(CFButton(L("用我自己的通道…", "Use my own key…"), style: .primary, size: .small) { [weak self] in self?.openClientSetup(r.name) })
            }
        }
        btns.append(more)
        let row = hstack([iconTile(r.iconName, size: 40), infoCol, flexibleSpacer()] + btns, spacing: 10, alignment: .top)
        card.addRow(row)

        if r.isDrive {
            card.addDivider()
            let own = r.usesOwnClient
            let ch = Pill(own ? SharedKeyCopy.ownPill + "（" + GoogleClientCredentials.shortID(r.clientID ?? "") + "）" : SharedKeyCopy.pill,
                          tint: own ? .systemGreen : .systemOrange, symbol: own ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
            let note = captionLabel(own ? L("上传走你自己 Google 账号名下的通道，不和别的软件共用限速。", "Uploads go through a key under your own Google account — no throttling shared with other apps.")
                                        : SharedKeyCopy.note,
                                    maxWidth: 560)
            card.addRow(hstack([ch, note, flexibleSpacer()], spacing: 10, alignment: .centerY))
        }
        return card
    }

    private func confirmDelete(_ r: Remote) {
        let a = NSAlert()
        a.messageText = L("删除网盘配置「\(r.name)」？", "Remove remote “\(r.name)”?")
        a.informativeText = L("只删除本地登录配置，不会删除云端任何数据。", "This only removes the local login config; nothing in the cloud is deleted.")
        a.addButton(withTitle: L("删除", "Delete"))
        a.addButton(withTitle: L("取消", "Cancel"))
        if a.runModal() == .alertFirstButtonReturn { engine.deleteRemote(r.name) }
    }

    private func openAdd() { presentAsSheet(AddRemoteVC(engine: engine)) }
    func presentAddRemote() { openAdd() }
}

// MARK: - Add a cloud

/// "Add a cloud": Google Drive goes through the onboarding flow (quick start or own key);
/// other clouds use rclone's own Terminal wizard. The connection name lives under Advanced.
@MainActor
final class AddRemoteVC: NSViewController {
    let engine: QueueEngine
    private let nameField = NSTextField(string: "")
    private var advancedOpen = false
    private var nameError: String?
    private var stack: NSStackView!
    private var langObserver: NSObjectProtocol?

    init(engine: QueueEngine) { self.engine = engine; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let o = langObserver { NotificationCenter.default.removeObserver(o) } }

    /// gdrive, gdrive2, gdrive3… (first free name)
    static func uniqueDriveName(existing: [String]) -> String {
        if !existing.contains("gdrive") { return "gdrive" }
        var i = 2
        while existing.contains("gdrive\(i)") { i += 1 }
        return "gdrive\(i)"
    }

    override func loadView() {
        let root = BackdropView(frame: NSRect(x: 0, y: 0, width: 600, height: 500))
        view = root
        preferredContentSize = root.frame.size
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.widthAnchor.constraint(equalToConstant: 600).isActive = true   // long titles wrap instead of widening the sheet
        nameField.stringValue = Self.uniqueDriveName(existing: engine.remotes.map { $0.name })
        nameField.font = Theme.mono(12)
        let (scroll, s) = makeSheetScroll(inset: 30, top: 26)
        stack = s
        let footer = NSView(); footer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll); view.addSubview(footer)
        let line = HairlineView()
        let close = CFButton(L("关闭", "Close"), style: .secondary) { [weak self] in self.map { $0.dismiss($0) } }
        close.keyEquivalent = "\u{1b}"
        let row = hstack([flexibleSpacer(), close])
        row.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(line); footer.addSubview(row)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor), scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor), scroll.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: view.leadingAnchor), footer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            line.topAnchor.constraint(equalTo: footer.topAnchor), line.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            row.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 14), row.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -16),
            row.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 28), row.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -28),
        ])
        langObserver = NotificationCenter.default.addObserver(forName: .cfLanguageChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.render() }
        }
        render()
    }

    private func add(_ v: NSView, after: CGFloat? = nil) {
        stack.addArrangedSubview(v)
        v.leadingAnchor.constraint(equalTo: stack.leadingAnchor).isActive = true
        v.trailingAnchor.constraint(equalTo: stack.trailingAnchor).isActive = true
        if let after { stack.setCustomSpacing(after, after: v) }
    }

    private func render() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let t = makeLabel(L("添加云盘", "Add a cloud"), multiline: true); t.font = .systemFont(ofSize: 22, weight: .heavy)
        add(t, after: 16)

        // Google Drive (a second one: another account, e.g. the company's Google Workspace)
        let another = engine.remotes.contains { $0.isDrive }
        let drive = CardBox(title: nil)
        let dt = makeLabel(another ? L("另一个 Google 账号", "Another Google account") : "Google Drive", multiline: true)
        dt.font = .systemFont(ofSize: 15, weight: .semibold)
        let dd = wrapLabel(another
            ? L("比如公司的 Google Workspace。浏览器会打开 Google 登录页：在那里选另一个账号（或「使用其他账号」）。如果浏览器直接用了你平时的账号，先在浏览器里退出 Google 再试。原来的账号和备份都不变。",
                "For example your company's Google Workspace. Your browser opens Google's sign-in page: pick the other account there (or “Use another account”). If the browser signs in with your usual account automatically, sign out of Google there first. Your current account and backups stay as they are.")
            : L("在浏览器里登录 Google。可以用 rclone 公用通道快速开始，也可以用你自己的 Google 通道（大量备份推荐）。",
                "Sign in to Google in your browser. Start quickly with rclone's shared key, or use your own Google key (recommended for big backups)."),
                           font: Typo.caption, color: .secondaryLabelColor)
        let go = CFButton(another ? L("添加 Google 账号…", "Add Google account…") : L("设置 Google Drive…", "Set Up Google Drive…"),
                          style: .primary, size: .small, symbol: "arrow.right") { [weak self] in self?.setUpDrive() }
        go.keyEquivalent = "\r"
        let col = vstack([dt, dd, go], spacing: 3)
        col.setCustomSpacing(10, after: dd)
        for v in [dt, dd] { v.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true }
        drive.addRow(fillRow([iconTile("externaldrive.badge.icloud", size: 40), col], fill: col, alignment: .top))
        drive.addDivider()
        let adv = CFButton(L("高级", "Advanced"), style: .plain, size: .small, symbol: advancedOpen ? "chevron.down" : "chevron.right") { [weak self] in
            self?.advancedOpen.toggle(); self?.render()
        }
        drive.addRow(hstack([adv, flexibleSpacer()]))
        if advancedOpen {
            nameField.widthAnchor.constraint(equalToConstant: 160).isActive = true
            drive.addRow(captionedRow(title: L("连接名称", "Connection name"),
                                      caption: L("只有连接多个 Google 账号时才需要改。已有的名称会重新登录，不会被覆盖。",
                                                 "Only matters if you connect more than one Google account. An existing name is signed in again, not replaced."),
                                      control: nameField))
            if let e = nameError {
                let l = wrapLabel(e, font: Typo.caption, color: .systemRed)
                drive.addRow(fillRow([symbolView("xmark.octagon.fill", color: .systemRed, size: 11)!, l], fill: l, spacing: 6, alignment: .firstBaseline))
            }
        }
        add(drive, after: 12)

        // Other clouds
        let other = CardBox(title: nil)
        let ot = makeLabel(L("Dropbox、OneDrive、S3、Backblaze B2 等", "Dropbox, OneDrive, S3, Backblaze B2 and more"), multiline: true)
        ot.font = .systemFont(ofSize: 15, weight: .semibold)
        let od = wrapLabel(L("用 rclone 自带的终端向导添加，完成后点「我的网盘」页的「刷新」。",
                             "Add them with rclone's own Terminal wizard, then click Refresh on the Remotes page."),
                           font: Typo.caption, color: .secondaryLabelColor)
        let term = CFButton(L("在终端里打开 rclone config", "Open rclone config in Terminal"), style: .secondary, size: .small, symbol: "terminal") { [weak self] in
            self?.runConfigInTerminal()
        }
        let ocol = vstack([ot, od, term], spacing: 3)
        ocol.setCustomSpacing(10, after: od)
        for v in [ot, od] { v.widthAnchor.constraint(equalTo: ocol.widthAnchor).isActive = true }
        other.addRow(fillRow([iconTile("cloud", tint: .secondaryLabelColor, size: 40), ocol], fill: ocol, alignment: .top))
        add(other)
    }

    private func setUpDrive() {
        let raw = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String
        if raw.isEmpty {
            name = Self.uniqueDriveName(existing: engine.remotes.map { $0.name })
        } else if let ok = QueueEngine.validRemoteName(raw) {
            if let r = engine.remote(named: ok), !r.isDrive {
                nameError = L("「\(ok)」已经是另一种网盘，换个名称。", "“\(ok)” is already another kind of cloud — pick another name.")
                advancedOpen = true; render(); return
            }
            name = ok
        } else {
            nameError = L("连接名称只能用字母、数字、空格和 - _ .，并以字母、数字或 _ 开头。",
                          "Use letters, numbers, spaces, - _ or . for the name, starting with a letter, number or _.")
            advancedOpen = true; render(); return
        }
        nameError = nil
        dismiss(self)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .cfShowOnboarding, object: nil, userInfo: ["remote": name, "step": "choose"])
        }
    }

    /// Snapshot hook: submit a connection name (only invalid ones — a valid one would close the sheet)
    func debugSubmitName(_ name: String) { nameField.stringValue = name; advancedOpen = true; setUpDrive() }

    /// 'it'\''s' style quoting: safe for any path inside a POSIX shell command
    static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private func runConfigInTerminal() {
        guard let path = engine.rclonePath else { return }
        // Same config file the app uses, so the new remote shows up after Refresh (paths single-quoted for the shell)
        var cmd = Self.shellQuote(path) + " config"
        if let cfg = engine.configPath { cmd += " --config " + Self.shellQuote(cfg) }
        let escaped = cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = "tell application \"Terminal\"\ndo script \"\(escaped)\"\nactivate\nend tell"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        try? p.run()
    }
}

import AppKit
import Combine
import UniformTypeIdentifiers

// MARK: - Google OAuth client credentials (your own key)

/// The user's own Google OAuth client (client_id + client_secret), from the client_secret_….json that
/// Google Cloud's "Download JSON" produces, or pasted by hand.
struct GoogleClientCredentials: Equatable {
    var clientID: String
    var clientSecret: String
    /// Google Cloud project id from the JSON ("installed.project_id"), used for console deep links
    var projectID: String? = nil

    static func clean(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
         .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’`,; "))
    }

    static func looksLikeClientID(_ s: String) -> Bool {
        let t = clean(s)
        return t.hasSuffix(".apps.googleusercontent.com") && t.count > 40 && !t.contains(" ")
    }

    enum SecretCheck { case ok, unusual, empty, isClientID }
    static func checkSecret(_ s: String, clientID: String) -> SecretCheck {
        let t = clean(s)
        if t.isEmpty { return .empty }
        if t == clean(clientID) || looksLikeClientID(t) { return .isClientID }
        return t.hasPrefix("GOCSPX-") && t.count > 20 ? .ok : .unusual
    }

    enum ParseError: Error { case notJSON, webClient, missing }

    /// {"installed": {...}} is a Desktop app client (what rclone needs); {"web": {...}} is a Web application client.
    static func parse(jsonData: Data) -> Result<GoogleClientCredentials, ParseError> {
        guard let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else { return .failure(.notJSON) }
        if let inst = obj["installed"] as? [String: Any] ?? (obj["client_id"] != nil ? obj : nil) {
            let id = clean(inst["client_id"] as? String ?? "")
            let secret = clean(inst["client_secret"] as? String ?? "")
            guard looksLikeClientID(id), !secret.isEmpty else { return .failure(.missing) }
            let project = clean(inst["project_id"] as? String ?? "")
            return .success(GoogleClientCredentials(clientID: id, clientSecret: secret, projectID: project.isEmpty ? nil : project))
        }
        if obj["web"] != nil { return .failure(.webClient) }
        return .failure(.missing)
    }

    /// Finds a client ID / secret in any text (e.g. the clipboard)
    static func scan(text: String) -> (id: String?, secret: String?) {
        if let d = text.data(using: .utf8), case .success(let c) = parse(jsonData: d) { return (c.clientID, c.clientSecret) }
        func first(_ pattern: String) -> String? {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let r = Range(m.range, in: text) else { return nil }
            return String(text[r])
        }
        return (first("[0-9]{6,}-[a-z0-9]{10,}\\.apps\\.googleusercontent\\.com"), first("GOCSPX-[A-Za-z0-9_\\-]{10,}"))
    }

    /// Shows only the ends so the full ID never appears in the UI or logs
    static func shortID(_ id: String) -> String {
        let head = id.components(separatedBy: ".apps.googleusercontent.com").first ?? id
        return head.count > 14 ? String(head.prefix(6)) + "…" + String(head.suffix(4)) : head
    }
}

// MARK: - Small pieces

/// Text with **bold** segments (exact button names stand out)
@MainActor
func richLabel(_ s: String, font: NSFont = Typo.body, color: NSColor = .secondaryLabelColor) -> NSTextField {
    let out = NSMutableAttributedString()
    let bold = NSFont.systemFont(ofSize: font.pointSize, weight: .semibold)
    for (i, part) in s.components(separatedBy: "**").enumerated() {
        out.append(NSAttributedString(string: part, attributes: [
            .font: i % 2 == 1 ? bold : font, .foregroundColor: i % 2 == 1 ? NSColor.labelColor : color,
        ]))
    }
    let l = makeLabel("", multiline: true)
    l.attributedStringValue = out
    return l
}

/// Round tick the user sets when a step is done
@MainActor
final class TickBox: ThemedBox {
    var isOn = false { didSet { restyle() } }
    var onToggle: ((Bool) -> Void)?
    private let check = NSImageView()

    init(title: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        boxRadius = 11; boxBorderWidth = 1.5
        check.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
        check.symbolConfiguration = .init(pointSize: 10.5, weight: .bold)
        check.contentTintColor = Theme.onAccent
        check.translatesAutoresizingMaskIntoConstraints = false
        addSubview(check)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22), heightAnchor.constraint(equalToConstant: 22),
            check.centerXAnchor.constraint(equalTo: centerXAnchor), check.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilityLabel(title)
        toolTip = L("做完了就打勾", "Tick when done")
        restyle()
    }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        isOn.toggle(); onToggle?(isOn)
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func accessibilityValue() -> Any? { isOn ? 1 : 0 }
    override func accessibilityPerformPress() -> Bool { isOn.toggle(); onToggle?(isOn); return true }
    private func restyle() {
        fillColor = isOn ? Theme.accent : .clear
        strokeColor = isOn ? nil : NSColor.tertiaryLabelColor
        check.isHidden = !isOn
    }
}

// MARK: - Wizard: use your own Google key

/// A checklist in the order Google Cloud wants it (enable API → Auth Platform → Desktop client → Publish),
/// then import the JSON (auto-detected in Downloads) and sign in. The current connection is only replaced
/// after the new key passes a test.
@MainActor
final class ClientSetupVC: NSViewController, NSTextFieldDelegate {
    let engine: QueueEngine
    /// Called after a successful connect with the remote name (onboarding moves on; otherwise a Done state shows)
    var onConnected: ((String) -> Void)?

    private let preselect: String?
    private let prefill: GoogleClientCredentials?
    private let prefillSource: String?
    private let autoConnect: Bool
    private let openedAt = Date()

    private enum ConnectState { case idle, running, failed(message: String, diagnosis: GoogleDiagnosis?, unverified: String?), done(String) }
    private var state: ConnectState = .idle

    private var stack: NSStackView!
    private var scroll: NSScrollView!
    private var footerHost = NSView()
    private let idField = NSTextField(string: "")
    private let secretField = NSSecureTextField(string: "")
    private let idCheck = makeLabel("", size: 11, color: .secondaryLabelColor)
    private let secretCheck = makeLabel("", size: 11, color: .secondaryLabelColor)
    private var importNote: (String, NSColor)?
    private let remotePopup = NSPopUpButton()
    private var targetNames: [String] = []
    private var errorsOpen = false
    private var manualOpen = false
    private var signInView: SignInStatusView?
    private var connectBtn: CFButton?
    private var langObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()

    private var watcher: DownloadsWatcher?
    private var pollTimer: Timer?
    private var watcherCouldRead = true

    init(engine: QueueEngine, preselect: String? = nil, prefill: GoogleClientCredentials? = nil,
         prefillSource: String? = nil, autoConnect: Bool = false) {
        self.engine = engine; self.preselect = preselect
        self.prefill = prefill; self.prefillSource = prefillSource; self.autoConnect = autoConnect
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let o = langObserver { NotificationCenter.default.removeObserver(o) } }

    override func loadView() {
        // 760 pt tall at most, but never taller than the screen or (much) taller than the window it hangs from:
        // the checklist scrolls and the footer stays visible
        var h: CGFloat = 760
        if let screenH = NSScreen.main?.visibleFrame.height { h = min(h, screenH - 120) }
        if let parentH = (NSApp.keyWindow ?? NSApp.mainWindow)?.frame.height { h = min(h, max(560, parentH - 40)) }
        let root = BackdropView(frame: NSRect(x: 0, y: 0, width: 720, height: h.rounded()))
        view = root
        preferredContentSize = root.frame.size
    }

    // MARK: Ticks (persisted so the checklist survives closing the window)

    private static let ticksKey = "cf.clientSetup.ticks"
    private var ticks: Set<Int> {
        get { Set((Prefs.array(forKey: Self.ticksKey) as? [Int]) ?? []) }
        set { Prefs.set(Array(newValue).sorted(), forKey: Self.ticksKey) }
    }
    private func setTick(_ n: Int, _ on: Bool) { var t = ticks; if on { t.insert(n) } else { t.remove(n) }; ticks = t }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L("用你自己的 Google 通道", "Use your own Google key")
        let (sc, st) = makeSheetScroll(inset: 32, top: 26)
        scroll = sc; stack = st
        footerHost.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(sc); view.addSubview(footerHost)
        NSLayoutConstraint.activate([
            sc.topAnchor.constraint(equalTo: view.topAnchor), sc.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            sc.trailingAnchor.constraint(equalTo: view.trailingAnchor), sc.bottomAnchor.constraint(equalTo: footerHost.topAnchor),
            footerHost.leadingAnchor.constraint(equalTo: view.leadingAnchor), footerHost.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footerHost.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        idField.placeholderString = "1234567890-abc….apps.googleusercontent.com"
        secretField.placeholderString = "GOCSPX-…"
        for f in [idField, secretField] as [NSTextField] {
            f.delegate = self
            f.font = Theme.mono(12)
            f.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }
        remotePopup.onAction { [weak self] in self?.render() }
        rebuildTargets()
        if let c = prefill {
            idField.stringValue = c.clientID
            secretField.stringValue = c.clientSecret
            if let p = c.projectID { GoogleConsole.projectID = p }
            importNote = (L("已从「\(prefillSource ?? "JSON")」导入。", "Imported from “\(prefillSource ?? "JSON")”."), .systemGreen)
            setTick(3, true); setTick(5, true)
        } else if let r = engine.remote(named: targetName), r.usesOwnClient, let id = r.clientID {
            idField.stringValue = id
        }
        langObserver = NotificationCenter.default.addObserver(forName: .cfLanguageChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.render() }
        }
        engine.uiChange.sink { [weak self] in
            guard let self, case .idle = self.state else { return }
            self.syncConnectEnabled()
        }.store(in: &cancellables)
        // Tests point CLOUDFERRY_DOWNLOADS_DIR at a temp folder: watch it straight away
        if ProcessInfo.processInfo.environment["CLOUDFERRY_DOWNLOADS_DIR"] != nil { startWatchingDownloads() }
        render()
        if autoConnect, prefill != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, !self.engine.connecting, self.validate() else { return }
                self.startConnect()
            }
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        // Look for the JSON in Downloads the whole time the checklist is open (not needed when one came with it)
        if prefill == nil { startWatchingDownloads() }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        pollTimer?.invalidate(); pollTimer = nil
        signInView?.stop()
        if case .running = state { engine.cancelConnect(owner: self) }
    }

    // MARK: Layout

    private func add(_ v: NSView, after: CGFloat? = nil) {
        stack.addArrangedSubview(v)
        v.leadingAnchor.constraint(equalTo: stack.leadingAnchor).isActive = true
        v.trailingAnchor.constraint(equalTo: stack.trailingAnchor).isActive = true
        if let after { stack.setCustomSpacing(after, after: v) }
    }

    private func render() {
        let y = scroll.contentView.bounds.origin.y
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        signInView?.stop(); signInView = nil

        let t = makeLabel(L("用你自己的 Google 通道", "Use your own Google key"), multiline: true)
        t.font = .systemFont(ofSize: 24, weight: .heavy)
        add(t, after: 6)
        add(wrapLabel(L("一次设置，约 5 分钟，免费。这个通道只有你在用，Google 不会像对公用通道那样限速。网盘里的文件、备份文件夹、队列和历史记录都不受影响。",
                        "Once, about 5 minutes, free. Only you use this key, so Google doesn't throttle it the way it throttles the shared one. Your files, backup folders, queue and history stay as they are."),
                      font: Typo.body, color: .secondaryLabelColor), after: 16)
        add(BannerView(kind: .warning,
                       title: L("浏览器里登录了好几个 Google 账号？", "Signed in to several Google accounts in your browser?"),
                       message: L("Google Cloud 右上角的头像要是你要备份到的那个账号。最省事的办法：在只登录了这个账号的浏览器窗口里打开下面的链接。",
                                  "The avatar at the top right of Google Cloud must be the account you back up to. Easiest: open the links below in a browser window where only that account is signed in.")),
            after: 10)
        let projectRow: NSView
        if let p = GoogleConsole.projectID {
            projectRow = hstack([osdLabel(L("项目", "Project")), Pill(p, tint: Theme.accent, symbol: "folder"),
                                 captionLabel(L("链接会直接打开这个项目。", "Links open this project."), maxWidth: nil), flexibleSpacer()], spacing: 8)
        } else {
            projectRow = captionLabel(L("还没有 Google Cloud 项目？第 1 步打开的页面会先让你新建一个，名字随意。",
                                        "No Google Cloud project yet? The page in step 1 asks you to create one first — any name works."), maxWidth: nil)
        }
        add(projectRow, after: 18)

        let tk = ticks
        add(stepCard(1, title: L("启用 Google Drive API", "Turn on the Google Drive API"),
                     text: L("打开页面，点「**启用 Enable**」。如果显示「**管理 Manage**」，说明已经启用了。",
                             "Open the page and click **Enable**. If it says **Manage**, it's already on."),
                     page: .enableAPI, ticked: tk.contains(1)), after: 10)
        add(stepCard(2, title: L("设置 Google Auth Platform", "Set up Google Auth Platform"),
                     text: L("点「**开始 Get started**」，应用名称填 CloudFerry、选你的邮箱，受众选「**外部 External**」，同意条款后点「**创建 Create**」。已经看到概览页面就说明做过了。",
                             "Click **Get started**, name it CloudFerry and pick your email, choose **External**, agree, then click **Create**. If you see an overview page instead, it's already done."),
                     page: .authOverview, ticked: tk.contains(2)), after: 10)
        add(stepCard(3, title: L("新建「桌面应用」客户端并下载 JSON", "Create a Desktop client and download its JSON"),
                     text: L("应用类型选「**桌面应用 Desktop app**」，点「**创建 Create**」，再在弹窗里点「**下载 JSON Download JSON**」。密钥只显示这一次。",
                             "Choose **Desktop app** as the application type, click **Create**, then click **Download JSON** in the dialog. The secret is shown only this once."),
                     page: .createClient, ticked: tk.contains(3), extra: watcherLine()), after: 10)
        add(stepCard(4, title: L("发布应用", "Publish the app"),
                     text: L("在「目标对象 Audience」页点「**发布应用 Publish app**」→「**确认 Confirm**」，状态应显示「**正式版 In production**」。停在「测试 Testing」的话，每 7 天就会被登出一次。",
                             "On Audience click **Publish app**, then **Confirm** — the status should read **In production**. Left in Testing, Google signs CloudFerry out every 7 days."),
                     page: .audience, ticked: tk.contains(4), extra: publishExtra()), after: 10)
        add(importCard(ticked: tk.contains(5)), after: 10)
        add(connectCard(), after: 18)
        add(errorsSection())

        let close = CFButton(L("关闭", "Close"), style: .secondary) { [weak self] in self.map { $0.dismiss($0) } }
        close.keyEquivalent = "\u{1b}"
        let guide = CFButton(L("图文教程", "Illustrated guide"), style: .plain, size: .small, symbol: "book") { NSWorkspace.shared.open(HelpLinks.googleSetupGuide) }
        var right: [NSView] = []
        switch state {
        case .done:
            let done = CFButton(L("完成", "Done"), style: .primary, size: .large, symbol: "checkmark") { [weak self] in self.map { $0.dismiss($0) } }
            done.keyEquivalent = "\r"
            right = [done]
            connectBtn = nil
        case .running:
            right = [waitingForSignInLabel()]
            connectBtn = nil
        case .idle, .failed:
            let b = CFButton(L("连接并登录", "Connect & sign in"), style: .primary, size: .large, symbol: "arrow.up.forward.app") { [weak self] in self?.startConnect() }
            b.keyEquivalent = "\r"
            connectBtn = b
            right = [b]
        }
        setFooter(left: [close, guide], right: right)
        validate()
        view.layoutSubtreeIfNeeded()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func setFooter(left: [NSView], right: [NSView]) {
        footerHost.subviews.forEach { $0.removeFromSuperview() }
        let line = HairlineView()
        let row = hstack(left + [flexibleSpacer()] + right, spacing: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        footerHost.addSubview(line); footerHost.addSubview(row)
        NSLayoutConstraint.activate([
            line.topAnchor.constraint(equalTo: footerHost.topAnchor), line.leadingAnchor.constraint(equalTo: footerHost.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: footerHost.trailingAnchor),
            row.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 14), row.bottomAnchor.constraint(equalTo: footerHost.bottomAnchor, constant: -16),
            row.leadingAnchor.constraint(equalTo: footerHost.leadingAnchor, constant: 28), row.trailingAnchor.constraint(equalTo: footerHost.trailingAnchor, constant: -28),
        ])
    }

    /// One checklist step: tick · STEP 0n · title · [Open this page] / one sentence with the exact button names
    private func stepCard(_ n: Int, title: String, text: String, page: GoogleConsole.Page?, ticked: Bool, extra: NSView? = nil) -> NSView {
        let card = CardBox(title: nil)
        card.stack.spacing = 8
        let tick = TickBox(title: title)
        tick.isOn = ticked
        tick.onToggle = { [weak self] on in self?.setTick(n, on) }
        let num = osdLabel(String(format: L("第 %02d 步", "Step %02d"), n), color: ticked ? Theme.accent : .tertiaryLabelColor)
        let t = makeLabel(title, multiline: true); t.font = .systemFont(ofSize: 14, weight: .semibold)
        if ticked { t.textColor = .secondaryLabelColor }
        let head = vstack([num, t], spacing: 2)
        t.widthAnchor.constraint(equalTo: head.widthAnchor).isActive = true
        head.setContentHuggingPriority(.defaultLow, for: .horizontal)
        var top: [NSView] = [tick, head]
        if let page {
            top.append(CFButton(L("打开这个页面", "Open this page"), style: .secondary, size: .small, symbol: "arrow.up.right") { [weak self] in
                self?.openConsole(page, step: n)
            })
        }
        card.addRow(fillRow(top, fill: head, alignment: .centerY))
        var body: [NSView] = [richLabel(text, font: NSFont.systemFont(ofSize: 12.5))]
        if let extra { body.append(extra) }
        let col = vstack(body, spacing: 10)
        for v in body { v.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true }
        let indent = NSView(); indent.translatesAutoresizingMaskIntoConstraints = false
        indent.widthAnchor.constraint(equalToConstant: 22).isActive = true
        card.addRow(fillRow([indent, col], fill: col))
        return card
    }

    private func openConsole(_ page: GoogleConsole.Page, step: Int) {
        NSWorkspace.shared.open(GoogleConsole.url(page))
        startWatchingDownloads()   // normally already running since the window opened
    }

    private func watcherLine() -> NSView? {
        guard let w = watcher else { return nil }
        if !w.canRead {
            // macOS privacy: CloudFerry wasn't allowed to look in Downloads
            let ic = symbolView("lock.fill", color: .systemOrange, size: 11)!
            let l = captionLabel(L("CloudFerry 看不到“\(w.directory.lastPathComponent)”文件夹，没法自动导入。请用下面的「选择文件…」，或者在隐私设置里允许 CloudFerry 访问“下载”文件夹。",
                                   "CloudFerry can't see your “\(w.directory.lastPathComponent)” folder, so it can't import automatically. Use Choose file… below, or allow CloudFerry to access Downloads in Privacy settings."),
                                 maxWidth: nil, color: .systemOrange)
            let open = CFButton(L("打开隐私设置", "Open Privacy settings"), style: .plain, size: .small, symbol: "arrow.up.right") {
                NSWorkspace.shared.open(HelpLinks.privacySettings)
            }
            let col = vstack([l, open], spacing: 4)
            l.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
            return fillRow([ic, col], fill: col, spacing: 8, alignment: .firstBaseline)
        }
        let dot = themedBox(fill: Theme.accent, radius: 3.5, border: 0)
        dot.widthAnchor.constraint(equalToConstant: 7).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 7).isActive = true
        let l = captionLabel(L("正在“\(w.directory.lastPathComponent)”文件夹里等 client_secret_….json，下载好会自动导入（只读取这一个文件）。",
                               "Watching “\(w.directory.lastPathComponent)” for client_secret_….json — it's imported automatically (only that file is read)."), maxWidth: nil)
        return fillRow([dot, l], fill: l, spacing: 8, alignment: .centerY)
    }

    private func publishExtra() -> NSView {
        let col = NSStackView(); col.orientation = .vertical; col.alignment = .leading; col.spacing = 6
        let intro = captionLabel(L("如果 Google 要求填写主页、隐私政策或授权域名，可以用 CloudFerry 的公开页面：",
                                   "If Google asks for a home page, privacy policy or authorized domain, you can use CloudFerry's public pages:"), maxWidth: nil)
        col.addArrangedSubview(intro)
        intro.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        for (label, value) in [(L("主页", "Home page"), HelpLinks.homePage), (L("隐私政策", "Privacy policy"), HelpLinks.privacyPage),
                               (L("授权域名", "Authorized domain"), HelpLinks.authorizedDomain)] {
            let k = makeLabel(label, color: .tertiaryLabelColor); k.font = Typo.caption
            k.widthAnchor.constraint(equalToConstant: 108).isActive = true
            let v = makeLabel(value, color: .secondaryLabelColor, mono: true); v.font = Theme.mono(11)
            v.isSelectable = true; v.lineBreakMode = .byTruncatingMiddle
            v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let copy = CFButton(L("拷贝", "Copy"), style: .plain, size: .small, symbol: "doc.on.doc")
            copy.onAction { [weak copy] in
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string)
                copy?.setTitle(L("已拷贝", "Copied"))
            }
            let row = hstack([k, v, flexibleSpacer(), copy], spacing: 8)
            col.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        }
        let skip = richLabel(L("「**数据访问 Data Access**」页面可以跳过：登录时 CloudFerry 会自己申请 Google Drive 权限。",
                               "You can skip **Data Access** — CloudFerry asks for Google Drive access when you sign in."),
                             font: Typo.caption, color: .tertiaryLabelColor)
        col.addArrangedSubview(skip)
        skip.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        return col
    }

    // MARK: Step 5: import

    private func importCard(ticked: Bool) -> NSView {
        let card = CardBox(title: nil)
        card.stack.spacing = 10
        let tick = TickBox(title: L("导入 JSON", "Import the JSON"))
        tick.isOn = ticked
        tick.onToggle = { [weak self] on in self?.setTick(5, on) }
        let num = osdLabel(String(format: L("第 %02d 步", "Step %02d"), 5), color: ticked ? Theme.accent : .tertiaryLabelColor)
        let t = makeLabel(L("把下载的 JSON 交给 CloudFerry", "Give CloudFerry the JSON you downloaded"), multiline: true)
        t.font = .systemFont(ofSize: 14, weight: .semibold)
        let head = vstack([num, t], spacing: 2)
        card.addRow(fillRow([tick, head], fill: head, alignment: .centerY))

        let drop = DropView()
        drop.translatesAutoresizingMaskIntoConstraints = false
        drop.heightAnchor.constraint(equalToConstant: 76).isActive = true
        let dropLabel = makeLabel(L("把 client_secret_….json 拖到这里", "Drop client_secret_….json here"), size: 13, weight: .medium, color: .secondaryLabelColor)
        let pickBtn = CFButton(L("选择文件…", "Choose file…"), style: .secondary, size: .small) { [weak self] in self?.pickFile() }
        let pasteBtn = CFButton(L("从剪贴板粘贴", "Paste from clipboard"), style: .plain, size: .small, symbol: "doc.on.clipboard") { [weak self] in self?.pasteFromClipboard() }
        let dropInner = vstack([dropLabel, hstack([pickBtn, pasteBtn], spacing: 6)], spacing: 6, alignment: .centerX)
        dropInner.translatesAutoresizingMaskIntoConstraints = false
        drop.addSubview(dropInner)
        NSLayoutConstraint.activate([dropInner.centerXAnchor.constraint(equalTo: drop.centerXAnchor),
                                     dropInner.centerYAnchor.constraint(equalTo: drop.centerYAnchor)])
        drop.onDrop = { [weak self] urls in self?.importFiles(urls) }
        card.addRow(drop)
        if let (text, color) = importNote {
            let sym = color == .systemGreen ? "checkmark.circle.fill" : (color == .systemRed ? "xmark.octagon.fill" : "info.circle.fill")
            let note = makeLabel(text, color: color, multiline: true); note.font = Typo.caption
            card.addRow(hstack([symbolView(sym, color: color, size: 12)!, note], spacing: 6, alignment: .firstBaseline))
        }
        // The fields: shown when filled or when the user wants to type them
        let filled = !idField.stringValue.isEmpty || !secretField.stringValue.isEmpty
        if filled || manualOpen {
            card.addRow(fieldRow(L("客户端 ID", "Client ID"), idField, idCheck))
            card.addRow(fieldRow(L("客户端密钥", "Client secret"), secretField, secretCheck))
        } else {
            let manual = CFButton(L("手动填写客户端 ID 和密钥", "Enter the client ID and secret by hand"), style: .plain, size: .small, symbol: "chevron.right") { [weak self] in
                self?.manualOpen = true; self?.render()
            }
            card.addRow(hstack([manual, flexibleSpacer()]))
        }
        return card
    }

    private func fieldRow(_ title: String, _ field: NSTextField, _ check: NSTextField) -> NSView {
        let l = makeLabel(title, size: 13, weight: .medium)
        l.widthAnchor.constraint(equalToConstant: 96).isActive = true
        let col = vstack([field, check], spacing: 3)
        field.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        return fillRow([l, col], fill: col, spacing: 8)
    }

    // MARK: Step 6: connect

    private func connectCard() -> NSView {
        let card = CardBox(title: nil)
        card.stack.spacing = 10
        let num = osdLabel(String(format: L("第 %02d 步", "Step %02d"), 6), color: Theme.accent)
        let t = makeLabel(L("连接并登录", "Connect and sign in"), multiline: true); t.font = .systemFont(ofSize: 14, weight: .semibold)
        remotePopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        var isRunning = false
        if case .running = state { isRunning = true }
        remotePopup.isEnabled = !isRunning
        let target = osdLabel(L("连接", "Connection"))
        card.addRow(hstack([vstack([num, t], spacing: 2), flexibleSpacer(), target, remotePopup], spacing: 10))
        card.addRow(currentLine())

        switch state {
        case .idle:
            card.addRow(richLabel(L("浏览器会打开 Google 登录页。因为这个通道只有你在用，Google 会显示「**Google 尚未验证此应用**」——这是正常的：点「**高级**」→「**转至 …（不安全）**」，勾选「**查看、修改、创建和删除您的所有 Google 云端硬盘文件**」，再点「**继续**」。",
                                    "Your browser opens Google's sign-in. Because only you use this key, Google shows “**Google hasn't verified this app**” — that's expected: click **Advanced** → **Go to … (unsafe)**, tick “**See, edit, create and delete all of your Google Drive files**”, then click **Continue**."),
                                  font: NSFont.systemFont(ofSize: 12.5)))
            card.addRow(captionLabel(L("放心：登录没完成或新通道测试不通过时，原来的连接原样保留；测试通过才替换。",
                                       "Safe: if sign-in doesn't finish or the new key fails its test, the current connection is kept as is. It's only replaced after a passing test."), maxWidth: nil, color: .tertiaryLabelColor))
        case .running:
            let sv = SignInStatusView(engine: engine, ownKey: true, owner: self)
            sv.onCancel = { [weak self] in guard let self else { return }; self.engine.cancelConnect(owner: self) }
            sv.onBrowserError = { [weak self] d in guard let self else { return }; self.engine.cancelConnect(owner: self, diagnosis: d) }
            signInView = sv
            card.addRow(sv)
            sv.start()
        case .failed(let message, let diagnosis, let unverified):
            var buttons: [NSView] = []
            if let d = diagnosis, let ft = d.fixTitle, d.fix != .retry, d.fix != .ownKeyWizard {
                buttons.append(CFButton(ft, style: .primary, size: .small) { [weak self] in
                    guard let self else { return }
                    performGoogleFix(d.fix, from: self, engine: self.engine, remote: self.targetName) { [weak self] in self?.startConnect() }
                })
            }
            if let r = unverified {
                buttons.append(CFButton(L("再测试一次", "Test again"), style: .secondary, size: .small, symbol: "arrow.clockwise") { [weak self] in self?.testAgain(r) })
            }
            let title = diagnosis?.title ?? (message.components(separatedBy: "\n").first ?? message)
            let detail = diagnosis?.detail ?? L("常见原因：还没「发布应用」、在浏览器里点了取消、密钥填错。改好后再点「连接并登录」。",
                                                "Common causes: the app isn't published, Cancel was clicked in the browser, or the secret is wrong. Fix it and click Connect & sign in again.")
            card.addRow(diagnosisCard(title: title, detail: detail, raw: diagnosis == nil ? message : nil, buttons: buttons,
                                      tint: unverified != nil ? .systemOrange : .systemRed))
        case .done(let detail):
            card.addRow(diagnosisCard(title: L("已切换到你自己的通道", "Now using your own key"),
                                      detail: L("「\(targetName)」现在用你自己的通道。", "“\(targetName)” now uses your own key.") + (detail.isEmpty ? "" : "\n" + detail),
                                      raw: nil, buttons: [], tint: .systemGreen))
        }
        return card
    }

    private func currentLine() -> NSView {
        let l: NSTextField
        if let r = engine.remote(named: targetName) {
            if r.usesOwnClient {
                l = captionLabel(L("现在：已经在用你自己的通道（\(GoogleClientCredentials.shortID(r.clientID ?? ""))）。导入另一个客户端就会换过去。",
                                   "Now: already on your own key (\(GoogleClientCredentials.shortID(r.clientID ?? ""))). Import a different client to switch to it."),
                                 maxWidth: nil, color: .systemGreen)
            } else {
                l = captionLabel(L("现在：rclone 公用通道 → 将换成你自己的通道。", "Now: rclone's shared key → switches to your own."), maxWidth: nil, color: .systemOrange)
            }
        } else {
            l = captionLabel(L("还没有这个连接，会新建一个并设为默认备份目的地。", "This connection doesn't exist yet; it's created and becomes the default backup destination."), maxWidth: nil)
        }
        return l
    }

    // MARK: Errors, in the order people hit them

    private func errorsSection() -> NSView {
        let card = CardBox(title: nil)
        card.stack.spacing = 10
        let toggle = CFButton(L("Google 显示错误？", "Google shows an error?"), style: .plain, size: .small,
                              symbol: errorsOpen ? "chevron.down" : "chevron.right") { [weak self] in
            self?.errorsOpen.toggle(); self?.render()
        }
        card.addRow(hstack([toggle, flexibleSpacer(), captionLabel(L("按出现顺序", "In the order people hit them"), maxWidth: nil, color: .tertiaryLabelColor)]))
        guard errorsOpen else { return card }
        let codes: [GoogleDiagnosis.Code] = [.invalidClient, .accessBlocked, .redirectMismatch, .orgInternal, .adminPolicy, .unverified]
        for (i, c) in codes.enumerated() {
            let d = QueueEngine.make(c, ownKey: true)
            card.addDivider()
            // Google's error texts are long: wrap them inside the column instead of widening the sheet
            let err = makeLabel(d.errorText, color: .systemRed, multiline: true, mono: true); err.font = Theme.mono(11.5, .medium)
            err.isSelectable = true
            let title = makeLabel(d.title, multiline: true); title.font = .systemFont(ofSize: 13, weight: .semibold)
            let detail = wrapLabel(d.detail, font: Typo.caption, color: .secondaryLabelColor)
            let col = vstack([err, title, detail], spacing: 3)
            for v in [err, title, detail] { v.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true }
            col.setContentHuggingPriority(.defaultLow, for: .horizontal)
            var row: [NSView] = [osdLabel(String(format: "%02d", i + 1)), col]
            if case .openURL(let u) = d.fix, let ft = d.fixTitle {
                row.append(CFButton(ft, style: .secondary, size: .small, symbol: "arrow.up.right") { NSWorkspace.shared.open(u) })
            }
            card.addRow(fillRow(row, fill: col))
        }
        return card
    }

    // MARK: Targets

    private func rebuildTargets() {
        let drives = engine.remotes.filter { $0.isDrive }.map { $0.name }
        targetNames = drives
        if let p = preselect, !targetNames.contains(p) { targetNames.append(p) }
        if targetNames.isEmpty { targetNames = ["gdrive"] }
        remotePopup.removeAllItems()
        for n in targetNames { remotePopup.addItem(withTitle: drives.contains(n) ? n : n + L("（新建）", " (new)")) }
        let dest = engine.defaultDestRemote.map(RemoteSpec.base)   // a Shared drive default belongs to its account
        let want = preselect ?? (drives.contains(dest ?? "") ? dest : nil)
            ?? engine.remotes.first(where: { $0.isDrive && !$0.usesOwnClient })?.name
        if let want, let i = targetNames.firstIndex(of: want) { remotePopup.selectItem(at: i) }
    }

    private var targetName: String { targetNames[safe: remotePopup.indexOfSelectedItem] ?? "gdrive" }

    // MARK: Import

    private func pickFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        if let d = DownloadsWatcher.defaultDirectory { panel.directoryURL = d }
        panel.message = L("选择 Google 下载的 client_secret_….json", "Choose the client_secret_….json downloaded from Google")
        guard let win = view.window else { return }
        panel.beginSheetModal(for: win) { [weak self] resp in
            if resp == .OK, let u = panel.url { self?.importFiles([u]) }
        }
    }

    /// Imports the first .json; `found` = picked up automatically from Downloads
    func importFiles(_ urls: [URL], found: Bool = false) {
        defer { render() }
        guard let u = urls.first(where: { $0.pathExtension.lowercased() == "json" }) else {
            importNote = (L("请拖入 .json 文件（Google 控制台里「下载 JSON」得到的）。", "Please drop a .json file (from Download JSON in Google Cloud)."), .systemRed)
            return
        }
        let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size < 64_000, let data = try? Data(contentsOf: u) else {
            importNote = (L("读不了这个文件。", "Couldn't read this file."), .systemRed); return
        }
        switch GoogleClientCredentials.parse(jsonData: data) {
        case .success(let c):
            idField.stringValue = c.clientID
            secretField.stringValue = c.clientSecret
            if let p = c.projectID { GoogleConsole.projectID = p }
            setTick(3, true); setTick(5, true)
            importNote = found
                ? (L("在下载文件夹里找到「\(u.lastPathComponent)」，已导入。用完可以删掉这个文件（凭据会保存在 rclone 配置里）。",
                     "Found “\(u.lastPathComponent)” in Downloads and imported it. You can delete the file afterwards (the credentials are saved in rclone's config)."), .systemGreen)
                : (L("已从「\(u.lastPathComponent)」导入。用完可以删掉这个文件（凭据会保存在 rclone 配置里）。",
                     "Imported from “\(u.lastPathComponent)”. You can delete the file afterwards (the credentials are saved in rclone's config)."), .systemGreen)
        case .failure(.webClient):
            importNote = (L("这是「网页应用 Web application」类型的客户端，会出现 redirect_uri_mismatch。请新建一个「桌面应用 Desktop app」类型的客户端，再下载它的 JSON。",
                            "This is a “Web application” client — it fails with redirect_uri_mismatch. Create a “Desktop app” client instead and download its JSON."), .systemRed)
        case .failure(.missing):
            importNote = (L("这个 JSON 里没有完整的客户端 ID 和密钥。Google 只在创建时显示一次密钥：在客户端详情页点「添加密钥 Add secret」，再下载 JSON。",
                            "This JSON lacks a full client ID and secret. Google shows the secret only once: on the client's page click Add secret, then download the JSON."), .systemRed)
        case .failure(.notJSON):
            importNote = (L("这不是 Google 的凭据 JSON。", "This isn't a Google credentials JSON."), .systemRed)
        }
    }

    private func pasteFromClipboard() {
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        let (id, secret) = GoogleClientCredentials.scan(text: text)
        if let id { idField.stringValue = id }
        if let secret { secretField.stringValue = secret }
        if id == nil && secret == nil {
            importNote = (L("剪贴板里没找到客户端 ID（…apps.googleusercontent.com）或密钥（GOCSPX-…）。", "No client ID (…apps.googleusercontent.com) or secret (GOCSPX-…) on the clipboard."), .systemOrange)
        } else {
            importNote = (L("已从剪贴板填入", "Filled from the clipboard:") + (id != nil ? L(" 客户端 ID", " client ID") : "") + (secret != nil ? L(" 密钥", " secret") : "")
                          + L("。Google 的拷贝按钮一次只拷贝一项，拷贝另一项后再点一次。", ". Google's copy buttons copy one value at a time — copy the other and click again."), .secondaryLabelColor)
        }
        manualOpen = true
        render()
    }

    func controlTextDidChange(_ obj: Notification) { validate() }

    // MARK: Downloads watcher (read-only, only files created after this window opened)

    private func startWatchingDownloads() {
        guard pollTimer == nil, let dir = DownloadsWatcher.defaultDirectory else { return }
        let isNew = watcher == nil
        if isNew { watcher = DownloadsWatcher(directory: dir, since: openedAt) }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.pollDownloads() } }
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
        if isNew, isViewLoaded { render() }
    }

    /// Checks Downloads once; imports the newest client_secret JSON (unless one is being signed in with)
    func pollDownloads() {
        guard let w = watcher else { return }
        let found = w.poll()
        if w.canRead != watcherCouldRead {
            // Privacy permission denied (or granted later): update the line under step 3
            watcherCouldRead = w.canRead
            if found.isEmpty { render() }
        }
        guard let u = found.last else { return }
        if case .running = state { return }
        importFiles([u], found: true)
    }

    // MARK: Validation

    @discardableResult
    private func validate() -> Bool {
        let id = GoogleClientCredentials.clean(idField.stringValue)
        let secret = GoogleClientCredentials.clean(secretField.stringValue)
        var ok = true
        if id.isEmpty { idCheck.stringValue = L("以 .apps.googleusercontent.com 结尾", "Ends with .apps.googleusercontent.com"); idCheck.textColor = .secondaryLabelColor; ok = false }
        else if GoogleClientCredentials.looksLikeClientID(id) { idCheck.stringValue = "✓ " + GoogleClientCredentials.shortID(id); idCheck.textColor = .systemGreen }
        else { idCheck.stringValue = L("不像客户端 ID：应以 .apps.googleusercontent.com 结尾", "Doesn't look like a client ID (should end with .apps.googleusercontent.com)"); idCheck.textColor = .systemRed; ok = false }

        switch GoogleClientCredentials.checkSecret(secret, clientID: id) {
        case .empty: secretCheck.stringValue = L("以 GOCSPX- 开头（不是客户端 ID）", "Starts with GOCSPX- (not the client ID)"); secretCheck.textColor = .secondaryLabelColor; ok = false
        case .isClientID: secretCheck.stringValue = L("这里填成了客户端 ID。密钥是另一串，以 GOCSPX- 开头。", "That's the client ID. The secret is a different string starting with GOCSPX-."); secretCheck.textColor = .systemRed; ok = false
        case .unusual: secretCheck.stringValue = L("通常以 GOCSPX- 开头，请确认没拷贝错", "Usually starts with GOCSPX- — double-check it"); secretCheck.textColor = .systemOrange
        case .ok: secretCheck.stringValue = "✓ GOCSPX-•••• (\(secret.count))"; secretCheck.textColor = .systemGreen
        }
        connectBtn?.isEnabled = ok && !engine.connecting
        return ok
    }

    private func syncConnectEnabled() { connectBtn?.isEnabled = validate() && !engine.connecting }

    // MARK: Connect

    private func startConnect() {
        guard validate() else {
            importNote = (L("先导入 JSON，或者填好客户端 ID 和密钥。", "Import the JSON first, or fill in the client ID and secret."), .systemOrange)
            manualOpen = true
            render(); return
        }
        let name = targetName
        let id = GoogleClientCredentials.clean(idField.stringValue)
        let secret = GoogleClientCredentials.clean(secretField.stringValue)
        state = .running
        render()
        engine.connectDrive(name: name, clientID: id, clientSecret: secret, useOwnClientID: true, owner: self) { [weak self] ok in
            guard let self else { return }
            if ok { self.succeeded(name: name, detail: self.engine.lastConnectDetail ?? "") }
            else {
                self.state = .failed(message: self.engine.lastConnectFailure ?? L("没有完成。", "Didn't complete."),
                                     diagnosis: self.engine.lastConnectDiagnosis, unverified: self.engine.lastConnectUnverifiedRemote)
                self.rebuildTargetsKeepingSelection(name)
                self.render()
            }
        }
        // connectDrive can refuse synchronously (e.g. a transfer is using this connection)
        if !engine.connecting, case .running = state {
            state = .failed(message: engine.lastConnectFailure ?? L("没有开始。", "Didn't start."), diagnosis: engine.lastConnectDiagnosis, unverified: nil)
            render()
        }
    }

    private func testAgain(_ remote: String) {
        Task { @MainActor in
            let r = await engine.retestConnection(remote: remote)
            if r.ok { self.succeeded(name: remote, detail: r.message) }
            else { self.state = .failed(message: r.message, diagnosis: r.diagnosis, unverified: remote); self.render() }
        }
    }

    private func succeeded(name: String, detail: String) {
        for n in 1...5 { setTick(n, true) }
        rebuildTargetsKeepingSelection(name)
        if let cb = onConnected {
            dismiss(self)
            cb(name)
            return
        }
        state = .done(detail)
        render()
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { fadeIn(stack, duration: 0.2) }
    }

    private func rebuildTargetsKeepingSelection(_ name: String) {
        rebuildTargets()
        if let i = targetNames.firstIndex(of: name) { remotePopup.selectItem(at: i) }
    }

    // MARK: Test / snapshot hooks

    var debugFields: (id: String, secret: String, note: String?) { (idField.stringValue, secretField.stringValue, importNote?.0) }
    var isWatchingDownloads: Bool { watcher != nil && pollTimer != nil }
    var debugWatcherCanRead: Bool { watcher?.canRead ?? true }
    /// Snapshot hook: the line shown when macOS doesn't let CloudFerry look in Downloads (no real folder is read)
    func debugShowDownloadsDenied() {
        watcher = DownloadsWatcher(directory: URL(fileURLWithPath: "/private/var/empty/cf-snapshot-no-access/Downloads", isDirectory: true), since: openedAt)
        _ = watcher?.poll()
        render()
    }
    func debugStartWatching() { startWatchingDownloads() }
    func debugShow(errorsOpen open: Bool, failure: GoogleDiagnosis? = nil, running: Bool = false) {
        errorsOpen = open
        if let failure { state = .failed(message: failure.message, diagnosis: failure, unverified: nil) }
        render()
        if running {
            state = .running; render()
            signInView?.stop()
            signInView?.debugShow(elapsed: 64, url: URL(string: "http://127.0.0.1:53682/auth?state=Xk3fQ9snapshotDemo"))
        }
    }
}

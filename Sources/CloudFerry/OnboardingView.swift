import AppKit
import Combine

// First-run onboarding and Google connection UI:
//   OnboardingVC      Welcome → Choose (Quick start / own key) → Sign in → Connected → Backup folder → Ready
//   SignInStatusView  live sign-in panel (auth link Open/Copy, elapsed time, "Stuck?" after 60 s, Cancel)
//   diagnosisCard     a failure explained in plain words with one fix button
//   ReauthorizeVC     one-button "Sign in to Google again" sheet that keeps the remote's key

extension Notification.Name {
    /// Post from anywhere to open the "Set Up Google Drive" flow. userInfo (all optional):
    ///   "urls": [URL]   items to queue for backup once connected (onboarding queues them on Finish)
    ///   "remote": String connection name to create / sign in again
    ///   "step": "welcome" | "choose"
    static let cfShowOnboarding = Notification.Name("cfShowOnboarding")
    /// Posted when onboarding finishes. userInfo: "remote": String, "folder": String, "queued": Int
    static let cfOnboardingFinished = Notification.Name("cfOnboardingFinished")
}

@MainActor private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

/// Multiline label that wraps inside stacks
@MainActor func wrapLabel(_ text: String, font: NSFont = Typo.body, color: NSColor = .labelColor) -> NSTextField {
    let l = makeLabel(text, color: color, multiline: true)
    l.font = font
    return l
}

/// Small sheet footer: hairline + buttons
@MainActor private func footerBar(left: [NSView], right: [NSView]) -> NSView {
    let bar = NSView(); bar.translatesAutoresizingMaskIntoConstraints = false
    let line = HairlineView()
    let row = hstack(left + [flexibleSpacer()] + right, spacing: 8)
    row.translatesAutoresizingMaskIntoConstraints = false
    bar.addSubview(line); bar.addSubview(row)
    NSLayoutConstraint.activate([
        line.topAnchor.constraint(equalTo: bar.topAnchor), line.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
        line.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
        row.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 14),
        row.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -16),
        row.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 28),
        row.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -28),
    ])
    return bar
}

/// Vertical scroll body for sheets (content pinned to the width, flipped so it starts at the top)
@MainActor func makeSheetScroll(inset: CGFloat = 32, top: CGFloat = 22) -> (NSScrollView, NSStackView) {
    let scroll = NSScrollView()
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.translatesAutoresizingMaskIntoConstraints = false
    let doc = FlippedView(); doc.translatesAutoresizingMaskIntoConstraints = false
    let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 14
    stack.translatesAutoresizingMaskIntoConstraints = false
    doc.addSubview(stack)
    scroll.documentView = doc
    NSLayoutConstraint.activate([
        doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
        doc.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
        doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
        stack.topAnchor.constraint(equalTo: doc.topAnchor, constant: top),
        stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -20),
        stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: inset),
        stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -inset),
    ])
    return (scroll, stack)
}

/// A horizontal row in which `fill` takes all the width the other views leave (NSStackView's default
/// gravity distribution would otherwise leave the slack at the end and wrap text at half width).
@MainActor
func fillRow(_ views: [NSView], fill: NSView, spacing: CGFloat = 12, alignment: NSLayoutConstraint.Attribute = .top) -> NSStackView {
    let row = hstack(views, spacing: spacing, alignment: alignment)
    row.distribution = .fill
    for v in views where v !== fill {
        v.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        (v as? NSStackView)?.setHuggingPriority(.defaultHigh, for: .horizontal)
    }
    fill.setContentHuggingPriority(.init(1), for: .horizontal)
    (fill as? NSStackView)?.setHuggingPriority(.init(1), for: .horizontal)
    return row
}

/// Footer status shown while rclone waits for the browser (instead of a disabled button, whose label is hard to read)
@MainActor
func waitingForSignInLabel() -> NSView {
    let sp = NSProgressIndicator(); sp.style = .spinning; sp.controlSize = .small
    sp.startAnimation(nil)
    let l = makeLabel(L("等待浏览器里完成登录…", "Waiting for you to finish in the browser…"), color: .secondaryLabelColor)
    l.font = .systemFont(ofSize: 13, weight: .medium)
    return hstack([sp, l], spacing: 8, alignment: .centerY)
}

// MARK: - Fix actions (shared by onboarding, wizard, reauthorize, Help)

/// `onConnected`: when the fix opens the own-key wizard, called with the remote name after it connects
/// (so the flow that hit the error moves on instead of staying on the failure screen).
@MainActor
func performGoogleFix(_ fix: GoogleDiagnosis.Fix, from vc: NSViewController, engine: QueueEngine,
                      remote: String?, retry: (() -> Void)?, onConnected: ((String) -> Void)? = nil) {
    switch fix {
    case .openURL(let u): NSWorkspace.shared.open(u)
    case .privacySettings: NSWorkspace.shared.open(HelpLinks.privacySettings)
    case .retry: retry?()
    case .signInAgain:
        if let retry { retry() }
        else if let r = remote, engine.remote(named: r) != nil { vc.presentAsSheet(ReauthorizeVC(engine: engine, remote: r)) }
        else { NotificationCenter.default.post(name: .cfShowOnboarding, object: nil) }
    case .ownKeyWizard:
        let wiz = ClientSetupVC(engine: engine, preselect: remote)
        wiz.onConnected = onConnected
        vc.presentAsSheet(wiz)
    case .none: break
    }
}

/// A failure explained: icon, title, one-sentence fix, the raw error (small), and buttons.
/// The icon follows the tint (red ✕, green ✓, orange ⚠, anything else ⓘ) unless `symbol` is given.
@MainActor
func diagnosisCard(title: String, detail: String, raw: String?, buttons: [NSView], tint: NSColor = .systemOrange,
                   symbol: String? = nil) -> NSView {
    let box = ThemedBox(); box.translatesAutoresizingMaskIntoConstraints = false
    box.fillColor = tint.withAlphaComponent(0.09); box.chamfer = 10; box.boxRadius = 10
    let sym: String
    if let symbol { sym = symbol }
    else if tint == .systemRed { sym = "xmark.octagon.fill" }
    else if tint == .systemGreen { sym = "checkmark.circle.fill" }
    else if tint == .systemOrange || tint == .systemYellow { sym = "exclamationmark.triangle.fill" }
    else { sym = "info.circle.fill" }
    let icon = symbolView(sym, color: tint, size: 15)!
    let t = wrapLabel(title, font: .systemFont(ofSize: 13.5, weight: .semibold))
    let dtl = wrapLabel(detail, font: Typo.caption, color: .secondaryLabelColor)
    var col: [NSView] = [t, dtl]
    if let raw, !raw.isEmpty {
        let r = makeLabel(QueueEngine.redactForDiagnostics(raw).trimmingCharacters(in: .whitespacesAndNewlines),
                          color: .tertiaryLabelColor, multiline: true, mono: true)
        r.font = Theme.mono(10.5); r.maximumNumberOfLines = 3; r.lineBreakMode = .byTruncatingTail
        r.isSelectable = true
        col.append(r)
    }
    if !buttons.isEmpty { col.append(hstack(buttons, spacing: 8)) }
    let v = vstack(col, spacing: 6)
    for x in v.arrangedSubviews where x is NSTextField { x.widthAnchor.constraint(equalTo: v.widthAnchor).isActive = true }
    v.setCustomSpacing(10, after: col[col.count - 2])
    // Icon pinned top-left; the text column takes the full remaining width of the card
    icon.translatesAutoresizingMaskIntoConstraints = false
    v.translatesAutoresizingMaskIntoConstraints = false
    box.addSubview(icon); box.addSubview(v)
    NSLayoutConstraint.activate([
        icon.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16),
        icon.topAnchor.constraint(equalTo: box.topAnchor, constant: 15),
        icon.widthAnchor.constraint(equalToConstant: 18),
        v.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
        v.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -16),
        v.topAnchor.constraint(equalTo: box.topAnchor, constant: 14),
        v.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -14),
    ])
    return box
}

// MARK: - Live sign-in panel

/// Shows what's happening while rclone waits for Google: the sign-in link (Open / Copy), elapsed time,
/// a "Stuck?" checklist (opens by itself after 60 s) and Cancel. Polls the engine once a second in all
/// run-loop modes, so it keeps ticking inside sheets and modal windows.
@MainActor
final class SignInStatusView: ThemedBox {
    private let engine: QueueEngine
    private let ownKey: Bool
    /// The sheet that started the sign-in (Cancel is only enabled while its sign-in waits for the browser)
    private weak var owner: AnyObject?
    var onCancel: (() -> Void)?
    /// The user picked the error Google shows in the browser: the host stops waiting and explains it
    var onBrowserError: ((GoogleDiagnosis) -> Void)?
    /// Shared key only: stop and switch to "Use your own Google key" (the way out when Google refuses the shared key)
    var onUseOwnKey: (() -> Void)?

    private let spinner = NSProgressIndicator()
    private let phase = makeLabel("", multiline: true)
    private let clock = makeLabel("00:00")
    private let link = makeLabel("", mono: true)
    private let openBtn = CFButton(L("打开", "Open"), style: .secondary, size: .small, symbol: "arrow.up.right")
    private let copyBtn = CFButton(L("拷贝链接", "Copy link"), style: .secondary, size: .small, symbol: "doc.on.doc")
    private let stuckToggle = CFButton(L("卡住了？", "Stuck?"), style: .plain, size: .small, symbol: "chevron.right")
    private let stuckPanel = NSStackView()
    private var cancelBtn: CFButton?
    private var errorPicker: CFButton?
    private var timer: Timer?
    private var stuckAutoOpened = false
    private var debugElapsed: TimeInterval?
    private var debugURL: URL?

    init(engine: QueueEngine, ownKey: Bool, owner: AnyObject? = nil) {
        self.engine = engine; self.ownKey = ownKey; self.owner = owner
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        fillColor = Theme.card; chamfer = 12; boxRadius = Theme.Radius.card; glassCapable = true
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        spinner.style = .spinning; spinner.controlSize = .small
        phase.font = .systemFont(ofSize: 13, weight: .medium)
        clock.font = Typo.osd(13, .semibold); clock.textColor = Theme.accent
        clock.setContentHuggingPriority(.required, for: .horizontal)
        clock.toolTip = L("已等待时间", "Time waiting")
        let top = hstack([spinner, phase, flexibleSpacer(), osdLabel(L("已等待", "Elapsed")), clock], spacing: 8, alignment: .centerY)

        link.font = Theme.mono(11.5); link.textColor = .secondaryLabelColor
        link.lineBreakMode = .byTruncatingMiddle; link.maximumNumberOfLines = 1; link.isSelectable = true
        link.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let linkBox = themedBox(fill: Theme.controlFill, radius: 7, border: 0)
        linkBox.chamfer = 6
        link.translatesAutoresizingMaskIntoConstraints = false
        linkBox.addSubview(link)
        NSLayoutConstraint.activate([
            link.leadingAnchor.constraint(equalTo: linkBox.leadingAnchor, constant: 10),
            link.trailingAnchor.constraint(equalTo: linkBox.trailingAnchor, constant: -10),
            link.centerYAnchor.constraint(equalTo: linkBox.centerYAnchor),
            linkBox.heightAnchor.constraint(equalToConstant: 26),
        ])
        linkBox.setContentHuggingPriority(.defaultLow, for: .horizontal)
        openBtn.onAction { [weak self] in if let u = self?.currentURL { NSWorkspace.shared.open(u) } }
        copyBtn.onAction { [weak self] in
            guard let self, let u = self.currentURL else { return }
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(u.absoluteString, forType: .string)
            self.copyBtn.setTitle(L("已拷贝", "Copied")); self.copyBtn.setSymbol("checkmark")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                self?.copyBtn.setTitle(L("拷贝链接", "Copy link")); self?.copyBtn.setSymbol("doc.on.doc")
            }
        }
        let linkRow = hstack([linkBox, openBtn, copyBtn], spacing: 8)
        let hint = wrapLabel(L("浏览器没弹出来就点「打开」。要用另一个浏览器（已登录对的 Google 账号的那个），点「拷贝链接」粘贴过去。",
                               "If no browser window opened, click Open. To use another browser — the one signed in to the right Google account — copy the link into it."),
                             font: Typo.caption, color: .secondaryLabelColor)

        stuckToggle.onAction { [weak self] in self?.setStuckOpen(self?.stuckPanel.isHidden ?? true, animated: true) }
        let cancel = CFButton(L("取消登录", "Cancel sign-in"), style: .secondary, size: .small) { [weak self] in self?.onCancel?() }
        cancelBtn = cancel
        let bottom = hstack([stuckToggle, flexibleSpacer(), cancel], spacing: 8)

        stuckPanel.orientation = .vertical; stuckPanel.alignment = .leading; stuckPanel.spacing = 10
        stuckPanel.isHidden = true
        let tips: [(String, String, String)] = [
            ("person.crop.circle.badge.questionmark", L("登录的 Google 账号不对？", "Wrong Google account?"),
             L("在 Google 页面上点「使用其他账号」；或者把链接拷贝到无痕窗口里打开。", "On Google's page choose “Use another account”, or copy the link into a private window.")),
            ("exclamationmark.shield", L("出现“Google 尚未验证此应用”", "“Google hasn't verified this app”"),
             ownKey ? L("用自己的通道时这是正常的：点「高级」→「转至 …（不安全）」。", "Expected with your own key: click Advanced → Go to … (unsafe).")
                    : L("点「高级」→「转至 …（不安全）」即可继续。", "Click Advanced → Go to … (unsafe) to continue.")),
            ("checkmark.square", L("勾选 Google 云端硬盘权限", "Tick the Google Drive box"),
             L("在权限页勾选「查看、修改、创建和删除您的所有 Google 云端硬盘文件」，否则 CloudFerry 无法上传。",
               "On the permissions page, tick “See, edit, create and delete all of your Google Drive files” — otherwise CloudFerry can't upload.")),
            ("network", L("防火墙、VPN 或安全软件", "Firewall, VPN or security app"),
             L("浏览器要能访问本机的 127.0.0.1:53682。暂时关掉 VPN、防火墙或安全软件，再试一次。",
               "The browser has to reach 127.0.0.1:53682 on this Mac. Pause the VPN, firewall or security app and try again.")),
        ]
        // Errors Google shows only in the browser (rclone never hears about them and just keeps waiting)
        let picker = CFButton(L("选择你看到的错误…", "Pick the error you see…"), style: .secondary, size: .small, symbol: "list.bullet")
        picker.onAction { [weak self] in self?.showErrorMenu() }
        errorPicker = picker
        var errorButtons: [NSView] = [picker]
        if !ownKey {
            errorButtons.append(CFButton(L("用我自己的通道…", "Use my own key…"), style: .plain, size: .small, symbol: "key") { [weak self] in
                self?.onUseOwnKey?()
            })
        }
        let errorTip = (
            "exclamationmark.bubble",
            L("Google 显示了错误页？", "Google shows an error page?"),
            ownKey ? L("比如 invalid_client、Access blocked、Error 400。CloudFerry 收不到这些错误，会一直等下去：选出你看到的那一个，就会告诉你怎么改。",
                       "Such as invalid_client, Access blocked or Error 400. CloudFerry can't see these and would keep waiting — pick the one you see and it tells you what to fix.")
                   : L("比如 invalid_client、Access blocked、Error 400。CloudFerry 收不到这些错误，会一直等下去：选出你看到的那一个。如果 Google 不再接受 rclone 公用通道，换成你自己的通道（约 5 分钟）就能解决。",
                       "Such as invalid_client, Access blocked or Error 400. CloudFerry can't see these and would keep waiting — pick the one you see. If Google no longer accepts rclone's shared key, your own key fixes it (about 5 minutes)."))
        // In the order people meet them: account picker → unverified screen / error page → permissions → network
        var allTips: [(String, String, String, NSView?)] = tips.map { ($0.0, $0.1, $0.2, nil) }
        allTips.insert((errorTip.0, errorTip.1, errorTip.2, hstack(errorButtons, spacing: 6)), at: min(2, allTips.count))
        for (sym, title, text, accessory) in allTips {
            let ic = symbolView(sym, color: Theme.accent, size: 13)!
            ic.translatesAutoresizingMaskIntoConstraints = false
            ic.widthAnchor.constraint(equalToConstant: 20).isActive = true
            let t = makeLabel(title); t.font = .systemFont(ofSize: 12.5, weight: .semibold)
            let d = wrapLabel(text, font: Typo.caption, color: .secondaryLabelColor)
            let col = vstack([t, d] + (accessory.map { [$0] } ?? []), spacing: 2)
            if let accessory { col.setCustomSpacing(8, after: d); col.setCustomSpacing(0, after: accessory) }
            d.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
            let row = hstack([ic, col], spacing: 10, alignment: .top)
            stuckPanel.addArrangedSubview(row)
            row.leadingAnchor.constraint(equalTo: stuckPanel.leadingAnchor).isActive = true
            row.trailingAnchor.constraint(equalTo: stuckPanel.trailingAnchor).isActive = true
        }

        let col = vstack([top, linkRow, hint, HairlineView(), bottom, stuckPanel], spacing: 12)
        col.translatesAutoresizingMaskIntoConstraints = false
        for v in col.arrangedSubviews { v.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true }
        addSubview(col)
        NSLayoutConstraint.activate([
            col.topAnchor.constraint(equalTo: topAnchor, constant: 16), col.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            col.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18), col.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
        ])
        refresh()
    }

    private var currentURL: URL? { debugURL ?? engine.connectAuthURL }

    /// The errors Google shows in the browser, in the order people meet them
    static func browserErrorCodes(ownKey: Bool) -> [GoogleDiagnosis.Code] {
        ownKey ? [.invalidClient, .accessBlocked, .redirectMismatch, .orgInternal, .adminPolicy, .deletedClient]
               : [.invalidClient, .deletedClient, .accessBlocked, .adminPolicy, .orgInternal]
    }

    private func showErrorMenu() {
        guard let b = errorPicker else { return }
        let m = NSMenu()
        for code in Self.browserErrorCodes(ownKey: ownKey) {
            let d = QueueEngine.make(code, ownKey: ownKey)
            let it = NSMenuItem(title: d.errorText, action: #selector(MenuAction.fire), keyEquivalent: "")
            let a = MenuAction { [weak self] in self?.onBrowserError?(d) }
            it.target = a; it.representedObject = a
            m.addItem(it)
        }
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: b.bounds.height + 4), in: b)
    }

    func start() {
        stuckAutoOpened = false
        setStuckOpen(false, animated: false)
        spinner.startAnimation(nil)
        timer?.invalidate()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        refresh()
    }
    func stop() { timer?.invalidate(); timer = nil; spinner.stopAnimation(nil) }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { stop() } }

    /// Snapshot / test hook: pretend we've been waiting `elapsed` seconds with this link
    func debugShow(elapsed: TimeInterval, url: URL?) {
        debugElapsed = elapsed; debugURL = url
        spinner.startAnimation(nil)
        refresh()
    }

    private func refresh() {
        let elapsed = debugElapsed ?? engine.connectStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        clock.stringValue = String(format: "%02d:%02d", Int(elapsed) / 60, Int(elapsed) % 60)
        let url = currentURL
        link.stringValue = url?.absoluteString ?? L("正在准备 Google 登录链接…", "Preparing the Google sign-in link…")
        openBtn.isEnabled = url != nil; copyBtn.isEnabled = url != nil
        let p = engine.connectPhase
        phase.stringValue = debugElapsed != nil || p.isEmpty
            ? L("请在浏览器里登录 Google，最后点「继续 / 允许」", "Sign in to Google in your browser, then click Continue / Allow")
            : p
        // Once rclone has the token the connection is being tested (a few seconds): nothing left to cancel
        let waiting = debugElapsed != nil || engine.isWaitingForBrowser(owner: owner)
        cancelBtn?.isEnabled = waiting
        errorPicker?.isEnabled = waiting
        if elapsed >= 60 && !stuckAutoOpened {
            stuckAutoOpened = true
            setStuckOpen(true, animated: debugElapsed == nil)
        }
    }

    private func setStuckOpen(_ open: Bool, animated: Bool) {
        stuckPanel.isHidden = !open
        stuckToggle.setSymbol(open ? "chevron.down" : "chevron.right")
        if open && animated && !reduceMotion { fadeIn(stuckPanel, duration: 0.22) }
    }
}

// MARK: - Choice card (radio-style)

@MainActor
final class OptionCard: ThemedBox {
    var isSelected = false { didSet { restyle() } }
    var onSelect: (() -> Void)?
    private let radio = ThemedBox()
    private let dot = ThemedBox()
    private var hovering = false { didSet { restyle() } }

    init(title: String, tag: String, tagTint: NSColor, body: String, facts: [String]) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        chamfer = 12; boxRadius = Theme.Radius.card
        radio.translatesAutoresizingMaskIntoConstraints = false
        radio.boxRadius = 9; radio.boxBorderWidth = 1.5
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.boxRadius = 4.5
        radio.addSubview(dot)
        NSLayoutConstraint.activate([
            radio.widthAnchor.constraint(equalToConstant: 18), radio.heightAnchor.constraint(equalToConstant: 18),
            dot.widthAnchor.constraint(equalToConstant: 9), dot.heightAnchor.constraint(equalToConstant: 9),
            dot.centerXAnchor.constraint(equalTo: radio.centerXAnchor), dot.centerYAnchor.constraint(equalTo: radio.centerYAnchor),
        ])
        let t = makeLabel(title); t.font = .systemFont(ofSize: 14.5, weight: .semibold)
        let pill = Pill(tag, tint: tagTint)
        let head = hstack([t, pill, flexibleSpacer()], spacing: 8)
        let b = wrapLabel(body, font: Typo.body, color: .secondaryLabelColor)
        var rows: [NSView] = [head, b]
        for f in facts {
            let ic = symbolView("checkmark", color: Theme.accent, size: 10.5)!
            let l = wrapLabel(f, font: Typo.caption, color: .secondaryLabelColor)
            rows.append(hstack([ic, l], spacing: 6, alignment: .firstBaseline))
        }
        let col = vstack(rows, spacing: 6)
        col.setCustomSpacing(8, after: head)
        for r in col.arrangedSubviews { r.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true }
        let h = hstack([radio, col], spacing: 14, alignment: .top)
        h.translatesAutoresizingMaskIntoConstraints = false
        addSubview(h)
        NSLayoutConstraint.activate([
            h.topAnchor.constraint(equalTo: topAnchor, constant: 16), h.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            h.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18), h.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            radio.topAnchor.constraint(equalTo: h.topAnchor, constant: 1),
        ])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil))
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(title)
        restyle()
    }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onSelect?() }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func accessibilityValue() -> Any? { isSelected ? 1 : 0 }
    override func accessibilityPerformPress() -> Bool { onSelect?(); return true }
    private func restyle() {
        fillColor = isSelected ? Theme.accent.withAlphaComponent(0.11) : (hovering ? Theme.controlFillHover : Theme.card)
        radio.strokeColor = isSelected ? Theme.accent : NSColor.tertiaryLabelColor
        radio.fillColor = .clear
        dot.fillColor = isSelected ? Theme.accent : .clear
    }
}

// MARK: - Step rail ("01 WELCOME — 02 CONNECT — 03 FOLDER — 04 READY")

@MainActor
private func stepRail(current: Int) -> NSView {
    let titles = [L("欢迎", "Welcome"), L("连接", "Connect"), L("文件夹", "Folder"), L("完成", "Ready")]
    var views: [NSView] = []
    for (i, t) in titles.enumerated() {
        let color: NSColor = i == current ? Theme.accent : (i < current ? .secondaryLabelColor : .tertiaryLabelColor)
        let s = NSMutableAttributedString(attributedString: osdString(String(format: "%02d", i + 1), color: color, size: 10.5))
        s.append(NSAttributedString(string: "  "))
        s.append(osdString(i < current ? t + " ✓" : t, color: color, size: 10.5))
        let l = NSTextField(labelWithString: ""); l.attributedStringValue = s
        views.append(l)
        if i < titles.count - 1 {
            let seg = themedBox(fill: i < current ? Theme.accent.withAlphaComponent(0.55) : Theme.hairline, radius: 0, border: 0)
            seg.heightAnchor.constraint(equalToConstant: 1.5).isActive = true
            seg.widthAnchor.constraint(greaterThanOrEqualToConstant: 14).isActive = true
            seg.setContentHuggingPriority(.defaultLow, for: .horizontal)
            views.append(seg)
        }
    }
    return hstack(views, spacing: 10, alignment: .centerY)
}

/// Language pop-up (follows Loc; changing it relocalizes the whole app)
@MainActor
func languageSwitch() -> NSPopUpButton {
    LanguagePopUp(controlSize: .small)
}

// MARK: - Onboarding

@MainActor
final class OnboardingVC: NSViewController {
    enum Step: Int { case welcome, choose, signIn, connected, folder, ready }

    /// The ingest branch provides a Drive folder picker; while nil the "Choose…" button stays hidden.
    /// (presenting VC, remote name, current path, completion with the picked path or nil)
    static var chooseFolderHook: ((NSViewController, String, String, @escaping (String?) -> Void) -> Void)?

    let engine: QueueEngine
    private(set) var step: Step
    private(set) var remoteName: String
    private(set) var pendingURLs: [URL]
    private var useOwnKey = false
    /// The user clicked one of the two cards on the Choose step (until then the default follows the connection's key)
    private var keyChoiceMade = false
    private var folder: String
    private var signInFailed: (message: String, diagnosis: GoogleDiagnosis?, unverified: String?)?
    private var connectedDetail: String?
    private var signInOwnKey = false
    private var startedSignIn = false
    /// How the last sign-in was started, so "Try again" repeats the user's choice (e.g. own key → shared key)
    private var lastSignInReauthorize = false
    /// The account email the Connected / Ready step shows (re-render only when it changes)
    private var shownEmail: String?
    private var advancedOpen = false
    /// Adding another Google account (a new connection name while one is already connected): the sign-in doesn't
    /// take over the default backup destination, and Connected offers Done / "Back up here by default".
    let addingAccount: Bool
    /// An account on the user's own key whose key a new account can reuse ("Use the same Google key")
    private let sameKeySource: String?
    private var useSameKey = false
    private var signInSameKey = false
    private var savedDefault: (remote: String?, path: String)?

    private var railHost = NSView()
    private var langHost = NSStackView()
    private var bodyStack: NSStackView!
    private var bodyScroll: NSScrollView!
    private var footerHost = NSView()
    private var signInView: SignInStatusView?
    private let nameField = NSTextField(string: "")
    private let folderField = NSTextField(string: "")
    private var cancellables = Set<AnyCancellable>()
    private var langObserver: NSObjectProtocol?

    init(engine: QueueEngine, remote: String? = nil, urls: [URL] = [], start: Step = .welcome) {
        self.engine = engine
        let drive = engine.remote(named: engine.defaultDestRemote ?? "").flatMap { $0.isDrive ? $0 : nil }
            ?? engine.remotes.first(where: { $0.isDrive })
        self.remoteName = remote.flatMap { QueueEngine.validRemoteName($0) } ?? drive?.name ?? "gdrive"
        self.pendingURLs = urls
        self.step = start
        let adding = engine.remote(named: self.remoteName) == nil && engine.remotes.contains(where: { $0.isDrive })
        self.addingAccount = adding
        let own = engine.ownKeyDriveRemotes
        self.sameKeySource = adding ? (own.first { $0.name == engine.defaultDestRemote.map(RemoteSpec.base) } ?? own.first)?.name : nil
        self.useSameKey = adding && self.sameKeySource != nil
        let dest = engine.defaultDestPath.trimmingCharacters(in: .whitespaces)
        self.folder = dest.isEmpty ? "CloudFerry-Backup" : dest
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    private var targetRemote: Remote? { engine.remote(named: remoteName) }

    override func loadView() {
        let root = BackdropView(frame: NSRect(x: 0, y: 0, width: 680, height: 620))
        view = root
        preferredContentSize = root.frame.size
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let header = NSView(); header.translatesAutoresizingMaskIntoConstraints = false
        railHost.translatesAutoresizingMaskIntoConstraints = false
        langHost.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(railHost); header.addSubview(langHost)
        let headLine = HairlineView()
        let (scroll, stack) = makeSheetScroll()
        bodyScroll = scroll; bodyStack = stack
        footerHost.translatesAutoresizingMaskIntoConstraints = false
        for v in [header, headLine, scroll, footerHost] { view.addSubview(v) }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.topAnchor, constant: 18),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 32),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28),
            header.heightAnchor.constraint(equalToConstant: 26),
            railHost.leadingAnchor.constraint(equalTo: header.leadingAnchor), railHost.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            railHost.trailingAnchor.constraint(lessThanOrEqualTo: langHost.leadingAnchor, constant: -16),
            langHost.trailingAnchor.constraint(equalTo: header.trailingAnchor), langHost.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            headLine.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 14),
            headLine.leadingAnchor.constraint(equalTo: view.leadingAnchor), headLine.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: headLine.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footerHost.topAnchor),
            footerHost.leadingAnchor.constraint(equalTo: view.leadingAnchor), footerHost.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footerHost.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        nameField.stringValue = remoteName
        nameField.font = Theme.mono(12)
        folderField.stringValue = folder
        folderField.font = Theme.mono(12.5)
        folderField.placeholderString = "CloudFerry-Backup"
        langObserver = NotificationCenter.default.addObserver(forName: .cfLanguageChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.render(animated: false) }
        }
        engine.uiChange.sink { [weak self] in self?.engineChanged() }.store(in: &cancellables)
        render(animated: false)
    }

    deinit { if let o = langObserver { NotificationCenter.default.removeObserver(o) } }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        // Closing the window must not leave a sign-in waiting on port 53682
        if startedSignIn { engine.cancelConnect(owner: self) }
        signInView?.stop()
    }

    private func engineChanged() {
        // The account email arrives asynchronously. uiChange also fires for queue progress and log lines,
        // so only rebuild when the email shown actually changed (no flicker, no lost clicks).
        guard step == .connected || step == .ready, isViewLoaded else { return }
        if engine.accountEmail(for: remoteName) != shownEmail { render(animated: false) }
    }

    /// Items dropped while the flow is already open are queued too when it finishes
    func addPendingURLs(_ urls: [URL]) {
        let new = urls.filter { u in !pendingURLs.contains(u) }
        guard !new.isEmpty else { return }
        pendingURLs += new
        if isViewLoaded, step == .welcome || step == .ready { render(animated: false) }
    }

    // MARK: Navigation

    func go(_ s: Step) {
        if s == .connected { engine.refreshAccountEmails(force: true) }
        step = s
        render(animated: true)
    }

    private func render(animated: Bool) {
        // header
        railHost.subviews.forEach { $0.removeFromSuperview() }
        let railIndex: Int
        switch step { case .welcome: railIndex = 0; case .choose, .signIn, .connected: railIndex = 1; case .folder: railIndex = 2; case .ready: railIndex = 3 }
        let rail = stepRail(current: railIndex)
        rail.translatesAutoresizingMaskIntoConstraints = false
        railHost.addSubview(rail)
        NSLayoutConstraint.activate([rail.leadingAnchor.constraint(equalTo: railHost.leadingAnchor), rail.trailingAnchor.constraint(equalTo: railHost.trailingAnchor),
                                     rail.topAnchor.constraint(equalTo: railHost.topAnchor), rail.bottomAnchor.constraint(equalTo: railHost.bottomAnchor)])
        langHost.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if step == .welcome {   // the Ready summary has its own language row
            let g = symbolView("globe", color: .secondaryLabelColor, size: 12)!
            langHost.addArrangedSubview(g); langHost.addArrangedSubview(languageSwitch())
            langHost.spacing = 6
        }
        // body
        bodyStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        signInView?.stop(); signInView = nil
        switch step {
        case .welcome: buildWelcome()
        case .choose: buildChoose()
        case .signIn: buildSignIn()
        case .connected: buildConnected()
        case .folder: buildFolder()
        case .ready: buildReady()
        }
        bodyScroll.contentView.scroll(to: .zero)
        if animated && !reduceMotion { fadeIn(bodyStack, duration: 0.2) }
    }

    private func add(_ v: NSView, spacingAfter: CGFloat? = nil) {
        bodyStack.addArrangedSubview(v)
        v.leadingAnchor.constraint(equalTo: bodyStack.leadingAnchor).isActive = true
        v.trailingAnchor.constraint(equalTo: bodyStack.trailingAnchor).isActive = true
        if let s = spacingAfter { bodyStack.setCustomSpacing(s, after: v) }
    }

    private func titleBlock(_ title: String, _ subtitle: String?) {
        let t = makeLabel(title, multiline: true); t.font = .systemFont(ofSize: 24, weight: .heavy)
        add(t, spacingAfter: subtitle == nil ? 20 : 6)
        if let subtitle { add(wrapLabel(subtitle, font: Typo.body, color: .secondaryLabelColor), spacingAfter: 22) }
    }

    private func setFooter(left: [NSView], right: [NSView]) {
        footerHost.subviews.forEach { $0.removeFromSuperview() }
        let bar = footerBar(left: left, right: right)
        footerHost.addSubview(bar)
        NSLayoutConstraint.activate([bar.leadingAnchor.constraint(equalTo: footerHost.leadingAnchor), bar.trailingAnchor.constraint(equalTo: footerHost.trailingAnchor),
                                     bar.topAnchor.constraint(equalTo: footerHost.topAnchor), bar.bottomAnchor.constraint(equalTo: footerHost.bottomAnchor)])
    }

    // MARK: Welcome

    private func buildWelcome() {
        let logo = NSImageView(image: makeLogoImage(size: 52))
        logo.translatesAutoresizingMaskIntoConstraints = false
        logo.widthAnchor.constraint(equalToConstant: 52).isActive = true
        logo.heightAnchor.constraint(equalToConstant: 52).isActive = true
        add(hstack([logo, flexibleSpacer()]), spacingAfter: 18)
        titleBlock(L("欢迎使用 CloudFerry", "Welcome to CloudFerry"),
                   L("Mac 上最快的 Google Drive 客户端。先连上你的 Google Drive，大约一分钟。",
                     "The fast Google Drive client for Mac. Let's connect your Google Drive — it takes about a minute."))
        let bullets: [(String, String, String)] = [
            ("sdcard", L("储存卡、文件夹直接备份到 Google Drive", "Back up cards and folders straight to Google Drive"),
             L("不会先拷贝到电脑上，硬盘满了也能备份；每次传完都会自动核对。",
               "Nothing is copied to your Mac first, so it works even when your disk is full — and every backup is checked when it finishes.")),
            ("bolt.horizontal", L("多线程上传，整夜挂机", "Parallel uploads that run all night"),
             L("同时传多个文件，跑满你的宽带；断网自动重试，Mac 不会睡着。",
               "Several files at once to fill your connection; it retries when the network drops and keeps the Mac awake.")),
            ("folder", L("像访达一样浏览网盘", "Browse your Drive like Finder"),
             L("预览、拖进拖出、下载、共享，都不用打开浏览器。", "Preview, drag in and out, download and share — no browser needed.")),
        ]
        let card = CardBox(title: nil)
        card.stack.spacing = 16
        for (sym, t, d) in bullets {
            let title = makeLabel(t); title.font = .systemFont(ofSize: 13.5, weight: .semibold)
            let detail = wrapLabel(d, font: Typo.caption, color: .secondaryLabelColor)
            let col = vstack([title, detail], spacing: 3)
            detail.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
            card.addRow(hstack([iconTile(sym, size: 32), col], spacing: 14, alignment: .top))
        }
        add(card, spacingAfter: 16)
        if !pendingURLs.isEmpty {
            add(BannerView(kind: .info, title: L("连上 Google Drive 后会备份这 \(pendingURLs.count) 个项目", "Connect Google Drive to back up these \(pendingURLs.count) item(s)"),
                           message: pendingURLs.prefix(3).map { $0.lastPathComponent }.joined(separator: " · ") + (pendingURLs.count > 3 ? " …" : "")))
        }
        let later = CFButton(L("稍后再说", "Set up later"), style: .plain) { [weak self] in self?.skip() }
        let go = CFButton(L("开始", "Get started"), style: .primary, size: .large, symbol: "arrow.right") { [weak self] in self?.go(.choose) }
        go.keyEquivalent = "\r"
        setFooter(left: [later], right: [go])
    }

    private func skip() {
        Prefs.set(true, forKey: "cf.onboarding.dismissed")
        dismiss(self)
    }

    // MARK: Choose

    private func buildChoose() {
        let existing = targetRemote
        let existingOwn = existing?.usesOwnClient == true
        if addingAccount {
            titleBlock(L("添加另一个 Google 账号", "Add another Google account"),
                       L("比如公司的 Google Workspace。原来的账号和它的备份都不变；新账号在「浏览网盘」里单独显示，也有自己的 750 GB/天额度。",
                         "For example your company's Google Workspace. Your current account and its backups stay as they are; the new one shows up on its own in Browse with its own 750 GB/day allowance."))
        } else {
            titleBlock(L("用哪种方式连接 Google？", "How should CloudFerry connect to Google?"),
                       L("两种方式文件都存在你自己的 Google Drive 里，只有你能看到。", "Either way your files go to your own Google Drive, and only you can see them."))
        }
        var same: OptionCard?
        if let src = sameKeySource {
            let c = OptionCard(title: L("用同一个 Google 通道", "Use the same Google key"),
                               tag: L("推荐 · 约 1 分钟", "RECOMMENDED · ≈ 1 MIN"), tagTint: Theme.accent,
                               body: L("沿用「\(engine.displayName(forRemote: src))」已经在用的你自己的通道，不用再设置，直接登录另一个账号。",
                                       "Reuses the key of your own that “\(engine.displayName(forRemote: src))” already uses — nothing to set up, just sign in with the other account."),
                               facts: [L("一个通道可以登录任意 Google 账号", "One key works for any Google account"),
                                       L("公司账号的管理员可能需要先允许这个应用", "A company admin may need to allow the app first")])
            same = c
            add(c, spacingAfter: 10)
        }
        let quick = OptionCard(
            title: existingOwn ? L("换回 rclone 公用通道", "Switch to rclone's shared key") : L("快速开始", "Quick start"),
            tag: L("约 1 分钟", "≈ 1 MIN"), tagTint: .secondaryLabelColor,
            body: existingOwn
                ? L("「\(remoteName)」现在用的是你自己的通道。只有想停用它时才选这个。", "“\(remoteName)” uses your own key now. Only choose this if you want to stop using it.")
                : L("用 rclone 内置的公用通道登录，一分钟就能用。", "Sign in with rclone's built-in key and start in about a minute. ") + SharedKeyCopy.note,
            facts: existingOwn ? [] : [L("不用设置，只要在浏览器里登录", "Nothing to set up — just sign in in your browser"),
                                       L("以后随时可以换成自己的通道", "You can switch to your own key any time")])
        let own = OptionCard(
            title: existingOwn ? L("用你自己的通道重新登录", "Sign in again with your own key") : L("你自己的 Google 通道", "Your own Google key"),
            tag: sameKeySource != nil ? L("新建一个通道 · 约 5 分钟", "A NEW KEY · ≈ 5 MIN") : L("大量备份推荐 · 约 5 分钟", "RECOMMENDED FOR BIG BACKUPS · ≈ 5 MIN"),
            tagTint: sameKeySource != nil ? .secondaryLabelColor : Theme.accent,
            body: existingOwn
                ? L("沿用「\(remoteName)」现在的通道，重新登录一次。", "Keeps the key “\(remoteName)” uses now and signs in again.")
                : L("跟着清单在 Google Cloud 里免费建一个通道。只有你在用，上传又快又稳。",
                    "Create a free key in Google Cloud with a short checklist. Only you use it, so uploads stay fast and steady."),
            facts: existingOwn ? [] : [L("不和别人共用限速", "No throttling shared with other apps"),
                                       L("缩略图、共享等功能也更顺畅", "Thumbnails and sharing work best with it")])
        // A connection on its own key defaults to "Sign in again with your own key": Return never moves it to the shared key
        if !keyChoiceMade { useOwnKey = existingOwn }
        let sameOn = same != nil && useSameKey
        quick.isSelected = !useOwnKey && !sameOn; own.isSelected = useOwnKey && !sameOn; same?.isSelected = sameOn
        quick.onSelect = { [weak self, weak quick, weak own, weak same] in
            self?.useOwnKey = false; self?.useSameKey = false; self?.keyChoiceMade = true
            quick?.isSelected = true; own?.isSelected = false; same?.isSelected = false
        }
        own.onSelect = { [weak self, weak quick, weak own, weak same] in
            self?.useOwnKey = true; self?.useSameKey = false; self?.keyChoiceMade = true
            quick?.isSelected = false; own?.isSelected = true; same?.isSelected = false
        }
        same?.onSelect = { [weak self, weak quick, weak own, weak same] in
            self?.useSameKey = true; self?.useOwnKey = false; self?.keyChoiceMade = true
            quick?.isSelected = false; own?.isSelected = false; same?.isSelected = true
        }
        add(quick, spacingAfter: 10)
        add(own, spacingAfter: 18)

        let ic = symbolView("person.2", color: .secondaryLabelColor, size: 12)!
        // rclone's Google sign-in can't make Google show its account chooser, so say what to do instead
        let warn = wrapLabel(addingAccount
            ? L("浏览器会打开 Google 登录页，请在那里选择另一个账号（或点「使用其他账号」）。CloudFerry 没法强制 Google 弹出选账号的页面：如果它直接用了你平时的账号，先在浏览器里退出 Google，或者把登录链接拷贝到无痕窗口再登录。",
                "Your browser opens Google's sign-in page: choose the other account there (or click “Use another account”). CloudFerry can't make Google show its account chooser, so if it signs in with your usual account automatically, sign out of Google in the browser first, or copy the sign-in link into a private window.")
            : L("浏览器里登录了好几个 Google 账号？Google 让你选账号时，选你要备份到的那个网盘所属的账号。",
                "Signed in to several Google accounts in your browser? When Google asks, pick the account whose Drive you want to back up to."),
                             font: Typo.caption, color: .secondaryLabelColor)
        add(hstack([ic, warn], spacing: 8, alignment: .firstBaseline), spacingAfter: 12)

        // Advanced: connection name
        let adv = CFButton(L("高级", "Advanced"), style: .plain, size: .small, symbol: advancedOpen ? "chevron.down" : "chevron.right") { [weak self] in
            guard let self else { return }
            self.remoteName = self.cleanName(self.nameField.stringValue) ?? self.remoteName
            self.advancedOpen.toggle(); self.render(animated: false)
        }
        add(hstack([adv, flexibleSpacer()]))
        if advancedOpen {
            nameField.stringValue = remoteName
            nameField.widthAnchor.constraint(equalToConstant: 180).isActive = true
            add(captionedRow(title: L("连接名称", "Connection name"),
                             caption: L("只有连接多个 Google 账号时才需要改。已有的名称会重新登录，不会被覆盖。",
                                        "Only matters if you connect more than one Google account. An existing name is signed in again, not replaced."),
                             control: nameField))
        }
        // Adding an account starts here (no Welcome to go back to): the left button closes the sheet
        let back = addingAccount
            ? CFButton(L("取消", "Cancel"), style: .secondary) { [weak self] in self.map { $0.dismiss($0) } }
            : CFButton(L("返回", "Back"), style: .secondary) { [weak self] in self?.go(.welcome) }
        let next = CFButton(L("继续", "Continue"), style: .primary, size: .large, symbol: "arrow.right") { [weak self] in self?.continueFromChoose() }
        next.keyEquivalent = "\r"
        setFooter(left: [back], right: [next])
    }

    private func cleanName(_ s: String) -> String? { QueueEngine.validRemoteName(s) }

    private func continueFromChoose() {
        if advancedOpen {
            guard let n = cleanName(nameField.stringValue) else {
                let a = NSAlert()
                a.messageText = L("连接名称只能用字母、数字、空格、- _ .", "Use letters, numbers, spaces, - _ or . for the connection name")
                a.beginSheetModal(for: view.window!) { _ in }
                return
            }
            remoteName = n
        }
        if let r = targetRemote, r.type != "drive" {
            let a = NSAlert()
            a.messageText = L("「\(remoteName)」已经是另一种网盘", "“\(remoteName)” is already another kind of cloud")
            a.informativeText = L("在「高级」里换个连接名称。", "Pick another connection name under Advanced.")
            a.beginSheetModal(for: view.window!) { _ in }
            return
        }
        if useSameKey, sameKeySource != nil, targetRemote == nil {
            startSignIn(reauthorize: false, sameKey: true)
        } else if useOwnKey {
            if targetRemote?.usesOwnClient == true { startSignIn(reauthorize: true); return }
            openOwnKeyWizard()
        } else {
            startSignIn(reauthorize: false)
        }
    }

    /// Adding an account: remember where backups go now, and put it back after the sign-in
    /// (a successful sign-in makes the new connection the default; the user decides that on Connected)
    private func rememberDefaultIfAdding() {
        guard addingAccount, savedDefault == nil else { return }
        savedDefault = (engine.defaultDestRemote, engine.defaultDestPath)
    }
    private func restoreDefaultIfAdding() {
        guard addingAccount, let saved = savedDefault, let r = saved.remote, engine.remote(named: r) != nil else { return }
        engine.defaultDestRemote = r
        engine.defaultDestPath = saved.path
        engine.scheduleSave()
    }

    /// "Use your own Google key" on top of this sheet; when it connects, the flow carries on from Connected
    private func openOwnKeyWizard() {
        rememberDefaultIfAdding()
        let wiz = ClientSetupVC(engine: engine, preselect: remoteName)
        wiz.onConnected = { [weak self] name in self?.ownKeyConnected(name) }
        presentAsSheet(wiz)
    }

    private func ownKeyConnected(_ name: String) {
        restoreDefaultIfAdding()
        remoteName = name
        connectedDetail = engine.lastConnectDetail
        signInOwnKey = true
        signInFailed = nil
        startedSignIn = false
        go(.connected)
    }

    // MARK: Sign in

    private func startSignIn(reauthorize: Bool, sameKey: Bool = false) {
        signInFailed = nil
        startedSignIn = true
        lastSignInReauthorize = reauthorize
        signInSameKey = sameKey
        rememberDefaultIfAdding()
        let existing = targetRemote
        signInOwnKey = sameKey || (reauthorize ? (existing?.usesOwnClient ?? false) : false)
        go(.signIn)
        // A refusal (another sign-in running, a transfer using this connection) calls `done` right away,
        // which shows the reason on the failure screen.
        let done: (Bool) -> Void = { [weak self] ok in self?.signInFinished(ok) }
        if sameKey, let src = sameKeySource {
            engine.connectWithSameKey(as: src, name: remoteName, owner: self, completion: done)
        } else if reauthorize {
            engine.reauthorize(remote: remoteName, owner: self, completion: done)
        } else {
            // Moving an own-key remote to the shared key only happens because the user picked that card explicitly
            engine.connectDrive(name: remoteName, clientID: "", clientSecret: "", useOwnClientID: false,
                                allowSharedKey: existing?.usesOwnClient == true && keyChoiceMade && !useOwnKey, owner: self, completion: done)
        }
    }

    private func signInFinished(_ ok: Bool) {
        startedSignIn = false
        if ok { restoreDefaultIfAdding() }
        if ok {
            connectedDetail = engine.lastConnectDetail
            go(.connected)
        } else {
            signInFailed = (engine.lastConnectFailure ?? L("没有完成。", "Didn't complete."), engine.lastConnectDiagnosis, engine.lastConnectUnverifiedRemote)
            if step == .signIn { render(animated: false) }
        }
    }

    private func buildSignIn() {
        if let f = signInFailed {
            let unverified = f.unverified != nil
            titleBlock(unverified ? L("已经登录，但还差一步", "Signed in — one more thing") : L("登录没有完成", "Sign-in didn't finish"), nil)
            var buttons: [NSView] = []
            if let d = f.diagnosis, let ft = d.fixTitle, d.fix != .retry {
                buttons.append(CFButton(ft, style: .primary, size: .small) { [weak self] in
                    guard let self else { return }
                    performGoogleFix(d.fix, from: self, engine: self.engine, remote: self.remoteName,
                                     retry: { [weak self] in self?.retrySignIn() },
                                     onConnected: { [weak self] name in self?.ownKeyConnected(name) })
                })
            }
            let title = f.diagnosis?.title ?? (f.message.components(separatedBy: "\n").first ?? f.message)
            let detail = f.diagnosis?.detail ?? f.message.components(separatedBy: "\n").dropFirst().joined(separator: "\n")
            add(diagnosisCard(title: title, detail: detail.isEmpty ? L("再试一次；还不行就看下面的常见原因。", "Try again; if it keeps failing, check the common causes below.") : detail,
                              raw: f.diagnosis == nil ? nil : rawTail(), buttons: buttons, tint: unverified ? .systemOrange : .systemRed), spacingAfter: 16)
            if f.diagnosis == nil { addCommonCauses(offerOwnKey: !signInOwnKey) }
            let back = CFButton(L("返回", "Back"), style: .secondary) { [weak self] in self?.signInFailed = nil; self?.go(.choose) }
            let again: CFButton
            if unverified, let r = f.unverified {
                again = CFButton(L("再测试一次", "Test again"), style: .primary, size: .large, symbol: "arrow.clockwise") { [weak self] in self?.testAgain(r) }
            } else {
                again = CFButton(L("再试一次", "Try again"), style: .primary, size: .large, symbol: "arrow.clockwise") { [weak self] in self?.retrySignIn() }
            }
            again.keyEquivalent = "\r"
            setFooter(left: [back], right: [again])
            return
        }
        titleBlock(L("在浏览器里登录 Google", "Sign in to Google in your browser"),
                   L("浏览器打开了 Google 登录页。选择你的账号，勾选 Google 云端硬盘权限，最后点「继续」。完成后这里会自动往下走。",
                     "Your browser opened Google's sign-in page. Choose your account, tick the Google Drive box, then click Continue. This window moves on by itself when you're done."))
        let sv = SignInStatusView(engine: engine, ownKey: signInOwnKey, owner: self)
        sv.onCancel = { [weak self] in guard let self else { return }; self.engine.cancelConnect(owner: self) }
        sv.onBrowserError = { [weak self] d in guard let self else { return }; self.engine.cancelConnect(owner: self, diagnosis: d) }
        sv.onUseOwnKey = { [weak self] in
            guard let self else { return }
            self.engine.cancelConnect(owner: self)
            self.openOwnKeyWizard()
        }
        signInView = sv
        add(sv)
        sv.start()
        let back = CFButton(L("返回", "Back"), style: .secondary) { [weak self] in self?.confirmStopSignIn { self?.go(.choose) } }
        setFooter(left: [back], right: [waitingForSignInLabel()])
    }

    private func addCommonCauses(offerOwnKey: Bool) {
        let card = CardBox(title: nil)
        card.stack.spacing = 8
        let h = makeLabel(L("常见原因", "Common causes")); h.font = .systemFont(ofSize: 12.5, weight: .semibold)
        card.addRow(h)
        var causes = [L("在 Google 页面上点了「取消」，或者关掉了那个页面。", "Cancel was clicked on Google's page, or the page was closed."),
                      L("没有勾选 Google 云端硬盘权限。", "The Google Drive box wasn't ticked."),
                      L("VPN、防火墙或安全软件挡住了 127.0.0.1:53682。", "A VPN, firewall or security app blocked 127.0.0.1:53682.")]
        if offerOwnKey {
            causes.append(L("Google 显示了错误页（比如 invalid_client 或 Access blocked）：可能是不再接受 rclone 公用通道，换成你自己的通道就能解决。",
                            "Google showed an error page (such as invalid_client or Access blocked): it may no longer accept rclone's shared key — your own key fixes that."))
        }
        for t in causes {
            let l = wrapLabel(t, font: Typo.caption, color: .secondaryLabelColor)
            card.addRow(fillRow([makeLabel("·", color: Theme.accent), l], fill: l, spacing: 8, alignment: .firstBaseline))
        }
        if offerOwnKey {
            let own = CFButton(L("用我自己的通道…", "Use my own key…"), style: .secondary, size: .small, symbol: "key") { [weak self] in
                self?.openOwnKeyWizard()
            }
            card.addRow(hstack([own, flexibleSpacer()]))
        }
        add(card)
    }

    private func rawTail() -> String? {
        let lines = engine.connectLog.split(separator: "\n").map(String.init).filter {
            let l = $0.lowercased(); return l.contains("error") || l.contains("failed") || l.contains("denied")
        }
        return lines.suffix(2).joined(separator: "\n")
    }

    /// Repeats the user's last choice (e.g. an own-key remote the user chose to move to the shared key stays that way)
    private func retrySignIn() {
        signInFailed = nil
        // Once the new connection exists (e.g. signed in but the test failed), "again" means signing it in again
        startSignIn(reauthorize: lastSignInReauthorize || (signInSameKey && targetRemote != nil),
                    sameKey: signInSameKey && targetRemote == nil)
    }

    private func testAgain(_ remote: String) {
        Task { @MainActor in
            let r = await engine.retestConnection(remote: remote)
            if r.ok {
                self.restoreDefaultIfAdding()
                self.remoteName = remote
                self.connectedDetail = r.message
                self.signInFailed = nil
                self.go(.connected)
            } else {
                self.signInFailed = (r.diagnosis?.message ?? r.message, r.diagnosis, remote)
                self.render(animated: true)
            }
        }
    }

    private func confirmStopSignIn(_ then: @escaping () -> Void) {
        guard engine.connecting, let w = view.window else { then(); return }
        let a = NSAlert()
        a.messageText = L("停止登录？", "Stop signing in?")
        a.informativeText = L("浏览器里的登录页会失效，之后可以随时重新开始。", "The sign-in page in your browser stops working; you can start again any time.")
        a.addButton(withTitle: L("停止", "Stop"))
        a.addButton(withTitle: L("继续等待", "Keep waiting"))
        a.beginSheetModal(for: w) { [weak self] r in
            guard r == .alertFirstButtonReturn, let self else { return }
            self.engine.cancelConnect(owner: self)
            self.startedSignIn = false
            then()
        }
    }

    // MARK: Connected

    private func buildConnected() {
        let check = symbolView("checkmark.circle.fill", color: Theme.accent, size: 40)!
        add(hstack([check, flexibleSpacer()]), spacingAfter: 12)
        if addingAccount {
            let now = engine.defaultDestRemote.map { engine.locationName(spec: $0) + ":" + (engine.defaultDestPath.isEmpty ? "/" : engine.defaultDestPath) }
            titleBlock(L("已添加这个 Google 账号", "Google account added"),
                       L("它在「浏览网盘」里单独显示（包括它的共享云端硬盘）。", "It shows up on its own in Browse, with its Shared drives.")
                       + (now.map { L("备份仍然传到 \($0)。", " Backups still go to \($0).") } ?? ""))
        } else {
            titleBlock(L("已连接 Google Drive", "Connected to Google Drive"),
                       L("CloudFerry 现在可以备份到这个 Google Drive 了。", "CloudFerry can now back up to this Google Drive."))
        }
        let r = targetRemote
        let card = CardBox(title: nil)
        let email = engine.accountEmail(for: remoteName)
        shownEmail = email
        let notYou = CFButton(L("不是你？", "Not you?"), style: .plain, size: .small) { [weak self] in self?.notYou() }
        card.addRow(summaryRow(L("Google 账号", "Google account"),
                               value: email ?? L("已登录（正在查询账号…）", "Signed in (looking up the account…)"), mono: false, trailing: [notYou]))
        card.addDivider()
        let own = r?.usesOwnClient ?? signInOwnKey
        card.addRow(summaryRow(L("连接", "Connection"), value: remoteName, mono: true,
                               trailing: [Pill(own ? SharedKeyCopy.ownPill : SharedKeyCopy.pill, tint: own ? .systemGreen : .secondaryLabelColor,
                                               symbol: own ? "checkmark.shield.fill" : nil)]))
        if let d = connectedDetail, !d.isEmpty {
            card.addDivider()
            card.addRow(summaryRow(L("测试", "Test"), value: d.components(separatedBy: "\n").first ?? d, mono: false,
                                   trailing: [symbolView("checkmark", color: .systemGreen, size: 12)!]))
        }
        add(card)
        // Signed in to the same Google account as an existing connection: almost certainly the wrong account
        if addingAccount, let dup = engine.duplicateAccount(of: remoteName) {
            let again = CFButton(L("用另一个账号重新登录", "Sign in with another account"), style: .primary, size: .small) { [weak self] in self?.notYou() }
            add(diagnosisCard(title: L("这和「\(engine.displayName(forRemote: dup))」是同一个 Google 账号", "This is the same Google account as “\(engine.displayName(forRemote: dup))”"),
                              detail: L("想添加公司账号的话，重新登录，在 Google 页面上选另一个账号。", "To add your company account, sign in again and pick the other account on Google's page."),
                              raw: nil, buttons: [again]), spacingAfter: 0)
            bodyStack.setCustomSpacing(14, after: card)
        }
        if addingAccount {
            let makeDefault = CFButton(L("以后备份到这个账号…", "Back up here by default…"), style: .secondary) { [weak self] in self?.go(.folder) }
            makeDefault.toolTip = L("把以后的备份（包括储存卡）改传到这个账号；也可以在备份窗口里随时选别的账号或共享云端硬盘。",
                                    "Send future backups (cards too) to this account; you can also pick any account or Shared drive in the backup window.")
            let done = CFButton(L("完成", "Done"), style: .primary, size: .large, symbol: "checkmark") { [weak self] in self?.finishAdding() }
            done.keyEquivalent = "\r"
            setFooter(left: [], right: [makeDefault, done])
            return
        }
        let next = CFButton(L("继续", "Continue"), style: .primary, size: .large, symbol: "arrow.right") { [weak self] in self?.go(.folder) }
        next.keyEquivalent = "\r"
        setFooter(left: [], right: [next])
    }

    /// Added another account and kept the default destination: close and show the new account in Browse
    private func finishAdding() {
        restoreDefaultIfAdding()
        let name = remoteName
        dismiss(self)
        if engine.remote(named: name) != nil {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .cfRevealInBrowse, object: nil, userInfo: ["remote": name, "path": ""])
            }
        }
    }

    /// Title column of the summary cards: 120pt, or wider when a title runs longer in this language (German, French…)
    private static var summaryTitleWidth: CGFloat {
        let titles = [L("Google 账号", "Google account"), L("连接", "Connection"), L("测试", "Test"),
                      L("备份到", "Backups go to"), L("界面语言", "Language")]
        let widest = titles.map { ceil(($0 as NSString).size(withAttributes: [.font: Typo.rowTitle]).width) + 4 }.max() ?? 0
        return min(max(120, widest), 200)
    }
    private func summaryRow(_ title: String, value: String, mono: Bool, trailing: [NSView] = []) -> NSView {
        let t = makeLabel(title, color: .secondaryLabelColor); t.font = Typo.rowTitle
        t.widthAnchor.constraint(equalToConstant: Self.summaryTitleWidth).isActive = true
        let v = makeLabel(value, multiline: true); v.font = mono ? Theme.mono(13, .medium) : .systemFont(ofSize: 13, weight: .medium)
        v.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return hstack([t, v, flexibleSpacer()] + trailing, spacing: 10, alignment: .centerY)
    }

    private func notYou() {
        guard let w = view.window else { return }
        let a = NSAlert()
        a.messageText = L("换一个 Google 账号？", "Use a different Google account?")
        a.informativeText = L("重新登录，在 Google 页面上选「使用其他账号」。如果浏览器自动用了原来的账号，先在浏览器里退出 Google，或者把登录链接拷贝到无痕窗口。",
                              "Sign in again and choose “Use another account” on Google's page. If the browser signs you in automatically, sign out of Google there first, or copy the sign-in link into a private window.")
        a.addButton(withTitle: L("重新登录", "Sign in again"))
        a.addButton(withTitle: L("取消", "Cancel"))
        a.beginSheetModal(for: w) { [weak self] r in
            guard r == .alertFirstButtonReturn, let self else { return }
            self.startSignIn(reauthorize: true)
        }
    }

    // MARK: Folder

    private func buildFolder() {
        titleBlock(L("备份到哪个文件夹？", "Where should backups go?"),
                   L("在你的 Google Drive 里选一个文件夹。不存在的话，第一次备份时会自动建好。",
                     "Pick a folder in your Google Drive. CloudFerry creates it on the first backup if it doesn't exist."))
        let card = CardBox(title: nil)
        let prefix = osdLabel(remoteName + ":", color: .secondaryLabelColor, size: 11.5)
        folderField.stringValue = folder
        folderField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        var row: [NSView] = [prefix, folderField]
        if Self.chooseFolderHook != nil {
            row.append(CFButton(L("选择…", "Choose…"), style: .secondary, size: .small, symbol: "folder") { [weak self] in self?.chooseFolder() })
        }
        let h = hstack(row, spacing: 10)
        card.addRow(h)
        card.addRow(wrapLabel(L("每张储存卡放进里面「日期 项目 / 子场次（可选）/ 机位」文件夹；同一机位的第二张卡进「Card 2」，不会互相覆盖。想用老的「卡名_日期」：「设置 → 储存卡备份 → 经典」。",
                                "Each card goes into a date + project / optional sub-shoot / camera folder inside; a second card from the same camera goes into “Card 2”, so cards never overwrite each other. The old CardName_date layout is under Settings → Card backups → Classic."),
                              font: Typo.caption, color: .secondaryLabelColor))
        add(card, spacingAfter: 14)

        let perm = CardBox(title: nil)
        let t = makeLabel(L("第一次备份储存卡时，macOS 会问一次", "macOS asks once, the first time you back up a card")); t.font = .systemFont(ofSize: 13, weight: .semibold)
        let d = wrapLabel(L("系统会询问 CloudFerry 能否访问「可移除的宗卷」上的文件，点「允许」。CloudFerry 只读取储存卡，绝不会改动或删除卡里的任何东西。",
                            "macOS asks whether CloudFerry may access files on removable volumes — click Allow. CloudFerry only reads the card; it never changes or deletes anything on it."),
                          font: Typo.caption, color: .secondaryLabelColor)
        let col = vstack([t, d], spacing: 3)
        d.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        perm.addRow(hstack([iconTile("lock.shield", size: 32), col], spacing: 14, alignment: .top))
        add(perm)
        let back = CFButton(L("返回", "Back"), style: .secondary) { [weak self] in self?.saveFolderField(); self?.go(.connected) }
        let next = CFButton(L("继续", "Continue"), style: .primary, size: .large, symbol: "arrow.right") { [weak self] in
            self?.saveFolderField(); self?.go(.ready)
        }
        next.keyEquivalent = "\r"
        setFooter(left: [back], right: [next])
    }

    private func saveFolderField() {
        folder = folderField.stringValue.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "/")))
    }

    private func chooseFolder() {
        saveFolderField()
        Self.chooseFolderHook?(self, remoteName, folder) { [weak self] picked in
            guard let self, let picked else { return }
            self.folder = picked.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            self.folderField.stringValue = self.folder
        }
    }

    // MARK: Ready

    private func buildReady() {
        titleBlock(L("准备好了", "You're ready"),
                   L("插上相机储存卡，或者把文件夹拖进 CloudFerry 窗口，就开始备份了。", "Plug in a camera card or drag a folder onto the CloudFerry window to start a backup."))
        let card = CardBox(title: nil)
        let own = targetRemote?.usesOwnClient ?? signInOwnKey
        shownEmail = engine.accountEmail(for: remoteName)
        card.addRow(summaryRow(L("Google 账号", "Google account"), value: shownEmail ?? remoteName, mono: false,
                               trailing: [Pill(own ? SharedKeyCopy.ownPill : SharedKeyCopy.pill, tint: own ? .systemGreen : .secondaryLabelColor)]))
        card.addDivider()
        card.addRow(summaryRow(L("备份到", "Backups go to"), value: remoteName + ":" + (folder.isEmpty ? " " + L("（网盘最上层）", "(top of My Drive)") : folder), mono: true))
        card.addDivider()
        card.addRow(summaryRow(L("界面语言", "Language"), value: Loc.current.nativeName, mono: false, trailing: [languageSwitch()]))
        add(card, spacingAfter: 14)
        if !own {
            let tip = wrapLabel(L("以后想换成自己的通道：「我的网盘」→「用我自己的通道…」。", "To switch to your own key later: Remotes → Use my own key…"),
                                font: Typo.caption, color: .tertiaryLabelColor)
            add(tip)
        }
        let title = pendingURLs.isEmpty ? L("完成", "Done") : L("备份这 \(pendingURLs.count) 个项目", "Back up \(pendingURLs.count) item(s)")
        let done = CFButton(title, style: .primary, size: .large, symbol: "checkmark") { [weak self] in self?.finish() }
        done.keyEquivalent = "\r"
        let back = CFButton(L("返回", "Back"), style: .secondary) { [weak self] in self?.go(.folder) }
        setFooter(left: [back], right: [done])
    }

    private func finish() {
        engine.defaultDestPath = folder
        if engine.remote(named: remoteName) != nil { engine.defaultDestRemote = remoteName }
        engine.scheduleSave()
        Prefs.set(true, forKey: "cf.onboarding.done")
        var queued = 0
        if !pendingURLs.isEmpty, engine.remote(named: remoteName) != nil {
            engine.addUploadJobs(sources: pendingURLs, destRemote: remoteName, destPath: folder)
            queued = pendingURLs.count
        }
        NotificationCenter.default.post(name: .cfOnboardingFinished, object: nil,
                                        userInfo: ["remote": remoteName, "folder": folder, "queued": queued])
        dismiss(self)
    }

    // MARK: Snapshot hook

    /// Puts the flow into a given state without touching Google (screenshots only).
    func debugShow(_ s: Step, failure: GoogleDiagnosis? = nil, unverified: Bool = false, elapsed: TimeInterval = 75) {
        step = s
        if let failure { signInFailed = (failure.message, failure, unverified ? remoteName : nil) } else { signInFailed = nil }
        if s == .connected || s == .ready { connectedDetail = L("连接正常 · 已用 1.7 TB / 共 5 TB", "OK · used 1.7 TB / 5 TB") }
        render(animated: false)
        signInView?.stop()
        signInView?.debugShow(elapsed: elapsed, url: URL(string: "http://127.0.0.1:53682/auth?state=Xk3fQ9snapshotDemo"))
    }
    func debugSetAdvanced(_ open: Bool) { advancedOpen = open; render(animated: false) }
    var debugUsesSameKey: Bool { useSameKey && sameKeySource != nil }
    var debugUsesOwnKey: Bool { useOwnKey }
    func debugSelectOwnKey(_ own: Bool) { useOwnKey = own; keyChoiceMade = true; render(animated: false) }
    /// Snapshot hook: a sign-in that ended without a recognised error (Cancel, page closed)
    func debugShowCanceled() {
        step = .signIn; signInOwnKey = false
        signInFailed = (L("已取消。", "Canceled."), nil, nil)
        render(animated: false)
    }
    /// Self-test hooks (REAUTH): drive the real Choose → Sign in → Try again path
    func debugContinueFromChoose() { continueFromChoose() }
    func debugRetrySignIn() { retrySignIn() }
    var debugFailure: (message: String, code: GoogleDiagnosis.Code?)? { signInFailed.map { ($0.message, $0.diagnosis?.code) } }
}

// MARK: - Sign in again (keeps the remote's key)

@MainActor
final class ReauthorizeVC: NSViewController {
    let engine: QueueEngine
    let remoteName: String
    private var stack: NSStackView!
    private var footerHost = NSView()
    private var running = false
    private var result: (ok: Bool, message: String, diagnosis: GoogleDiagnosis?, unverified: String?)?
    private var signInView: SignInStatusView?

    init(engine: QueueEngine, remote: String) { self.engine = engine; self.remoteName = remote; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    private var remote: Remote? { engine.remote(named: remoteName) }

    override func loadView() {
        let root = BackdropView(frame: NSRect(x: 0, y: 0, width: 600, height: 540))
        view = root
        preferredContentSize = root.frame.size
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let (scroll, s) = makeSheetScroll(inset: 30, top: 26)
        stack = s
        footerHost.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll); view.addSubview(footerHost)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor), scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor), scroll.bottomAnchor.constraint(equalTo: footerHost.topAnchor),
            footerHost.leadingAnchor.constraint(equalTo: view.leadingAnchor), footerHost.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footerHost.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        render()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        if running { engine.cancelConnect(owner: self) }
        signInView?.stop()
    }

    private func add(_ v: NSView, after: CGFloat? = nil) {
        stack.addArrangedSubview(v)
        v.leadingAnchor.constraint(equalTo: stack.leadingAnchor).isActive = true
        v.trailingAnchor.constraint(equalTo: stack.trailingAnchor).isActive = true
        if let after { stack.setCustomSpacing(after, after: v) }
    }

    private func render() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        signInView?.stop(); signInView = nil
        let own = remote?.usesOwnClient ?? false
        let t = makeLabel(L("重新登录 Google", "Sign in to Google again"), multiline: true); t.font = .systemFont(ofSize: 22, weight: .heavy)
        add(t, after: 14)

        // the connection being signed in
        let card = CardBox(title: nil)
        let name = makeLabel(remoteName); name.font = Theme.mono(14, .semibold)
        let pill = Pill(own ? SharedKeyCopy.ownPill + "（" + GoogleClientCredentials.shortID(remote?.clientID ?? "") + "）" : SharedKeyCopy.pill,
                        tint: own ? .systemGreen : .systemOrange, symbol: own ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
        var col: [NSView] = [hstack([name, pill], spacing: 8)]
        if let e = engine.accountEmail(for: remoteName) { col.append(makeLabel(e, color: .secondaryLabelColor)) }
        card.addRow(hstack([iconTile("externaldrive.badge.icloud", size: 36), vstack(col, spacing: 4), flexibleSpacer()], spacing: 12))
        add(card, after: 16)

        if let r = result {
            if r.ok {
                add(diagnosisCard(title: L("已重新登录", "Signed in again"), detail: r.message, raw: nil, buttons: [], tint: .systemGreen))
                let done = CFButton(L("完成", "Done"), style: .primary, size: .large) { [weak self] in self.map { $0.dismiss($0) } }
                done.keyEquivalent = "\r"
                setFooter(left: [], right: [done])
                return
            }
            var buttons: [NSView] = []
            if let d = r.diagnosis, let ft = d.fixTitle, d.fix != .retry, d.fix != .signInAgain {
                buttons.append(CFButton(ft, style: .primary, size: .small) { [weak self] in
                    guard let self else { return }
                    performGoogleFix(d.fix, from: self, engine: self.engine, remote: self.remoteName,
                                     retry: { [weak self] in self?.start() },
                                     onConnected: { [weak self] _ in self?.ownKeySucceeded() })
                })
            }
            add(diagnosisCard(title: r.diagnosis?.title ?? L("登录没有完成", "Sign-in didn't finish"),
                              detail: r.diagnosis?.detail ?? r.message, raw: nil, buttons: buttons, tint: .systemRed), after: 12)
        } else if running {
            let sv = SignInStatusView(engine: engine, ownKey: own, owner: self)
            sv.onCancel = { [weak self] in guard let self else { return }; self.engine.cancelConnect(owner: self) }
            sv.onBrowserError = { [weak self] d in guard let self else { return }; self.engine.cancelConnect(owner: self, diagnosis: d) }
            sv.onUseOwnKey = { [weak self] in
                guard let self else { return }
                self.engine.cancelConnect(owner: self)
                let wiz = ClientSetupVC(engine: self.engine, preselect: self.remoteName)
                wiz.onConnected = { [weak self] _ in self?.ownKeySucceeded() }
                self.presentAsSheet(wiz)
            }
            signInView = sv
            add(sv)
            sv.start()
            let cancel = CFButton(L("取消", "Cancel"), style: .secondary) { [weak self] in guard let self else { return }; self.engine.cancelConnect(owner: self) }
            setFooter(left: [cancel], right: [waitingForSignInLabel()])
            return
        } else {
            let body = own
                ? L("CloudFerry 会打开浏览器，用同一个通道（你自己的）重新登录。网盘里的文件、队列和历史记录都不变；新登录测试通过才替换。",
                    "CloudFerry opens your browser to sign in again with the same key (your own). Your files, queue and history stay as they are; the new sign-in only replaces the old one after it passes a test.")
                : L("CloudFerry 会打开浏览器重新登录，仍然用 rclone 公用通道。", "CloudFerry opens your browser to sign in again, still on rclone's shared key. ") + SharedKeyCopy.note
            add(wrapLabel(body, font: Typo.body, color: .secondaryLabelColor))
        }
        let cancel = CFButton(L("取消", "Cancel"), style: .secondary) { [weak self] in self.map { $0.dismiss($0) } }
        cancel.keyEquivalent = "\u{1b}"
        let other = CFButton(own ? L("换一个通道…", "Use a different key…") : L("用我自己的通道…", "Use my own key…"), style: .secondary) { [weak self] in
            guard let self else { return }
            let presenter = self.presentingViewController
            let engine = self.engine, name = self.remoteName
            self.dismiss(self)
            DispatchQueue.main.async { presenter?.presentAsSheet(ClientSetupVC(engine: engine, preselect: name)) }
        }
        let go = CFButton(result == nil ? L("重新登录", "Sign in again") : L("再试一次", "Try again"), style: .primary, size: .large, symbol: "arrow.up.forward.app") { [weak self] in self?.start() }
        go.keyEquivalent = "\r"
        setFooter(left: [cancel], right: [other, go])
    }

    private func setFooter(left: [NSView], right: [NSView]) {
        footerHost.subviews.forEach { $0.removeFromSuperview() }
        let bar = footerBar(left: left, right: right)
        footerHost.addSubview(bar)
        NSLayoutConstraint.activate([bar.leadingAnchor.constraint(equalTo: footerHost.leadingAnchor), bar.trailingAnchor.constraint(equalTo: footerHost.trailingAnchor),
                                     bar.topAnchor.constraint(equalTo: footerHost.topAnchor), bar.bottomAnchor.constraint(equalTo: footerHost.bottomAnchor)])
    }

    /// The own-key wizard (opened from a failure) connected this remote: show success here too
    private func ownKeySucceeded() {
        running = false
        result = (true, engine.lastConnectDetail ?? L("连接正常", "OK"), nil, nil)
        render()
    }

    private func start() {
        result = nil
        running = true
        render()
        engine.reauthorize(remote: remoteName, owner: self) { [weak self] ok in
            guard let self else { return }
            self.running = false
            let e = self.engine
            self.result = ok ? (true, e.lastConnectDetail ?? L("连接正常", "OK"), nil, nil)
                             : (false, e.lastConnectFailure ?? L("没有完成。", "Didn't complete."), e.lastConnectDiagnosis, e.lastConnectUnverifiedRemote)
            self.render()
        }
    }

    /// Snapshot hook
    func debugShowRunning() {
        running = true; render(); signInView?.stop()
        signInView?.debugShow(elapsed: 12, url: URL(string: "http://127.0.0.1:53682/auth?state=Xk3fQ9snapshotDemo"))
    }
    func debugShowResult(ok: Bool, diagnosis: GoogleDiagnosis?) {
        running = false
        result = (ok, ok ? L("连接正常 · 已用 1.7 TB / 共 5 TB", "OK · used 1.7 TB / 5 TB") : (diagnosis?.message ?? ""), diagnosis, nil)
        render()
    }
}

import AppKit
import QuartzCore

// "All done" card shown on Transfers when the whole queue has finished (v1.4), and the collapsible
// "Last run" row it turns into after Dismiss or when a new run starts.

private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

// MARK: - Badge (chamfered tile + glyph; a short pop + ring ripple the first time a summary appears)

@MainActor
final class SummaryBadgeView: NSView {
    private let plate = CAShapeLayer()
    private let ring = CAShapeLayer()
    private let glyph = CALayer()
    private let symbol: String
    private let tint: NSColor
    private let side: CGFloat

    init(symbol: String, tint: NSColor, size: CGFloat = 44) {
        self.symbol = symbol; self.tint = tint; self.side = size
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: size).isActive = true
        heightAnchor.constraint(equalToConstant: size).isActive = true
        setContentHuggingPriority(.required, for: .horizontal)
        layer?.masksToBounds = false
        for l in [ring, plate, glyph] as [CALayer] { layer?.addSublayer(l) }
        ring.fillColor = nil
        ring.lineWidth = 1.5
        ring.opacity = 0
        glyph.contentsGravity = .center
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.plate.fillColor = self.tint.withAlphaComponent(0.16).cgColor
            self.plate.strokeColor = self.tint.withAlphaComponent(0.38).cgColor
            self.ring.strokeColor = self.tint.cgColor
            let cfg = NSImage.SymbolConfiguration(pointSize: self.side * 0.42, weight: .bold)
                .applying(.init(paletteColors: [self.tint]))
            if let img = NSImage(systemSymbolName: self.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
                var r = CGRect(origin: .zero, size: img.size)
                self.glyph.contents = img.cgImage(forProposedRect: &r, context: nil, hints: nil)
                self.glyph.contentsScale = self.window?.backingScaleFactor ?? 2
                self.glyph.bounds = CGRect(origin: .zero, size: img.size)
            }
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func layout() {
        super.layout()
        let b = bounds
        let center = CGPoint(x: b.midX, y: b.midY)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for l in [plate, ring] as [CAShapeLayer] {
            l.bounds = b; l.position = center
            l.path = chamferCGPath(b.insetBy(dx: 0.75, dy: 0.75), side * 0.22)
        }
        plate.lineWidth = 1
        glyph.position = center
        CATransaction.commit()
    }

    /// One-shot completion animation (skipped with Reduce Motion).
    func celebrate() {
        guard !reduceMotion else { return }
        let pop = CASpringAnimation(keyPath: "transform.scale")
        pop.fromValue = 0.55; pop.toValue = 1
        pop.mass = 0.8; pop.stiffness = 260; pop.damping = 14
        pop.duration = pop.settlingDuration
        plate.add(pop, forKey: "pop"); glyph.add(pop, forKey: "pop")

        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 1; grow.toValue = 1.75
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.8; fade.toValue = 0
        let g = CAAnimationGroup()
        g.animations = [grow, fade]
        g.duration = 0.9
        g.beginTime = CACurrentMediaTime() + 0.08
        g.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(g, forKey: "ripple")
    }
}

// MARK: - Shared details (tiles, safe to format, issues)

/// One label for every "Retry failed" button (queue header, summary card).
func retryFailedTitle(_ n: Int) -> String { L("重试失败的任务（\(n)）", "Retry failed (\(n))") }

@MainActor
private func summaryTiles(_ s: RunSummary, engine: QueueEngine) -> NSView {
    func tile(_ title: String, _ value: String, _ detail: String, valueColor: NSColor = .labelColor) -> NSStackView {
        let v = makeLabel(value, color: valueColor)
        let d = makeLabel(detail, color: .secondaryLabelColor)
        d.font = Typo.caption; d.lineBreakMode = .byTruncatingTail
        d.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let b = metricBlock(title: title, value: v, detail: d)
        v.font = Typo.metric(18); v.lineBreakMode = .byTruncatingTail
        return b
    }
    let checking = s.jobIDs.contains { engine.verifyingJobs.contains($0) }
    let verifiedValue = s.verifiable > 0 ? "\(s.verified) / \(s.verifiable)" : "—"
    let verifiedDetail: String
    if checking { verifiedDetail = L("正在核对…", "Checking…") }
    else if s.verifiable == 0 { verifiedDetail = L("没有需要核对的上传", "No uploads to check") }
    else if s.verified == s.verifiable { verifiedDetail = L("与网盘一致", "Match the cloud") }
    else { verifiedDetail = L("\(s.verifiable - s.verified) 个未通过或未校验", "\(s.verifiable - s.verified) failed or not checked") }
    let tasksLine = s.failed > 0 ? L("完成 \(s.completed)/\(s.tasks) 个任务", "\(s.completed)/\(s.tasks) tasks done")
                                 : (s.completed == 1 ? L("1 个任务", "1 task") : L("\(s.completed) 个任务", "\(s.completed) tasks"))
                                   + (s.cards > 0 ? " · " + (s.cards == 1 ? L("1 张卡", "1 card") : L("\(s.cards) 张卡", "\(s.cards) cards")) : "")
    let tiles: [NSStackView] = [
        tile(L("已传输", "Transferred"), Format.bytes(s.bytes), tasksLine),
        tile(L("用时", "Duration"), s.duration >= 1 ? Format.duration(s.duration) : "—",
             Format.clock(s.startedAt) + " → " + Format.clock(s.finishedAt)),
        tile(L("平均速度", "Avg speed"), s.avgSpeed.map { Format.speed($0) } ?? "—",
             s.peakSpeed > 0 ? L("峰值 ", "peak ") + Format.speed(s.peakSpeed) : L("传输时的平均值", "while transferring")),
        tile(L("已校验", "Verified"), verifiedValue, verifiedDetail,
             valueColor: s.verifiable > 0 && s.verified == s.verifiable ? Theme.success : .labelColor),
    ]
    var row: [NSView] = []
    for (i, t) in tiles.enumerated() {
        if i > 0 {
            let sep = HairlineView()
            sep.removeConstraints(sep.constraints)
            sep.widthAnchor.constraint(equalToConstant: 1).isActive = true
            row.append(sep)
        }
        row.append(t)
    }
    let tilesRow = hstack(row, spacing: 14, alignment: .top)
    // Spread the four equal tiles across the whole box (labels alone don't stretch like the live card's bars)
    tilesRow.distribution = .fill
    for t in tiles { t.setContentHuggingPriority(.defaultLow, for: .horizontal) }
    for t in tiles.dropFirst() { t.widthAnchor.constraint(equalTo: tiles[0].widthAnchor).isActive = true }
    for v in row where v is HairlineView { v.heightAnchor.constraint(equalTo: tilesRow.heightAnchor).isActive = true }
    for t in tiles { for sub in t.arrangedSubviews.dropFirst(2) { sub.widthAnchor.constraint(equalTo: t.widthAnchor).isActive = true } }
    let box = themedBox(fill: Theme.contentBackground.withAlphaComponent(0.7), radius: 10, border: 0)
    box.chamfer = 9
    tilesRow.translatesAutoresizingMaskIntoConstraints = false
    box.addSubview(tilesRow)
    NSLayoutConstraint.activate([
        tilesRow.topAnchor.constraint(equalTo: box.topAnchor, constant: 12),
        tilesRow.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -12),
        tilesRow.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
        tilesRow.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -14),
    ])
    return box
}

@MainActor
private func safeToFormatRow(_ s: RunSummary) -> NSView? {
    guard !s.safeToFormat.isEmpty else { return nil }
    let pill = Pill(L("可放心格式化", "Safe to format"), tint: Theme.success, symbol: "checkmark.shield.fill")
    let names = makeLabel(s.safeToFormat.joined(separator: ", "))
    names.font = Typo.rowTitle
    names.lineBreakMode = .byTruncatingTail
    names.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    let note = makeLabel(L("整张卡已上传，且最近一次校验通过", "Whole card uploaded and its latest check against the cloud passed"),
                         color: .secondaryLabelColor)
    note.font = Typo.caption
    note.lineBreakMode = .byTruncatingTail
    note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return hstack([pill, names, note], spacing: 10, alignment: .centerY)
}

@MainActor
private func issuesBlock(_ s: RunSummary, engine: QueueEngine, retryButton: NSView?) -> NSView? {
    guard !s.issues.isEmpty else { return nil }
    let title = makeLabel(L("需要处理", "Needs attention"))
    title.font = .systemFont(ofSize: 12.5, weight: .semibold)
    let count = Pill("\(s.issues.count)", tint: Theme.warning)
    var head: [NSView] = [title, count, flexibleSpacer()]
    if let retryButton { head.append(retryButton) }
    let header = hstack(head, spacing: 8)
    var rows: [NSView] = [header]
    for i in s.issues.prefix(5) {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: i.isVerify ? "exclamationmark.shield.fill" : "exclamationmark.triangle.fill", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
        icon.contentTintColor = i.isVerify ? Theme.danger : Theme.warning
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
        let name = makeLabel(i.name); name.font = Typo.rowTitle
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let reason = makeLabel(i.reason, color: .secondaryLabelColor, multiline: true)
        reason.font = Typo.caption
        reason.maximumNumberOfLines = 2
        reason.isSelectable = true
        let col = vstack([name, reason], spacing: 2)
        for v in [name, reason] { v.widthAnchor.constraint(lessThanOrEqualTo: col.widthAnchor).isActive = true }
        col.setContentHuggingPriority(.defaultLow, for: .horizontal)
        col.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let r = hstack([icon, col], spacing: 8, alignment: .top)
        rows.append(r)
    }
    if s.issues.count > 5 {
        let more = makeLabel(L("另有 \(s.issues.count - 5) 项，见下面的队列", "+\(s.issues.count - 5) more in the queue below"), color: .tertiaryLabelColor)
        more.font = Typo.caption
        rows.append(more)
    }
    let block = vstack(rows, spacing: 8)
    header.widthAnchor.constraint(equalTo: block.widthAnchor).isActive = true
    for r in rows.dropFirst() { r.widthAnchor.constraint(lessThanOrEqualTo: block.widthAnchor).isActive = true }
    return block
}

/// "312 GB of 750 GB used in the last 24 h (Google’s daily upload cap)"
@MainActor
private func capFootnote(_ engine: QueueEngine) -> NSView? {
    let r = engine.primaryCapRemote
    let used = engine.capUsed24h(r)
    guard used > 0 else { return nil }
    let l = makeLabel(L("Google 每日上限：过去 24 小时已上传 ", "Google daily cap: ") + Format.bytes(used) + " / " + Format.bytes(QueueEngine.dailyCapBytes)
                      + L("", " used in the last 24 h"), color: .tertiaryLabelColor)
    l.font = Typo.caption
    l.toolTip = L("Google Drive 每个账号滚动 24 小时内约可上传 750 GB；用满后队列自动暂停，额度恢复后继续。",
                  "Google Drive allows about 750 GB of uploads per account in any rolling 24 hours; at the cap the queue pauses and continues when quota frees up.")
    return l
}

// MARK: - "All done" card

@MainActor
final class RunSummaryCard: CardBox {
    let summary: RunSummary
    private let badge: SummaryBadgeView

    init(summary s: RunSummary, engine: QueueEngine, onReveal: @escaping () -> Void) {
        summary = s
        let tint = s.hasIssues ? Theme.warning : Theme.success
        badge = SummaryBadgeView(symbol: s.hasIssues ? "exclamationmark" : "checkmark", tint: tint)
        super.init(title: nil)
        stack.spacing = 14
        strokeColor = tint.withAlphaComponent(0.35)
        setAccessibilityLabel(s.headline + ". " + s.countsLine)

        let title = makeLabel(s.headline)
        title.font = .systemFont(ofSize: 18, weight: .semibold)
        let tc = osdLabel("")
        tc.attributedStringValue = osdString("END  TC " + Format.timecode(s.duration), color: .tertiaryLabelColor)
        let titleRow = hstack([title, tc], spacing: 10, alignment: .firstBaseline)
        let sub = makeLabel(L("完成于 ", "Finished ") + Format.clockDay(s.finishedAt) + " · " + s.countsLine, color: .secondaryLabelColor)
        sub.font = Typo.caption
        sub.lineBreakMode = .byTruncatingTail
        sub.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let titleCol = vstack([titleRow, sub], spacing: 3)
        titleCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var actions: [NSView] = []
        if s.revealRemote != nil || s.revealLocal != nil {
            let b = CFButton(s.revealLocal != nil ? L("在访达中显示", "Show in Finder") : L("在 CloudFerry 中查看", "Show in CloudFerry"),
                             style: .secondary, size: .small, symbol: "folder", action: onReveal)
            b.toolTip = s.revealLocal ?? ((s.revealRemote ?? "") + ":" + s.revealPath)
            actions.append(b)
        }
        if s.revealIsDrive, let r = s.revealRemote {
            let fs = r + ":" + s.revealPath
            let b = CFButton(L("在 Google Drive 打开", "Open in Google Drive"), style: .secondary, size: .small, symbol: "safari") {
                engine.openInDriveWeb(fs: fs)
            }
            actions.append(b)
        }
        let dismiss = CFButton(L("关闭", "Dismiss"), style: .plain, size: .small) { engine.dismissRunSummary() }
        dismiss.toolTip = L("收起这张卡片（记录会留在「上一轮」和历史记录里）", "Hide this card (it stays under “Last run” and in History)")
        actions.append(dismiss)
        addRow(hstack([badge, titleCol, flexibleSpacer()] + actions, spacing: 12))

        addRow(summaryTiles(s, engine: engine))
        if let safe = safeToFormatRow(s) { addRow(safe) }
        let failedNow = engine.failedJobs.count
        let retry: NSView? = failedNow > 0
            ? CFButton(retryFailedTitle(failedNow), style: .secondary, size: .small, symbol: "arrow.clockwise") {
                engine.retryFailed()
            } : nil
        if let issues = issuesBlock(s, engine: engine, retryButton: retry) { addDivider(); addRow(issues) }
        if let foot = capFootnote(engine) { addRow(foot) }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Called once per new summary when it first appears.
    func celebrate() {
        guard !reduceMotion else { return }
        fadeIn(self, duration: 0.28)
        badge.celebrate()
    }
}

// MARK: - "Last run" (collapsed summary + recent files)

@MainActor
final class LastRunView: CardBox {
    init(summary s: RunSummary, engine: QueueEngine, expanded: Bool, onToggle: @escaping () -> Void) {
        super.init(title: nil)
        stack.spacing = 12
        let chevron = NSImageView()
        chevron.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
        chevron.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        chevron.contentTintColor = .secondaryLabelColor
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.widthAnchor.constraint(equalToConstant: 14).isActive = true
        let title = makeLabel(L("上一轮", "Last run"))
        title.font = .systemFont(ofSize: 12.5, weight: .semibold)
        var line = Format.clockDay(s.finishedAt) + " · " + s.countsLine
        if s.verifiable > 0 { line += " · " + L("已校验 \(s.verified)/\(s.verifiable)", "verified \(s.verified)/\(s.verifiable)") }
        let detail = makeLabel(line, color: .secondaryLabelColor)
        detail.font = Typo.number(11.5)
        detail.lineBreakMode = .byTruncatingTail
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var head: [NSView] = [chevron, title, detail, flexibleSpacer()]
        if s.hasIssues {
            let n = s.issues.count
            head.append(Pill((n == 1 ? L("1 项需处理", "1 needs attention") : L("\(n) 项需处理", "\(n) need attention")), tint: Theme.warning, symbol: "exclamationmark.triangle.fill"))
        }
        else { head.append(Pill(L("全部完成", "All done"), tint: Theme.success, symbol: "checkmark")) }
        let header = hstack(head, spacing: 8)
        header.toolTip = expanded ? L("点击收起", "Click to collapse") : L("点击展开详情", "Click for details")
        addRow(header)
        let click = NSClickGestureRecognizer(target: self, action: #selector(headerClicked))
        header.addGestureRecognizer(click)
        toggle = onToggle
        guard expanded else { return }
        addRow(summaryTiles(s, engine: engine))
        if let safe = safeToFormatRow(s) { addRow(safe) }
        if let issues = issuesBlock(s, engine: engine, retryButton: nil) { addRow(issues) }
        if !s.recentFiles.isEmpty {
            let t = makeLabel(L("最后完成的文件", "Last files")); t.font = .systemFont(ofSize: 12, weight: .semibold)
            let list = NSStackView(); list.orientation = .vertical; list.alignment = .leading; list.spacing = 0
            for f in s.recentFiles.prefix(8) {
                let r = DoneFileRow(); r.show(f)
                list.addArrangedSubview(r)
                r.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
            }
            let col = vstack([t, list], spacing: 6)
            list.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
            addRow(col)
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    private var toggle: (() -> Void)?
    @objc private func headerClicked() { toggle?() }
}

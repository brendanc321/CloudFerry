import AppKit

// 菜单栏（v1.3）：单色模板图标（跟随系统明暗）+ 下拉菜单顶部的实时状态面板

enum MenuBarState { case idle, active, paused, failed }

/// 菜单栏图标：和 App 图标同一个「圆环 C + 箭头」，单色模板图（系统自动配黑/白）
@MainActor
func menuBarGlyph(_ state: MenuBarState) -> NSImage? {
    // 打包好的「G + 箭头」模板图（18pt，@2x 像素）；暂停时半透明，失败时菜单栏文字会显示「!」
    if let g = bundledMenuGlyph {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            NSGraphicsContext.current?.imageInterpolation = .high
            g.draw(in: rect, from: .zero, operation: .sourceOver, fraction: state == .paused ? 0.45 : 1)
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "CloudFerry"
        return img
    }
    let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
        guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
        let black = CGColor(gray: 0, alpha: 1)
        let T = rect.width, k: CGFloat = 1.3          // 放大一点填满 18pt
        switch state {
        case .idle, .active:
            drawCRingMark(ctx, origin: .zero, size: T, ring: black, arrow: black, scale: k)
        case .paused:
            drawCRingMark(ctx, origin: .zero, size: T, ring: black, arrow: nil, scale: k)
            ctx.setFillColor(black)
            ctx.fill(CGRect(x: T * 0.36, y: T * 0.34, width: T * 0.1, height: T * 0.32))
            ctx.fill(CGRect(x: T * 0.54, y: T * 0.34, width: T * 0.1, height: T * 0.32))
        case .failed:
            drawCRingMark(ctx, origin: .zero, size: T, ring: black, arrow: nil, scale: k)
            ctx.setFillColor(black)
            ctx.fill(CGRect(x: T * 0.45, y: T * 0.44, width: T * 0.1, height: T * 0.24))
            ctx.fill(CGRect(x: T * 0.45, y: T * 0.30, width: T * 0.1, height: T * 0.09))
        }
        return true
    }
    img.isTemplate = true
    img.accessibilityDescription = "CloudFerry"
    return img
}

@MainActor
final class StatusPanelView: NSView {
    static let width: CGFloat = 312

    private let logo = NSImageView()
    private let appName = makeLabel("CloudFerry")
    private let statusPill = Pill("", tint: .secondaryLabelColor)

    private let route = makeLabel("", color: .secondaryLabelColor)
    private let bar = GradientProgressBar()
    private let pct = makeLabel("—")
    private let bytes = makeLabel("", color: .secondaryLabelColor)
    private let speed = makeLabel("", color: Theme.accent)
    private let eta = makeLabel("", color: .secondaryLabelColor)
    private let bits = makeLabel("", color: .secondaryLabelColor)
    private let spark = ThroughputChartView()
    private let files = makeLabel("", color: .secondaryLabelColor)
    /// "All done ≈ 06:10 · 3 more queued" (whole-queue forecast while more tasks follow)
    private let forecastLine = makeLabel("", color: .secondaryLabelColor)
    private var activeBox: NSStackView!
    /// Which block the open menu shows (switched only when the menu opens, so it never jumps while open).
    private enum Mode { case active, done, idle }
    private var shownMode: Mode = .idle

    private let idleTitle = makeLabel("", color: .secondaryLabelColor)
    private var idleBox: NSStackView!

    // v1.4: end-of-queue summary
    private let doneIcon = NSImageView()
    private let doneTitle = makeLabel("")
    private let doneDetail = makeLabel("", color: .secondaryLabelColor)
    private let doneExtra = makeLabel("", color: .secondaryLabelColor)
    private let doneIssue = makeLabel("", color: .secondaryLabelColor)
    private var doneBox: NSStackView!

    /// "Source not found: /Volumes/A002 (card/drive may be unplugged — …)" → "Source not found: /Volumes/A002"; also drops a " · quick check" tail
    static func compactReason(_ r: String) -> String {
        var t = r
        for open in [" (", "（", " · "] {
            if let k = t.range(of: open), k.lowerBound > t.startIndex { t = String(t[..<k.lowerBound]) }
        }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// The big speed value of the live block (self-test).
    var liveSpeedText: String { speed.stringValue }

    /// One short line for the live block once nothing is transferring.
    static func stateLine(_ state: QueueState, engine: QueueEngine) -> String {
        switch state {
        case .running: return L("正在收尾…", "Finishing up…")
        case .verifying: return L("正在与网盘核对上传结果…", "Checking uploads against the cloud…")
        case .waiting(.retry(let d)): return L("等待自动重试（", "Retrying ") + Format.relative(d) + L("）", "")
        case .waiting(.dailyCap): return L("已到 Google 每日上限，稍后自动续传", "Daily Google cap reached; resumes automatically")
        case .waiting(.card(let name)): return L("等待插入储存卡「\(name)」", "Waiting for card “\(name)”")
        case .paused: return L("已暂停", "Paused")
        case .done(let s), .doneWithIssues(let s): return s.headline + " · " + L("完成于 ", "finished ") + Format.clockDay(s.finishedAt)
        case .idle: return L("当前没有任务在传", "Nothing transferring")
        }
    }

    private let todayValue = makeLabel("", color: .secondaryLabelColor)
    private let todayBar = GradientProgressBar()

    private var root: NSStackView!

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 100))
        logo.image = makeLogoImage(size: 26)
        logo.translatesAutoresizingMaskIntoConstraints = false
        logo.widthAnchor.constraint(equalToConstant: 26).isActive = true
        logo.heightAnchor.constraint(equalToConstant: 26).isActive = true
        appName.font = .systemFont(ofSize: 13.5, weight: .semibold)
        let head = hstack([logo, appName, flexibleSpacer(), statusPill], spacing: 9)

        route.font = Typo.caption; route.lineBreakMode = .byTruncatingMiddle
        route.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bar.barHeight = 6; bar.segmented = true; bar.translatesAutoresizingMaskIntoConstraints = false
        pct.font = Typo.number(12.5, .semibold)
        bytes.font = Typo.number(11.5)
        speed.font = Typo.number(12.5, .semibold)
        eta.font = Typo.caption
        bits.font = Typo.number(11)
        files.font = Typo.caption
        forecastLine.font = Typo.caption
        forecastLine.lineBreakMode = .byTruncatingTail
        forecastLine.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spark.translatesAutoresizingMaskIntoConstraints = false
        spark.heightAnchor.constraint(equalToConstant: 30).isActive = true
        spark.compact = true; spark.windowSize = 60
        let line1 = hstack([pct, bytes, flexibleSpacer(), speed], spacing: 6, alignment: .firstBaseline)
        let line2 = hstack([eta, flexibleSpacer(), bits], spacing: 6, alignment: .firstBaseline)
        activeBox = vstack([route, bar, line1, line2, forecastLine, spark, files], spacing: 6)
        activeBox.setCustomSpacing(9, after: route)
        for v in [route, bar, line1, line2, forecastLine, spark, files] as [NSView] { v.widthAnchor.constraint(equalTo: activeBox.widthAnchor).isActive = true }

        idleTitle.font = Typo.caption
        idleTitle.lineBreakMode = .byWordWrapping; idleTitle.maximumNumberOfLines = 3
        idleTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        idleBox = vstack([idleTitle], spacing: 4)
        idleTitle.widthAnchor.constraint(equalTo: idleBox.widthAnchor).isActive = true

        doneIcon.symbolConfiguration = .init(pointSize: 13, weight: .bold)
        doneTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        doneDetail.font = Typo.number(11.5)
        doneDetail.lineBreakMode = .byWordWrapping; doneDetail.maximumNumberOfLines = 2
        doneDetail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for l in [doneExtra, doneIssue] {
            l.font = Typo.caption
            l.lineBreakMode = .byWordWrapping; l.maximumNumberOfLines = 3
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        doneIssue.textColor = Theme.warning
        let doneHead = hstack([doneIcon, doneTitle], spacing: 6)
        doneBox = vstack([doneHead, doneDetail, doneExtra, doneIssue], spacing: 4)
        for v in [doneDetail, doneExtra, doneIssue] as [NSView] { v.widthAnchor.constraint(equalTo: doneBox.widthAnchor).isActive = true }

        let todayLabel = makeLabel(L("24 小时内已上传", "Uploaded · last 24 h"), color: .secondaryLabelColor)
        todayLabel.font = Typo.caption
        todayValue.font = Typo.number(11)
        todayBar.barHeight = 4; todayBar.segmented = true; todayBar.translatesAutoresizingMaskIntoConstraints = false
        let todayRow = hstack([todayLabel, flexibleSpacer(), todayValue], spacing: 6)
        let today = vstack([todayRow, todayBar], spacing: 5)
        for v in [todayRow, todayBar] as [NSView] { v.widthAnchor.constraint(equalTo: today.widthAnchor).isActive = true }

        let sep = HairlineView()
        root = vstack([head, activeBox, doneBox, idleBox, sep, today], spacing: 12)
        root.translatesAutoresizingMaskIntoConstraints = false
        addSubview(root)
        for v in [head, activeBox, doneBox, idleBox, sep, today] as [NSView] { v.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            root.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            root.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            widthAnchor.constraint(equalToConstant: Self.width),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// structural = true 时才切换布局（菜单打开前调用）；打开期间只改数字，避免菜单跳动
    func update(_ engine: QueueEngine, structural: Bool) {
        let job = engine.activeJob
        let state = engine.queueState
        let failed = engine.failedJobs
        let (pillText, pillTint): (String, NSColor) = {
            switch state {
            case .running: return job != nil ? (L("传输中", "Transferring"), Theme.accent) : (L("收尾中", "Finishing"), Theme.accent)
            case .verifying: return (L("核对中", "Checking"), Theme.accent)
            case .waiting(.retry): return (L("等待重试", "Retrying soon"), Theme.warning)
            case .waiting(.dailyCap): return (L("每日上限", "Daily cap"), Theme.warning)
            case .waiting(.card): return (L("等待储存卡", "Waiting for card"), Theme.warning)
            case .paused: return (L("已暂停", "Paused"), Theme.warning)
            case .done: return (L("全部完成", "All done"), Theme.success)
            case .doneWithIssues: return (L("需要处理", "Needs attention"), Theme.warning)
            case .idle: return failed.isEmpty ? (L("空闲", "Idle"), .secondaryLabelColor) : (L("有任务失败", "Task failed"), Theme.danger)
            }
        }()
        statusPill.setText(pillText); statusPill.tint = pillTint

        let summary = state.summary
        let mode: Mode = job != nil ? .active : (summary != nil ? .done : .idle)
        let queuedMore = engine.jobs.filter { $0.status == .queued }.count
        let forecast = job != nil && queuedMore > 0 ? engine.queueForecast() : nil
        if structural {
            shownMode = mode
            activeBox.isHidden = mode != .active
            doneBox.isHidden = mode != .done
            idleBox.isHidden = mode != .idle
            forecastLine.isHidden = forecast == nil
        }
        if let s = summary, shownMode == .done {
            doneIcon.image = NSImage(systemSymbolName: s.hasIssues ? "exclamationmark.triangle.fill" : "checkmark.circle.fill", accessibilityDescription: nil)
            doneIcon.contentTintColor = s.hasIssues ? Theme.warning : Theme.success
            // The pill above already says "All done" / "Needs attention": lead with when
            doneTitle.stringValue = L("完成于 ", "Finished ") + Format.clockDay(s.finishedAt)
            var parts = s.countsLine.components(separatedBy: " · ")
            if let a = s.avgSpeed { parts.append(L("平均 ", "avg ") + Format.speed(a)) }
            // Wrap only between segments, never inside "99.5 MB/s" or "平均" (NBSP + word joiners; CJK breaks anywhere)
            doneDetail.stringValue = parts.map {
                $0.replacingOccurrences(of: " ", with: "\u{00A0}").map(String.init).joined(separator: "\u{2060}")
            }.joined(separator: " · ")
            var extra: [String] = []
            if !s.safeToFormat.isEmpty { extra.append(L("可放心格式化：", "Safe to format: ") + s.safeToFormat.joined(separator: ", ")) }
            if s.verifiable > 0 && s.safeToFormat.isEmpty { extra.append(L("已校验 \(s.verified)/\(s.verifiable)", "Verified \(s.verified)/\(s.verifiable)")) }
            doneExtra.stringValue = extra.joined(separator: "\n")
            doneExtra.isHidden = extra.isEmpty
            if let i = s.issues.first {
                // The panel is narrow: name + the reason without its "(reconnect it and…)" hint; full text on hover
                doneIssue.stringValue = "“\(i.name)” — " + Self.compactReason(i.reason)
                    + (s.issues.count > 1 ? L("（另有 \(s.issues.count - 1) 项）", " (+\(s.issues.count - 1) more)") : "")
                doneIssue.toolTip = i.reason
            }
            doneIssue.isHidden = s.issues.isEmpty
        }
        if let j = job, shownMode == .active {
            route.stringValue = j.sourceLabel + "  →  " + j.destLabel
            bar.progress = j.hasSizeInfo ? j.progress : 0
            pct.stringValue = j.hasSizeInfo ? "\(Int(j.progress * 100))%" : L("扫描中", "Scanning")
            bytes.stringValue = Format.bytes(j.bytes) + (j.totalBytes > 0 ? " / " + Format.bytes(j.totalBytes) : "")
            speed.stringValue = Format.speed(j.speed); speed.textColor = Theme.accent
            // v1.4: when a speed limit is on, show it here instead of the Mbps figure (both don't fit on one line)
            bits.stringValue = engine.effectiveLimitBytes.map { L("限速 ", "Limit ") + Format.speed($0) } ?? ("≈ " + Format.bits(j.speed))
            bits.textColor = engine.effectiveLimitBytes == nil ? .secondaryLabelColor : .systemOrange
            if let s = j.etaSeconds, s > 0 {
                eta.stringValue = "ETA " + Format.timecode(s) + L(" · 约 ", " · ≈ ") + Format.clock(Date().addingTimeInterval(Double(s))) + L(" 完成", " done")
            } else { eta.stringValue = L("正在估算剩余时间…", "Estimating time left…") }
            spark.values = engine.speedHistory; spark.live = true
            files.stringValue = L("文件 ", "Files ") + "\(j.transfersDone) / \(max(j.totalTransfers, j.transfersDone))"
                + L(" · \(engine.liveFiles.count) 个连接", " · \(engine.liveFiles.count) connections")
                + (j.errorsCount > 0 ? L(" · 出错 \(j.errorsCount)", " · \(j.errorsCount) errors") : "")
            if !forecastLine.isHidden {
                forecastLine.stringValue = forecast.map {
                    QueueEngine.forecastPhrase($0, sentence: true, pausedNote: false) + L(" · 另有 \(queuedMore) 个排队", " · \(queuedMore) more queued")
                } ?? ""
                forecastLine.toolTip = forecast.flatMap { QueueEngine.forecastPausedNote($0) }
            }
        } else if shownMode == .active {
            // The menu was opened while transferring and the transfer has ended: the live values go idle right
            // away instead of freezing on the last speed / ETA (the layout switches the next time it opens).
            pct.stringValue = summary != nil ? "100%" : "—"
            if summary != nil { bar.progress = 1 }
            bytes.stringValue = summary.map { Format.bytes($0.bytes) } ?? ""
            speed.stringValue = "—"; speed.textColor = .tertiaryLabelColor
            bits.stringValue = L("空闲", "Idle")
            eta.stringValue = Self.stateLine(state, engine: engine)
            spark.values = engine.speedHistory; spark.live = false
            files.stringValue = summary?.countsLine ?? ""
            forecastLine.stringValue = ""
        }
        if mode == .active && shownMode != .active, let j = job {
            // A transfer started while the menu was open: say so in the block that's showing.
            let line = L("正在传输 ", "Transferring ") + j.sourceLabel + " · " + Format.speed(j.speed)
            if shownMode == .done { doneTitle.stringValue = line } else { idleTitle.stringValue = line; idleTitle.textColor = Theme.accent }
        } else if mode != .active && shownMode == .idle {
            switch state {
            case .paused:
                idleTitle.stringValue = engine.globalPaused ? L("已全部暂停。点下面的「全部继续」接着传。", "Everything is paused. Click Resume all below to continue.")
                    : engine.storageFullSince != nil ? L("网盘空间已满，队列已暂停。腾出空间后在 CloudFerry 里点「继续」。", "Google Drive is full — queue paused. Free up space, then click Resume in CloudFerry.")
                    : L("有任务已暂停。在 CloudFerry 里点「继续」接着传。", "Some tasks are paused. Resume them in CloudFerry to continue.")
            case .running:
                idleTitle.stringValue = L("正在收尾…", "Finishing up…")
            case .verifying:
                idleTitle.stringValue = L("正在与网盘核对上传结果，完成后会通知你。", "Checking uploads against the cloud; you'll be notified when it's done.")
            case .waiting(.retry(let d)):
                idleTitle.stringValue = L("临时出错，", "Temporary error; retrying ") + Format.relative(d) + L(" 自动重试。", ".")
            case .waiting(.dailyCap(let d)):
                idleTitle.stringValue = L("已到 Google 每日上限，", "Daily Google cap reached; resumes ") + (d.map { Format.relative($0) } ?? "—")
                    + L(" 自动续传。等待期间 Mac 可以睡眠。", ". Your Mac may sleep meanwhile.")
            case .waiting(.card(let name)):
                idleTitle.stringValue = L("插入储存卡「\(name)」后继续。", "Insert card “\(name)” to continue.")
            case .idle, .done, .doneWithIssues:
                if let f = failed.first {
                    // Name the failed task and why (first line of the error)
                    idleTitle.stringValue = "“\(f.sourceLabel)” " + L("失败：", "failed: ") + Self.compactReason(QueueEngine.shortReason(f.error))
                        + (failed.count > 1 ? L("（另有 \(failed.count - 1) 个）", " (+\(failed.count - 1) more)") : "")
                    idleTitle.textColor = Theme.danger
                } else {
                    idleTitle.stringValue = L("没有正在传的任务。把储存卡拖到 Dock 图标上就能开始备份。", "Nothing transferring. Drop a card on the Dock icon to start a backup.")
                }
            }
            if failed.isEmpty || state != .idle { idleTitle.textColor = .secondaryLabelColor }
        }
        let cap = QueueEngine.dailyCapBytes
        let today = engine.todayUploaded
        todayValue.stringValue = Format.bytes(today) + " / " + Format.bytes(cap)
        todayValue.textColor = today > cap - 100_000_000_000 ? Theme.warning : .secondaryLabelColor
        todayBar.progress = min(1, Double(today) / Double(cap))

        if structural {
            layoutSubtreeIfNeeded()
            let h = root.fittingSize.height + 24
            setFrameSize(NSSize(width: Self.width, height: h))
        }
    }
}

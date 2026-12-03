import AppKit

// MARK: - Job row pieces (v1.4)
//
// Kept out of TransfersView.swift so that file only gets one-line hooks: verify pills/captions (never "safe to
// format" unless the latest check of a whole card passed), the plain-language problem area with ONE fix button,
// "Insert card … to continue", the preset tag on queued rows and the per-task Preset ▸ submenu.

extension JobRowView {

    static func smallCaption(_ t: String, _ c: NSColor = .secondaryLabelColor, lines: Int = 1) -> NSTextField {
        let l = makeLabel(t, color: c, multiline: lines > 1)
        l.font = Typo.caption
        l.maximumNumberOfLines = lines
        l.lineBreakMode = lines > 1 ? .byWordWrapping : .byTruncatingTail
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return l
    }

    // MARK: Verify

    /// Status pill of a completed task: shows the latest check, and "safe to format" only when it's really safe.
    static func completedPill(_ job: TransferJob, _ engine: QueueEngine) -> Pill {
        if engine.verifyingJobs.contains(job.id) {
            if engine.isVerifyRunning(job.id) {
                var t = L("校验中", "Verifying")
                if let p = engine.verifyProgress(job.id), p.total > 0 { t += " \(min(99, p.done * 100 / p.total))%" } else { t += "…" }
                return Pill(t, tint: Theme.accent, symbol: "hourglass")
            }
            return Pill(L("等待校验", "Waiting to verify"), tint: .secondaryLabelColor, symbol: "clock")
        }
        switch job.verifyState {
        case .needsCard?:
            return Pill(L("插卡后校验", "Insert card to verify"), tint: .secondaryLabelColor, symbol: "sdcard")
        case .failed?:
            return Pill(L("校验未通过", "Verify failed"), tint: .systemRed, symbol: "xmark.shield.fill")
        case .error? where !job.verified:
            return Pill(L("未能校验", "Couldn't verify"), tint: .systemOrange, symbol: "exclamationmark.shield")
        default: break
        }
        if job.safeToFormat {
            return Pill(L("已校验 · 可放心格式化", "Verified · safe to format"), tint: .systemGreen, symbol: "checkmark.shield.fill")
        }
        if job.latestCheckPassed {
            if job.direction == .upload && job.isCardJob && !job.isWholeCardBackup {
                // Not the green shield: only part of the card is in the cloud, so it isn't safe to format
                let p = Pill(L("已校验 · 只备份了一部分", "Verified · partial backup"), tint: .systemOrange, symbol: "checkmark.circle")
                p.toolTip = L("选中的文件都已校验，但卡里还有没备份的内容，不要格式化这张卡。",
                              "The chosen files are verified, but the rest of the card isn't backed up — don't format it.")
                return p
            }
            return Pill(L("已校验", "Verified"), tint: .systemGreen, symbol: "checkmark.shield.fill")
        }
        return Pill(job.status.label, tint: .systemGreen, symbol: "checkmark")
    }

    /// Lines under a completed task about its checks. A failed check's note is always shown.
    static func verifyCaptions(_ job: TransferJob, _ engine: QueueEngine) -> [NSView] {
        var v: [NSView] = []
        if engine.verifyingJobs.contains(job.id) {
            if engine.isVerifyRunning(job.id), let p = engine.verifyProgress(job.id), p.total > 0 {
                v.append(smallCaption(L("正在核对 \(p.done) / \(p.total) 个文件…（可以在右键菜单里取消）", "Checking \(p.done) / \(p.total) files… (cancel from the right-click menu)")))
            } else if !engine.isVerifyRunning(job.id) {
                v.append(smallCaption(L("排队等待校验（校验一次只跑一个）", "Waiting its turn to be checked (one check at a time)")))
            }
            return v
        }
        switch job.verifyState {
        case .needsCard?:
            v.append(smallCaption(L("插入储存卡\(job.cardDescription)后会自动校验。", "Insert card \(job.cardDescription) and the check runs by itself."), .secondaryLabelColor, lines: 2))
        case .failed?:
            v.append(smallCaption(L("校验结果：", "Verify: ") + (job.verifyNote ?? "") + L(" · 先不要格式化储存卡", " · don't format the card yet"), .systemRed, lines: 3))
        case .error?:
            let note = String((job.verifyNote ?? "").drop { $0 == "?" || $0 == " " })
            v.append(job.verified
                     ? smallCaption(L("最近一次校验没能完成：", "The last check couldn't run: ") + note + L("。之前的校验结果仍然有效。", ". The earlier check still stands."), .systemOrange, lines: 2)
                     : smallCaption(L("没能校验：", "Couldn't verify: ") + note, .systemOrange, lines: 2))
        default:
            // A failed verdict is always shown (also on records from before v1.4)
            if let note = job.verifyNote, !job.latestCheckPassed, !note.hasPrefix("?") {
                v.append(smallCaption(L("校验结果：", "Verify: ") + note, .systemRed, lines: 3))
            }
        }
        if job.latestCheckPassed && job.direction == .upload && job.isCardJob && !job.coversWholeCard {
            v.append(smallCaption(L("只备份了卡里的一部分，所以不提示“可格式化”", "Only part of the card was backed up, so it doesn't say “safe to format”"), .tertiaryLabelColor))
        }
        return v
    }

    // MARK: Waiting for card

    static func waitingForCardView(_ job: TransferJob) -> NSView {
        let name = job.volumeName ?? job.sourceLabel
        var facts: [String] = []
        if let t = job.volumeTotal, t > 0 { facts.append(TransferJob.cardCapacityText(t)) }
        if let seen = job.volumeLastSeen { facts.append(L("最后连接于 ", "last seen ") + Format.clock(seen)) }
        let factText = facts.isEmpty ? "" : L("（", " (") + facts.joined(separator: L("，", ", ")) + L("）", ")")
        var v: [NSView] = [smallCaption(L("插入储存卡「\(name)」\(factText)后自动继续 · 已传完的文件不会重传",
                                          "Insert card ‘\(name)’\(factText) to continue · finished files won't be re-sent"), .systemOrange, lines: 2)]
        if let e = job.error, !e.isEmpty { v.append(smallCaption(e, .secondaryLabelColor, lines: 2)) }
        return vstack(v, spacing: 4)
    }

    static func waitingForCardPill(_ job: TransferJob) -> Pill {
        Pill(L("等待插卡「\(job.volumeName ?? job.sourceLabel)」", "Insert card ‘\(job.volumeName ?? job.sourceLabel)’"), tint: .systemOrange, symbol: "sdcard")
    }

    // MARK: Problems

    /// Headline + one-line explanation + ONE fix button; the raw error sits behind "Details" with "Copy details".
    static func problemView(_ job: TransferJob, _ engine: QueueEngine, _ info: JobProblemInfo) -> NSView {
        let color: NSColor = info.severe ? .systemRed : .systemOrange
        let head = makeLabel(info.headline, color: color, multiline: true)
        head.font = .systemFont(ofSize: 12.5, weight: .semibold)
        head.maximumNumberOfLines = 2
        head.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let detail = smallCaption(info.detail, .secondaryLabelColor, lines: 3)
        var rows: [NSView] = [head, detail]

        var buttons: [NSView] = []
        if let action = info.action {
            let fix = CFButton(info.actionTitle, style: info.severe ? .primary : .secondary, size: .small)
            fix.onAction { [weak fix] in runFix(action, job: job, engine: engine, from: fix) }
            buttons.append(fix)
        }
        let raw = (job.error ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var rawLabel: NSTextField? = nil
        if !raw.isEmpty {
            let r = smallCaption(String(raw.prefix(1200)), .tertiaryLabelColor, lines: 8)
            r.isSelectable = true
            r.isHidden = true
            rawLabel = r
            let toggle = CFButton(L("详情", "Details"), style: .plain, size: .small, symbol: "chevron.right")
            toggle.onAction { [weak toggle, weak r] in
                guard let r else { return }
                r.isHidden.toggle()
                toggle?.setSymbol(r.isHidden ? "chevron.right" : "chevron.down")
            }
            let copy = CFButton(L("拷贝详情", "Copy details"), style: .plain, size: .small, symbol: "doc.on.doc")
            copy.onAction {
                let text = [info.headline, job.sourceFs + " → " + job.destFs, raw] + (job.failedFiles ?? []).prefix(200).map { "  " + $0 }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text.joined(separator: "\n"), forType: .string)
            }
            buttons += [toggle, copy]
        }
        if !buttons.isEmpty { rows.append(hstack(buttons, spacing: 6, alignment: .centerY)) }
        if let rawLabel { rows.append(rawLabel) }
        let v = vstack(rows, spacing: 5)
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return v
    }

    static func runFix(_ action: JobFixAction, job: TransferJob, engine: QueueEngine, from view: NSView?) {
        switch action {
        case .openPrivacySettings:
            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") { NSWorkspace.shared.open(u) }
        case .retry:
            engine.retry(job.id)
        case .fixConnection:
            (view?.window?.contentViewController as? RootSplitVC)?.reconnectBestWay()
        case .changeDestination:
            askNewDestination(job, engine, window: view?.window)
        case .openDriveTrash:
            if let u = URL(string: "https://drive.google.com/drive/trash") { NSWorkspace.shared.open(u) }
        case .resumeQueue:
            engine.resumeAfterStorageFull()
        case .retryFailedFiles:
            engine.retryFailedFiles(job.id)
        }
    }

    /// "Change destination…": edit the cloud path (same remote by default) and re-queue. A destination that can't work
    /// (no remote prefix, unknown remote) is refused with the reason, and the dialog comes back with what was typed.
    static func askNewDestination(_ job: TransferJob, _ engine: QueueEngine, window: NSWindow?, typed: String? = nil, problem: String? = nil) {
        let a = NSAlert()
        a.messageText = L("换一个目的地", "Choose another destination")
        var info = L("格式：网盘名:文件夹/子文件夹（例如 gdrive:CloudFerry-Backup/A002）。任务会改到新位置重新排队；旧位置里已传的文件会保留。",
                     "Format: remote:folder/subfolder (e.g. gdrive:CloudFerry-Backup/A002). The task is re-queued with the new destination; files already sent to the old one stay there.")
        if let problem {
            info = "⚠︎ " + problem + "\n\n" + info
            a.alertStyle = .warning
        }
        a.informativeText = info
        let field = NSTextField(string: typed ?? job.destFs)
        field.frame = NSRect(x: 0, y: 0, width: 380, height: 24)
        a.accessoryView = field
        a.addButton(withTitle: L("改并重新排队", "Change & re-queue"))
        a.addButton(withTitle: L("取消", "Cancel"))
        let done: (NSApplication.ModalResponse) -> Void = { r in
            guard r == .alertFirstButtonReturn else { return }
            let text = field.stringValue
            if let p = engine.changeDestination(job.id, to: text) {
                // Ask again after this sheet has gone away
                DispatchQueue.main.async { askNewDestination(job, engine, window: window, typed: text, problem: p) }
            }
        }
        if let window { a.beginSheetModal(for: window, completionHandler: done) } else { done(a.runModal()) }
    }

    // MARK: Presets

    /// Small tag on queued rows: which preset (or "Custom") this task will use.
    static func presetTagPill(_ job: TransferJob, _ engine: QueueEngine) -> Pill {
        let stale = engine.hasOlderSettings(job)
        let pinned = job.presetPinned == true
        let p = Pill(engine.presetTag(for: job), tint: stale ? .systemOrange : (pinned ? .secondaryLabelColor : .tertiaryLabelColor),
                     symbol: pinned ? "pin.fill" : "slider.horizontal.3")
        p.toolTip = stale
            ? L("这个任务用的是之前的设置。右键 → 预设 可以修改，或在队列上方点「全部改用当前设置」。", "This task uses the previous settings. Right-click → Preset to change it, or click “Apply current settings” above the queue.")
            : pinned
                ? L("这个预设是你给这个任务单独选的，改设置不会影响它。右键 → 预设 可以修改。", "You picked this preset for this task; changing Settings won't affect it. Right-click → Preset to change it.")
                : L("这个任务会用的设置预设。右键 → 预设 可以修改。", "Settings preset this task will use. Right-click → Preset to change it.")
        return p
    }

    /// Row menu: Preset ▸ (current settings / each preset).
    static func presetMenuItem(_ job: TransferJob, _ engine: QueueEngine) -> NSMenuItem {
        let item = NSMenuItem(title: L("预设", "Preset"), action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: nil)
        let sub = NSMenu()
        func add(_ title: String, checked: Bool, _ action: @escaping () -> Void) {
            let it = NSMenuItem(title: title, action: #selector(MenuAction.fire), keyEquivalent: "")
            let a = MenuAction(action); it.target = a; it.representedObject = a
            it.state = checked ? .on : .off
            sub.addItem(it)
        }
        let id = job.id
        add(L("当前设置（", "Current settings (") + engine.selectedPresetName + L("）", ")"),
            checked: job.presetPinned != true && QueueEngine.sameTransferSettings(job.settings, engine.settings)) { engine.setPreset(nil, forJob: id) }
        sub.addItem(.separator())
        for p in Preset.all {
            add(p.name, checked: job.presetID == p.id && QueueEngine.sameTransferSettings(job.settings, p.settings)) { engine.setPreset(p, forJob: id) }
        }
        item.submenu = sub
        return item
    }
}

/// Banner with two buttons (BannerView has one): e.g. storage full → [Open Drive Trash] [Resume], Resume being primary.
@MainActor
func twoActionBanner(kind: BannerView.Kind, title: String, message: String,
                     primary: (String, () -> Void), secondary: (String, () -> Void)) -> BannerView {
    let b = BannerView(kind: kind, title: title, message: message)
    if let row = b.subviews.compactMap({ $0 as? NSStackView }).first {
        row.addArrangedSubview(flexibleSpacer())
        row.addArrangedSubview(CFButton(secondary.0, style: .secondary, size: .small, action: secondary.1))
        row.addArrangedSubview(CFButton(primary.0, style: .primary, size: .small, action: primary.1))
        row.setCustomSpacing(8, after: row.arrangedSubviews[row.arrangedSubviews.count - 2])
    }
    return b
}

import Foundation

// Live-state self-test (CLOUDFERRY_SELFTEST_LIVE=<alias remote>) and demo variants for snapshots
// (CLOUDFERRY_DEMO=done | issues | idle). Test data only: temp files under CLOUDFERRY_DATA_DIR, a local
// alias remote from a temp RCLONE_CONFIG; never a card, never a real cloud.

extension QueueEngine {

    func runLiveSelfTest(remote r: String) async {
        func out(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
        var fails: [String] = []
        func check(_ ok: Bool, _ what: String) {
            if !ok { fails.append(what) }
            out((ok ? "  ok    " : "  FAIL  ") + what)
        }
        func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }
        let env = ProcessInfo.processInfo.environment
        guard isTestDataDir, let cfg = env["RCLONE_CONFIG"], cfg == configPath,
              !cfg.hasPrefix(NSHomeDirectory() + "/.config"), remote(named: r)?.type == "alias" else {
            out("LIVE_FAIL unsafe environment: needs CLOUDFERRY_DATA_DIR, a temp RCLONE_CONFIG and an alias remote")
            shutdown(); exit(3)
        }
        let now = Date()

        // 1) Decimal units
        check(Format.bytes(750_000_000_000) == "750 GB", "Format.bytes(750 GB) = \(Format.bytes(750_000_000_000))")
        check(Format.bytes(-5) == "—", "Format.bytes(negative) = —")
        check(Format.bytes(238_400_000_000) == "238.4 GB", "Format.bytes(238.4 GB) = \(Format.bytes(238_400_000_000))")
        check(Format.bytes(1_234_567_890) == "1.23 GB", "Format.bytes(1.23 GB) = \(Format.bytes(1_234_567_890))")
        check(Format.bytes(999_999) == "1 MB" && Format.bytes(0) == "0 B", "Format.bytes rounding / zero")

        // 2) Rolling-24 h cap meter, per remote, plus migration of the v1.3 per-day counter
        let savedUsage = capUsage, savedPause = capPausedUntil
        capUsage = [:]; capPausedUntil = [:]
        addCapUsage(remote: "gA", bytes: 100_000_000_000, at: now.addingTimeInterval(-25 * 3600))
        addCapUsage(remote: "gA", bytes: 200_000_000_000, at: now.addingTimeInterval(-2 * 3600))
        addCapUsage(remote: "gA", bytes: 50_000_000_000, at: now)
        check(capUsed24h("gA", now: now) == 250_000_000_000, "cap: rolling 24 h drops bytes older than 24 h (\(capUsed24h("gA", now: now)))")
        check(capUsed24h("gB", now: now) == 0, "cap: counted per remote")
        check(capRemaining("gA", now: now) == 500_000_000_000, "cap: remaining = 750 GB − used")
        capUsage = [:]
        migrateLegacyCap(dailyCapUntil: now.addingTimeInterval(3600),
                         dailyUploads: [Self.dayKey(now): 300_000_000_000], now: now)
        check(capUsed24h("gZ", now: now) == 300_000_000_000, "cap: v1.3 counter migrated (applies to every remote)")
        check(dailyCapUntil != nil && capPausedUntil[Self.legacyCapKey] != nil, "cap: v1.3 pause migrated")
        capUsage = [:]; capPausedUntil = ["gA": now.addingTimeInterval(3600)]
        let upA = TransferJob(sourceFs: "/tmp/x", sourceLabel: "a", destFs: "gA:x", destLabel: "x", direction: .upload, presetName: "t", settings: settings)
        let upOther = TransferJob(sourceFs: "/tmp/x", sourceLabel: "b", destFs: "\(r):x", destLabel: "x", direction: .upload, presetName: "t", settings: settings)
        let down = TransferJob(sourceFs: "gA:x", sourceLabel: "c", destFs: "/tmp/y", destLabel: "y", direction: .download, presetName: "t", settings: settings)
        check(capBlocks(upA) && !capBlocks(upOther) && !capBlocks(down), "cap: pause blocks only uploads into that remote")
        capPausedUntil = [:]
        setCap(for: down, until: now.addingTimeInterval(3600))
        check(capPausedUntil.isEmpty && !capBlocks(upA), "cap: a download over quota pauses no remote (\(capPausedUntil.keys.sorted()))")
        setCap(for: upA, until: now.addingTimeInterval(3600))
        check(capBlocks(upA) && !capBlocks(upOther), "cap: an upload over quota pauses only its own remote")
        capUsage = savedUsage; capPausedUntil = savedPause

        // 3) Forecast simulation pauses 24 h when the budget runs out
        let i1 = ForecastItem(id: UUID(), bytes: 100_000_000_000, capRemote: "gA", notBefore: nil)
        let i2 = ForecastItem(id: UUID(), bytes: 800_000_000_000, capRemote: "gA", notBefore: nil)
        let f = Self.simulateQueue([i1, i2], speed: 100_000_000, now: now, capUsed: ["gA": 700_000_000_000], capUntil: [:])
        let expect = now.addingTimeInterval(500 + 86_400 + 500 + 7_500 + 86_400 + 500)
        check(f.capPauses == 2 && abs(f.finishAt.timeIntervalSince(expect)) < 1 && !f.partial,
              "forecast: cap pauses=\(f.capPauses) finish=+\(Int(f.finishAt.timeIntervalSince(now)))s")
        check(abs((f.starts[i2.id] ?? now).timeIntervalSince(now.addingTimeInterval(87_400))) < 1, "forecast: per-row start time")
        let fp = Self.simulateQueue([ForecastItem(id: UUID(), bytes: nil, capRemote: nil, notBefore: nil)], speed: 1, now: now, capUsed: [:], capUntil: [:])
        check(fp.partial, "forecast: unknown size marks the estimate partial")
        // Bytes written 23 h ago leave the rolling window during the run: no pause (10 MB/s, 100 GB)
        let t0 = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 3600) * 3600 + 100)
        let ia = ForecastItem(id: UUID(), bytes: 100_000_000_000, capRemote: "gA", notBefore: nil)
        let fa = Self.simulateQueue([ia], speed: 10_000_000, now: t0, capBuckets: ["gA": [Self.hourIndex(t0) - 23: 700_000_000_000]], capUntil: [:])
        check(fa.capPauses == 0 && abs(fa.finishAt.timeIntervalSince(t0) - 10_000) < 1,
              "forecast: old bytes age out of the 24 h window (pauses=\(fa.capPauses) +\(Int(fa.finishAt.timeIntervalSince(t0)))s)")
        var fx = f; fx.pausedExcluded = 1
        check(Self.forecastPhrase(fx, now: now, sentence: true).hasPrefix(L("全部完成", "All done"))
              && Self.forecastPhrase(fx, now: now).contains(L("已暂停", "paused")),
              "forecast: '\(Self.forecastPhrase(fx, now: now, sentence: true))' (sentence case, names paused tasks)")

        // 3b) "Safe to format" is decided per physical card (volume UUID), from its latest task, never by name
        func cardJob(_ uuid: String?, _ name: String = "EOS_DIGITAL", dest: String, ok: Bool, at: Double, excludes: [String] = []) -> TransferJob {
            var st = settings; st.customExcludes = excludes
            var j = TransferJob(sourceFs: "/Volumes/" + name, sourceLabel: name, destFs: "\(r):Backup/" + dest, destLabel: dest,
                                direction: .upload, presetName: "t", settings: st)
            j.volumeName = name; j.volumeUUID = uuid; j.status = .completed; j.finishedAt = now.addingTimeInterval(at)
            j.verified = true   // the sticky flag: only the latest note tells whether the last check passed
            j.verifyNote = ok ? "✓ 10 files match" : "✗ 2 differences"
            return j
        }
        func summary(_ js: [TransferJob]) -> RunSummary {
            buildSummary(jobs: js, startedAt: now.addingTimeInterval(-900), finishedAt: now, bytes: 1, activeSeconds: 10, peak: 1)
        }
        let c1 = cardJob("UUID-AAAA1111", dest: "EOS_DIGITAL_2026-12-03", ok: true, at: -300)
        let c2 = cardJob("UUID-BBBB2222", dest: "EOS_DIGITAL_2026-12-03_2", ok: false, at: -200)
        let sc = summary([c1, c2])
        check(sc.cards == 2 && sc.safeToFormat == ["EOS_DIGITAL (→ EOS_DIGITAL_2026-12-03)"],
              "cards: two cards named EOS_DIGITAL stay apart; only the passing one is safe (\(sc.safeToFormat))")
        check(sc.issues.map { $0.name } == ["EOS_DIGITAL (→ EOS_DIGITAL_2026-12-03_2)"], "cards: the card with differences is named apart (\(sc.issues.map { $0.name }))")
        var c3 = cardJob("UUID-AAAA1111", dest: "EOS_DIGITAL_2026-12-03", ok: true, at: -100)
        c3.status = .failed; c3.error = "boom"
        check(summary([c1, c3]).safeToFormat.isEmpty, "cards: a later failure for the same card withdraws 'safe to format'")
        let c4 = cardJob("UUID-AAAA1111", dest: "EOS_DIGITAL_2026-12-03", ok: false, at: -50)
        check(summary([c1, c4]).safeToFormat.isEmpty, "cards: a later check with differences withdraws 'safe to format'")
        let ce = cardJob("UUID-CCCC3333", "A002", dest: "A002_2026-12-03", ok: true, at: -50, excludes: ["*.XML"])
        check(summary([ce]).safeToFormat.isEmpty && !Self.isSafeToFormat(ce), "cards: custom exclude rules → not safe to format")
        check(Self.isSafeToFormat(c1) && !Self.isSafeToFormat(c2) && Self.verifyFailed(c2) && !Self.latestVerifyPassed(c2),
              "cards: task pills use the latest check, not the sticky verified flag")
        let noID = [cardJob(nil, "NO NAME", dest: "NO NAME", ok: true, at: -60), cardJob(nil, "NO NAME", dest: "NO NAME", ok: false, at: -40)]
        check(summary(noID).safeToFormat.isEmpty, "cards: without a volume ID, same-name cards are judged together (conservative)")

        // 3c) Attention mark: a run that needs attention shows "!" even when nothing has status failed
        let savedRun = lastRun, savedDismissed = lastRunDismissed, savedSeen = summarySeenAt, savedFailSeen = failuresSeenAt
        lastRun = sc; lastRunDismissed = false; summarySeenAt = nil
        check(failedJobs.isEmpty && attentionBadge == "!", "attention: check differences give ! (not ✓) (\(attentionBadge ?? "nil"))")
        var clean = sc; clean.issues = []
        lastRun = clean
        check(attentionBadge == "✓", "attention: a clean run gives ✓")
        markAttentionSeen()
        check(attentionBadge == nil, "attention: quiet once seen")
        lastRun = savedRun; lastRunDismissed = savedDismissed; summarySeenAt = savedSeen; failuresSeenAt = savedFailSeen

        // 3d) Test runs never look at the owner's drives
        check(externalVolumes.allSatisfy { $0.url.path.hasPrefix("/Volumes/CFTEST_") }, "isolation: only CFTEST_ volumes are listed in test runs")

        // 3e) Long Browse operations keep the Mac awake (and an open run from ending; see 5b)
        beginBackgroundOp()
        check(queueSnapshot().background && keepAwakeReason() != nil, "browse ops: keep the Mac awake")
        endBackgroundOp()
        check(!queueSnapshot().background && keepAwakeReason() == nil, "browse ops: released when they end")

        // 4) Synchronous state checks (no await in between, so the run loop can't interleave)
        check(queueState == .idle, "state: idle before anything is queued (\(queueState))")
        var w = TransferJob(sourceFs: "/tmp/nope", sourceLabel: "__w", destFs: "\(r):w", destLabel: "w", direction: .upload, presetName: "t", settings: settings)
        w.status = .waitingRetry; w.resumeAfter = now.addingTimeInterval(600)
        jobs.append(w)
        if case .waiting(.retry) = queueState { check(true, "state: waiting(retry)") } else { check(false, "state: waiting(retry) (\(queueState))") }
        check(keepAwakeReason() != nil, "keep-awake: held while waiting to retry")
        jobs[jobs.count - 1].status = .waitingDailyCap
        if case .waiting(.dailyCap) = queueState { check(true, "state: waiting(dailyCap)") } else { check(false, "state: waiting(dailyCap) (\(queueState))") }
        check(keepAwakeReason() == nil, "keep-awake: released during the daily-cap wait")
        jobs[jobs.count - 1].status = .queued
        globalPaused = true
        check(queueState == .paused && keepAwakeReason() == nil, "state: paused (Pause all) and Mac may sleep")
        globalPaused = false
        // Drive full: queued tasks wait for the user — paused state, Mac may sleep, nothing holds a run open
        storageFullSince = now
        let sf = queueSnapshot(now: now)
        check(queueState == .paused && keepAwakeReason() == nil && !sf.startable && !sf.hasActiveWork && sf.parked == 1,
              "state: storage full reads as paused, Mac may sleep (\(queueState))")
        storageFullSince = nil
        // A task paused on its own / waiting for its card is parked: it doesn't keep the run from ending
        jobs[jobs.count - 1].status = .waitingForCard
        let cw = queueSnapshot(now: now)
        check(!cw.hasActiveWork && cw.parked == 1 && cw.hasPendingWork, "state: card wait is parked work")
        jobs.removeAll { $0.id == w.id }

        // 5) End to end: two folders → alias remote, throttled so the live values can be watched
        let fm = FileManager.default
        let base = AppPaths.supportDir.appendingPathComponent("livetest")
        try? fm.removeItem(at: base)
        let a = base.appendingPathComponent("LIVE_A"), b = base.appendingPathComponent("LIVE_B"), c = base.appendingPathComponent("LIVE_C")
        for d in [a, b, c] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func blob() -> Data {
            var d = Data(count: 4_000_000)
            d.withUnsafeMutableBytes { raw in
                let p = raw.bindMemory(to: UInt64.self)
                for k in 0..<p.count { seed = seed &* 6364136223846793005 &+ 1442695040888963407; p[k] = seed }
            }
            return d
        }
        for k in 0..<3 { fm.createFile(atPath: a.appendingPathComponent("CLIP_\(k).MP4").path, contents: blob()) }
        for k in 0..<2 { fm.createFile(atPath: b.appendingPathComponent("IMG_\(k).CR3").path, contents: blob()) }
        fm.createFile(atPath: c.appendingPathComponent("IMG_9.CR3").path, contents: blob())
        // v1.4 merge: the engine pushes its own limit when it starts (Bandwidth.swift, async). Let that land first,
        // then set the test's 2M and read it back, so a late startup push can't reset it to "off" mid-run.
        await sleep(0.5)
        for _ in 0..<10 {
            _ = try? await client?.call("core/bwlimit", ["rate": "2M"])
            if let r = try? await client?.call("core/bwlimit"), (r["bytesPerSecond"] as? Int ?? 0) > 0 { break }
            await sleep(0.2)
        }

        let n0 = live.notifyCount
        let runT0 = Date()
        addUploadJobs(sources: [a, b], destRemote: r, destPath: "LiveTest")
        let ids = Set(jobs.map { $0.id })
        var sawRunning = false, sawSpeed = false, sawAwake = false, earlyDone = false, resetChecked = false, resetOK = false
        var doneAt: Date? = nil, lastFinishAt: Date? = nil
        var persisted: LivePersist.OpenRun? = nil
        let panel = StatusPanelView()
        var panelOpened = false, panelIdled = false
        for _ in 0..<900 {
            await sleep(0.1)
            let mine = jobs.filter { ids.contains($0.id) }
            let allFinal = mine.allSatisfy { $0.status.isFinal }
            let st = queueState
            if st == .running && activeJob != nil {
                sawRunning = true
                // The menu-bar panel is opened while transferring (and stays open until the end)
                if !panelOpened { panelOpened = true; panel.update(self, structural: true) }
                // A save mid-run carries the open run, so a crash or quit doesn't lose it
                if persisted == nil, (live.run?.bytes ?? 0) > 0, let data = try? JSONEncoder().encode(livePersist()),
                   let back = try? JSONDecoder().decode(LivePersist.self, from: data) { persisted = back.openRun }
            }
            if panelOpened { panel.update(self, structural: false) }
            if (activeJob?.speed ?? 0) > 0 { sawSpeed = true }
            if live.keepAwakeReason != nil { sawAwake = true }
            if st.summary != nil && !allFinal { earlyDone = true }
            if allFinal && !resetChecked {
                resetChecked = true
                lastFinishAt = Date()
                resetOK = activeJob == nil && liveFiles.isEmpty
                    && mine.allSatisfy { $0.speed == 0 && $0.etaSeconds == nil && $0.transferringNames.isEmpty }
                if !resetOK {
                    out("    live after finish: active=\(activeJob != nil) files=\(liveFiles.count) speeds=\(mine.map { $0.speed }) eta=\(mine.map { $0.etaSeconds ?? -1 })")
                }
                panel.update(self, structural: false)
                panelIdled = panel.liveSpeedText == "—"
            }
            if st.summary != nil && allFinal { doneAt = Date(); break }
        }
        check(sawRunning && sawSpeed, "e2e: running with a live speed (running=\(sawRunning) speed=\(sawSpeed))")
        check(sawAwake, "keep-awake: held while transferring")
        check(resetOK, "e2e: speed / ETA / now-transferring reset the moment the last task finished")
        check(panelOpened && panelIdled, "menu bar: a panel left open shows idle values once the transfer ends (\(panel.liveSpeedText))")
        check((persisted?.bytes ?? 0) > 0 && persisted?.jobIDs.isEmpty == false, "persist: a mid-run save carries the open run")
        // Keep-awake is taken once and released once: not dropped between a finished upload and its check
        let awakeOn = L("保持唤醒（", "Keeping the Mac awake ("), awakeOff = L("不再阻止 Mac 睡眠", "Mac may sleep again")
        let seq = log.filter { $0.time >= runT0 && $0.time <= (doneAt ?? Date()) }
            .compactMap { $0.message.hasPrefix(awakeOn) ? "on" : ($0.message.hasPrefix(awakeOff) ? "off" : nil) }
        check(seq == ["on", "off"] || seq == ["on"], "keep-awake: no flapping during the run (\(seq))")
        check(!earlyDone, "e2e: no 'done' before the last task finished")
        check(doneAt != nil, "e2e: queue reached done")
        if let d = doneAt, let l = lastFinishAt {
            out("    done \(String(format: "%.1f", d.timeIntervalSince(l)))s after the last transfer (includes the automatic check)")
        }
        if let s = lastRun {
            check(s.completed == 2 && s.failed == 0 && !s.hasIssues, "summary: 2 completed, no issues")
            check(s.bytes == 20_000_000, "summary: bytes = 20 MB (\(s.bytes))")
            check(s.verifiable == 2 && s.verified == 2, "summary: 2/2 verified (\(s.verified)/\(s.verifiable))")
            check(s.revealRemote == r && s.revealPath == "LiveTest", "summary: reveal \(s.revealRemote ?? "-"):\(s.revealPath)")
            check(s.avgSpeed != nil && s.activeSeconds >= 1 && s.duration >= s.activeSeconds - 1.5,
                  "summary: avg \(s.avgSpeed.map { Format.speed($0) } ?? "-") over \(Int(s.activeSeconds))s, wall \(Int(s.duration))s")
            check(s.cards == 0 && s.safeToFormat.isEmpty, "summary: folders are not cards")
            out("    summary: \(s.headline) · \(s.countsLine)")
        } else { check(false, "summary: lastRun missing") }
        check(live.notifyCount - n0 == 1, "notifications: exactly one for the whole queue (\(live.notifyCount - n0))")
        check(live.lastNotification?.title == L("全部完成", "All done"), "notifications: titled \(live.lastNotification?.title ?? "-")")
        await sleep(2.5)
        check(speedHistory.suffix(2).allSatisfy { $0 == 0 }, "chart: decays to zero when idle")
        check(liveElapsed == 0 && liveFiles.isEmpty && activeJob == nil, "live: elapsed / files idle")
        check(live.keepAwakeReason == nil, "keep-awake: released when done")
        check(capUsed24h(r) == 0, "cap: uploads to a non-Google remote don't count toward the 750 GB meter")
        check(queueForecast() == nil, "forecast: none when nothing is pending")
        // (The Transfers page may already have marked it seen if the window is in front; test the rule itself)
        summarySeenAt = lastRun.map { $0.finishedAt.addingTimeInterval(-1) }
        check(hasUnseenCompletion, "attention: completion unseen until looked at")
        markAttentionSeen()
        check(!hasUnseenCompletion, "attention: seen")

        // History refresh signature reacts to verification changes
        let sig = historySignature()
        if !history.isEmpty {
            let keep = history[0].verifyNote
            history[0].verifyNote = (keep ?? "") + "x"
            check(historySignature() != sig, "history: signature changes with verifyNote")
            history[0].verifyNote = keep
        }

        // 5b) A run interrupted by a quit / crash continues after relaunch and is summarised as a whole;
        //     a long Browse download keeps it open; a run left for hours is closed quietly.
        let n2 = live.notifyCount
        let restoredStart = Date().addingTimeInterval(-600)
        beginBackgroundOp()
        restoreOpenRun(.init(startedAt: restoredStart, jobIDs: Array(ids), bytes: 20_000_000,
                             activeSeconds: 12, peakSpeed: 2_000_000, lastActive: Date().addingTimeInterval(-60)))
        await sleep(3.2)
        check(runInProgress, "browse ops: an open run waits for a Browse download before 'done'")
        endBackgroundOp()
        let bgEnd = Date()
        var restored: RunSummary? = nil
        for _ in 0..<60 {
            await sleep(0.1)
            if !runInProgress, let s = lastRun, !lastRunDismissed { restored = s; break }
        }
        if let s = restored {
            // It ends when its last activity (here the Browse download) ended, not after the debounce
            check(s.completed == 2 && s.bytes == 20_000_000 && abs(s.duration - bgEnd.timeIntervalSince(restoredStart)) < 2,
                  "restored run: whole run summarised (\(s.completed) tasks, \(s.bytes) B, \(Int(s.duration)) s)")
        } else { check(false, "restored run: reached done") }
        check(live.notifyCount - n2 == 1, "restored run: one notification (\(live.notifyCount - n2))")
        let n3 = live.notifyCount
        restoreOpenRun(.init(startedAt: Date().addingTimeInterval(-8 * 3600), jobIDs: Array(ids), bytes: 1,
                             activeSeconds: 1, peakSpeed: 1, lastActive: Date().addingTimeInterval(-7 * 3600)))
        for _ in 0..<30 { await sleep(0.1); if !runInProgress { break } }
        check(!runInProgress && live.notifyCount == n3 && abs((lastRun?.duration ?? 0) - 3600) < 2,
              "restored run: a stale run is closed at its last activity, without a notification")

        // 6) A failing task: done-with-issues, one notification, retry, clear finished + failed
        let n1 = live.notifyCount
        addJob(sourceFs: base.appendingPathComponent("LIVE_MISSING").path, sourceLabel: "LIVE_MISSING",
               destFs: "\(r):LiveTest/missing", destLabel: "missing", direction: .upload)
        addUploadJobs(sources: [c], destRemote: r, destPath: "LiveTest")
        var issuesState: QueueState? = nil
        var sawLastRunDemoted = false
        for _ in 0..<600 {
            await sleep(0.1)
            if runInProgress && lastRunDismissed { sawLastRunDemoted = true }
            if case .doneWithIssues = queueState { issuesState = queueState; break }
            if case .done = queueState, !runInProgress, lastRun?.completed == 1 { issuesState = queueState; break }
        }
        check(sawLastRunDemoted, "summary: previous run moves to 'Last run' when a new run starts")
        if case .doneWithIssues(let s)? = issuesState {
            check(s.failed == 1 && s.completed == 1 && s.issues.first?.name == "LIVE_MISSING",
                  "issues: 1 failed + 1 completed (\(s.issues.map { $0.name + ": " + $0.reason }))")
        } else { check(false, "issues: reached doneWithIssues (\(String(describing: issuesState)))") }
        check(live.notifyCount - n1 == 1, "notifications: one for the run with a failure (\(live.notifyCount - n1))")
        check(live.lastNotification?.body.contains("LIVE_MISSING") ?? false, "notifications: names the failed task")
        failuresSeenAt = nil
        check(hasUnseenFailures, "attention: failure badge until the queue is seen")
        markAttentionSeen()
        check(!hasUnseenFailures, "attention: badge quiet once seen")
        check(retryFailed() == 1 && jobs.contains { $0.sourceLabel == "LIVE_MISSING" && $0.status == .queued }, "housekeeping: Retry failed re-queues")
        for _ in 0..<80 {
            await sleep(0.1)
            if !runInProgress, case .doneWithIssues = queueState, jobs.first(where: { $0.sourceLabel == "LIVE_MISSING" })?.status == .failed { break }
        }
        clearFinishedAndFailed()
        check(jobs.isEmpty, "housekeeping: Clear finished + failed empties the queue (\(jobs.count) left)")
        check(history.contains { $0.sourceLabel == "LIVE_MISSING" && $0.status == .failed }, "housekeeping: failed task stays in History")
        dismissRunSummary()
        check(queueState == .idle, "summary: Dismiss returns to idle (\(queueState))")

        _ = try? await client?.call("core/bwlimit", ["rate": "off"])
        try? fm.removeItem(at: base)
        out(fails.isEmpty ? "LIVE_OK checks passed" : "LIVE_FAIL \(fails.count) failed: " + fails.joined(separator: " | "))
        shutdown()
        exit(fails.isEmpty ? 0 : 1)
    }

    /// CLOUDFERRY_DEMO=done | issues | mismatch | lastrun | idle — the end states for screenshots (on top of the running demo data).
    func applyDemoVariant() {
        let v = ProcessInfo.processInfo.environment["CLOUDFERRY_DEMO"] ?? "1"
        let now = Date()
        if let q = jobs.first(where: { $0.status == .queued }) {
            live.sizeCache[q.id] = (Self.sizeKey(q), 128_000_000_000)   // the demo card's used space
        }
        switch v {
        case "done", "issues", "mismatch", "lastrun":
            let runStart = now.addingTimeInterval(-3_660)
            jobs.removeAll { $0.status == .paused }
            for i in jobs.indices where jobs[i].status == .running || jobs[i].status == .queued {
                let isA002 = jobs[i].sourceLabel == "A002"
                let failed = (v == "issues" || v == "lastrun") && isA002
                jobs[i].speed = 0; jobs[i].etaSeconds = nil; jobs[i].transferringNames = []
                jobs[i].startedAt = isA002 ? now.addingTimeInterval(-1_240) : runStart
                jobs[i].finishedAt = now.addingTimeInterval(isA002 ? -95 : -1_250)
                if isA002 {
                    jobs[i].totalBytes = 112_900_000_000; jobs[i].totalTransfers = 286
                    jobs[i].bytes = failed ? 41_200_000_000 : 112_900_000_000
                    jobs[i].transfersDone = failed ? 97 : 286
                } else {
                    jobs[i].bytes = jobs[i].totalBytes; jobs[i].transfersDone = jobs[i].totalTransfers
                }
                jobs[i].activeSeconds = isA002 ? 1_140 : 2_390
                if failed {
                    jobs[i].status = .failed
                    jobs[i].error = L("找不到来源：/Volumes/A002（储存卡/硬盘可能已拔出。插回后点「重试」）",
                                      "Source not found: /Volumes/A002 (card/drive may be unplugged — reconnect it and click Retry)")
                } else {
                    jobs[i].status = .completed
                    jobs[i].verified = true
                    jobs[i].verifyNote = "✓ \(jobs[i].totalTransfers) " + L("个文件全部一致", "files match") + " · " + L("快速核对", "quick check")
                }
            }
            if v == "mismatch", let i = jobs.firstIndex(where: { $0.sourceLabel == "EOS_DIGITAL" }) {
                // Two cards both named EOS_DIGITAL (camera default): one passed its check, one found differences
                jobs[i].volumeUUID = "6C1F0A2E-0000-4AAA-8000-000000000001"
                jobs[i].verifyNote = "✗ " + L("3 个文件与网盘不一致", "3 files differ from the cloud") + " · " + L("快速核对", "quick check")
                var twin = TransferJob(sourceFs: "/Volumes/EOS_DIGITAL", sourceLabel: "EOS_DIGITAL", destFs: jobs[i].destFs + "_2",
                                       destLabel: jobs[i].destLabel + "_2", direction: .upload, presetName: "balanced", settings: settings)
                twin.volumeName = "EOS_DIGITAL"; twin.volumeUUID = "9B77D3C4-0000-4BBB-8000-000000000002"
                twin.status = .completed; twin.totalBytes = 64_000_000_000; twin.bytes = twin.totalBytes
                twin.totalTransfers = 980; twin.transfersDone = 980
                twin.startedAt = now.addingTimeInterval(-700); twin.finishedAt = now.addingTimeInterval(-120); twin.activeSeconds = 560
                twin.verified = true
                twin.verifyNote = "✓ 980 " + L("个文件全部一致", "files match") + " · " + L("快速核对", "quick check")
                jobs.insert(twin, at: i + 1)
            }
            let runJobs = jobs.filter { ($0.finishedAt ?? .distantPast) >= runStart }
            let bytes = runJobs.reduce(Int64(0)) { $0 + ($1.status == .completed ? $1.doneBytes : $1.bytes) }
            var s = buildSummary(jobs: runJobs, startedAt: runStart, finishedAt: now.addingTimeInterval(-90),
                                 bytes: bytes, activeSeconds: 3_530, peak: 131_000_000)
            s.revealIsDrive = true
            s.recentFiles = recentDone
            lastRun = s
            lastRunDismissed = v == "lastrun"    // "Last run": the summary after Dismiss
            recentDone = []
            liveFiles = []; liveElapsed = 0
            speedHistory += Array(repeating: 0, count: 40)
            peakSpeed = 131_000_000
        case "idle":
            jobs = []
            recentDone = []; liveFiles = []; liveElapsed = 0
            speedHistory = []
        default:
            break
        }
    }
}

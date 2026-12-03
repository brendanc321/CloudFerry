import Foundation
import AppKit

// MARK: - Job-safety self-tests (v1.4)
//
// CLOUDFERRY_SELFTEST=1 CLOUDFERRY_SELFTEST_JOBS=1 (after the normal SELFTEST_OK run). Fake local data only:
// local→local copies inside the test data dir; the "cloud" is a local folder. Card tests run only when
// CLOUDFERRY_SELFTEST_CARDIMGS=<a.dmg>:<b.dmg> points at disk images whose volumes are named CFTEST_*
// (created by the test script). Nothing here touches real cards, real Drive or the user's data.
//
// Persistence is a two-run test: CLOUDFERRY_SELFTEST_JOBS=persist1, then persist2 with the same data dir.

extension QueueEngine {

    private func jt_wait(_ seconds: Double, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if cond() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return cond()
    }

    private func jt_status(_ id: UUID) -> JobStatus? { jobs.first { $0.id == id }?.status }
    private func jt_job(_ id: UUID) -> TransferJob? { jobs.first { $0.id == id } ?? history.first { $0.id == id } }

    private func jt_files(_ dir: URL, count: Int, size: Int, prefix: String = "f", sub: String? = nil) {
        let fm = FileManager.default
        let d = sub.map { dir.appendingPathComponent($0) } ?? dir
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        for i in 0..<count {
            var bytes = [UInt8](repeating: 0, count: size)
            for k in stride(from: 0, to: size, by: 4096) { bytes[k] = UInt8((i * 31 + k / 4096) & 0xFF) }
            fm.createFile(atPath: d.appendingPathComponent("\(prefix)\(i).bin").path, contents: Data(bytes))
        }
    }

    /// Number of *.bin files (ignores rclone partials and macOS volume housekeeping)
    private func jt_count(_ dir: URL) -> Int {
        let all = FileManager.default.enumerator(atPath: dir.path)?.allObjects as? [String] ?? []
        return all.filter { p in
            guard p.hasSuffix(".bin") else { return false }
            var d: ObjCBool = false
            return FileManager.default.fileExists(atPath: dir.appendingPathComponent(p).path, isDirectory: &d) && !d.boolValue
        }.count
    }

    /// rclone jobs that haven't finished (sync/copy and checks)
    private func jt_unfinishedRcloneJobs() async -> [Int] {
        guard let client, let l = try? await client.call("job/list") else { return [] }
        let ids = (l["jobids"] as? [NSNumber])?.map { $0.intValue } ?? []
        var out: [Int] = []
        for id in ids {
            if let st = try? await client.call("job/status", ["jobid": id]), !(st["finished"] as? Bool ?? true) { out.append(id) }
        }
        return out
    }

    /// All label texts inside a view (pills, captions), for checking what a row would show.
    private func jt_texts(_ v: NSView) -> [String] {
        var out: [String] = []
        if let t = v as? NSTextField { out.append(t.stringValue) }
        for s in v.subviews { out += jt_texts(s) }
        return out
    }

    private func jt_currentBwlimit() async -> Double {
        guard let client, let r = try? await client.call("core/bwlimit") else { return -2 }
        return (r["bytesPerSecond"] as? NSNumber)?.doubleValue ?? -2
    }

    func runJobsSelfTest(err: (String) -> Void) async {
        let fm = FileManager.default
        let base = AppPaths.supportDir.appendingPathComponent("jobstest")
        try? fm.removeItem(at: base)
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        let noClone = ":local,no_clone=true:"   // real byte copies (APFS clones would bypass the speed limit)
        var failures: [String] = []
        func report(_ name: String, _ ok: Bool, _ detail: String) {
            if !ok { failures.append(name) }
            err("\(name)_\(ok ? "OK" : "FAIL") \(detail)\n")
        }

        // ── 1. Error classes (pure) ──────────────────────────────────────────────────────────────
        do {
            let cases: [(String, Bool, JobErrorKind)] = [
                ("googleapi: Error 403: The user's Drive storage quota has been exceeded., storageQuotaExceeded", true, .storageFull),
                ("googleapi: Error 403: User rate limit exceeded., userRateLimitExceeded", true, .dailyCap),   // rclone's daily-cap text (as in v1.3)
                ("User rate limit exceeded.", true, .dailyCap),
                ("googleapi: Error 403: Rate Limit Exceeded, rateLimitExceeded", true, .other),
                ("Post \"https://www.googleapis.com/upload/drive/v3/files\": dial tcp: lookup www.googleapis.com: no such host", true, .other),
                ("Post \"https://www.googleapis.com/upload/drive/v3/files\": dial tcp: lookup www.googleapis.com: no such host", false, .offline),
                ("googleapi: Error 403: Google Drive API has not been used in project 123 before or it is disabled., accessNotConfigured", true, .driveSetup),
                ("googleapi: Error 403: Request had insufficient authentication scopes., insufficientPermissions", true, .driveSetup),
                ("googleapi: Error 403: The user does not have sufficient permissions for this file., insufficientFilePermissions", true, .sharedReadOnly),
                ("couldn't fetch token: invalid_grant: maybe token expired? - try refreshing with \"rclone config reconnect gdrive:\"", true, .auth),
                ("open /Volumes/CFTEST_X/DCIM/IMG_0001.CR3: operation not permitted", true, .permission),
                ("read /Volumes/CFTEST_X/DCIM/IMG_0001.CR3: input/output error", true, .cardRead),
                ("googleapi: Error 404: File not found: 1AbC., notFound", true, .destMissing),
                ("directory not found", true, .sourceMissing),
                ("failed to open source object: device not configured", true, .sourceMissing),
            ]
            var bad: [String] = []
            for (msg, up, want) in cases {
                let got = Self.classifyJobError(msg, direction: .upload, destIsLocal: false, networkUp: up)
                if got != want { bad.append("\(want.rawValue)≠\(got.rawValue):\(msg.prefix(40))") }
            }
            if Self.classifyJobError("googleapi: Error 404: File not found: x., notFound", direction: .download, destIsLocal: true, networkUp: true) != .sourceMissing { bad.append("download404") }
            // Problems on this Mac win over "offline": a card read error during a Wi-Fi drop still says "Do NOT format"
            let offlineLocal: [(String, JobErrorKind)] = [
                ("read /Volumes/CFTEST_X/DCIM/C0001.MP4: input/output error", .cardRead),
                ("open /Volumes/CFTEST_X/DCIM: operation not permitted", .permission),
                ("open /Volumes/CFTEST_X/DCIM/C0001.MP4: no such file or directory", .sourceMissing),
                ("couldn't fetch token: Post \"https://oauth2.googleapis.com/token\": context deadline exceeded", .offline),
            ]
            for (msg, want) in offlineLocal {
                let got = Self.classifyJobError(msg, direction: .upload, destIsLocal: false, networkUp: false)
                if got != want { bad.append("offline:\(want.rawValue)≠\(got.rawValue)") }
            }
            // A local→local copy never waits for the internet
            if Self.classifyJobError("directory not found", direction: .local, destIsLocal: true, networkUp: false, sourceIsLocal: true) != .sourceMissing { bad.append("localOffline") }
            // Card capacity as printed on the card (decimal, marketed size)
            let caps: [(Int64, String)] = [(63_864_000_000, "64 GB"), (64_000_000_000, "64 GB"), (255_869_321_216, "256 GB"),
                                           (500_107_862_016, "500 GB"), (1_000_204_886_016, "1 TB"), (31_914_983_424, "32 GB")]
            for (b, want) in caps where TransferJob.cardCapacityText(b) != want { bad.append("cap \(b)=\(TransferJob.cardCapacityText(b))") }
            // --tpslimit: the shipped default (10/20) isn't passed; anything else is
            let savedTPS = settings
            settings.tpsLimit = 10; settings.tpsLimitBurst = 20
            let a0 = daemonExtraArgs()
            settings.tpsLimit = 5
            let a1 = daemonExtraArgs()
            settings.tpsLimit = 0
            let a2 = daemonExtraArgs()
            settings = savedTPS
            if !a0.isEmpty || a1 != ["--tpslimit", "5", "--tpslimit-burst", "20"] || !a2.isEmpty { bad.append("tps \(a0) \(a1) \(a2)") }
            report("ERRCLASS", bad.isEmpty, "cases=\(cases.count + 1 + offlineLocal.count + 1) caps=\(caps.count) tps=ok bad=\(bad)")
        }

        // ── 2. Bandwidth timetable (pure) ────────────────────────────────────────────────────────
        do {
            var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
            func at(_ wd: Int, _ h: Int, _ m: Int) -> Date {   // 2026-11-30 is a Monday
                cal.date(from: DateComponents(year: 2026, month: 11, day: 30 + wd, hour: h, minute: m))!
            }
            let day = BandwidthSchedule.parse("08:00,20M 23:00,off")
            let week = BandwidthSchedule.parse("Mon-00:00,512 Fri-23:59,10M Sat-10:00,1M Sun-20:00,off")
            var bad: [String] = []
            if day?.rate(at: at(0, 7, 0), calendar: cal) != "off" { bad.append("day07") }
            if day?.rate(at: at(0, 12, 0), calendar: cal) != "20M" { bad.append("day12") }
            if day?.rate(at: at(2, 23, 30), calendar: cal) != "off" { bad.append("day2330") }
            if week?.rate(at: at(2, 12, 0), calendar: cal) != "512" { bad.append("wedNoon") }
            if week?.rate(at: at(5, 12, 0), calendar: cal) != "1M" { bad.append("sat") }
            if week?.rate(at: at(0, 0, 0).addingTimeInterval(-60), calendar: cal) != "off" { bad.append("sunNight") }
            if BandwidthSchedule.parse("abc") != nil || BandwidthSchedule.parse("25:00,1M") != nil || BandwidthSchedule.parse("08:00,1X") != nil { bad.append("invalid") }
            if BandwidthSchedule.parse("20M")?.rate(at: Date()) != "20M" || BandwidthSchedule.parse("")?.rate(at: Date()) != "off" { bad.append("single") }
            if BandwidthSchedule.bytesPerSecond("20M") != 20 * 1_048_576 || BandwidthSchedule.bytesPerSecond("512") != 512 * 1024 { bad.append("units") }
            if !BandwidthSchedule.isValidRate("10M:2M") { bad.append("txrx") }
            let n = Self.nextOccurrence(hour: 23, minute: 0, after: at(0, 22, 0), calendar: cal)
            let n2 = Self.nextOccurrence(hour: 23, minute: 0, after: at(0, 23, 30), calendar: cal)
            if n != at(0, 23, 0) || n2 != at(1, 23, 0) { bad.append("nextOcc") }
            // Menu cap vs. Settings: the smaller wins
            let savedS = settings, savedL = speedLimitMBps
            settings.bwLimit = "20M"; speedLimitMBps = 5
            let e1 = effectiveBandwidth()
            settings.bwLimit = "1M"
            let e2 = effectiveBandwidth()
            settings = savedS; speedLimitMBps = savedL
            if e1 != "4882K" || e2 != "1M" { bad.append("effective \(e1) \(e2)") }
            report("SCHEDULE", bad.isEmpty, "bad=\(bad)")
        }

        // ── 3. Settings reach queued tasks ───────────────────────────────────────────────────────
        do {
            pauseAll()
            let src = base.appendingPathComponent("settings-src")
            jt_files(src, count: 1, size: 1000)
            let savedSettings = settings, savedPreset = selectedPresetID
            addJob(sourceFs: src.path, sourceLabel: "__jt_settings_1__", destFs: base.appendingPathComponent("settings-dst/1").path, destLabel: "x", direction: .local)
            let a = jobs.last!.id
            addJob(sourceFs: src.path, sourceLabel: "__jt_settings_2__", destFs: base.appendingPathComponent("settings-dst/2").path, destLabel: "x", direction: .local)
            let b = jobs.last!.id
            let ids: Set<UUID> = [a, b]
            func stale() -> Int { pendingJobsWithOlderSettings.filter { ids.contains($0.id) }.count }
            let s0 = stale()
            let other = Preset.all.first { !Self.sameTransferSettings($0.settings, settings) }!
            applyPreset(other)
            let s1 = stale()
            var s = settings; s.bwLimit = "5M"; settings = s     // the live speed limit doesn't make tasks "stale"
            let s1b = stale()
            settings.bwLimit = ""
            // A preset picked for one task from its row menu is deliberate: not "older", and "Apply" leaves it alone
            let pin = Preset.all.first { !Self.sameTransferSettings($0.settings, other.settings) }!
            setPreset(pin, forJob: a)
            let sPinned = stale()
            applyCurrentSettingsToPending()
            let s2 = stale()
            let ja = jt_job(a)!
            let keptA = ja.presetPinned == true && Self.sameTransferSettings(ja.settings, pin.settings) && presetTag(for: ja) == Self.presetShortName(pin.id)
            let tagB = presetTag(for: jt_job(b)!)
            // Back to "Current settings" un-pins it
            setPreset(nil, forJob: a)
            let unpinned = jt_job(a)?.presetPinned == nil && Self.sameTransferSettings(jt_job(a)!.settings, settings)
            remove(a); remove(b)
            settings = savedSettings; selectedPresetID = savedPreset
            resumeAll()
            let ok = s0 == 0 && s1 == 2 && s1b == 2 && sPinned == 1 && s2 == 0 && keptA && unpinned && tagB == Self.presetShortName(other.id)
            report("SETTINGS_APPLY", ok, "before=\(s0) afterChange=\(s1) bwOnly=\(s1b) pinned=\(sPinned) afterApply=\(s2) keptPinned=\(keptA) unpin=\(unpinned) tagB=\(tagB)")
        }

        // ── 4. Pause / remove races ──────────────────────────────────────────────────────────────
        do {
            let src = base.appendingPathComponent("race-src")
            jt_files(src, count: 6, size: 1_000_000)
            setSpeedLimit(1)   // ~1 MB/s so a run lasts a few seconds
            try? await Task.sleep(nanoseconds: 600_000_000)
            var detail: [String] = []
            var ok = true

            // a) Pause while rclone is starting the job
            let dstA = base.appendingPathComponent("race-dst-a")
            runtime.testHookAfterStartCall = { [weak self] id in self?.pause(id); self?.runtime.testHookAfterStartCall = nil }
            addJob(sourceFs: src.path, sourceLabel: "__jt_race_pause__", destFs: noClone + dstA.path, destLabel: "x", direction: .local)
            let idA = jobs.last!.id
            let pausedA = await jt_wait(10) { jt_status(idA) == .paused }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let unfinishedA = await jt_unfinishedRcloneJobs()
            let filesA = jt_count(dstA)
            let okA = pausedA && jt_status(idA) == .paused && activeJob == nil && unfinishedA.isEmpty && filesA < 6
            ok = ok && okA
            detail.append("pauseDuringStart=\(okA)(paused=\(pausedA) running=\(unfinishedA) files=\(filesA))")
            remove(idA)

            // b) Remove while rclone is starting the job
            let dstB = base.appendingPathComponent("race-dst-b")
            runtime.testHookAfterStartCall = { [weak self] id in self?.remove(id); self?.runtime.testHookAfterStartCall = nil }
            addJob(sourceFs: src.path, sourceLabel: "__jt_race_remove__", destFs: noClone + dstB.path, destLabel: "x", direction: .local)
            let idB = jobs.last!.id
            let goneB = await jt_wait(10) { !jobs.contains { $0.id == idB } }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let unfinishedB = await jt_unfinishedRcloneJobs()
            let okB = goneB && unfinishedB.isEmpty && jt_count(dstB) < 6 && activeJob == nil
            ok = ok && okB
            detail.append("removeDuringStart=\(okB)(running=\(unfinishedB) files=\(jt_count(dstB)))")

            // c) Pause while a poll is in flight: must stay paused (not overwritten, no auto-retry)
            let dstC = base.appendingPathComponent("race-dst-c")
            addJob(sourceFs: src.path, sourceLabel: "__jt_race_poll__", destFs: noClone + dstC.path, destLabel: "x", direction: .local)
            let idC = jobs.last!.id
            _ = await jt_wait(10) { jt_status(idC) == .running }
            runtime.testHookAfterPollStats = { [weak self] id in
                guard id == idC else { return }
                self?.pause(id); self?.runtime.testHookAfterPollStats = nil
            }
            let pausedC = await jt_wait(10) { jt_status(idC) == .paused }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            let c = jt_job(idC)
            let unfinishedC = await jt_unfinishedRcloneJobs()
            let okC = pausedC && c?.status == .paused && c?.error == nil && c?.autoRetries == nil && c?.jobid == nil && unfinishedC.isEmpty
            ok = ok && okC
            detail.append("pauseDuringPoll=\(okC)(status=\(c?.status.rawValue ?? "-") err=\(c?.error ?? "-") running=\(unfinishedC))")

            // d) Resume right away: waits for the old run to stop, then completes; all files arrive once
            setSpeedLimit(nil)
            resume(idC)
            let doneC = await jt_wait(30) { jt_status(idC) == .completed }
            let okD = doneC && jt_count(dstC) == 6
            ok = ok && okD
            detail.append("resume=\(okD)(files=\(jt_count(dstC)))")
            runtime.testHookAfterStartCall = nil; runtime.testHookAfterPollStats = nil
            report("RACE", ok, detail.joined(separator: " "))
        }

        // ── 5. Speed limit really limits (core/bwlimit) ──────────────────────────────────────────
        do {
            let src = base.appendingPathComponent("bw-src")
            jt_files(src, count: 1, size: 10_000_000)
            setSpeedLimit(2)   // 2 MB/s
            try? await Task.sleep(nanoseconds: 800_000_000)
            let live = await jt_currentBwlimit()
            let dst = base.appendingPathComponent("bw-dst")
            addJob(sourceFs: src.path, sourceLabel: "__jt_bw__", destFs: noClone + dst.path, destLabel: "x", direction: .local)
            let id = jobs.last!.id
            _ = await jt_wait(10) { jt_status(id) == .running }
            let t0 = Date()
            let done = await jt_wait(60) { jt_status(id) == .completed }
            let secs = Date().timeIntervalSince(t0)
            let mbps = 10.0 / max(secs, 0.01)
            setSpeedLimit(nil)
            try? await Task.sleep(nanoseconds: 800_000_000)
            let off = await jt_currentBwlimit()
            // Settings timetable applies live too
            let saved = settings.bwLimit
            settings.bwLimit = "00:00,512K"
            applyBandwidthIfNeeded(force: true)
            try? await Task.sleep(nanoseconds: 800_000_000)
            let sched = await jt_currentBwlimit()
            settings.bwLimit = saved
            applyBandwidthIfNeeded(force: true)
            try? await Task.sleep(nanoseconds: 500_000_000)
            let ok = done && secs >= 3.5 && mbps <= 2.8 && abs(live - 1953 * 1024) < 2048 && off <= 0 && abs(sched - 512 * 1024) < 1024
            report("BWLIMIT", ok, String(format: "10MB in %.1fs = %.2f MB/s at 2 MB/s limit; live=%.0f off=%.0f schedule=%.0f", secs, mbps, live, off, sched))
        }

        // ── 6. Verify: quick pass, then forced full fail → verified=false; needs-card; serial queue ─────
        do {
            let src = base.appendingPathComponent("v-src")
            jt_files(src, count: 5, size: 200_000)
            let dst = base.appendingPathComponent("v-dst")
            addJob(sourceFs: src.path, sourceLabel: "__jt_verify__", destFs: dst.path, destLabel: "x", direction: .local)
            let id = jobs.last!.id
            _ = await jt_wait(30) { jt_status(id) == .completed }
            verify(id, full: false)
            _ = await jt_wait(30) { !verifyingJobs.contains(id) }
            let q = jt_job(id)
            let quickOK = q?.verified == true && q?.verifyState == .passed && q?.verifyMode == "quick" && q?.verifiedAt != nil
            // Same size, different bytes: only the full hash check can see it
            fm.createFile(atPath: dst.appendingPathComponent("f2.bin").path, contents: Data(repeating: 0xFF, count: 200_000))
            // A full check asked for while a quick one is running is queued right after it (never dropped)
            verify(id, full: false)
            let quickRunning = isVerifyRunning(id) && runtime.verifyRunning?.full == false
            verify(id, full: true)
            let fullQueued = runtime.verifyQueue.contains { $0.id == id && $0.full } && jt_job(id)?.verifyPendingFull == true
            let menusHidden = !verifyWouldQueue(id, full: false) && !verifyWouldQueue(id, full: true)
            _ = await jt_wait(30) { !verifyingJobs.contains(id) }
            let followUp = quickRunning && fullQueued && menusHidden
            let f = jt_job(id)
            let h = history.first { $0.id == id }
            let fullFail = f?.verified == false && f?.verifyState == .failed && f?.verifyMode == "full" && h?.verified == false && h?.verifyState == .failed
            // Card not inserted: "insert card to verify", never a mismatch; the previous result stands
            var card = TransferJob(sourceFs: "/Volumes/CFTEST_GONE/DCIM", sourceLabel: "__jt_card_gone__", destFs: dst.path, destLabel: "x",
                                   direction: .upload, presetName: "t", settings: settings)
            card.status = .completed; card.verified = true; card.verifyState = .passed
            card.volumeName = "CFTEST_GONE"; card.volumeUUID = "00000000-0000-4000-8000-00000000C0DE"; card.volumeRoot = "/Volumes/CFTEST_GONE"
            history.insert(card, at: 0)
            verify(card.id, full: false)
            let g = history.first { $0.id == card.id }
            let needsCard = g?.verifyState == .needsCard && g?.verifyPending == true && g?.verified == true && !verifyingJobs.contains(card.id)
                && g?.safeToFormat == false
            cancelVerify(card.id)
            let gc = history.first { $0.id == card.id }
            let canceled = gc?.verifyPending == nil && gc?.verifyState == .canceled && gc?.latestCheckPassed == true
            history.removeAll { $0.id == card.id }
            let ok = quickOK && followUp && fullFail && needsCard && canceled && !(f?.safeToFormat ?? true)
            report("VERIFY", ok, "quickPass=\(quickOK) fullAfterQuick=\(followUp)(running=\(quickRunning) queued=\(fullQueued) menus=\(menusHidden)) fullFail=\(fullFail)(note=\(f?.verifyNote ?? "-")) needsCard=\(needsCard) cancel=\(canceled)")

            // Cancel while rclone is still starting the check: it is stopped, and nothing is recorded
            do {
                let before = jt_job(id)
                var startedJid: Int? = nil
                runtime.testHookBeforeVerifyCall = { [weak self] vid in
                    guard vid == id else { return }
                    self?.runtime.testHookBeforeVerifyCall = nil
                    self?.cancelVerify(vid)
                }
                runtime.testHookAfterVerifyStart = { [weak self] vid in
                    guard vid == id else { return }
                    self?.runtime.testHookAfterVerifyStart = nil
                    startedJid = self?.runtime.verifyRcloneJob
                }
                verify(id, full: true)
                _ = await jt_wait(15) { !verifyingJobs.contains(id) }
                let after = jt_job(id)
                let unfinished = await jt_unfinishedRcloneJobs()
                var how = "-"
                if let jid = startedJid, let client, let st = try? await client.call("job/status", ["jobid": jid]) {
                    how = (st["error"] as? String ?? "").isEmpty ? "ranToEnd" : "stopped"
                }
                let ok = startedJid != nil && after?.verifiedAt == before?.verifiedAt && after?.verifyState == before?.verifyState
                    && after?.verifyPending == nil && unfinished.isEmpty
                report("VERIFY_CANCEL", ok, "rcloneJob=\(startedJid.map(String.init) ?? "-") \(how) recorded=\(after?.verifiedAt != before?.verifiedAt) running=\(unfinished)")
            }

            // The engine dies in the middle of a check (crash → automatic restart): the check runs again on the new engine
            do {
                try? fm.removeItem(at: dst.appendingPathComponent("f2.bin"))
                try? fm.copyItem(at: src.appendingPathComponent("f2.bin"), to: dst.appendingPathComponent("f2.bin"))
                let oldClient = client
                runtime.testHookAfterVerifyStart = { [weak self] vid in
                    guard vid == id, let c = self?.client else { return }
                    self?.runtime.testHookAfterVerifyStart = nil
                    _ = try? await c.call("core/quit")
                }
                verify(id, full: true)
                let restarted = await jt_wait(60) { client != nil && client !== oldClient && engineAlive }
                let rerun = await jt_wait(60) {
                    !verifyingJobs.contains(id) && jt_job(id)?.verifyPending == nil && jt_job(id)?.verifyState == .passed && jt_job(id)?.verifyMode == "full"
                }
                let r = jt_job(id)
                report("VERIFY_RESTART", restarted && rerun, "engineRestarted=\(restarted) rerunPassed=\(rerun) state=\(r?.verifyState?.rawValue ?? "-") pending=\(r?.verifyPending.map { "\($0)" } ?? "nil")")
                runtime.testHookAfterVerifyStart = nil
            }
            remove(id)
        }

        // ── 7. Error handling paths: storage full, partial failure, offline resume ──────────────
        do {
            pauseAll()
            var bad: [String] = []
            // Storage full (cloud): account-level stop, the task stays queued
            var sf = TransferJob(sourceFs: base.path, sourceLabel: "__jt_full__", destFs: "fakedrive:x", destLabel: "x", direction: .upload, presetName: "t", settings: settings)
            sf.status = .running
            jobs.append(sf)
            finish(&sf, success: false, error: "googleapi: Error 403: The user's Drive storage quota has been exceeded., storageQuotaExceeded")
            commit(sf)
            if !(sf.status == .queued && storageFullSince != nil && sf.errorKind == .storageFull && sf.problemInfo?.action == .openDriveTrash) { bad.append("storageFull") }
            resumeAfterStorageFull()
            if storageFullSince != nil || jt_job(sf.id)?.errorKind != nil { bad.append("storageResume") }
            remove(sf.id)
            // Partial failure after retries: names of the failed files + [Retry just these]
            var pf = TransferJob(sourceFs: base.path, sourceLabel: "__jt_partial__", destFs: base.appendingPathComponent("pf-dst").path, destLabel: "x", direction: .local, presetName: "t", settings: settings)
            pf.status = .running; pf.autoRetries = 50
            jobs.append(pf)
            runtime.failedNames[pf.id] = ["DCIM/C0042.MP4", "DCIM/C0043.MP4", "DCIM/C0044.MP4"]
            finish(&pf, success: false, error: "3 errors: last error: failed to copy: unexpected EOF")
            commit(pf)
            let info = pf.problemInfo
            if !(pf.status == .failed && pf.failedFiles?.count == 3 && info?.action == .retryFailedFiles && (info?.headline.contains("C0042.MP4") ?? false)) { bad.append("partial(\(info?.headline ?? "-"))") }
            let before = jobs.count
            retryFailedFiles(pf.id)
            let retryJob = jobs.count == before + 1 ? jobs.last : nil
            if retryJob?.includeFiles != ["DCIM/C0042.MP4", "DCIM/C0043.MP4", "DCIM/C0044.MP4"] || retryJob?.sourceFs != base.path { bad.append("retryJust") }
            if let r = retryJob { remove(r.id) }
            remove(pf.id); history.removeAll { $0.id == pf.id }
            // Card read error: amber/red "Do NOT format", no retry
            var cr = TransferJob(sourceFs: base.path, sourceLabel: "__jt_cardread__", destFs: "fakedrive:x", destLabel: "x", direction: .upload, presetName: "t", settings: settings)
            cr.status = .running
            jobs.append(cr)
            finish(&cr, success: false, error: "read /Volumes/CFTEST_X/DCIM/C0001.MP4: input/output error")
            commit(cr)
            if !(cr.status == .failed && cr.errorKind == .cardRead && cr.autoRetries == nil && (cr.problemInfo?.detail.contains(L("不要格式化", "NOT format")) ?? false) && !cr.safeToFormat) { bad.append("cardRead") }
            remove(cr.id); history.removeAll { $0.id == cr.id }
            // Offline: waits for the connection, resumes when it's back (without using up retries)
            var off = TransferJob(sourceFs: base.path, sourceLabel: "__jt_offline__", destFs: "fakedrive:x", destLabel: "x", direction: .upload, presetName: "t", settings: settings)
            off.status = .running
            jobs.append(off)
            runtime.networkUp = false
            finish(&off, success: false, error: "dial tcp: lookup www.googleapis.com: no such host")
            commit(off)
            if !(off.status == .waitingRetry && off.errorKind == .offline && off.autoRetries == nil) { bad.append("offlineClass(\(off.status.rawValue))") }
            networkChanged(true)
            let resumed = await jt_wait(6) { jt_status(off.id) == .queued }
            if !resumed { bad.append("offlineResume") }
            remove(off.id)
            // macOS refused card access when the task was queued: the row says so at once, with the Privacy button
            var pr = TransferJob(sourceFs: "/Volumes/CFTEST_PERM/DCIM", sourceLabel: "__jt_perm__", destFs: "fakedrive:x", destLabel: "x", direction: .upload, presetName: "t", settings: settings)
            pr.volumeName = "CFTEST_PERM"; pr.volumeUUID = "00000000-0000-4000-8000-00000000BEEF"; pr.volumeRoot = "/Volumes/CFTEST_PERM"
            jobs.append(pr)
            cardAccessDenied(root: "/Volumes/CFTEST_PERM")
            if let p = jt_job(pr.id), !(p.status == .failed && p.errorKind == .permission && p.problemInfo?.action == .openPrivacySettings) { bad.append("permProbe(\(p.status.rawValue))") }
            remove(pr.id)
            // "Change destination…" refuses paths that can't work and keeps the task as it was
            var cd = TransferJob(sourceFs: base.path, sourceLabel: "__jt_dest__", destFs: "fakedrive:gone", destLabel: "x", direction: .upload, presetName: "t", settings: settings)
            cd.status = .failed; cd.errorKind = .destMissing; cd.error = "googleapi: Error 404: File not found: x., notFound"
            jobs.append(cd)
            let p1 = changeDestination(cd.id, to: "CloudFerry-Backup/A002")      // no remote: would write to a local folder
            let p2 = changeDestination(cd.id, to: "nosuchremote:CloudFerry-Backup")
            let p3 = changeDestination(cd.id, to: "/tmp/somewhere")              // a cloud task can't become a local copy here
            let unchanged = jt_job(cd.id)?.destFs == "fakedrive:gone" && jt_status(cd.id) == .failed
            let p4 = changeDestination(cd.id, to: " fakedrive:CloudFerry-Backup/new ")
            let changed = p4 == nil && jt_job(cd.id)?.destFs == "fakedrive:CloudFerry-Backup/new" && jt_status(cd.id) == .queued
            if p1 == nil || p2 == nil || p3 == nil || !unchanged || !changed { bad.append("changeDest(\(p1 != nil),\(p2 != nil),\(p3 != nil),\(unchanged),\(changed))") }
            remove(cd.id)
            resumeAll()
            report("ERRPATHS", bad.isEmpty, "bad=\(bad)")
        }

        // ── 8. Cards (CFTEST_ disk images only) ──────────────────────────────────────────────────
        if let imgs = ProcessInfo.processInfo.environment["CLOUDFERRY_SELFTEST_CARDIMGS"] {
            let paths = imgs.split(separator: ":").map(String.init)
            if paths.count == 2 { await jt_cardTest(imageA: paths[0], imageB: paths[1], base: base, report: report) }
            else { report("CARD", false, "need two images") }
        }

        try? fm.removeItem(at: base)
        err(failures.isEmpty ? "JOBS_OK\n" : "JOBS_FAIL \(failures)\n")
    }

    // MARK: Card test helpers (only ever touch CFTEST_ images this test attached)

    /// hdiutil attach → mount point (must be /Volumes/CFTEST_…)
    private func jt_attach(_ image: String) async -> String? {
        let out = await jt_run("/usr/bin/hdiutil", ["attach", image, "-plist", "-noverify", "-noautofsck"])
        guard let data = out.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let ents = plist["system-entities"] as? [[String: Any]] else { return nil }
        let mp = ents.compactMap { $0["mount-point"] as? String }.first
        guard let mp, mp.hasPrefix("/Volumes/CFTEST_") else {
            if let mp { _ = await jt_run("/usr/bin/hdiutil", ["detach", mp, "-force"]) }
            return nil
        }
        return mp
    }

    private func jt_detach(_ mountPoint: String) async {
        guard mountPoint.hasPrefix("/Volumes/CFTEST_") else { return }
        _ = await jt_run("/usr/bin/hdiutil", ["detach", mountPoint, "-force"])
    }

    private func jt_run(_ exe: String, _ args: [String]) async -> String {
        await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: exe)
                p.arguments = args
                let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
                do { try p.run() } catch { cont.resume(returning: ""); return }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                cont.resume(returning: String(data: data, encoding: .utf8) ?? "")
            }
        }
    }

    private func jt_cardTest(imageA: String, imageB: String, base: URL, report: (String, Bool, String) -> Void) async {
        var mounted: [String] = []
        var detail: [String] = []
        var ok = true
        func check(_ name: String, _ cond: Bool) { detail.append("\(name)=\(cond)"); ok = ok && cond }
        pauseAll()
        guard let mpA = await jt_attach(imageA) else { report("CARD", false, "attach A failed"); resumeAll(); return }
        mounted.append(mpA)
        _ = await jt_wait(5) { FileManager.default.fileExists(atPath: mpA + "/DCIM") }
        let drive = base.appendingPathComponent("drive")
        try? FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        let before = Set(jobs.map { $0.id })
        addUploadJobs(sources: [URL(fileURLWithPath: mpA, isDirectory: true)], destRemote: "fakedrive", destPath: "CloudFerry-Backup")
        guard let j0 = jobs.first(where: { !before.contains($0.id) }) else {
            report("CARD", false, "no job"); for m in mounted { await jt_detach(m) }; resumeAll(); return
        }
        let id = j0.id
        let uuidA = j0.volumeUUID
        check("bound", uuidA != nil && j0.volumeRoot == mpA && (j0.volumeTotal ?? 0) > 0)
        check("localMount", Self.localMountPoints().contains(mpA) && Self.localMountPoints().contains("/"))
        // The New Task sheet (addJob) ties a card source to its card too
        addJob(sourceFs: mpA + "/DCIM", sourceLabel: "__jt_newtask__", destFs: "fakedrive:x", destLabel: "x", direction: .upload)
        if let nt = jobs.last, nt.sourceLabel == "__jt_newtask__" {
            check("newTaskBound", nt.volumeUUID == uuidA && nt.volumeRoot == mpA && nt.isCardJob && Self.cardRelPath(of: nt) == "DCIM")
            remove(nt.id)
        } else { check("newTaskBound", false) }
        // Real byte copies into a local "cloud" folder, slowed down so the card can be pulled mid-upload
        let folder = (j0.destFs.split(separator: ":", maxSplits: 1).last.map(String.init) ?? "x")
        let dest = drive.appendingPathComponent(folder)
        if let i = jobs.firstIndex(where: { $0.id == id }) {
            jobs[i].destFs = ":local,no_clone=true:" + dest.path
            jobs[i].settings.transfers = 1      // one file at a time, so some are finished before the card is pulled
        }
        setSpeedLimit(1)
        try? await Task.sleep(nanoseconds: 500_000_000)
        resumeAll()
        let started = await jt_wait(30) { jt_count(dest) >= 2 }
        check("started", started)
        // Remember the files that were already finished: they must not be sent again after the card is back
        func inodes() -> [String: Int] {
            var m: [String: Int] = [:]
            for f in (FileManager.default.enumerator(atPath: dest.path)?.allObjects as? [String] ?? []) where f.hasSuffix(".bin") {
                if let n = (try? FileManager.default.attributesOfItem(atPath: dest.appendingPathComponent(f).path))?[.systemFileNumber] as? Int { m[f] = n }
            }
            return m
        }
        let finishedBefore = inodes()

        // Pull the card mid-upload → waits for that card (not failed)
        await jt_detach(mpA); mounted.removeAll { $0 == mpA }
        let waiting = await jt_wait(10) { jt_status(id) == .waitingForCard }
        check("waitingForCard", waiting)
        let filesAfterPull = jt_count(dest)

        // A different card with the same name at the same path must NOT be uploaded into this task
        guard let mpB = await jt_attach(imageB) else { report("CARD", false, "attach B failed " + detail.joined(separator: " ")); resumeAll(); setSpeedLimit(nil); return }
        mounted.append(mpB)
        try? await Task.sleep(nanoseconds: 7_000_000_000)   // longer than the 5 s safety rescan
        let other = (FileManager.default.enumerator(atPath: dest.path)?.allObjects as? [String] ?? []).filter { $0.contains("OTHER") }
        check("differentCardIgnored", jt_status(id) == .waitingForCard && other.isEmpty && mpB == mpA && (jt_job(id)?.error?.isEmpty == false))

        // Tasks of this card that failed while it was out (as v1.3 did): a recent one resumes with the card, an old one doesn't
        func failedOut(_ label: String, ago: TimeInterval) -> UUID {
            var f = TransferJob(sourceFs: mpA + "/DCIM", sourceLabel: label, destFs: ":local,no_clone=true:" + base.appendingPathComponent(label).path,
                                destLabel: "x", direction: .upload, presetName: "t", settings: settings)
            f.volumeName = j0.volumeName; f.volumeUUID = uuidA; f.volumeRoot = mpA; f.volumeTotal = j0.volumeTotal
            f.status = .failed; f.errorKind = .sourceMissing; f.finishedAt = Date().addingTimeInterval(-ago)
            jobs.append(f)
            return f.id
        }
        let recentFail = failedOut("__jt_failed_recent__", ago: 3600)
        let oldFail = failedOut("__jt_failed_old__", ago: 2 * 86400)

        // The right card comes back at another mount path ("CFTEST_A 1") → resumes there, finished files not re-sent
        setSpeedLimit(nil)
        guard let mpA2 = await jt_attach(imageA) else { report("CARD", false, "re-attach A failed " + detail.joined(separator: " ")); for m in mounted { await jt_detach(m) }; resumeAll(); return }
        mounted.append(mpA2)
        let recentResumed = await jt_wait(10) { jt_status(recentFail) != .failed }
        check("recentFailureResumed", recentResumed)
        check("oldFailureLeft", jt_status(oldFail) == .failed)
        remove(recentFail); remove(oldFail)
        let done = await jt_wait(40) { jt_status(id) == .completed }
        let j = jt_job(id)
        let total = jt_count(URL(fileURLWithPath: mpA2))
        let otherAfter = (FileManager.default.enumerator(atPath: dest.path)?.allObjects as? [String] ?? []).filter { $0.contains("OTHER") }
        check("resumedAtNewPath", done && mpA2 != mpA && j?.sourceFs == mpA2 && j?.volumeRoot == mpA2)
        check("allFiles", jt_count(dest) == total && otherAfter.isEmpty)
        let after = inodes()
        check("finishedNotResent", !finishedBefore.isEmpty && finishedBefore.allSatisfy { after[$0.key] == $0.value })
        // Auto quick check after upload → whole card verified → safe to format
        _ = await jt_wait(30) { !verifyingJobs.contains(id) && jt_job(id)?.verifyState != nil }
        check("safeToFormat", jt_job(id)?.safeToFormat == true)

        // Check with the card out → "insert card to verify"; comes back → runs by itself
        await jt_detach(mpA2); mounted.removeAll { $0 == mpA2 }
        _ = await jt_wait(5) { !FileManager.default.fileExists(atPath: mpA2) }
        verify(id, full: true)
        let needs = jt_job(id)?.verifyState == .needsCard && jt_job(id)?.verifyPending == true
        check("needsCard", needs && jt_job(id)?.verified == true)
        guard let mpA3 = await jt_attach(imageA) else { report("CARD", false, "re-attach A (2) failed " + detail.joined(separator: " ")); for m in mounted { await jt_detach(m) }; resumeAll(); return }
        mounted.append(mpA3)
        let autoChecked = await jt_wait(30) { jt_job(id)?.verifyPending == nil && jt_job(id)?.verifyMode == "full" }
        check("checkOnReinsert", autoChecked && jt_job(id)?.verifyState == .passed)

        // Card pulled while a full check runs → "insert card to verify", never "differences found". One cloud copy is
        // made different first, so a check that wrongly reached a verdict would say "failed" here.
        let destFiles = (FileManager.default.enumerator(atPath: dest.path)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".bin") }.sorted()
        if let victim = destFiles.first {
            let path = dest.appendingPathComponent(victim).path
            let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? 0
            try? FileManager.default.removeItem(atPath: path)
            FileManager.default.createFile(atPath: path, contents: Data(repeating: 0xEE, count: max(size, 1)))
        }
        var pulled = false
        runtime.testHookAfterVerifyStart = { [weak self] vid in
            guard vid == id, let self else { return }
            self.runtime.testHookAfterVerifyStart = nil
            await self.jt_detach(mpA3)
            pulled = true
        }
        verify(id, full: true)
        _ = await jt_wait(30) { !verifyingJobs.contains(id) }
        runtime.testHookAfterVerifyStart = nil
        mounted.removeAll { $0 == mpA3 }
        let mc = jt_job(id)
        check("pulledMidCheck", pulled && mc?.verifyState == .needsCard && mc?.verifyPending == true && mc?.safeToFormat == false)
        // Back in: the check runs by itself and still finds the real difference
        guard let mpA4 = await jt_attach(imageA) else { report("CARD", false, "re-attach A (3) failed " + detail.joined(separator: " ")); for m in mounted { await jt_detach(m) }; resumeAll(); return }
        mounted.append(mpA4)
        let rechecked = await jt_wait(30) { jt_job(id)?.verifyPending == nil && jt_job(id)?.verifyState == .failed }
        check("recheckFindsDifference", rechecked && jt_job(id)?.verified == false && jt_job(id)?.safeToFormat == false)

        for m in mounted { await jt_detach(m) }
        remove(id)
        report("CARD", ok, "pulledAfter=\(filesAfterPull) files " + detail.joined(separator: " "))
    }

    // MARK: Two-run persistence test

    /// persist1: pause the queue until +1 h with a 5 MB/s cap, queue a task, leave a check pending; then quit.
    /// persist2: all of it must be back: still paused (nothing started), cap re-applied, the pending check runs.
    func runJobsPersistTest(_ mode: String, err: (String) -> Void) async {
        let fm = FileManager.default
        if mode == "legacy" { runLegacyVerifyTest(err: err); return }
        let base = AppPaths.supportDir.appendingPathComponent("persisttest")
        if mode == "persist1" {
            try? fm.removeItem(at: base)
            jt_files(base.appendingPathComponent("src"), count: 3, size: 100_000)
            // A finished copy whose check was interrupted (pending)
            let dst = base.appendingPathComponent("dst")
            try? fm.createDirectory(at: dst, withIntermediateDirectories: true)
            for f in (try? fm.contentsOfDirectory(atPath: base.appendingPathComponent("src").path)) ?? [] {
                try? fm.copyItem(at: base.appendingPathComponent("src/" + f), to: dst.appendingPathComponent(f))
            }
            var done = TransferJob(sourceFs: base.appendingPathComponent("src").path, sourceLabel: "__jt_persist_done__", destFs: dst.path,
                                   destLabel: "x", direction: .local, presetName: "t", settings: settings)
            done.status = .completed; done.finishedAt = Date(); done.verifyPending = true; done.verifyPendingFull = false
            jobs.append(done); history.insert(done, at: 0)
            pauseAll(until: Date().addingTimeInterval(3600))
            setSpeedLimit(5)
            addJob(sourceFs: base.appendingPathComponent("src").path, sourceLabel: "__jt_persist_queued__",
                   destFs: base.appendingPathComponent("dst2").path, destLabel: "x", direction: .local)
            // A task waiting for its card is written as "paused" + flag, so CloudFerry 1.3 can still read the queue
            var wc = TransferJob(sourceFs: "/Volumes/CFTEST_AWAY/DCIM", sourceLabel: "__jt_persist_card__", destFs: "fakedrive:x",
                                 destLabel: "x", direction: .upload, presetName: "t", settings: settings)
            wc.volumeName = "CFTEST_AWAY"; wc.volumeUUID = "00000000-0000-4000-8000-0000000A4A4A"; wc.volumeRoot = "/Volumes/CFTEST_AWAY"
            wc.status = .waitingForCard
            jobs.append(wc)
            save(immediate: true)
            var downgradeOK = false
            if let data = try? Data(contentsOf: AppPaths.stateFile),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let js = obj["jobs"] as? [[String: Any]],
               let raw = js.first(where: { $0["sourceLabel"] as? String == "__jt_persist_card__" }) {
                downgradeOK = raw["status"] as? String == "paused" && raw["savedWaitingForCard"] as? Bool == true
            }
            // A status from a newer build decodes as paused (never starts by itself) instead of losing the queue
            let future = (try? JSONDecoder().decode([JobStatus].self, from: Data("[\"someFutureStatus\", \"queued\"]".utf8))) ?? []
            let futureOK = future == [.paused, .queued]
            let ok = downgradeOK && futureOK
            err((ok ? "PERSIST1_OK " : "PERSIST1_FAIL ") + "paused=\(globalPaused) until=\(pausedUntil.map { Format.clock($0) } ?? "-") limit=\(speedLimitMBps ?? 0) waitingForCardSavedAsPaused=\(downgradeOK) futureStatus=\(futureOK)\n")
            return
        }
        // persist2
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        let queued = jobs.first { $0.sourceLabel == "__jt_persist_queued__" }
        let doneJob = jobs.first { $0.sourceLabel == "__jt_persist_done__" }
        _ = await jt_wait(20) { doneJob.map { !verifyingJobs.contains($0.id) && jt_job($0.id)?.verifyPending == nil } ?? false }
        let live = await jt_currentBwlimit()
        let checked = doneJob.flatMap { jt_job($0.id) }
        let card = jobs.first { $0.sourceLabel == "__jt_persist_card__" }
        let ok = globalPaused && pausedUntil != nil && speedLimitMBps == 5 && queued?.status == .queued
            && fm.fileExists(atPath: base.appendingPathComponent("dst2").path) == false
            && abs(live - 4882 * 1024) < 2048 && checked?.verifyState == .passed && checked?.verified == true
            && card?.status == .waitingForCard && card?.savedWaitingForCard == nil
        err((ok ? "PERSIST_OK " : "PERSIST_FAIL ") + "paused=\(globalPaused) until=\(pausedUntil.map { Format.clock($0) } ?? "-") limit=\(speedLimitMBps ?? 0) live=\(Int(live)) queued=\(queued?.status.rawValue ?? "-") pendingCheck=\(checked?.verifyState?.rawValue ?? "-") cardTask=\(card?.status.rawValue ?? "-")\n")
        try? fm.removeItem(at: base)
    }

    // MARK: Records verified by v1.3 (CLOUDFERRY_SELFTEST_JOBS=legacy, data dir pre-filled by the test script)

    /// The test script writes state.json + history.json holding a v1.3 record whose quick check passed and whose later full
    /// check failed: verified=true, note "✗ …", no verifyState. Loaded by v1.4 it must never say "safe to format", and the
    /// red note must be shown. A v1.3 record whose last check passed ("✓ …") still counts as verified.
    func runLegacyVerifyTest(err: (String) -> Void) {
        var bad: [String] = []
        let failedQ = jobs.first { $0.sourceLabel.hasPrefix("__jt_legacy_failed") }
        let failedH = history.first { $0.sourceLabel.hasPrefix("__jt_legacy_failed") }
        let passedH = history.first { $0.sourceLabel.hasPrefix("__jt_legacy_passed") }
        for (name, r) in [("queue", failedQ), ("history", failedH)] {
            guard let r else { bad.append("\(name):missing"); continue }
            if r.verified || r.verifyState != .failed || r.safeToFormat || r.latestCheckPassed || r.verifyMode != "full" { bad.append("\(name):\(r.verified),\(r.verifyState?.rawValue ?? "nil"),\(r.safeToFormat)") }
        }
        if let r = failedQ {
            let pill = jt_texts(JobRowView.completedPill(r, self)).joined(separator: " ")
            let caps = JobRowView.verifyCaptions(r, self).flatMap { jt_texts($0) }.joined(separator: " ")
            if pill.contains(L("可放心格式化", "safe to format")) || !pill.contains(L("校验未通过", "Verify failed")) { bad.append("pill=\(pill)") }
            if !caps.contains("C0042.MP4") { bad.append("note=\(caps)") }
        }
        // Hardening without the migration: a nil-state record with a "✗" note never reads as passed
        if var raw = failedH {
            raw.verified = true; raw.verifyState = nil
            if raw.latestCheckPassed || raw.safeToFormat { bad.append("unmigrated") }
        }
        if let p = passedH { if !(p.verified && p.latestCheckPassed && p.verifyState == nil) { bad.append("passedLegacy") } } else { bad.append("passed:missing") }
        // v1.3 failures carry no errorKind: load() classifies their message (card out → "Source not found")
        let kinds = jobs.filter { $0.sourceLabel.hasPrefix("__jt_legacy_cardout") || $0.sourceLabel.hasPrefix("__jt_legacy_other") }
            .map { "\($0.sourceLabel)=\($0.errorKind.map { "\($0)" } ?? "nil")" }.sorted()
        if kinds != ["__jt_legacy_cardout=sourceMissing", "__jt_legacy_other=storageFull"] { bad.append("legacyKinds=\(kinds)") }
        // A source that isn't spelled under its card's root never counts as the whole card
        var odd = TransferJob(sourceFs: "/volumes/ssd/Footage", sourceLabel: "x", destFs: "fakedrive:x", destLabel: "x",
                              direction: .upload, presetName: "t", settings: settings)
        odd.volumeName = "SSD"; odd.volumeUUID = "U"; odd.volumeRoot = "/Volumes/SSD"
        if odd.coversWholeCard || Self.cardRelPathUnderRoot(of: odd) != nil { bad.append("oddPathWholeCard") }
        odd.sourceFs = "/Volumes/SSD"
        if !odd.coversWholeCard { bad.append("rootNotWhole") }
        err((bad.isEmpty ? "LEGACY_OK " : "LEGACY_FAIL ") + "bad=\(bad)\n")
    }

    // MARK: Demo data for snapshots (CLOUDFERRY_DEMO=1 CLOUDFERRY_DEMO_JOBS=1)

    func injectJobsDemo() {
        let r = defaultDestRemote ?? "gdrive"
        func job(_ label: String, _ st: JobStatus, vol: String? = nil) -> TransferJob {
            var j = TransferJob(sourceFs: "/Volumes/\(vol ?? label)", sourceLabel: label, destFs: "\(r):CloudFerry-Backup/\(label)_2026-12-03",
                                destLabel: label, direction: .upload, presetName: selectedPresetName, settings: settings)
            j.status = st; j.volumeName = vol; j.volumeUUID = vol.map { _ in UUID().uuidString }
            j.volumeRoot = vol.map { "/Volumes/\($0)" }; j.volumeTotal = 64_000_000_000
            j.totalBytes = 41_000_000_000; j.bytes = 17_400_000_000; j.transfersDone = 812; j.totalTransfers = 1930
            return j
        }
        var waiting = job("Untitled", .waitingForCard, vol: "Untitled")
        waiting.volumeLastSeen = Calendar.current.date(bySettingHour: 23, minute: 10, second: 0, of: Date())
        var partial = job("A003", .failed, vol: "A003")
        partial.error = "3 errors: last error: failed to copy: read /Volumes/A003/PRIVATE/M4ROOT/CLIP/C0042.MP4: input/output error"
        partial.errorKind = .cardRead
        partial.failedFiles = ["PRIVATE/M4ROOT/CLIP/C0042.MP4", "PRIVATE/M4ROOT/CLIP/C0043.MP4", "PRIVATE/M4ROOT/CLIP/C0044.MP4"]
        var perm = job("EOS_DIGITAL", .failed, vol: "EOS_DIGITAL")
        perm.error = "open /Volumes/EOS_DIGITAL/DCIM/100CANON: operation not permitted"
        perm.errorKind = .permission
        var offline = job("SD_CARD", .waitingRetry, vol: "SD_CARD")
        offline.errorKind = .offline; offline.error = "dial tcp: lookup www.googleapis.com: no such host"
        offline.resumeAfter = Date().addingTimeInterval(1800)
        var stale = job("DJI_MINI", .queued, vol: "DJI_MINI")
        if let other = Preset.all.first(where: { !Self.sameTransferSettings($0.settings, settings) }) {
            stale.settings = other.settings; stale.presetID = other.id; stale.presetName = other.name
        }
        // A preset picked on purpose from the row menu: shown pinned, not flagged as older settings
        var pinned = job("GOPRO", .queued, vol: "GOPRO")
        if let other = Preset.all.last(where: { !Self.sameTransferSettings($0.settings, settings) }) {
            pinned.settings = other.settings; pinned.presetID = other.id; pinned.presetName = other.name; pinned.presetPinned = true
        }
        var vfail = job("A001", .completed, vol: "A001")
        vfail.bytes = vfail.totalBytes; vfail.transfersDone = vfail.totalTransfers
        vfail.verified = false; vfail.verifyState = .failed; vfail.verifyMode = "full"; vfail.verifiedAt = Date()
        vfail.verifyNote = "✗ " + L("1926 个文件一致，2 个不一致（C0042.MP4, C0043.MP4）", "1926 files match, 2 different (C0042.MP4, C0043.MP4)") + " · " + L("完整哈希", "full hash")
        var vcard = job("A002", .completed, vol: "A002")
        vcard.bytes = vcard.totalBytes; vcard.transfersDone = vcard.totalTransfers
        vcard.verified = true; vcard.verifyState = .needsCard; vcard.verifyPending = true; vcard.verifyMode = "quick"
        var safe = job("CFCARD", .completed, vol: "CFCARD")
        safe.bytes = safe.totalBytes; safe.transfersDone = safe.totalTransfers
        safe.verified = true; safe.verifyState = .passed; safe.verifyMode = "quick"; safe.verifiedAt = Date()
        jobs = Array(jobs.prefix(2)) + [waiting, stale, pinned, offline, partial, perm, vfail, vcard, safe]
        speedLimitMBps = 20
        if ProcessInfo.processInfo.environment["CLOUDFERRY_DEMO_STORAGEFULL"] != nil { storageFullSince = Date() }
    }
}

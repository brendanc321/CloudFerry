import AppKit

// Live queue state (v1.4): one derived QueueState that every surface uses (Transfers subtitle + telemetry,
// menu bar title/icon + panel, Dock badge, sidebar badge), the end-of-queue "All done" summary, queue
// housekeeping, keep-awake reasons, the queue forecast and the rolling-24 h per-remote daily-cap meter.

// MARK: - Types

/// What the queue is doing right now. "Done" only appears after the queue has been quiet for
/// `QueueEngine.doneDebounce` seconds and post-queue checks have ended, so it never flashes between cards.
enum QueueState: Equatable {
    case idle
    case running
    case verifying
    case waiting(WaitReason)
    case paused
    case done(RunSummary)
    case doneWithIssues(RunSummary)

    var summary: RunSummary? {
        switch self {
        case .done(let s), .doneWithIssues(let s): return s
        case .idle, .running, .verifying, .waiting, .paused: return nil
        }
    }
}

enum WaitReason: Equatable {
    /// Earliest automatic retry.
    case retry(Date)
    /// Google's daily upload cap; the queue resumes at this time (if known).
    case dailyCap(Date?)
    /// Reserved for card-tied jobs ("Insert card ‘A002’ to continue"); payload = card name.
    case card(String)
}

/// What one run of the queue did (from the first job starting until the queue went quiet).
struct RunSummary: Codable, Equatable {
    struct Issue: Codable, Equatable {
        var id: UUID
        var name: String
        var reason: String
        /// True when the transfer finished but the check against the cloud found differences.
        var isVerify: Bool
    }
    var startedAt: Date
    var finishedAt: Date
    var jobIDs: [UUID]
    var completed: Int
    var failed: Int
    var canceled: Int
    var cards: Int
    /// Bytes actually moved during the run (decimal units when shown).
    var bytes: Int64
    /// Seconds during which a transfer was running (excludes retry / cap waits).
    var activeSeconds: Double
    var peakSpeed: Double
    var verified: Int
    var verifiable: Int
    /// Cards whose whole-card upload passed its latest check.
    var safeToFormat: [String]
    var issues: [Issue]
    var revealRemote: String?
    var revealPath: String
    var revealLocal: String?
    var revealIsDrive: Bool
    /// The last files of the run (not persisted).
    var recentFiles: [DoneFile] = []

    enum CodingKeys: String, CodingKey {
        case startedAt, finishedAt, jobIDs, completed, failed, canceled, cards, bytes, activeSeconds, peakSpeed
        case verified, verifiable, safeToFormat, issues, revealRemote, revealPath, revealLocal, revealIsDrive
    }

    var hasIssues: Bool { !issues.isEmpty }
    var duration: Double { max(0, finishedAt.timeIntervalSince(startedAt)) }
    var avgSpeed: Double? { activeSeconds >= 1 && bytes > 0 ? Double(bytes) / activeSeconds : nil }
    var tasks: Int { completed + failed }

    var headline: String {
        if issues.isEmpty { return L("全部完成", "All done") }
        let n = issues.count
        return (n == 1 ? L("已完成 · 1 项需要处理", "Done · 1 needs attention") : L("已完成 · \(n) 项需要处理", "Done · \(n) need attention"))
    }
    /// "3 tasks · 2 cards · 412.6 GB · 1h 12m"
    var countsLine: String {
        var p: [String] = [(tasks == 1 ? L("1 个任务", "1 task") : L("\(tasks) 个任务", "\(tasks) tasks"))]
        if cards > 0 { p.append((cards == 1 ? L("1 张卡", "1 card") : L("\(cards) 张卡", "\(cards) cards"))) }
        p.append(Format.bytes(bytes))
        if duration >= 1 { p.append(Format.duration(duration)) }
        return p.joined(separator: " · ")
    }
}

/// Persisted live state (inside state.json). Decoding never throws, so a newer or damaged
/// block can never make the whole queue file unreadable.
struct LivePersist: Codable {
    var capUsage: [String: [String: Int64]] = [:]
    var capUntil: [String: Date] = [:]
    var lastRun: RunSummary? = nil
    var lastRunDismissed = false
    var failuresSeenAt: Date? = nil
    var summarySeenAt: Date? = nil
    /// The run that was in progress when the app quit or crashed (so the next "All done" covers the whole night).
    var openRun: OpenRun? = nil

    struct OpenRun: Codable, Equatable {
        var startedAt: Date
        var jobIDs: [UUID]
        var bytes: Int64
        var activeSeconds: Double
        var peakSpeed: Double
        /// Last moment the run still had work (transferring, queued, waiting, checking).
        var lastActive: Date
    }

    init() {}
    enum CodingKeys: String, CodingKey { case capUsage, capUntil, lastRun, lastRunDismissed, failuresSeenAt, summarySeenAt, openRun }
    init(from decoder: Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        capUsage = (try? c?.decodeIfPresent([String: [String: Int64]].self, forKey: .capUsage)) ?? [:]
        capUntil = (try? c?.decodeIfPresent([String: Date].self, forKey: .capUntil)) ?? [:]
        lastRun = try? c?.decodeIfPresent(RunSummary.self, forKey: .lastRun)
        lastRunDismissed = (try? c?.decodeIfPresent(Bool.self, forKey: .lastRunDismissed)) ?? false
        failuresSeenAt = try? c?.decodeIfPresent(Date.self, forKey: .failuresSeenAt)
        summarySeenAt = try? c?.decodeIfPresent(Date.self, forKey: .summarySeenAt)
        openRun = try? c?.decodeIfPresent(OpenRun.self, forKey: .openRun)
    }
}

/// In-memory bookkeeping for the current run (not published; the published results are lastRun etc.).
struct LiveTracker {
    struct Run {
        var startedAt: Date
        var jobIDs: Set<UUID> = []
        var bytes: Int64 = 0
        var activeSeconds: Double = 0
        var lastActive: Date
        /// Restored from state.json after a relaunch (its end time is capped at `lastActive`).
        var restored = false
        init(startedAt: Date) { self.startedAt = startedAt; lastActive = startedAt }
    }
    var run: Run? = nil
    var quietSince: Date? = nil
    var lastTick: Date? = nil
    var lastPeriodicSave: Date? = nil
    var wasVerifying = false
    var keepAwakeReason: String? = nil
    var notifyCount = 0
    var lastNotification: (title: String, body: String)? = nil
    /// Estimated source size per job (key = what the estimate depends on).
    var sizeCache: [UUID: (key: String, bytes: Int64?)] = [:]
    /// When the current attempt of each running job started (for the run's active time).
    var attemptStart: [UUID: Date] = [:]
    /// Uploads that just finished and whose automatic check is about to start (finish() dispatches it on the
    /// next run-loop turn), so the queue reads as "checking" and keep-awake isn't dropped in between.
    var pendingVerify: [UUID: Date] = [:]
    /// Speed samples recorded since the current run started (avg / peak describe this run only).
    var runSamples = 0
    /// Long Browse operations (downloads to the Mac, link downloads, cross-remote moves) in flight.
    var backgroundOps = 0
}

struct ForecastItem {
    var id: UUID
    var bytes: Int64?
    /// Google remote whose daily cap these bytes count against (nil = not capped).
    var capRemote: String?
    var notBefore: Date?
}

struct QueueForecast: Equatable {
    var finishAt: Date
    var starts: [UUID: Date]
    /// Some sizes were unknown, so the real finish is probably later.
    var partial: Bool
    var capPauses: Int
    /// Paused tasks left out of the estimate.
    var pausedExcluded = 0
}

// MARK: - Engine: queue state

extension QueueEngine {
    nonisolated static let dailyCapBytes: Int64 = 750_000_000_000
    /// Quiet time before the queue counts as done (covers the gap between cards and before auto-verify starts).
    static let doneDebounce: TimeInterval = 2
    static let legacyCapKey = "*"
    /// Test runs never post real notifications (they would appear under the real app's bundle id).
    static let suppressSystemNotifications: Bool = isTestDataDir
        || ProcessInfo.processInfo.environment.keys.contains { $0.hasPrefix("CLOUDFERRY_SELFTEST") }

    struct QueueSnapshot {
        var running = false, startable = false, pausedJobs = false, pendingWhilePaused = false
        var retryAt: Date? = nil, capAt: Date? = nil, capWaiting = false
        var verifying = false
        /// A task waits for its card to be inserted again (jobs: .waitingForCard); the run isn't done yet.
        var cardWait: String? = nil
        /// Long Browse operations (they keep an open run from ending and the Mac awake).
        var background = false
        /// Cloud storage is full: queued tasks wait for the user (account-level stop), they don't start by themselves.
        var storageFull = false
        /// Tasks that only move again when the user acts: paused one by one, waiting for their card, or queued behind
        /// a full Drive. Unless the whole queue is paused they don't hold a run open, so the rest is still summarised
        /// (and its failures reported) when it ends.
        var parked = 0
        var hasPendingWork: Bool { running || startable || pausedJobs || pendingWhilePaused || retryAt != nil || capWaiting || cardWait != nil || storageFull }
        /// Work that will move without the user.
        var hasActiveWork: Bool { running || startable || pendingWhilePaused || retryAt != nil || capWaiting }
    }

    func queueSnapshot(now: Date = Date()) -> QueueSnapshot {
        var s = QueueSnapshot()
        for j in jobs {
            // Exhaustive on purpose: a new JobStatus must be classified here (no default).
            switch j.status {
            case .running: s.running = true
            case .queued:
                if let until = capResumeDate(for: j, now: now) { s.capWaiting = true; s.capAt = Self.earliest(s.capAt, until) }
                else if globalPaused { s.pendingWhilePaused = true }
                else if storageFullSince != nil { s.storageFull = true; s.parked += 1 }
                else { s.startable = true }
            case .paused: s.pausedJobs = true; s.parked += 1
            case .waitingRetry: s.retryAt = Self.earliest(s.retryAt, j.resumeAfter ?? now)
            case .waitingDailyCap: s.capWaiting = true; s.capAt = Self.earliest(s.capAt, j.resumeAfter ?? capResumeDate(for: j, now: now))
            case .waitingForCard: if s.cardWait == nil { s.cardWait = j.volumeName ?? j.sourceLabel }; s.parked += 1
            case .completed, .failed, .canceled: break
            }
        }
        s.verifying = !verifyingJobs.isEmpty || live.pendingVerify.values.contains { now.timeIntervalSince($0) < Self.pendingVerifyWindow }
        s.background = live.backgroundOps > 0
        return s
    }

    /// How long a finished upload counts as "checking" before its automatic check has registered.
    static let pendingVerifyWindow: TimeInterval = 1.5

    private static func earliest(_ a: Date?, _ b: Date?) -> Date? {
        guard let a else { return b }
        guard let b else { return a }
        return min(a, b)
    }

    var queueState: QueueState {
        let s = queueSnapshot()
        if s.running { return .running }
        if globalPaused && (s.pendingWhilePaused || s.pausedJobs || s.retryAt != nil || s.capWaiting || s.cardWait != nil) { return .paused }
        if s.startable { return .running }
        if s.verifying { return .verifying }
        if s.storageFull { return .paused }   // "Google Drive is full — queue paused" (TransfersView)
        if let r = s.retryAt { return .waiting(.retry(r)) }
        if s.capWaiting { return .waiting(.dailyCap(s.capAt)) }
        if let card = s.cardWait { return .waiting(.card(card)) }
        if s.pausedJobs { return .paused }
        if live.run != nil { return .running }          // finishing up (inside the done debounce)
        if let r = lastRun, !lastRunDismissed { return r.hasIssues ? .doneWithIssues(r) : .done(r) }
        return .idle
    }

    /// True while a run is open (a job ran and the queue hasn't been quiet long enough to call it done).
    var runInProgress: Bool { live.run != nil }

    // MARK: Live tick (1 Hz, from the run loop)

    func liveTick(now: Date = Date()) {
        live.lastTick = now
        let active = activeJob
        if active == nil {
            // Nothing is transferring: live values go idle immediately; the chart decays to zero.
            if !liveFiles.isEmpty { liveFiles = [] }
            if liveElapsed != 0 { liveElapsed = 0 }
            if speedHistory.suffix(300).contains(where: { $0 > 0 }) {
                speedHistory.append(0)
                if speedHistory.count > 300 { speedHistory.removeFirst(speedHistory.count - 300) }
                if live.run != nil { live.runSamples += 1 }
            }
        }
        // An automatic check that has registered (or never started) no longer counts as pending.
        live.pendingVerify = live.pendingVerify.filter {
            !verifyingJobs.contains($0.key) && now.timeIntervalSince($0.value) < Self.pendingVerifyWindow
        }
        let s = queueSnapshot(now: now)
        if live.run == nil, s.running || s.startable { startRun(now) }
        if var run = live.run {
            if let a = active { run.jobIDs.insert(a.id) }
            // A run restored after a relaunch that was left for hours: close it where it stopped, quietly.
            if run.restored, now.timeIntervalSince(run.lastActive) > Self.staleRunAfter {
                live.run = run
                endRun(now, notify: false)
            } else if !(globalPaused ? s.hasPendingWork : s.hasActiveWork) && !s.verifying && !s.background {
                live.run = run
                if let q = live.quietSince {
                    if now.timeIntervalSince(q) >= Self.doneDebounce { endRun(now, parked: s.parked) }
                } else {
                    live.quietSince = now
                }
            } else {
                run.lastActive = now
                live.run = run
                live.quietSince = nil
            }
        }
        // Save an open run (bytes, active time, cap meter) now and then, so a crash doesn't lose the night's numbers.
        if live.run != nil, now.timeIntervalSince(live.lastPeriodicSave ?? .distantPast) >= 30 {
            live.lastPeriodicSave = now
            scheduleSave()
        }
        // A check that finished after the summary was shown → refresh its verified / safe-to-format lines.
        if live.wasVerifying && !s.verifying { refreshSummaryVerification() }
        live.wasVerifying = s.verifying
        updateKeepAwake()
    }

    /// A restored open run whose last activity is older than this is closed instead of continued.
    static let staleRunAfter: TimeInterval = 6 * 3600

    private func startRun(_ now: Date) {
        live.run = LiveTracker.Run(startedAt: now)
        live.quietSince = nil
        live.runSamples = 0
        peakSpeed = 0
        // The previous summary becomes "Last run".
        if lastRun != nil && !lastRunDismissed { lastRunDismissed = true }
    }

    private func endRun(_ now: Date, notify shouldNotify: Bool = true, parked: Int = 0) {
        guard let run = live.run else { return }
        // The run ended when the queue went quiet (not after the debounce); a restored run at its last activity.
        var ended = min(now, live.quietSince ?? now)
        if run.restored { ended = min(ended, max(run.lastActive, run.startedAt)) }
        live.run = nil
        live.quietSince = nil
        var s = buildSummary(jobs: jobsInRun(ids: run.jobIDs, since: run.startedAt), startedAt: run.startedAt,
                             finishedAt: ended, bytes: run.bytes, activeSeconds: run.activeSeconds, peak: peakSpeed)
        guard s.tasks > 0 else { scheduleSave(); return }       // everything was canceled: nothing to report
        s.recentFiles = recentDone
        lastRun = s
        lastRunDismissed = false
        recentDone = []
        addLog(s.hasIssues ? .warn : .success, "■ " + L("队列结束：", "Queue finished: ") + s.headline + " · " + s.countsLine
               + (s.safeToFormat.isEmpty ? "" : L(" · 可格式化：", " · safe to format: ") + s.safeToFormat.joined(separator: ", ")))
        if shouldNotify { notifyRunFinished(s, parked: parked) }
        scheduleSave()
    }

    /// Final jobs of a run: the ones that ran in it, plus the ones that ended during it without running
    /// (e.g. "source not found" at start). The queue copy wins over the history copy.
    private func jobsInRun(ids: Set<UUID>, since: Date) -> [TransferJob] {
        var byID: [UUID: TransferJob] = [:]
        func take(_ j: TransferJob) {
            guard j.status.isFinal else { return }
            if ids.contains(j.id) || (j.finishedAt ?? .distantPast) >= since { byID[j.id] = j }
        }
        for j in history { take(j) }
        for j in jobs { take(j) }
        return byID.values.sorted { ($0.finishedAt ?? $0.createdAt) < ($1.finishedAt ?? $1.createdAt) }
    }

    func buildSummary(jobs list: [TransferJob], startedAt: Date, finishedAt: Date, bytes: Int64,
                      activeSeconds: Double, peak: Double) -> RunSummary {
        var completed = 0, failed = 0, canceled = 0, verified = 0, verifiable = 0
        var issues: [RunSummary.Issue] = []
        var dests: [String] = []
        // Cards are told apart by volume UUID (camera defaults like EOS_DIGITAL repeat), by name only without one.
        var cardOrder: [String] = []
        var byCard: [String: [TransferJob]] = [:]
        for j in list where j.status == .completed || j.status == .failed {
            guard let k = Self.cardKey(j) else { continue }
            if byCard[k] == nil { cardOrder.append(k) }
            byCard[k, default: []].append(j)
        }
        let labels = Self.cardLabels(byCard, order: cardOrder)
        func label(_ j: TransferJob) -> String {
            // A card-root task is named after its card; disambiguate it when two cards share the name.
            if let k = Self.cardKey(j), let l = labels[k], j.sourceLabel == j.volumeName { return l }
            return j.sourceLabel
        }
        for j in list {
            switch j.status {
            case .completed:
                completed += 1
                dests.append(j.destFs)
                if j.direction == .upload {
                    verifiable += 1
                    if Self.latestVerifyPassed(j) { verified += 1 }
                }
                if Self.verifyFailed(j), let note = j.verifyNote {
                    issues.append(.init(id: j.id, name: label(j), reason: L("校验发现差异：", "Check found differences: ")
                                        + (note.hasPrefix("✗ ") ? String(note.dropFirst(2)) : note), isVerify: true))
                }
            case .failed:
                failed += 1
                issues.append(.init(id: j.id, name: label(j), reason: Self.shortReason(j.error), isVerify: false))
            case .canceled:
                canceled += 1
            case .queued, .running, .paused, .waitingRetry, .waitingDailyCap, .waitingForCard:
                break
            }
        }
        // Safe to format: decided per physical card from its latest task in the run; any failure or
        // check difference for that card in the run rules it out.
        var safe: [String] = []
        for k in cardOrder {
            let js = byCard[k] ?? []
            guard let latest = js.max(by: { ($0.finishedAt ?? $0.createdAt) < ($1.finishedAt ?? $1.createdAt) }) else { continue }
            let clean = js.allSatisfy { $0.status == .completed && !Self.verifyFailed($0) }
            if clean && Self.isSafeToFormat(latest), let l = labels[k] { safe.append(l) }
        }
        if dests.isEmpty { dests = list.map { $0.destFs } }
        var s = RunSummary(startedAt: startedAt, finishedAt: finishedAt, jobIDs: list.map { $0.id },
                           completed: completed, failed: failed, canceled: canceled, cards: cardOrder.count,
                           bytes: max(bytes, 0), activeSeconds: activeSeconds, peakSpeed: peak,
                           verified: verified, verifiable: verifiable, safeToFormat: safe, issues: issues,
                           revealRemote: nil, revealPath: "", revealLocal: nil, revealIsDrive: false)
        let local = dests.filter { $0.hasPrefix("/") }
        if !local.isEmpty && local.count == dests.count {
            s.revealLocal = "/" + Self.commonPath(local)
        } else if let first = dests.first(where: { !$0.hasPrefix("/") }), let r = RemoteSpec.of(fs: first) {
            // The whole spec (a Shared drive is "gdrive,team_drive=…"), so "Show in CloudFerry" opens the right drive
            let paths = dests.filter { RemoteSpec.of(fs: $0) == r }.map { Self.pathPart(of: $0) }
            s.revealRemote = r
            s.revealPath = Self.commonPath(paths)
            s.revealIsDrive = remote(named: r)?.isDrive ?? false
        }
        return s
    }

    /// Identity of the physical card a job read from (nil = not from a card / drive).
    static func cardKey(_ j: TransferJob) -> String? {
        guard let n = j.volumeName else { return nil }
        if let u = j.volumeUUID, !u.isEmpty { return "uuid:" + u }
        return "name:" + n
    }

    /// Display name per card: the volume name, plus the cloud folder (or the volume ID) when two cards
    /// in the same run share a name, so "safe to format" can never point at the wrong card.
    static func cardLabels(_ byCard: [String: [TransferJob]], order: [String]) -> [String: String] {
        var names: [String: String] = [:]
        for k in order { names[k] = byCard[k]?.first?.volumeName ?? "?" }
        var labels: [String: String] = [:]
        for k in order {
            let n = names[k] ?? "?"
            let twins = order.filter { names[$0] == n }
            guard twins.count > 1 else { labels[k] = n; continue }
            func folder(_ key: String) -> String? {
                guard let j = byCard[key]?.first(where: { isWholeCard($0) }) ?? byCard[key]?.first else { return nil }
                let f = (pathPart(of: j.destFs) as NSString).lastPathComponent
                return f.isEmpty || f == n ? nil : f
            }
            let folders = twins.map { folder($0) }
            if let f = folder(k), Set(folders.compactMap { $0 }).count == twins.count {
                labels[k] = n + " (→ " + f + ")"
            } else if k.hasPrefix("uuid:") {
                labels[k] = n + " (" + L("卷 ID ", "volume ID ") + String(k.dropFirst(5).prefix(8)) + ")"
            } else {
                labels[k] = n + " (" + L("第 \((twins.firstIndex(of: k) ?? 0) + 1) 张", "card \((twins.firstIndex(of: k) ?? 0) + 1)") + ")"
            }
        }
        return labels
    }

    /// Re-read verification results for the shown summary (a manual or late check may have finished).
    func refreshSummaryVerification() {
        guard let r = lastRun else { return }
        let ids = Set(r.jobIDs)
        let queued = Set(jobs.map { $0.id })
        let list = history.filter { ids.contains($0.id) && !queued.contains($0.id) } + jobs.filter { ids.contains($0.id) }
        guard !list.isEmpty else { return }
        var n = buildSummary(jobs: list, startedAt: r.startedAt, finishedAt: r.finishedAt, bytes: r.bytes,
                             activeSeconds: r.activeSeconds, peak: r.peakSpeed)
        n.recentFiles = r.recentFiles
        n.jobIDs = r.jobIDs
        if n != r { lastRun = n; scheduleSave() }
    }

    /// The most recent check of this task passed (`verified` alone is sticky: a later failed check keeps it true).
    /// The latest check that reached a verdict passed. One model for the whole app: the jobs work's
    /// `TransferJob.latestCheckPassed` (verifyState-aware, legacy "✓/✗" notes, pending re-checks never pass).
    static func latestVerifyPassed(_ j: TransferJob) -> Bool { j.latestCheckPassed }
    /// The job backed up a whole card (its source is the volume root) with nothing left out by the user's own
    /// exclude rules, so a passing check means the card can be formatted. (System junk like .Spotlight-V100 is
    /// always skipped and is safe to lose.)
    /// Delegates to `TransferJob.coversWholeCard` (card root, no file selection, no single file, no custom excludes).
    static func isWholeCard(_ j: TransferJob) -> Bool { j.coversWholeCard }
    /// One finished task on its own: a whole-card upload whose latest check against the cloud passed
    /// (`TransferJob.safeToFormat`, shared with the queue rows and History).
    static func isSafeToFormat(_ j: TransferJob) -> Bool { j.safeToFormat }
    /// Latest check of a finished upload found differences (a check that couldn't run keeps the earlier failure).
    static func verifyFailed(_ j: TransferJob) -> Bool {
        switch j.verifyState {
        case .failed?: return true
        case .passed?: return false
        // Pre-1.4 record (no state): its note tells how the last check went
        case nil: return j.verifyNote?.hasPrefix("✗") ?? false
        // This check couldn't run / was canceled / waits for the card: an earlier failed verdict still stands
        case .error?, .canceled?, .needsCard?: return !j.verified && j.verifiedAt != nil
        }
    }
    static func shortReason(_ e: String?) -> String {
        let first = (e ?? "").split(separator: "\n").first.map(String.init) ?? ""
        let t = first.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return L("未知错误", "Unknown error") }
        return t.count > 160 ? String(t.prefix(157)) + "…" : t
    }
    static func pathPart(of fs: String) -> String {
        guard !fs.hasPrefix("/"), let c = fs.firstIndex(of: ":") else { return fs }
        return String(fs[fs.index(after: c)...])
    }
    static func commonPath(_ paths: [String]) -> String {
        let comps = paths.map { $0.split(separator: "/").map(String.init) }
        guard var prefix = comps.first else { return "" }
        for c in comps.dropFirst() {
            var n = 0
            while n < min(prefix.count, c.count) && prefix[n] == c[n] { n += 1 }
            prefix = Array(prefix.prefix(n))
        }
        return prefix.joined(separator: "/")
    }

    // MARK: Byte accounting hooks (called from pollActiveJob / finish)

    /// Bytes a job moved since the last poll: counts toward this run and, for writes into Google Drive,
    /// toward that remote's rolling-24 h daily cap.
    func noteTransferred(_ job: TransferJob, _ delta: Int64) {
        guard delta > 0 else { return }
        live.run?.bytes += delta
        if let r = capWriteRemote(job), remote(named: r)?.isDrive ?? false { addCapUsage(remote: r, bytes: delta) }
    }

    /// A job (re)started transferring: the run's active time counts from here.
    func noteJobStarted(_ job: TransferJob) {
        live.attemptStart[job.id] = Date()
        if live.run == nil { startRun(Date()) }
        live.run?.jobIDs.insert(job.id)
    }

    /// A job just ended: zero its live fields (speed, ETA, "now transferring") and count bytes the last poll missed.
    func noteJobFinished(_ job: inout TransferJob, success: Bool) {
        job.speed = 0
        job.etaSeconds = nil
        job.transferringNames = []
        if !liveFiles.isEmpty { liveFiles = [] }
        if success {
            let missed = job.doneBytes - job.bytes
            if missed > 0 { noteTransferred(job, missed); job.bytes = job.doneBytes }
        }
        live.run?.jobIDs.insert(job.id)
        if let t = live.attemptStart.removeValue(forKey: job.id) { live.run?.activeSeconds += Date().timeIntervalSince(t) }
        // finish() starts the automatic check on the next run-loop turn: count it as checking from now on.
        if success && autoVerify && job.direction == .upload { live.pendingVerify[job.id] = Date() }
    }

    /// A speed sample was recorded for the running job (avg / peak of the current run use only these).
    func noteSpeedSample() { if live.run != nil { live.runSamples += 1 } }

    /// The current run's speed samples within the last `window` samples (empty when idle).
    func runSpeedSamples(window: Int) -> ArraySlice<Double> {
        guard live.run != nil else { return activeJob != nil ? speedHistory.suffix(window) : [] }
        return speedHistory.suffix(min(window, live.runSamples))
    }

    // MARK: Long Browse operations

    /// Browse downloads / link downloads / cross-remote moves run outside the queue. While one is in flight an
    /// open run doesn't end ("All done" would be premature) and the Mac stays awake. The 1 Hz live tick applies
    /// it, so quick operations (a rename, a server-side move) never toggle keep-awake.
    func beginBackgroundOp() { live.backgroundOps += 1 }
    func endBackgroundOp() { live.backgroundOps = max(0, live.backgroundOps - 1) }

    // MARK: Notifications

    private func notifyRunFinished(_ s: RunSummary, parked: Int = 0) {
        var body = s.countsLine
        if let a = s.avgSpeed { body += " · " + L("平均 ", "avg ") + Format.speed(a) }
        if !s.safeToFormat.isEmpty {
            body += "\n" + L("可放心格式化：", "Safe to format: ") + s.safeToFormat.joined(separator: ", ")
        }
        if let i = s.issues.first {
            body += "\n" + i.name + " — " + StatusPanelView.compactReason(i.reason)
            if s.issues.count > 1 { body += L("（另有 \(s.issues.count - 1) 项）", " (+\(s.issues.count - 1) more)") }
        }
        // Tasks still paused / waiting for a card / waiting for Drive space: never call that "All done"
        var title = s.headline
        if parked > 0 {
            body += "\n" + (parked == 1 ? L("还有 1 个任务在等你处理（已暂停、等插卡或网盘已满）", "1 task is still waiting for you (paused, waiting for its card, or Drive is full)") : L("还有 \(parked) 个任务在等你处理（已暂停、等插卡或网盘已满）", "\(parked) tasks are still waiting for you (paused, waiting for their card, or Drive is full)"))
            if s.issues.isEmpty { title = (parked == 1 ? L("已停下 · 1 个任务在等", "Stopped · 1 task waiting") : L("已停下 · \(parked) 个任务在等", "Stopped · \(parked) tasks waiting")) }
        }
        notify(title, body)
    }

    // MARK: Housekeeping

    var failedJobs: [TransferJob] { jobs.filter { $0.status == .failed } }

    @discardableResult
    func retryFailed() -> Int {
        let ids = failedJobs.map { $0.id }
        for id in ids { retry(id) }
        if !ids.isEmpty { addLog(.info, L("已重新排队 \(ids.count) 个失败的任务", "Re-queued \(ids.count) failed task(s)")) }
        return ids.count
    }

    /// Remove finished, canceled and failed tasks from the queue (all of them stay in History).
    func clearFinishedAndFailed() {
        jobs.removeAll { $0.status.isFinal }
        scheduleSave()
    }

    var unseenFailures: [TransferJob] {
        failedJobs.filter { j in failuresSeenAt.map { (j.finishedAt ?? .distantPast) > $0 } ?? true }
    }
    var hasUnseenFailures: Bool { !unseenFailures.isEmpty }
    var hasUnseenCompletion: Bool {
        guard let r = lastRun, !lastRunDismissed else { return false }
        return (summarySeenAt ?? .distantPast) < r.finishedAt
    }

    /// Dock / menu-bar / sidebar attention mark: "!" while a failure — or a finished run that needs attention
    /// (failures or check differences) — hasn't been seen; "✓" for an unseen clean finish; nil once seen.
    var attentionBadge: String? {
        if hasUnseenFailures { return "!" }
        if hasUnseenCompletion { return (lastRun?.hasIssues ?? false) ? "!" : "✓" }
        return nil
    }

    /// The user looked at the queue (Transfers page in front, or the menu-bar panel for the summary).
    func markAttentionSeen(failures: Bool = true) {
        var changed = false
        if hasUnseenCompletion { summarySeenAt = Date(); changed = true }
        if failures && hasUnseenFailures { failuresSeenAt = Date(); changed = true }
        if changed { scheduleSave() }
    }

    func dismissRunSummary() {
        guard lastRun != nil else { return }
        lastRunDismissed = true
        markAttentionSeen()
        scheduleSave()
    }

    /// Ask Browse to open a cloud folder (RootSplitVC observes .cfRevealInBrowse, declared in FolderSizes.swift).
    func postRevealInBrowse(remote: String, path: String) {
        NotificationCenter.default.post(name: .cfRevealInBrowse, object: nil,
                                        userInfo: ["remote": remote, "path": path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))])
    }
    func postRevealInBrowse(fs: String) {
        guard let r = RemoteSpec.of(fs: fs) else { return }
        postRevealInBrowse(remote: r, path: Self.pathPart(of: fs))
    }

    /// Cheap signature of History for refreshes: any status / verification change of any record changes it.
    func historySignature() -> Int {
        var h = Hasher()
        h.combine(history.count)
        for j in history {
            h.combine(j.id); h.combine(j.status.rawValue); h.combine(j.verified); h.combine(j.verifyNote)
            h.combine(j.verifyState?.rawValue); h.combine(j.verifiedAt); h.combine(j.verifyMode)
        }
        h.combine(verifyingJobs.count)
        for id in verifyingJobs.sorted(by: { $0.uuidString < $1.uuidString }) { h.combine(isVerifyRunning(id)) }
        return h.finalize()
    }

    // MARK: Keep awake

    /// Why the Mac should stay awake right now (nil = it may sleep). Not held through a 24 h daily-cap wait.
    func keepAwakeReason() -> String? {
        guard keepAwakeEnabled else { return nil }
        let s = queueSnapshot()
        if s.running { return L("正在传输", "transferring") }
        // Checks read the whole card for minutes too (the jobs verify queue)
        if s.verifying || runtime.verifyRunning != nil { return L("正在核对上传结果", "checking uploads") }
        if s.retryAt != nil && !globalPaused && storageFullSince == nil { return L("等待自动重试", "waiting to retry") }
        if s.startable { return L("队列里还有任务", "tasks queued") }
        if s.background { return L("正在从网盘下载或移动文件", "downloading or moving files from Browse") }
        return nil
    }

    // MARK: Rolling-24 h daily cap (per remote, hourly buckets)

    static func hourIndex(_ d: Date) -> Int { Int(floor(d.timeIntervalSince1970 / 3600)) }

    /// Remote that a job writes into (uploads and cloud→cloud copies); downloads never count.
    func capWriteRemote(_ j: TransferJob) -> String? {
        switch j.direction {
        case .upload, .remote: return remoteName(of: j.destFs)
        case .download, .local: return nil
        }
    }

    func addCapUsage(remote r: String, bytes: Int64, at: Date = Date()) {
        guard bytes > 0 else { return }
        let h = Self.hourIndex(at)
        var buckets = capUsage[r] ?? [:]
        buckets[String(h), default: 0] += bytes
        if buckets.count > 30 {
            for k in buckets.keys where (Int(k) ?? 0) <= h - 48 { buckets.removeValue(forKey: k) }
        }
        capUsage[r] = buckets
    }

    /// Bytes written into this remote in the last 24 hours (rolling, hourly buckets). Includes bytes
    /// migrated from the old global per-day counter, which count toward every remote.
    func capUsed24h(_ r: String?, now: Date = Date()) -> Int64 {
        let h = Self.hourIndex(now)
        func sum(_ d: [String: Int64]?) -> Int64 {
            (d ?? [:]).reduce(Int64(0)) { acc, kv in
                guard let k = Int(kv.key), k > h - 24, k <= h else { return acc }
                return acc + kv.value
            }
        }
        return sum(r.flatMap { capUsage[$0] }) + sum(capUsage[Self.legacyCapKey])
    }
    func capRemaining(_ r: String?, now: Date = Date()) -> Int64 { max(0, Self.dailyCapBytes - capUsed24h(r, now: now)) }

    /// The Google remote the cap meter describes: the running upload's, else the default destination.
    var primaryCapRemote: String? {
        if let a = activeJob, let r = capWriteRemote(a), remote(named: r)?.isDrive ?? false { return r }
        // The cap is per account: a Shared drive default ("gdrive,team_drive=…") counts toward its base remote
        let d = defaultDestRemote.map(RemoteSpec.base)
        if let d, remote(named: d)?.isDrive ?? true { return d }
        return remotes.first(where: { $0.isDrive })?.name ?? d
    }

    /// Uploaded into the primary Google remote in the last 24 hours (the cap is rolling, not per calendar day).
    var todayUploaded: Int64 { capUsed24h(primaryCapRemote) }

    /// When the daily-cap pause for this job's destination ends (nil = not paused).
    func capResumeDate(for j: TransferJob, now: Date = Date()) -> Date? {
        guard let r = capWriteRemote(j) else { return nil }
        var t = capPausedUntil[r]
        if let g = capPausedUntil[Self.legacyCapKey], remote(named: r)?.isDrive ?? true { t = max(t ?? g, g) }
        guard let u = t, u > now else { return nil }
        return u
    }
    func capBlocks(_ j: TransferJob, now: Date = Date()) -> Bool { capResumeDate(for: j, now: now) != nil }

    /// Latest active daily-cap pause across remotes (for banners). Setting nil clears every pause.
    var dailyCapUntil: Date? {
        get { let now = Date(); return capPausedUntil.values.filter { $0 > now }.max() }
        set { if let v = newValue { capPausedUntil[Self.legacyCapKey] = v } else { capPausedUntil.removeAll() } }
    }
    /// Remotes currently paused at the daily cap.
    var cappedRemotes: [String] {
        let now = Date()
        return capPausedUntil.filter { $0.value > now }.map { $0.key == Self.legacyCapKey ? "Google Drive" : $0.key }.sorted()
    }

    /// Pause uploads into the job's destination remote. Downloads and local copies never pause anything
    /// remote-wide (a download over quota only makes that one task wait, via its own resumeAfter).
    func setCap(for j: TransferJob, until: Date) {
        guard let r = capWriteRemote(j) else { return }
        capPausedUntil[r] = until
    }
    func clearCap(for j: TransferJob) {
        if let r = capWriteRemote(j) { capPausedUntil.removeValue(forKey: r) }
        capPausedUntil.removeValue(forKey: Self.legacyCapKey)
    }
    func pruneCaps(now: Date = Date()) {
        let expired = capPausedUntil.filter { $0.value <= now }.map { $0.key }
        for k in expired { capPausedUntil.removeValue(forKey: k) }
    }

    // MARK: Persistence

    func livePersist() -> LivePersist {
        var p = LivePersist()
        p.capUsage = capUsage
        p.capUntil = capPausedUntil
        p.lastRun = lastRun
        p.lastRunDismissed = lastRunDismissed
        p.failuresSeenAt = failuresSeenAt
        p.summarySeenAt = summarySeenAt
        if let r = live.run {
            let now = Date()
            // Count the attempts still in flight, so a crash right after this save loses at most ~30 s.
            let inFlight = live.attemptStart.values.reduce(0.0) { $0 + now.timeIntervalSince($1) }
            p.openRun = .init(startedAt: r.startedAt, jobIDs: Array(r.jobIDs), bytes: r.bytes,
                              activeSeconds: r.activeSeconds + inFlight, peakSpeed: peakSpeed, lastActive: r.lastActive)
        }
        return p
    }

    func restoreLive(from st: PersistState, now: Date = Date()) {
        if let lv = st.live {
            capUsage = lv.capUsage
            capPausedUntil = lv.capUntil
            lastRun = lv.lastRun
            lastRunDismissed = lv.lastRunDismissed
            failuresSeenAt = lv.failuresSeenAt
            summarySeenAt = lv.summarySeenAt
            if let o = lv.openRun { restoreOpenRun(o) }
            return
        }
        // v1.3.2 and older: one global pause and one per-calendar-day counter for every Google remote.
        migrateLegacyCap(dailyCapUntil: st.dailyCapUntil, dailyUploads: st.dailyUploads, now: now)
    }

    /// Continue a run interrupted by a quit / crash: jobs re-queued at load restart and join it; if nothing is
    /// left to do, the first quiet ticks finish it and the summary covers everything since it began. A run idle
    /// for more than `staleRunAfter` is closed at its last activity without a notification.
    func restoreOpenRun(_ o: LivePersist.OpenRun) {
        var r = LiveTracker.Run(startedAt: o.startedAt)
        r.jobIDs = Set(o.jobIDs); r.bytes = o.bytes; r.activeSeconds = o.activeSeconds
        r.lastActive = o.lastActive; r.restored = true
        live.run = r
        live.quietSince = nil
        live.runSamples = 0
        peakSpeed = o.peakSpeed
    }

    func migrateLegacyCap(dailyCapUntil cap: Date?, dailyUploads: [String: Int64]?, now: Date = Date()) {
        if let cap, cap > now { capPausedUntil[Self.legacyCapKey] = cap }
        guard let d = dailyUploads else { return }
        var b: [String: Int64] = [:]
        // Today's bytes: assume recent (conservative). Yesterday's: just before midnight, so they expire tonight.
        if let t = d[Self.dayKey(now)], t > 0 { b[String(Self.hourIndex(now))] = t }
        let midnight = Calendar.current.startOfDay(for: now)
        if let y = d[Self.dayKey(midnight.addingTimeInterval(-3600))], y > 0 {
            b[String(Self.hourIndex(midnight) - 1), default: 0] += y
        }
        if !b.isEmpty { capUsage[Self.legacyCapKey] = b }
    }

    // MARK: Forecast ("All done ≈ 04:20")

    /// Typical speed for the forecast: median of the recent non-zero samples, else of recent finished uploads.
    func forecastSpeed() -> Double? {
        func median(_ a: [Double]) -> Double { let s = a.sorted(); return s[s.count / 2] }
        let recent = speedHistory.suffix(180).filter { $0 > 0 }
        if recent.count >= 5 { return median(Array(recent)) }
        let past = history.lazy.filter { $0.status == .completed && ($0.activeSeconds ?? 0) > 20 }.compactMap { $0.averageSpeed }.prefix(10)
        return past.isEmpty ? nil : median(Array(past))
    }

    /// Bytes still to move for a job (nil = unknown). Sizes come from rclone once it has counted,
    /// else from cheap metadata: the card's used space, or the sizes of the listed files.
    func estimatedRemaining(_ j: TransferJob) -> Int64? {
        if j.hasSizeInfo { return max(0, j.totalBytes - j.bytes) }
        let key = Self.sizeKey(j)
        if let c = live.sizeCache[j.id], c.key == key { return c.bytes }
        let est = estimateSourceSize(j)
        live.sizeCache[j.id] = (key, est)
        return est
    }

    /// What a cached size estimate depends on (re-estimated when the job's source changes).
    static func sizeKey(_ j: TransferJob) -> String {
        "\(j.sourceFs)|\(j.includeFiles?.count ?? -1)|\(j.isSingleFile.map { "\($0)" } ?? "?")"
    }

    private func estimateSourceSize(_ j: TransferJob) -> Int64? {
        guard j.sourceIsLocal else { return nil }
        let fm = FileManager.default
        func size(_ p: String) -> Int64? { ((try? fm.attributesOfItem(atPath: p))?[.size] as? NSNumber)?.int64Value }
        if let names = j.includeFiles {
            var total: Int64 = 0
            for n in names { total += size((j.sourceFs as NSString).appendingPathComponent(n)) ?? 0 }
            return total
        }
        if (j.sourceFs as NSString).deletingLastPathComponent == "/Volumes" {
            // Test runs never look at real volumes (only CFTEST_ disk images they created).
            if isTestDataDir && !j.sourceFs.hasPrefix("/Volumes/CFTEST_") { return nil }
            var used: Int64? = nil
            if let v = externalVolumes.first(where: { $0.url.standardizedFileURL.path == j.sourceFs }) { used = v.used }
            else if let rv = try? URL(fileURLWithPath: j.sourceFs).resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]),
                    let t = rv.volumeTotalCapacity, let a = rv.volumeAvailableCapacity { used = Int64(max(0, t - a)) }
            guard let used else { return nil }
            // Same card into the same cloud folder again (incremental): what's already there is skipped.
            let prior = history.lazy.filter { $0.id != j.id && $0.status == .completed && $0.destFs == j.destFs
                && ($0.volumeUUID == nil || $0.volumeUUID == j.volumeUUID) }.map { $0.doneBytes }.max() ?? 0
            return max(0, used - prior)
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: j.sourceFs, isDirectory: &isDir) else { return nil }
        return isDir.boolValue ? nil : size(j.sourceFs)
    }

    /// Forecast for the whole queue (nil when paused, nothing pending, or no speed to go on).
    func queueForecast(now: Date = Date()) -> QueueForecast? {
        guard !globalPaused else { return nil }
        var items: [ForecastItem] = []
        var paused = 0
        let ordered = jobs.filter { $0.status == .running } + jobs.filter { $0.status != .running }
        for j in ordered {
            let cap = capWriteRemote(j).flatMap { remote(named: $0)?.isDrive == true ? $0 : nil }
            switch j.status {
            case .running, .queued:
                items.append(ForecastItem(id: j.id, bytes: estimatedRemaining(j), capRemote: cap, notBefore: nil))
            case .waitingRetry, .waitingDailyCap:
                items.append(ForecastItem(id: j.id, bytes: estimatedRemaining(j), capRemote: cap, notBefore: j.resumeAfter))
            case .paused:
                paused += 1
            case .waitingForCard:
                break   // can't start until its card is back: not forecast
            case .completed, .failed, .canceled:
                break
            }
        }
        guard !items.isEmpty, items.contains(where: { $0.bytes != nil }), let speed = forecastSpeed(), speed > 0 else { return nil }
        var buckets: [String: [Int: Int64]] = [:], until: [String: Date] = [:]
        for r in Set(items.compactMap { $0.capRemote }) {
            var b: [Int: Int64] = [:]
            for src in [capUsage[r], capUsage[Self.legacyCapKey]] {
                for (k, v) in src ?? [:] { if let h = Int(k) { b[h, default: 0] += v } }
            }
            buckets[r] = b
            if let u = capPausedUntil[r] ?? capPausedUntil[Self.legacyCapKey], u > now { until[r] = u }
        }
        var f = Self.simulateQueue(items, speed: speed, now: now, capBuckets: buckets, capUntil: until)
        f.pausedExcluded = paused
        return f
    }

    /// Plays the queue forward at `speed`. Bytes already written age out of each remote's rolling-24 h window
    /// as simulated time passes; when the budget still runs out the queue pauses 24 h (what the app does when
    /// Google refuses), then continues with a fresh budget.
    static func simulateQueue(_ items: [ForecastItem], speed: Double, now: Date, capBuckets: [String: [Int: Int64]],
                              capUntil: [String: Date], cap: Int64 = dailyCapBytes) -> QueueForecast {
        var t = now
        var buckets = capBuckets
        var starts: [UUID: Date] = [:]
        var partial = false, pauses = 0
        func used(_ r: String) -> Int64 {
            let h = hourIndex(t)
            return (buckets[r] ?? [:]).reduce(Int64(0)) { $1.key > h - 24 && $1.key <= h ? $0 + $1.value : $0 }
        }
        for it in items {
            if let nb = it.notBefore, nb > t { t = nb }
            if let r = it.capRemote, let u = capUntil[r], u > t { t = u; buckets[r] = [:] }
            starts[it.id] = t
            guard var left = it.bytes else { partial = true; continue }
            if let r = it.capRemote {
                var steps = 0
                while left > 0 && pauses < 400 && steps < 50_000 {
                    steps += 1
                    let budget = cap - used(r)
                    if budget <= 0 { t = t.addingTimeInterval(24 * 3600); buckets[r] = [:]; pauses += 1; continue }
                    // Never past the next hour boundary, so bytes leaving the window are noticed.
                    let toBoundary = Double(hourIndex(t) + 1) * 3600 - t.timeIntervalSince1970
                    let chunk = max(1, min(left, budget, Int64(speed * toBoundary)))
                    buckets[r, default: [:]][hourIndex(t), default: 0] += chunk
                    t = t.addingTimeInterval(Double(chunk) / speed)
                    left -= chunk
                }
            } else {
                t = t.addingTimeInterval(Double(left) / speed)
            }
        }
        return QueueForecast(finishAt: t, starts: starts, partial: partial, capPauses: pauses)
    }
    /// Convenience for tests: bytes already used count as written in the current hour (the conservative case).
    static func simulateQueue(_ items: [ForecastItem], speed: Double, now: Date, capUsed: [String: Int64],
                              capUntil: [String: Date], cap: Int64 = dailyCapBytes) -> QueueForecast {
        let h = hourIndex(now)
        return simulateQueue(items, speed: speed, now: now, capBuckets: capUsed.mapValues { [h: $0] }, capUntil: capUntil, cap: cap)
    }

    /// "All done ≈ 04:20" / "all done ≈ 04:20 or later (excl. 1 paused)". `sentence` capitalises the English
    /// when the phrase starts a line; after " · " it stays lowercase. Narrow places leave out the paused note
    /// (`pausedNote: false`) and put it in a tooltip (`forecastPausedNote`).
    static func forecastPhrase(_ f: QueueForecast, now: Date = Date(), sentence: Bool = false, pausedNote: Bool = true) -> String {
        let when = Format.clockDay(f.finishAt, now: now)
        // Whole sentences per variant, so translators never see an English word inserted into a placeholder
        var t: String
        switch (f.partial, sentence) {
        case (true, true): t = L("全部完成 ≈ \(when) 以后", "All done ≈ \(when) or later")
        case (true, false): t = L("全部完成 ≈ \(when) 以后", "all done ≈ \(when) or later")
        case (false, true): t = L("全部完成 ≈ \(when)", "All done ≈ \(when)")
        case (false, false): t = L("全部完成 ≈ \(when)", "all done ≈ \(when)")
        }
        if pausedNote && f.pausedExcluded > 0 {
            t += L("（不含 \(f.pausedExcluded) 个已暂停的任务）", " (excl. \(f.pausedExcluded) paused)")
        }
        return t
    }
    static func forecastPausedNote(_ f: QueueForecast) -> String? {
        f.pausedExcluded > 0 ? L("不含 \(f.pausedExcluded) 个已暂停的任务。", "Leaves out \(f.pausedExcluded) paused task(s).") : nil
    }
}

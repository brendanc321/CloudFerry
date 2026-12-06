import AppKit
import Combine

// Organize (v1.5): scanning, the per-scope cache and every action that changes the cloud.
//
//   · Scan: the scope's top level first, then each top-level folder as one recursive listing (rc operations/list,
//     recurse + MD5 + ListR, started with _async so Cancel can job/stop it). Progress = items listed (live, from
//     the job's stats group) + bytes of the folders already done. Google Drive shortcuts are skipped (they would
//     look like duplicates). CloudFerry's own "_CloudFerry-trash" folder is never part of a scan.
//   · Results are kept per scope (memory + <supportDir>/organize/*.json) with the time of the scan; a folder
//     inside a scanned scope reuses that scan. Every action updates the cached scans, so the cards update at once.
//   · Nothing is ever hard-deleted: Google Drive items go to the Drive Trash ("<remote>,use_trash=true:" so a
//     config with use_trash = false can't turn it off); clouds without a trash (local / alias, used by tests) get
//     "_CloudFerry-trash/<timestamp>/<original path>" instead. Only "Empty Trash" is permanent, and says so.
//   · Every change is logged (events.log) and announced with .cfCloudChanged so Browse drops exactly the stale
//     listings and folder sizes.

extension Notification.Name {
    /// Something in a cloud changed outside Browse. userInfo: "spec" (remote), "dirs" ([String]: folders that gained
    /// or lost items), "subtrees" ([String]: items that were moved, renamed or trashed).
    static let cfCloudChanged = Notification.Name("cfCloudChanged")
}

@MainActor
final class OrganizerStore {
    static let shared = OrganizerStore()
    /// Fires on every state change (scan progress, new results, action progress)
    let changed = PassthroughSubject<Void, Never>()
    weak var engine: QueueEngine? {
        didSet {
            guard engine !== oldValue, let engine else { return }
            // Transfers that finish into a scanned folder make that scan stale
            engineSub = engine.uiChange.sink { [weak self] in self?.checkFinishedJobs() }
            checkFinishedJobs()
        }
    }
    private var engineSub: AnyCancellable?

    // MARK: Scope (remembered)

    var remote: String? {
        get { Prefs.string(forKey: "cf.organize.remote") }
        set { Prefs.set(newValue, forKey: "cf.organize.remote"); refreshCurrent() }
    }
    var scope: String {
        get { Prefs.string(forKey: "cf.organize.scope") ?? "" }
        set { Prefs.set(newValue, forKey: "cf.organize.scope"); refreshCurrent() }
    }
    /// Set by "Organize This Folder…" in Browse: the page scans on arrival when that scope has no results yet
    var autoScan = false

    func setScope(remote r: String, path: String) {
        Prefs.set(r, forKey: "cf.organize.remote")
        Prefs.set(path.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")), forKey: "cf.organize.scope")
        refreshCurrent()
    }

    /// Clouds Organize works on: Google Drive; in test runs also local / alias remotes
    func eligibleRemotes(_ engine: QueueEngine) -> [Remote] {
        engine.remotes.filter { $0.isDrive || (isTestDataDir && ($0.type == "alias" || $0.type == "local")) }
    }
    func isDrive(_ remote: String) -> Bool { engine?.remote(named: remote)?.isDrive ?? true }

    // MARK: Scan state

    struct ScanProgress {
        var listed = 0
        var bytes: Int64 = 0
        var foldersDone = 0
        var foldersTotal = 0
        var current = ""
        let startedAt = Date()
        var fraction: Double { foldersTotal == 0 ? 0 : Double(foldersDone) / Double(foldersTotal) }
    }
    private(set) var scanning: ScanProgress?
    private(set) var scanError: String?
    private var scanTask: Task<Void, Never>?
    private var runningJobs: [Int: Int] = [:]       // rc job id → items listed so far
    private var scanDoneListed = 0                    // items of the listings already finished
    private var scanTruncated = false
    private func updateListed() {
        guard scanning != nil else { return }
        let n = scanDoneListed + runningJobs.values.reduce(0, +)
        scanning?.listed = n
        changed.send()
        if n > Self.maxItems, !scanTruncated {
            // Too big to hold (even one folder can be): stop here, keep what's done, mark the results incomplete
            scanTruncated = true
            scanCancelled = true
            cancelScanJobsOnly()
        }
    }
    private var scanCancelled = false
    /// Biggest scan kept in memory (the self-test lowers it to check the "incomplete" path)
    static var maxItems = 600_000

    private var scans: [String: OrgScan] = [:]
    private static func key(_ remote: String, _ scope: String) -> String { remote + "\u{1}" + scope }

    /// The scan the page shows (exact, or the part of a bigger scan of the same cloud)
    private(set) var current: OrgScan?
    private(set) var analysis: Analysis?
    private var analysisToken = 0
    /// Bumped whenever `analysis` is replaced (the page rebuilds its overview only then)
    private(set) var resultsVersion = 0
    /// Bumped whenever a cached scan changes (new scan, an action applied to it)
    private var generation = 0
    private var shownKey = ""

    struct Analysis {
        var dups: [DupGroup] = []
        var large: [OrgItem] = []
        var junk: [OrgItem] = []
        var junkBytes: Int64 = 0
        var empty: [OrgItem] = []          // deepest first
        var emptyTop = 0
        var kinds: [OrgAnalysis.KindTotal] = []
        var topFolders: [OrgAnalysis.FolderTotal] = []
        var totalBytes: Int64 = 0
        var fileCount = 0
        var folderCount = 0
        var looseMedia = 0                 // photos / videos directly in the scope folder (Sort by date)
        var dupTrashCount: Int { dups.filter(\.included).reduce(0) { $0 + $1.files.count - 1 } }
        var dupReclaim: Int64 { dups.filter(\.included).reduce(Int64(0)) { $0 + $1.reclaim } }
        var allDupReclaim: Int64 { dups.reduce(Int64(0)) { $0 + $1.reclaim } }
    }

    var keepRule: KeepRule = KeepRule(rawValue: Prefs.integer(forKey: "cf.organize.keepRule")) ?? .oldest {
        didSet {
            Prefs.set(keepRule.rawValue, forKey: "cf.organize.keepRule")
            guard var a = analysis else { return }
            for i in a.dups.indices { a.dups[i].keep = OrgAnalysis.keepIndex(a.dups[i].files, keepRule) }
            analysis = a; changed.send()
        }
    }
    /// Groups are named by their first file's path (not their index: the analysis can be replaced, with fewer
    /// groups, between a click and the sheet catching up)
    func setDupKeep(groupKey: String, filePath: String) {
        guard var a = analysis, let g = a.dups.firstIndex(where: { $0.files.first?.path == groupKey }),
              let f = a.dups[g].files.firstIndex(where: { $0.path == filePath }) else { return }
        a.dups[g].keep = f; analysis = a; changed.send()
    }
    func setDupIncluded(groupKey: String, _ on: Bool) {
        guard var a = analysis, let g = a.dups.firstIndex(where: { $0.files.first?.path == groupKey }) else { return }
        a.dups[g].included = on; analysis = a; changed.send()
    }
    func setAllDupsIncluded(_ on: Bool) {
        guard var a = analysis else { return }
        for i in a.dups.indices { a.dups[i].included = on }
        analysis = a; changed.send()
    }

    /// Re-pick the scan for the current remote + scope (memory, then disk) and analyse it
    func refreshCurrent() {
        guard let r = remote else { shownKey = ""; current = nil; analysis = nil; resultsVersion += 1; changed.send(); return }
        let s = scope
        // Nothing changed since it was shown (e.g. just coming back to the page): keep the analysis and the
        // user's per-group choices
        let k = "\(r)\u{1}\(s)\u{1}\(generation)"
        if k == shownKey, current != nil { changed.send(); return }
        if let src = sourceScan(r, s), let sub = src.subset(s) { shownKey = k; show(sub); return }
        shownKey = ""
        current = nil; analysis = nil; resultsVersion += 1; changed.send()
        // Saved from an earlier session?
        let url = Self.cacheURL(r, s)
        Task { [weak self] in
            let read = await Task.detached { () -> OrgScan? in
                guard let d = try? Data(contentsOf: url) else { return nil }
                return try? JSONDecoder().decode(OrgScan.self, from: d)
            }.value
            guard let self, var loaded = read, loaded.remote == self.remote, loaded.scope == self.scope, self.current == nil else { return }
            // Changed since (in an earlier session, or before this scan was loaded)?
            if !loaded.isStale, self.changedSince(loaded, at: loaded.scannedAt) { loaded.stale = true; self.save(loaded) }
            self.scans[Self.key(r, s)] = loaded
            self.generation += 1
            self.shownKey = "\(r)\u{1}\(s)\u{1}\(self.generation)"
            self.show(loaded)
        }
    }

    private func show(_ scan: OrgScan) {
        current = scan
        analysisToken += 1
        let token = analysisToken
        let rule = keepRule
        changed.send()
        Task { [weak self] in
            let a = await Task.detached { Self.analyse(scan, rule: rule) }.value
            guard let self, token == self.analysisToken else { return }
            self.analysis = a
            self.resultsVersion += 1
            self.changed.send()
        }
    }

    /// The cached scan the results for r / s come from: the exact one, or the newest bigger scan that holds s
    private func sourceScan(_ r: String, _ s: String) -> OrgScan? {
        if let exact = scans[Self.key(r, s)] { return exact }
        return scans.values.filter { $0.remote == r && OrgPath.isAncestorOrSelf($0.scope, of: s) }
            .sorted(by: { $0.scannedAt > $1.scannedAt }).first
    }

    // MARK: Staleness (the cloud changed in a way the scan doesn't know about)

    /// Mark stale every scan of `r` made before `at` that a change touches. `dirs`: folders that gained / lost
    /// items (a scope is touched when the folder is inside it). `subtrees`: items moved, deleted or written into
    /// (touched when they overlap the scope either way).
    private func markStale(remote r: String, dirs: [String] = [], subtrees: [String], before at: Date = Date()) {
        func hit(_ scope: String) -> Bool {
            dirs.contains { OrgPath.isAncestorOrSelf(scope, of: $0) }
                || subtrees.contains { OrgPath.isAncestorOrSelf(scope, of: $0) || OrgPath.isAncestorOrSelf($0, of: scope) }
        }
        var any = false
        for (k, var scan) in scans where scan.remote == r && !scan.isStale && scan.scannedAt < at && hit(scan.scope) {
            scan.stale = true
            scans[k] = scan
            save(scan)
            any = true
        }
        guard any else { return }
        // The page's results take the flag in place (no new analysis: the user's choices stay visible)
        let wasShown = "\(remote ?? "")\u{1}\(scope)\u{1}\(generation)"
        generation += 1
        if let c = current, c.remote == r, !c.isStale, sourceScan(r, c.scope)?.isStale == true {
            current?.stale = true
            if shownKey == wasShown { shownKey = "\(remote ?? "")\u{1}\(scope)\u{1}\(generation)" }
            engine?.addLog(.info, L("整理网盘：网盘在扫描后有变化，请重新扫描再整理 ", "Organize: the drive changed since the scan; rescan before tidying up ")
                           + "\(r):\(c.scope.isEmpty ? "/" : c.scope)")
        }
        changed.send()
    }

    /// Browse changed something itself (delete, move, rename, new folder…): scans that cover it are stale.
    /// Remembered per cloud too, for scans saved on disk that aren't loaded yet.
    func noteBrowseChange(spec: String, dirs: [String], subtrees: [String]) {
        guard !spec.contains(",") else { return }   // Shared with me / links: not the drive Organize scans
        Prefs.set(Date().timeIntervalSince1970, forKey: Self.changedAtKey(spec))
        markStale(remote: spec, dirs: dirs, subtrees: subtrees)
    }
    private static func changedAtKey(_ r: String) -> String { "cf.organize.changedAt." + r }

    /// Uploads / cloud-to-cloud copies into this cloud that finished after `at` and write inside or above the scope
    private func jobsTouched(_ scan: OrgScan, after at: Date) -> Bool {
        guard let engine else { return false }
        return (engine.jobs + engine.history).contains { j in
            guard j.direction == .upload || j.direction == .remote, j.status.isFinal, let done = j.finishedAt, done > at,
                  let (spec, p) = BrowseFormat.splitFs(j.destFs), spec == scan.remote else { return false }
            return OrgPath.isAncestorOrSelf(scan.scope, of: p) || OrgPath.isAncestorOrSelf(p, of: scan.scope)
        }
    }

    /// Whether `scan` (listed at `at`) missed a change: a finished transfer into it, or a change in Browse
    private func changedSince(_ scan: OrgScan, at: Date) -> Bool {
        let browse = Prefs.double(forKey: Self.changedAtKey(scan.remote))
        return (browse > 0 && Date(timeIntervalSince1970: browse) > at) || jobsTouched(scan, after: at)
    }

    /// Transfers that finished since the last look: the scans they write into are stale
    private var jobWatermark = Date.distantPast
    private func checkFinishedJobs() {
        guard let engine, !scans.isEmpty else { return }
        var newest = jobWatermark
        for j in engine.jobs + engine.history where (j.direction == .upload || j.direction == .remote) && j.status.isFinal {
            guard let done = j.finishedAt, done > jobWatermark, let (spec, p) = BrowseFormat.splitFs(j.destFs) else { continue }
            newest = max(newest, done)
            markStale(remote: spec, subtrees: [p], before: done)
        }
        jobWatermark = newest
    }

    // MARK: Transfers in the queue

    /// Paths a transfer that hasn't finished yet writes into or reads from, in this cloud
    func busyPaths(_ r: String) -> [String] {
        guard let engine else { return [] }
        var out: [String] = []
        for j in engine.jobs where !j.status.isFinal {
            for fs in [j.destFs, j.sourceFs] { if let (spec, p) = BrowseFormat.splitFs(fs), spec == r { out.append(p) } }
        }
        return out
    }
    /// An item a queued or running transfer uses: equal to, inside, or above one of its folders
    func isBusy(_ path: String, remote r: String) -> Bool {
        busyPaths(r).contains { OrgPath.isAncestorOrSelf(path, of: $0) || OrgPath.isAncestorOrSelf($0, of: path) }
    }

    nonisolated static func analyse(_ scan: OrgScan, rule: KeepRule) -> Analysis {
        var a = Analysis()
        let items = scan.items
        a.dups = OrgAnalysis.duplicates(items, rule: rule)
        a.large = OrgAnalysis.largest(items, limit: 100)
        a.junk = OrgAnalysis.junk(items)
        a.junkBytes = OrgAnalysis.junkBytes(a.junk, all: items)
        // A cut-short scan can't prove a folder is empty
        a.empty = scan.truncated ? [] : OrgAnalysis.emptyFolders(items, scope: scan.scope)
        a.emptyTop = OrgAnalysis.topmostEmpty(a.empty).count
        a.kinds = OrgAnalysis.kinds(items)
        a.topFolders = OrgAnalysis.topFolders(items, scope: scan.scope)
        for it in items {
            if it.isDir { a.folderCount += 1 } else {
                a.fileCount += 1; a.totalBytes += max(0, it.size)
                if it.parent == scan.scope, it.kind == .photo || it.kind == .video { a.looseMedia += 1 }
            }
        }
        return a
    }

    // MARK: Scanning

    func startScan() {
        guard scanning == nil, let engine, let client = engine.client, let r = remote else { return }
        let s = scope
        let drive = isDrive(r)
        let fs = (drive ? r + ",skip_shortcuts=true" : r) + ":"
        scanning = ScanProgress()
        scanError = nil
        scanCancelled = false
        runningJobs = [:]
        scanDoneListed = 0
        scanTruncated = false
        engine.addLog(.info, L("整理网盘：开始扫描 ", "Organize: scanning ") + "\(r):\(s.isEmpty ? "/" : s)")
        changed.send()
        scanTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.runScan(client: client, fs: fs, remote: r, scope: s, drive: drive)
            self.finishScan(outcome, remote: r, scope: s, drive: drive)
        }
    }

    func cancelScan() {
        guard scanning != nil else { return }
        scanCancelled = true
        if let client = engine?.client {
            for id in runningJobs.keys { Task { _ = try? await client.call("job/stop", ["jobid": id], timeout: 10) } }
        }
        changed.send()
    }

    private enum ScanOutcome { case done([OrgItem], truncated: Bool, failedFolders: [String]), failed(String), cancelled }

    private func runScan(client: RCClient, fs: String, remote r: String, scope s: String, drive: Bool) async -> ScanOutcome {
        let opt: [String: Any] = ["showHash": true, "hashTypes": ["md5"]]
        // 1) The scope's own level
        let top: [OrgItem]
        switch await runJob(client, "operations/list", ["fs": fs, "remote": s, "opt": opt]) {
        case .success(let out): top = await Self.parseOffMain(out)
        case .failure(.cancelled): return .cancelled
        case .failure(.error(let e)): return .failed(e)
        }
        var items = top.filter { !OrgPath.isInLocalTrash($0.path) }
        let dirs = items.filter(\.isDir)
        scanning?.foldersTotal = dirs.count + 1
        scanning?.foldersDone = 1
        scanning?.bytes = items.filter { !$0.isDir }.reduce(Int64(0)) { $0 + max(0, $1.size) }
        scanDoneListed = items.count
        updateListed()
        // 2) Each top-level folder recursively, two at a time
        var failed: [String] = []
        var queue = dirs.map(\.path)[...]
        await withTaskGroup(of: (String, Result<[OrgItem], JobStop>).self) { group in
            func launch() {
                guard let p = queue.popFirst() else { return }
                group.addTask { @MainActor [weak self] in
                    guard let self else { return (p, .failure(.cancelled)) }
                    self.scanning?.current = (p as NSString).lastPathComponent
                    // fewer parallel listers while a transfer runs (they share Drive's request budget)
                    let checkers = self.engine?.activeJob != nil ? 2 : 4
                    let body: [String: Any] = ["fs": fs, "remote": p, "opt": opt.merging(["recurse": true]) { $1 },
                                               "_config": ["UseListR": true, "Checkers": checkers]]
                    switch await self.runJob(client, "operations/list", body) {
                    case .success(let out): return (p, .success(await Self.parseOffMain(out)))
                    case .failure(let e): return (p, .failure(e))
                    }
                }
            }
            launch(); launch()
            for await (p, res) in group {
                switch res {
                case .success(let list):
                    items += list
                    scanDoneListed += list.count
                    scanning?.bytes += list.filter { !$0.isDir }.reduce(Int64(0)) { $0 + max(0, $1.size) }
                case .failure(.cancelled): break
                case .failure(.error(let e)):
                    failed.append(p)
                    engine?.addLog(.warn, L("整理网盘：读取失败 ", "Organize: couldn't list ") + "\(r):\(p) — \(e)")
                }
                scanning?.foldersDone += 1
                updateListed()
                if !scanCancelled { launch() }
            }
        }
        if scanCancelled && !scanTruncated { return .cancelled }
        return .done(items, truncated: scanTruncated, failedFolders: failed)
    }

    private func cancelScanJobsOnly() {
        guard let client = engine?.client else { return }
        for id in runningJobs.keys { Task { _ = try? await client.call("job/stop", ["jobid": id], timeout: 10) } }
    }

    private func finishScan(_ outcome: ScanOutcome, remote r: String, scope s: String, drive: Bool) {
        let startedAt = scanning?.startedAt ?? Date()
        let elapsed = Date().timeIntervalSince(startedAt)
        scanning = nil
        scanTask = nil
        runningJobs = [:]
        switch outcome {
        case .cancelled:
            engine?.addLog(.info, L("整理网盘：已取消扫描", "Organize: scan canceled"))
        case .failed(let e):
            scanError = e
            engine?.addLog(.error, L("整理网盘：扫描失败 ", "Organize: scan failed ") + "\(r):\(s) — \(e)")
        case .done(let items, let truncated, let failed):
            var scan = OrgScan(remote: r, scope: s, scannedAt: Date(), items: items, truncated: truncated, isDrive: drive)
            scan.items.sort { $0.path < $1.path }
            // Something landed in (or Browse changed) this scope while it was being listed: the lists may miss it
            if changedSince(scan, at: startedAt) { scan.stale = true }
            if !failed.isEmpty { scanError = L("有 \(failed.count) 个文件夹读不出来，结果里没有它们", "\(failed.count) folder(s) couldn't be read and are missing from the results") }
            if truncated { scanError = L("项目太多（超过 \(Self.maxItems / 1000)k），只扫描了一部分。请选一个文件夹再扫描。", "Too many items (over \(Self.maxItems / 1000)k): only part was scanned. Pick a folder and scan again.") }
            // A new scan replaces older scans inside it
            for (k, v) in scans where v.remote == r && OrgPath.isAncestorOrSelf(s, of: v.scope) { scans[k] = nil }
            scans[Self.key(r, s)] = scan
            generation += 1
            save(scan)
            engine?.addLog(.info, L("整理网盘：扫描完成 ", "Organize: scan finished ") + "\(r):\(s.isEmpty ? "/" : s) — "
                           + L("\(items.count) 项，用时 ", "\(items.count) items in ") + Format.duration(elapsed))
            if r == remote && s == scope { shownKey = "\(r)\u{1}\(s)\u{1}\(generation)"; show(scan) }
        }
        changed.send()
    }

    private enum JobStop: Error { case cancelled, error(String) }

    /// Start an rc call with _async and wait for it, reporting "listed" from the job's stats group
    private func runJob(_ client: RCClient, _ method: String, _ body: [String: Any]) async -> Result<[String: Any], JobStop> {
        var b = body; b["_async"] = true
        do {
            let r = try await client.call(method, b, timeout: 60)
            guard let id = (r["jobid"] as? NSNumber)?.intValue else { throw RcloneError.badResponse }
            runningJobs[id] = 0
            defer { runningJobs[id] = nil }
            if scanCancelled { _ = try? await client.call("job/stop", ["jobid": id], timeout: 10); return .failure(.cancelled) }
            var wait: UInt64 = 120_000_000
            let deadline = Date().addingTimeInterval(6 * 3600)
            while true {
                try? await Task.sleep(nanoseconds: wait)
                wait = min(wait * 2, 600_000_000)
                if Date() > deadline { _ = try? await client.call("job/stop", ["jobid": id], timeout: 10); return .failure(.error("timeout")) }
                if let st = try? await client.call("core/stats", ["group": "job/\(id)"], timeout: 10),
                   let n = (st["listed"] as? NSNumber)?.intValue, n != runningJobs[id] {
                    runningJobs[id] = n
                    updateListed()
                }
                let s = try await client.call("job/status", ["jobid": id], timeout: 300)
                guard (s["finished"] as? Bool) == true else { continue }
                if scanCancelled { return .failure(.cancelled) }
                guard (s["success"] as? Bool) == true, let out = s["output"] as? [String: Any] else {
                    return .failure(.error((s["error"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "?"))
                }
                return .success(out)
            }
        } catch {
            return .failure(scanCancelled ? .cancelled : .error(error.localizedDescription))
        }
    }

    nonisolated static func parseOffMain(_ out: [String: Any]) async -> [OrgItem] {
        let list = (out["list"] as? [[String: Any]]) ?? []
        return await Task.detached { parse(list) }.value
    }

    nonisolated static func parse(_ list: [[String: Any]]) -> [OrgItem] {
        list.compactMap { e in
            guard let p = e["Path"] as? String, !p.isEmpty else { return nil }
            let isDir = e["IsDir"] as? Bool ?? false
            let hashes = e["Hashes"] as? [String: Any]
            return OrgItem(path: p, size: isDir ? 0 : ((e["Size"] as? NSNumber)?.int64Value ?? -1), isDir: isDir,
                           modTime: OrgTime.parse(e["ModTime"] as? String), md5: (hashes?["md5"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                           mime: e["MimeType"] as? String, id: (e["ID"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    // MARK: Disk cache

    private static var cacheDir: URL {
        let d = AppPaths.supportDir.appendingPathComponent("organize", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private static func cacheURL(_ remote: String, _ scope: String) -> URL {
        var h: UInt64 = 0xcbf29ce484222325
        for b in key(remote, scope).utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return cacheDir.appendingPathComponent(String(h, radix: 36) + ".json")
    }
    private func save(_ scan: OrgScan) {
        let url = Self.cacheURL(scan.remote, scan.scope)
        guard scan.items.count <= 300_000 else { try? FileManager.default.removeItem(at: url); return }
        Task.detached(priority: .utility) {
            if let d = try? JSONEncoder().encode(scan) { try? d.write(to: url, options: .atomic) }
        }
    }

    /// Apply a finished change to every cached scan of the cloud: trashed paths (and what's inside) disappear,
    /// moved / renamed items take their new path
    private func applyChange(remote r: String, removed: [String], moved: [(from: String, to: String)]) {
        guard !removed.isEmpty || !moved.isEmpty else { return }
        let gone = Set(removed)
        let moveMap = Dictionary(moved.map { ($0.from, $0.to) }, uniquingKeysWith: { a, _ in a })
        for (k, var scan) in scans where scan.remote == r {
            scan.items.removeAll { it in
                if gone.contains(it.path) { return true }
                var p = it.parent
                while !p.isEmpty { if gone.contains(p) { return true }; p = (p as NSString).deletingLastPathComponent }
                return false
            }
            if !moveMap.isEmpty {
                var newDirs = Set<String>()
                // folders that moved take everything inside along (batch rename of folders)
                let dirSet = Set(scan.items.filter(\.isDir).map(\.path))
                let dirMoves = moved.filter { dirSet.contains($0.from) }
                for i in scan.items.indices {
                    let old = scan.items[i].path
                    if !dirMoves.isEmpty, let dm = dirMoves.first(where: { old.hasPrefix($0.from + "/") }) {
                        scan.items[i].path = dm.to + old.dropFirst(dm.from.count)
                        continue
                    }
                    guard let to = moveMap[old] else { continue }
                    scan.items[i].path = to
                    var p = (to as NSString).deletingLastPathComponent
                    while OrgPath.depth(p) > OrgPath.depth(scan.scope), !p.isEmpty { newDirs.insert(p); p = (p as NSString).deletingLastPathComponent }
                }
                let have = Set(scan.items.filter(\.isDir).map(\.path))
                for d in newDirs.subtracting(have) where OrgPath.isAncestorOrSelf(scan.scope, of: d) {
                    scan.items.append(OrgItem(path: d, size: 0, isDir: true, modTime: Date(), md5: nil, mime: "inode/directory", id: nil))
                }
                scan.items.sort { $0.path < $1.path }
            }
            scans[k] = scan
            save(scan)
        }
        generation += 1
        refreshCurrent()
    }

    /// Tell Browse (and the folder-size cache) what changed
    private func announce(remote r: String, dirs: Set<String>, subtrees: [String]) {
        let d = Array(dirs)
        FolderSizeStore.shared.invalidate(spec: r, dirs: d, subtrees: subtrees)
        NotificationCenter.default.post(name: .cfCloudChanged, object: nil, userInfo: ["spec": r, "dirs": d, "subtrees": subtrees])
    }

    // MARK: Actions

    struct ActionProgress {
        var title: String
        var done = 0
        var total: Int
        var failed = 0
        var stopping = false
    }
    struct ActionResult {
        var done = 0
        var failed: [String] = []
        var stopped = false
        var bytes: Int64 = 0
        /// Left alone: no longer as the scan saw it (Duplicates / Large files check again right before)
        var changed: [String] = []
        /// Left alone: a queued or running transfer uses it
        var busy: [String] = []
        /// Not tried because Stop was pressed
        var notTried: [String] = []
    }

    /// What trash() double-checks on the cloud right before each item goes
    enum TrashCheck {
        case none
        /// Each item must still be there exactly as scanned (same size and checksum, or size and time without one)
        case unchanged
        /// Same, and the copy that stays (by the path of each item that goes) must still be there unchanged
        case duplicates(kept: [String: OrgItem])
    }
    private(set) var action: ActionProgress?
    private var stopRequested = false
    var busy: Bool { action != nil }
    func stopAction() { guard action != nil else { return }; stopRequested = true; action?.stopping = true; changed.send() }

    /// A trash folder name no earlier action used (two actions in the same second must not share one: a second
    /// ".DS_Store" at the same path would replace the first in the trash)
    private var lastStamp = ""
    private var stampCount = 0
    private func nextStamp() -> String {
        let base = Self.stampFmt.string(from: Date())
        if base == lastStamp { stampCount += 1; return base + "-\(stampCount)" }
        lastStamp = base; stampCount = 1
        return base
    }
    private static let stampFmt: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HHmmss"; return f
    }()

    /// Move items to the trash. Google Drive: the Drive Trash (recoverable for 30 days). Other clouds:
    /// "_CloudFerry-trash/<timestamp>/<path>". `emptyFolders`: the items are folders believed empty — they are
    /// removed deepest first with rmdir, which refuses a folder that isn't empty (nothing new can get caught).
    /// Other folders in `items` are system junk folders and go as a whole.
    /// Items a queued / running transfer uses are skipped (`busy`); with a `check`, items that are no longer as
    /// scanned are skipped too (`changed`) and the scans covering them become stale.
    @discardableResult
    func trash(_ items: [OrgItem], remote r: String, what: String, emptyFolders: Bool = false, check: TrashCheck = .none) async -> ActionResult {
        guard action == nil, let engine, let client = engine.client, !items.isEmpty else { return ActionResult(failed: items.map(\.path)) }
        let drive = isDrive(r)
        let stamp = nextStamp()
        let trashRoot = OrgPath.join(OrgPath.localTrash, stamp)
        var result = ActionResult()
        var removed: [String] = []
        var removedFolder = false
        var dirs = Set<String>()
        var keptState: [String: Probe] = [:]   // the copies that stay, checked once each
        begin(what, total: items.count)
        engine.beginBackgroundOp(); defer { engine.endBackgroundOp() }
        engine.addLog(.info, L("整理网盘 · \(what)：开始把 \(items.count) 项移到回收站", "Organize · \(what): moving \(items.count) item(s) to the trash")
                      + (drive ? "" : " (\(r):\(trashRoot))"))
        // Empty folders: one depth level at a time, deepest first (a parent only empties after its children)
        let levels: [[OrgItem]] = emptyFolders
            ? Dictionary(grouping: items, by: { OrgPath.depth($0.path) }).sorted { $0.key > $1.key }.map(\.value)
            : [items]
        for level in levels {
            if stopRequested { break }
            await pool(level, width: drive ? 4 : 1) { it in
                if self.isBusy(it.path, remote: r) {
                    result.busy.append(it.path)
                    engine.addLog(.warn, L("整理网盘：有传输任务正在用它，没有动 ", "Organize: a transfer in the queue uses this; left alone ") + "\(r):\(it.path)")
                    return true
                }
                // Check again right before: the scan may be days old, and the cloud may have changed since
                var verdict = Probe.same
                switch check {
                case .none: break
                case .unchanged:
                    verdict = await Self.probe(it, remote: r, client: client)
                case .duplicates(let kept):
                    guard let k = kept[it.path] else { verdict = .changed; break }
                    let keptNow: Probe
                    if let known = keptState[k.path] { keptNow = known } else {
                        keptNow = await Self.probe(k, remote: r, client: client)
                        keptState[k.path] = keptNow
                    }
                    verdict = keptNow
                    if case .same = keptNow { verdict = await Self.probe(it, remote: r, client: client) }
                }
                switch verdict {
                case .same: break
                case .changed:
                    result.changed.append(it.path)
                    engine.addLog(.warn, L("整理网盘：扫描后有变化，没有动 ", "Organize: changed since the scan; left alone ") + "\(r):\(it.path)")
                    return true
                case .unknown(let e):
                    result.failed.append(it.path)
                    engine.addLog(.error, L("整理网盘：无法确认文件现在的状态，没有动 ", "Organize: couldn't check this again; left alone ") + "\(r):\(it.path) — \(e)")
                    return false
                }
                let err = await Self.trashOne(it, remote: r, drive: drive, trashRoot: trashRoot, emptyFolder: emptyFolders, client: client)
                if let err {
                    result.failed.append(it.path)
                    engine.addLog(.error, L("整理网盘：移到回收站失败 ", "Organize: couldn't move to trash ") + "\(r):\(it.path) — \(err)")
                } else {
                    result.done += 1
                    result.bytes += max(0, it.size)
                    removed.append(it.path)
                    if it.isDir { removedFolder = true }
                    dirs.insert(it.parent)
                    engine.addLog(.info, (drive ? L("已移到 Google Drive 回收站：", "Moved to Google Drive Trash: ")
                                                : L("已移到 \(OrgPath.localTrash)：", "Moved to \(OrgPath.localTrash): ")) + "\(r):\(it.path)")
                }
                return err == nil
            }
        }
        // Folders went to the Drive Trash through "<remote>,use_trash=true:": the plain "<remote>:" that Browse and
        // the other actions use still maps their paths to the trashed folder IDs. Drop every cached remote so a new
        // folder of the same name (or a move into one) is really made. Running transfers keep what they hold.
        if drive && removedFolder { _ = try? await client.call("fscache/clear") }
        result.stopped = stopRequested
        if !drive && result.done > 0 { dirs.insert("") }   // the trash folder appears at the top
        engine.addLog(result.failed.isEmpty ? .success : .warn,
                      L("整理网盘 · \(what)：完成 \(result.done) 项", "Organize · \(what): \(result.done) done")
                      + (result.failed.isEmpty ? "" : L("，\(result.failed.count) 项失败", ", \(result.failed.count) failed"))
                      + (result.changed.isEmpty ? "" : L("，\(result.changed.count) 项扫描后有变化、没有动", ", \(result.changed.count) changed since the scan and left alone"))
                      + (result.busy.isEmpty ? "" : L("，\(result.busy.count) 项正被传输任务使用、没有动", ", \(result.busy.count) in use by a transfer and left alone"))
                      + (result.stopped ? L("（已停止）", " (stopped)") : ""))
        end()
        // What changed under the scan: its lists can't be trusted any more there
        if !result.changed.isEmpty { markStale(remote: r, subtrees: result.changed) }
        announce(remote: r, dirs: dirs, subtrees: removed)
        applyChange(remote: r, removed: removed, moved: [])
        if drive, let rem = engine.remote(named: r) { Task { await engine.refreshQuota(for: rem) } }
        return result
    }

    enum Probe { case same, changed, unknown(String) }

    /// Is the file still at its path exactly as scanned? Same size and MD5; without an MD5 on either side,
    /// same size and modification time. Gone, now a folder, or different = changed.
    nonisolated private static func probe(_ it: OrgItem, remote r: String, client: RCClient) async -> Probe {
        do {
            let out = try await client.call("operations/stat", ["fs": r + ":", "remote": it.path,
                                                               "opt": ["showHash": true, "hashTypes": ["md5"]]], timeout: 120)
            guard let e = out["item"] as? [String: Any], let now = parse([e]).first, !now.isDir, now.size == it.size else { return .changed }
            if let a = it.md5, let b = now.md5 { return a.lowercased() == b.lowercased() ? .same : .changed }
            guard let t0 = it.modTime, let t1 = now.modTime else { return .changed }
            return abs(t0.timeIntervalSince(t1)) < 1 ? .same : .changed
        } catch {
            return .unknown(error.localizedDescription)
        }
    }

    /// Whether anything is at `path` now (nil: couldn't tell)
    nonisolated private static func exists(_ path: String, spec: String, client: RCClient) async -> Bool? {
        guard let out = try? await client.call("operations/stat", ["fs": spec + ":", "remote": path], timeout: 60) else { return nil }
        return out["item"] as? [String: Any] != nil
    }

    nonisolated private static func trashOne(_ it: OrgItem, remote r: String, drive: Bool, trashRoot: String,
                                             emptyFolder: Bool, client: RCClient) async -> String? {
        do {
            if drive {
                let fs = r + ",use_trash=true:"
                if it.isDir {
                    _ = try await client.call(emptyFolder ? "operations/rmdir" : "operations/purge", ["fs": fs, "remote": it.path], timeout: 600)
                } else {
                    _ = try await client.call("operations/deletefile", ["fs": fs, "remote": it.path], timeout: 600)
                }
            } else {
                let dst = OrgPath.join(trashRoot, it.path)
                if it.isDir && emptyFolder {
                    _ = try await client.call("operations/mkdir", ["fs": r + ":", "remote": dst], timeout: 120)
                    do { _ = try await client.call("operations/rmdir", ["fs": r + ":", "remote": it.path], timeout: 120) } catch {
                        _ = try? await client.call("operations/rmdir", ["fs": r + ":", "remote": dst], timeout: 120)
                        throw error
                    }
                } else if it.isDir {
                    _ = try await client.call("sync/move", ["srcFs": "\(r):\(it.path)", "dstFs": "\(r):\(dst)",
                                                            "createEmptySrcDirs": true, "deleteEmptySrcDirs": true], timeout: 7200)
                    _ = try? await client.call("operations/rmdir", ["fs": r + ":", "remote": it.path], timeout: 120)
                } else {
                    _ = try await client.call("operations/movefile", ["srcFs": r + ":", "srcRemote": it.path,
                                                                      "dstFs": r + ":", "dstRemote": dst], timeout: 7200)
                }
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Server-side moves (Sort by date). The destination folders are created first, one by one (two parallel
    /// moves into a missing folder could make two folders of the same name on Drive). Never overwrites: a
    /// destination that exists by now is skipped.
    @discardableResult
    func move(_ moves: [(item: OrgItem, to: String)], remote r: String, what: String) async -> ActionResult {
        guard action == nil, let engine, let client = engine.client, !moves.isEmpty else { return ActionResult(failed: moves.map(\.item.path)) }
        let drive = isDrive(r)
        var result = ActionResult()
        var done: [(from: String, to: String)] = []
        var dirs = Set<String>()
        begin(what, total: moves.count)
        engine.beginBackgroundOp(); defer { engine.endBackgroundOp() }
        engine.addLog(.info, L("整理网盘 · \(what)：开始移动 \(moves.count) 个文件", "Organize · \(what): moving \(moves.count) file(s)"))
        let free = moves.filter { !isBusy($0.item.path, remote: r) && !isBusy($0.to, remote: r) }
        for d in Set(free.map { ($0.to as NSString).deletingLastPathComponent }).sorted() where !d.isEmpty {
            _ = try? await client.call("operations/mkdir", ["fs": r + ":", "remote": d], timeout: 120)
        }
        await pool(moves.map { $0 }, width: drive ? 4 : 1) { m in
            var err: String?
            // A queued or running transfer reads or writes it (or the folder it would go into): leave it
            if self.isBusy(m.item.path, remote: r) || self.isBusy(m.to, remote: r) {
                result.busy.append(m.item.path)
                engine.addLog(.warn, L("整理网盘：有传输任务正在用它，没有移动 ", "Organize: a transfer in the queue uses this; not moved ") + "\(r):\(m.item.path)")
                return true
            }
            if (try? await client.call("operations/stat", ["fs": r + ":", "remote": m.to], timeout: 60))?["item"] as? [String: Any] != nil {
                err = L("目的地已有同名文件，已跳过", "Something with this name is already there; skipped")
            } else {
                do {
                    _ = try await client.call("operations/movefile", ["srcFs": r + ":", "srcRemote": m.item.path,
                                                                      "dstFs": r + ":", "dstRemote": m.to], timeout: 7200)
                } catch { err = error.localizedDescription }
            }
            if let err {
                result.failed.append(m.item.path)
                engine.addLog(.error, L("整理网盘：移动失败 ", "Organize: move failed ") + "\(r):\(m.item.path) — \(err)")
                return false
            }
            result.done += 1
            result.bytes += max(0, m.item.size)
            done.append((m.item.path, m.to))
            dirs.insert(m.item.parent); dirs.insert((m.to as NSString).deletingLastPathComponent)
            engine.addLog(.info, L("已移动：", "Moved: ") + "\(r):\(m.item.path) → \(m.to)")
            return true
        }
        result.stopped = stopRequested
        engine.addLog(result.failed.isEmpty ? .success : .warn,
                      L("整理网盘 · \(what)：移动了 \(result.done) 个文件", "Organize · \(what): moved \(result.done) file(s)")
                      + (result.failed.isEmpty ? "" : L("，\(result.failed.count) 个失败", ", \(result.failed.count) failed"))
                      + (result.busy.isEmpty ? "" : L("，\(result.busy.count) 个正被传输任务使用、没有动", ", \(result.busy.count) in use by a transfer and left alone")))
        end()
        announce(remote: r, dirs: dirs, subtrees: done.map(\.from))
        applyChange(remote: r, removed: [], moved: done)
        return result
    }

    /// Batch rename (steps from RenamePlanner.steps), one at a time in order, with the existing renameEntry.
    /// `spec` may carry connection parameters (Browse's Shared with me / links).
    /// Never replaces anything (rclone's move would delete what is at the new name): each step first checks that
    /// the new name is free and is skipped otherwise. A swap's second step runs only if its first step worked, and
    /// always runs once it did (Stop waits for it); an item that can't take its new name gets its own name back.
    /// `failed` / `notTried` name the items' original paths.
    @discardableResult
    func rename(_ steps: [(entry: RemoteEntry, to: String)], spec: String) async -> ActionResult {
        guard action == nil, let engine, let client = engine.client, !steps.isEmpty else { return ActionResult(failed: steps.map(\.entry.path)) }
        var result = ActionResult()
        var moved: [(from: String, to: String)] = []
        var dirs = Set<String>()
        func parent(_ p: String) -> String { (p as NSString).deletingLastPathComponent }
        func dest(_ i: Int) -> String { OrgPath.join(parent(steps[i].entry.path), steps[i].to) }
        // A step whose item is an earlier step's result (a swap's temporary name) depends on that step
        var producer: [String: Int] = [:]
        for i in steps.indices { producer[dest(i)] = i }
        let dependsOn: [Int?] = steps.indices.map { i in producer[steps[i].entry.path].flatMap { $0 < i ? $0 : nil } }
        var finalName: [Int: String] = [:]          // temporary step → the name its item finally gets
        for (i, d) in dependsOn.enumerated() { if let d { finalName[d] = steps[i].to } }
        var ok = [Bool](repeating: false, count: steps.count)
        begin(L("批量重命名", "Batch rename"), total: steps.count)
        engine.addLog(.info, L("批量重命名：\(steps.count) 步", "Batch rename: \(steps.count) step(s)"))
        for (i, s) in steps.enumerated() {
            defer { action?.done += 1; changed.send() }
            let first = dependsOn[i]
            let original = first.map { steps[$0].entry } ?? s.entry
            // Its first step didn't work: the item still has its own name, nothing more to do
            if let f = first, !ok[f] { continue }
            if first == nil && stopRequested { result.notTried.append(s.entry.path); continue }
            let to = dest(i)
            var why = ""
            switch await Self.exists(to, spec: spec, client: client) {
            case .some(false):
                if await engine.renameEntry(spec: spec, s.entry, to: s.to) { ok[i] = true } else { why = L("重命名失败", "the rename failed") }
            case .some(true): why = L("那里已经有同名的项目", "something with that name is already there")
            case nil: why = L("无法确认新名字是否已被占用", "couldn't check whether the new name is free")
            }
            if ok[i] {
                moved.append((s.entry.path, to))
                dirs.insert(parent(to))
                if finalName[i] == nil { result.done += 1 }
                continue
            }
            result.failed.append(original.path)
            action?.failed += 1
            let target = finalName[i] ?? s.to
            engine.addLog(.error, L("批量重命名：“\(original.name)” 没有改成 “\(target)”：\(why)", "Batch rename: “\(original.name)” wasn't renamed to “\(target)”: \(why)"))
            guard first != nil else { continue }
            // Stuck under its temporary name: give it its own name back if that's free
            let back = OrgPath.join(parent(s.entry.path), original.name)
            if await Self.exists(back, spec: spec, client: client) == false, await engine.renameEntry(spec: spec, s.entry, to: original.name) {
                moved.append((s.entry.path, back))
                engine.addLog(.info, L("批量重命名：“\(original.name)” 保留原来的名字", "Batch rename: “\(original.name)” keeps its old name"))
            } else {
                engine.addLog(.warn, L("批量重命名：“\(original.name)” 现在叫 “\(s.entry.name)”，请手动改回", "Batch rename: “\(original.name)” is now called “\(s.entry.name)”; please rename it back")
                              + " (\(spec):\(parent(s.entry.path).isEmpty ? "/" : parent(s.entry.path)))")
            }
        }
        result.stopped = stopRequested
        end()
        announce(remote: spec, dirs: dirs, subtrees: moved.map(\.from))
        // Chained temp names collapse into one move per item in the cached scans (a name given back: no move)
        var chain: [(String, String)] = []
        for m in moved {
            if let i = chain.firstIndex(where: { $0.1 == m.from }) { chain[i].1 = m.to } else { chain.append(m) }
        }
        chain.removeAll { $0.0 == $0.1 }
        if !spec.contains(",") { applyChange(remote: spec, removed: [], moved: chain.map { (from: $0.0, to: $0.1) }) }
        return result
    }

    private func begin(_ title: String, total: Int) {
        stopRequested = false
        action = ActionProgress(title: title, total: total)
        changed.send()
    }
    private func end() {
        action = nil
        stopRequested = false
        changed.send()
    }

    /// Run `op` over `items`, `width` at a time, until done or Stop. Updates the progress on the main actor.
    private func pool<T>(_ items: [T], width: Int, _ op: @escaping @MainActor (T) async -> Bool) async {
        var queue = items[...]
        await withTaskGroup(of: Bool.self) { group in
            func launch(_ stop: Bool) {
                guard !stop, let it = queue.popFirst() else { return }
                group.addTask { @MainActor in await op(it) }
            }
            for _ in 0..<max(1, width) { launch(stopRequested) }
            for await ok in group {
                action?.done += 1
                if !ok { action?.failed += 1 }
                changed.send()
                launch(stopRequested)
            }
        }
    }

    // MARK: Trash (Drive Trash / _CloudFerry-trash)

    /// Bytes in the trash: Drive's own number (about.trashed), or the size of _CloudFerry-trash
    private(set) var trashBytes: [String: Int64] = [:]
    func refreshTrash(_ r: String) {
        guard let engine else { return }
        Task { [weak self] in
            if self?.isDrive(r) ?? true {
                // A Shared drive has its own Trash, which the account quota doesn't report: nil = unknown
                if RemoteSpec.teamDrive(r) != nil { self?.trashBytes[r] = nil; self?.changed.send(); return }
                if let rem = engine.remote(named: r) { await engine.refreshQuota(for: rem) }
                self?.trashBytes[r] = engine.quotas[RemoteSpec.base(r)]?.trashed
            } else {
                self?.trashBytes[r] = await engine.sizePath(remote: r, path: OrgPath.localTrash)?.bytes ?? 0
            }
            self?.changed.send()
        }
    }

    /// Permanently empties the trash: Google Drive's whole Trash for this account (rc operations/cleanup), or
    /// CloudFerry's _CloudFerry-trash folder. Callers confirm twice first.
    func emptyTrash(_ r: String) async -> Bool {
        guard action == nil, let engine, let client = engine.client else { return false }
        let drive = isDrive(r)
        begin(L("清空回收站", "Empty Trash"), total: 1)
        engine.addLog(.warn, L("正在永久清空回收站：", "Permanently emptying the trash: ") + (drive ? "\(r): (Google Drive)" : "\(r):\(OrgPath.localTrash)"))
        var ok = true
        do {
            if drive {
                _ = try await client.call("operations/cleanup", ["fs": r + ":"], timeout: 1800)
            } else {
                _ = try await client.call("operations/purge", ["fs": r + ":", "remote": OrgPath.localTrash], timeout: 1800)
            }
            engine.addLog(.warn, L("回收站已清空：", "Trash emptied: ") + r)
        } catch {
            ok = false
            engine.addLog(.error, L("清空回收站失败：", "Couldn't empty the trash: ") + "\(r) — \(error.localizedDescription)")
        }
        // Cached remotes may still map paths to folders that were in the Trash (even after a partial cleanup)
        if drive { _ = try? await client.call("fscache/clear") }
        action?.done = 1
        end()
        if !drive { announce(remote: r, dirs: [""], subtrees: [OrgPath.localTrash]) }
        refreshTrash(r)
        return ok
    }

    // MARK: Folder listings for Sort by date / Batch rename

    /// The folder's files and what's in its subfolders down to `depth` levels (to spot name clashes)
    func listFolder(_ r: String, _ folder: String, depth: Int) async -> [OrgItem]? {
        guard let client = engine?.client else { return nil }
        let fs = (isDrive(r) ? r + ",skip_shortcuts=true" : r) + ":"
        guard let out = try? await client.call("operations/list", ["fs": fs, "remote": folder, "opt": ["recurse": depth > 1],
                                                                   "_config": ["MaxDepth": depth]], timeout: 600) else { return nil }
        return await Self.parseOffMain(out)
    }

    /// Google Drive photo capture times for the files directly in `folder`, by file ID
    func captureDates(_ r: String, _ folder: String) async -> [String: Date] {
        let base = RemoteSpec.base(r), driveID = RemoteSpec.teamDrive(r)
        let root = driveID.map { BrowseRoot(kind: .sharedDrive, remote: base, driveID: $0, title: base) } ?? BrowseRoot(kind: .remote, remote: base, title: base)
        guard let engine, isDrive(r),
              let fid = await engine.driveFolderID(root, path: folder) else { return [:] }
        var out: [String: Date] = [:]
        var page: String?
        for _ in 0..<20 {
            let url = DriveQuery.filesList(q: DriveQuery.childrenQuery(fid), fields: "nextPageToken,files(id,imageMediaMetadata(time))",
                                           driveID: driveID, pageToken: page)
            guard let (code, data) = await engine.driveRequest(remote: base, "GET", url), code == 200,
                  let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { break }
            for f in (j["files"] as? [[String: Any]]) ?? [] {
                if let id = f["id"] as? String, let d = OrgAnalysis.parseExifTime((f["imageMediaMetadata"] as? [String: Any])?["time"] as? String) {
                    out[id] = d
                }
            }
            page = j["nextPageToken"] as? String
            if page == nil { break }
        }
        return out
    }
}

// MARK: - Fast timestamp parsing (a scan can hold hundreds of thousands)

enum OrgTime {
    /// rclone's RFC 3339 times: "2026-12-05T17:59:43.313869223-05:00", "2026-11-03T10:00:00Z"
    static func parse(_ s: String?) -> Date? {
        guard let s else { return nil }
        let b = Array(s.utf8)
        guard b.count >= 19, b[4] == 45, b[7] == 45, b[13] == 58, b[16] == 58 else { return nil }
        func num(_ from: Int, _ len: Int) -> Int? {
            var v = 0
            for i in from..<(from + len) { let c = Int(b[i]) - 48; guard c >= 0, c <= 9 else { return nil }; v = v * 10 + c }
            return v
        }
        guard let y = num(0, 4), let mo = num(5, 2), let d = num(8, 2), let h = num(11, 2), let mi = num(14, 2), let se = num(17, 2) else { return nil }
        var i = 19
        var frac = 0.0
        if i < b.count, b[i] == 46 {
            i += 1
            var scale = 0.1
            while i < b.count, b[i] >= 48, b[i] <= 57 { frac += Double(b[i] - 48) * scale; scale /= 10; i += 1 }
        }
        var offset = 0
        if i + 5 < b.count, b[i] == 43 || b[i] == 45, let oh = num(i + 1, 2), let om = num(i + 4, 2) {
            offset = (oh * 3600 + om * 60) * (b[i] == 45 ? -1 : 1)
        }
        // days from civil (proleptic Gregorian)
        let yy = mo <= 2 ? y - 1 : y
        let era = (yy >= 0 ? yy : yy - 399) / 400
        let yoe = yy - era * 400
        let doy = (153 * (mo + (mo > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146097 + doe - 719468
        let secs = Double(days * 86400 + h * 3600 + mi * 60 + se - offset) + frac
        return Date(timeIntervalSince1970: secs)
    }
}

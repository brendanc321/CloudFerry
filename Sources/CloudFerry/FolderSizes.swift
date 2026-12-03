import AppKit

// Folder sizes for the Browse page (v1.4).
//
//   · A recursive listing (rc operations/list with recurse + fast-list / UseListR, started with _async so job/stop
//     can end it the moment the user goes somewhere else) is summed per directory, so one walk yields the size of
//     every folder below its target. Browse decides WHAT to walk (BrowseVC.planSizes): the open folder in one go,
//     or — at the top of a cloud and in very big folders — each subfolder that needs it on its own, deriving the
//     open folder's total from its own files + its subfolders (no walk of the whole Drive).
//   · At most 2 walks at a time. Automatic walks pause while a transfer runs (they'd compete with the upload for
//     Drive's request budget); "Calculate size" still runs, one at a time with fewer listers.
//   · Results persist in <supportDir>/folder-sizes.json, keyed by Drive folder ID when known (else spec + path),
//     each with computedAt = when its walk STARTED (anything that changed after that start makes it outdated).
//   · Changes are targeted: the changed folder and the folders above it are marked outdated (their numbers stay on
//     screen, dimmed, until a fresh walk replaces them); moved / deleted subtrees are dropped. Never everything.
//   · Drive shortcuts are skipped (skip_shortcuts), so nothing is counted twice; folders sharing a name with a
//     sibling can't be told apart by path and get no size of their own. Sizes some backends report for folders
//     (local: inode size) are ignored; files without a size (Google Docs) are counted separately as `sizeless`.
//   · A listing that grows past 300,000 items is stopped and replaced by operations/size (totals only, constant
//     memory) so a giant tree can't balloon the app or rclone.

extension Notification.Name {
    /// Open the Browse page at a location. userInfo: "remote" (rclone remote name or spec, e.g. "gdrive" or
    /// "gdrive,shared_with_me=true", or a whole "remote:path"), "path" (folder), optional "select" (item name or
    /// full path to select).
    static let cfRevealInBrowse = Notification.Name("cfRevealInBrowse")
}

extension RemoteEntry {
    /// rclone lists a resolved Google Drive shortcut with a composite "shortcutID<TAB>targetID" ID
    var isDriveShortcut: Bool { fileID?.contains("\t") ?? false }
}

// MARK: - Walk math (pure, runs off the main thread)

struct FolderAgg: Sendable, Equatable {
    var bytes: Int64 = 0
    var files = 0
    var sizeless = 0
    mutating func add(_ o: FolderAgg) { bytes += o.bytes; files += o.files; sizeless += o.sizeless }
}

struct FolderWalkResult: Sendable {
    let root: String
    var dirs: [String: FolderAgg]     // every directory in the walk (root included) → recursive totals
    var ids: [String: String]         // directory path → backend ID (Google Drive folder ID)
    let entries: Int
    let finishedAt: Date
    /// Folders whose path is shared by two or more folders (Drive allows duplicate names), plus everything inside
    /// them: their totals can't be attributed to one folder, so they get no record. Ancestors stay exact.
    var ambiguous: Set<String> = []
}

enum FolderWalkMath {
    static func parent(_ p: String) -> String {
        guard let i = p.lastIndex(of: "/") else { return "" }
        return String(p[..<i])
    }
    /// a == b, or a is a folder above b ("" is the top of the remote)
    static func isAncestorOrSelf(_ a: String, of b: String) -> Bool { a == b || a.isEmpty || b.hasPrefix(a + "/") }

    /// Sum a recursive listing (rclone ListJSON items) per directory. Paths are relative to the fs root.
    static func aggregate(_ list: [[String: Any]], root: String, finishedAt: Date = Date()) -> FolderWalkResult {
        var direct: [String: FolderAgg] = [:]
        var ids: [String: String] = [:]
        var dirs: Set<String> = [root]
        var dupes: Set<String> = []
        for e in list {
            guard let p = e["Path"] as? String, !p.isEmpty else { continue }
            if (e["IsDir"] as? Bool) == true {
                if !dirs.insert(p).inserted { dupes.insert(p) }
                if let id = e["ID"] as? String, !id.isEmpty { ids[p] = id }
                continue
            }
            let dir = parent(p)
            var a = direct[dir] ?? FolderAgg()
            let size = (e["Size"] as? NSNumber)?.int64Value ?? -1
            if size >= 0 { a.bytes += size; a.files += 1 } else { a.sizeless += 1 }
            direct[dir] = a
        }
        var total: [String: FolderAgg] = [:]
        for d in dirs { total[d] = FolderAgg() }
        // Push each directory's own files up the chain once (cheaper than walking the chain per file)
        for (d, a) in direct {
            var cur = d
            while isAncestorOrSelf(root, of: cur) {
                total[cur, default: FolderAgg()].add(a)
                if cur == root { break }
                cur = parent(cur)
            }
        }
        var ambiguous: Set<String> = []
        if !dupes.isEmpty {
            for d in dirs where dupes.contains(where: { d == $0 || d.hasPrefix($0 + "/") }) { ambiguous.insert(d) }
        }
        return FolderWalkResult(root: root, dirs: total, ids: ids, entries: list.count, finishedAt: finishedAt, ambiguous: ambiguous)
    }

    /// The same totals for a single folder's direct files (shortcuts excluded, like in a walk)
    static func filesOnly(_ entries: [RemoteEntry]) -> FolderAgg {
        var a = FolderAgg()
        for e in entries where !e.isDir && !e.isDriveShortcut {
            if e.size >= 0 { a.bytes += e.size; a.files += 1 } else { a.sizeless += 1 }
        }
        return a
    }

    static func grouped(_ n: Int) -> String {
        let f = NumberFormatter(); f.numberStyle = .decimal; f.locale = Loc.appleLocale
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    /// "≈ 3 h ago" / "约 3 小时前"
    static func age(_ d: Date, now: Date = Date()) -> String {
        let s = max(0, now.timeIntervalSince(d))
        if s < 60 { return L("刚刚", "just now") }
        if s < 3600 { let m = Int(s / 60); return L("约 \(m) 分钟前", "≈ \(m) min ago") }
        if s < 86_400 { let h = Int(s / 3600); return L("约 \(h) 小时前", "≈ \(h) h ago") }
        let days = Int(s / 86_400); return L("约 \(days) 天前", "≈ \(days) d ago")
    }
}

// MARK: - Persisted cache

struct FolderSizeRecord: Codable, Sendable, Equatable {
    var bytes: Int64
    var files: Int
    var sizeless: Int
    var computedAt: Date    // when the walk that produced it started
    var spec: String        // where it was computed (rclone spec, e.g. gdrive or gdrive,root_folder_id=…)
    var path: String        // folder path under that spec when computed
    var id: String?         // Drive folder ID (stable across moves / renames)
    /// Something inside changed after computedAt (upload, new folder, move, delete): the number is kept, dimmed,
    /// until a fresh walk replaces it. Optional so files written before this field still decode.
    var outdated: Bool? = nil

    var isOutdated: Bool { outdated ?? false }
    /// How many items a walk of this folder lists (decides how often it may be walked automatically)
    var weight: Int { files + sizeless }
    var agg: FolderAgg { FolderAgg(bytes: bytes, files: files, sizeless: sizeless) }
}

private struct FolderSizeFile: Codable, Sendable {
    var version = 1
    var uploadWatermark: Date?
    var records: [String: FolderSizeRecord]
}

@MainActor
final class FolderSizeStore {
    static let shared = FolderSizeStore()
    static let maxRecords = 40_000
    /// Folders this big (items listed) are never re-walked as a whole automatically: they are refreshed piece by
    /// piece when opened (their subfolders), or with ↻ / "Calculate size".
    static let bigWeight = 50_000

    /// How long a value counts as current. Changes made in CloudFerry are tracked exactly (outdated marks); this
    /// only catches edits made elsewhere (drive.google.com, other devices), so bigger folders are trusted longer.
    static func ttl(_ r: FolderSizeRecord) -> TimeInterval {
        switch r.weight {
        case ..<2_000: return 30 * 60
        case ..<20_000: return 6 * 3600
        default: return 24 * 3600
        }
    }
    static func isFresh(_ r: FolderSizeRecord, now: Date = Date()) -> Bool {
        !r.isOutdated && now.timeIntervalSince(r.computedAt) <= ttl(r)
    }

    private var records: [String: FolderSizeRecord] = [:]
    /// pathKey → idKey for records stored only under their Drive ID, so a folder opened by path (reveal, Recent
    /// backups, after a relaunch) still finds its number. Rebuilt from the records on load.
    private var pathIndex: [String: String] = [:]
    /// Recent changes (in memory): a walk that started before one of them stores its numbers as outdated
    private struct Change { let spec: String; let dirs: [String]; let subtrees: [String]; let at: Date }
    private var changes: [Change] = []
    /// Uploads that finished before this have already been reflected (invalidated) in the cache.
    /// Reading it loads the file first: the first engine tick can come before any lookup, and a nil mark would
    /// re-absorb every upload in the history and throw away good cached sizes.
    var uploadWatermark: Date? { load(); return watermark }
    private var watermark: Date?
    private var loaded = false
    private var saveTask: Task<Void, Never>?
    private var dirty = false
    private static let io = DispatchQueue(label: "com.cloudferry.folder-sizes", qos: .utility)

    var fileURL: URL { AppPaths.supportDir.appendingPathComponent("folder-sizes.json") }
    var count: Int { load(); return records.count }

    private init() {
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush(wait: true) }
        }
    }

    static func baseRemote(_ spec: String) -> String { String(spec.split(separator: ",", maxSplits: 1).first ?? Substring(spec)) }
    static func idKey(_ spec: String, _ id: String) -> String { "id|" + baseRemote(spec) + "|" + id }
    static func pathKey(_ spec: String, _ path: String) -> String { "p|" + spec + "|" + path }

    private func load() {
        guard !loaded else { return }
        loaded = true
        if let d = try? Data(contentsOf: fileURL), let f = try? JSONDecoder().decode(FolderSizeFile.self, from: d) {
            records = f.records
            watermark = f.uploadWatermark ?? Date()
        } else {
            // First run: uploads that finished before now can't have stale sizes in an empty cache
            watermark = Date()
        }
        rebuildIndex()
    }

    private func rebuildIndex() {
        pathIndex = [:]
        for (k, r) in records where k.hasPrefix("id|") { index(k, r) }
    }
    private func index(_ key: String, _ r: FolderSizeRecord) {
        let pk = Self.pathKey(r.spec, r.path)
        if let old = pathIndex[pk], old != key, let o = records[old], o.computedAt > r.computedAt { return }
        pathIndex[pk] = key
    }

    /// Re-read from disk (self-test: proves the cache survives a restart)
    func reloadFromDisk() { flush(wait: true); loaded = false; records = [:]; pathIndex = [:]; load() }

    /// The record for a folder. `id` (Drive) wins; a path record that belongs to a different folder ID is ignored
    /// (another folder used to live at that path).
    func lookup(spec: String, path: String, id: String?) -> FolderSizeRecord? {
        load()
        let byID = id.flatMap { records[Self.idKey(spec, $0)] }
        var byPath = records[Self.pathKey(spec, path)]
        if let b = byPath, let id, let bid = b.id, bid != id { byPath = nil }
        if byID == nil, byPath == nil, id == nil, let k = pathIndex[Self.pathKey(spec, path)], let r = records[k],
           r.spec == spec, r.path == path {
            return r
        }
        switch (byID, byPath) {
        case let (a?, b?): return a.computedAt >= b.computedAt ? a : b
        case let (a?, nil): return a
        default: return byPath
        }
    }

    /// The Drive folder ID last seen at spec:path (from an earlier walk), for lookups that only know the path
    func idForPath(spec: String, path: String) -> String? {
        load()
        guard let k = pathIndex[Self.pathKey(spec, path)], let r = records[k], r.spec == spec, r.path == path else { return nil }
        return r.id
    }

    /// Store a walk. `startedAt` becomes computedAt; changes recorded after it make the affected numbers outdated
    /// (or drop them, for moved / deleted subtrees). A newer, current record is never overwritten by an older walk.
    func store(_ res: FolderWalkResult, spec: String, rootID: String?, startedAt: Date) {
        load()
        let later = changes.filter { $0.spec == spec && $0.at > startedAt }
        for (p, a) in res.dirs {
            if res.ambiguous.contains(p) { continue }
            if later.contains(where: { $0.subtrees.contains { s in !s.isEmpty && (p == s || p.hasPrefix(s + "/")) } }) { continue }
            let stale = later.contains { $0.dirs.contains { FolderWalkMath.isAncestorOrSelf(p, of: $0) } }
            let id = p == res.root ? rootID : res.ids[p]
            let rec = FolderSizeRecord(bytes: a.bytes, files: a.files, sizeless: a.sizeless, computedAt: startedAt,
                                       spec: spec, path: p, id: id, outdated: stale ? true : nil)
            put(rec, byID: id, byPath: id == nil || p == res.root)
        }
        changed()
    }

    /// One folder's total (a leaf listed directly, or derived from its files + its subfolders' records)
    func storeSingle(spec: String, path: String, id: String?, _ a: FolderAgg, at: Date = Date(), outdated: Bool = false) {
        load()
        let rec = FolderSizeRecord(bytes: a.bytes, files: a.files, sizeless: a.sizeless, computedAt: at, spec: spec, path: path,
                                   id: id, outdated: outdated ? true : nil)
        put(rec, byID: id, byPath: true, force: true)
        changed()
    }

    private func put(_ rec: FolderSizeRecord, byID id: String?, byPath: Bool, force: Bool = false) {
        func keep(_ old: FolderSizeRecord?) -> Bool {
            guard !force, let old else { return false }
            return old.computedAt > rec.computedAt && (!old.isOutdated || rec.isOutdated)
        }
        if let id {
            let k = Self.idKey(rec.spec, id)
            if !keep(records[k]) { records[k] = rec; index(k, rec) }
        }
        if byPath {
            let k = Self.pathKey(rec.spec, rec.path)
            if !keep(records[k]) { records[k] = rec }
        }
    }

    /// Something changed under spec. `dirs`: folders whose contents changed — they and every folder above them are
    /// marked outdated (numbers stay, dimmed). `subtrees`: moved / renamed / deleted items — they and everything
    /// inside are dropped. `before`: when the change happened (default now); values computed later already include it.
    @discardableResult
    func invalidate(spec: String, dirs: [String], subtrees: [String] = [], before: Date? = nil) -> Int {
        load()
        let at = before ?? Date()
        changes.append(Change(spec: spec, dirs: dirs, subtrees: subtrees, at: at))
        let horizon = Date().addingTimeInterval(-6 * 3600)
        changes.removeAll { $0.at < horizon }
        if changes.count > 500 { changes.removeFirst(changes.count - 500) }
        var touched = 0
        for (k, r) in records where r.spec == spec && r.computedAt < at {
            if subtrees.contains(where: { !$0.isEmpty && (r.path == $0 || r.path.hasPrefix($0 + "/")) }) {
                records[k] = nil; touched += 1
            } else if !r.isOutdated, dirs.contains(where: { FolderWalkMath.isAncestorOrSelf(r.path, of: $0) }) {
                records[k]?.outdated = true; touched += 1
            }
        }
        if touched > 0 { changed() }
        return touched
    }

    func setUploadWatermark(_ d: Date) { load(); watermark = d; changed() }

    private func changed() {
        dirty = true
        if records.count > Self.maxRecords { prune() }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    /// Keep the newest walks; within one walk keep the shallow folders (the ones people actually look at)
    private func prune() {
        let keep = Int(Double(Self.maxRecords) * 0.9)
        let sorted = records.sorted { a, b in
            if a.value.computedAt != b.value.computedAt { return a.value.computedAt > b.value.computedAt }
            return a.value.path.split(separator: "/").count < b.value.path.split(separator: "/").count
        }
        records = Dictionary(uniqueKeysWithValues: sorted.prefix(keep).map { ($0.key, $0.value) })
        rebuildIndex()
    }

    /// Write the cache. Encoding tens of thousands of records happens on a background queue (the main thread only
    /// copies the dictionary); `wait` blocks until written (quit, self-tests).
    func flush(wait: Bool = false) {
        if loaded && dirty {
            dirty = false
            saveTask?.cancel(); saveTask = nil
            let file = FolderSizeFile(uploadWatermark: watermark, records: records)
            let url = fileURL
            Self.io.async {
                if let data = try? JSONEncoder().encode(file) { try? data.write(to: url, options: .atomic) }
            }
        }
        if wait { Self.io.sync {} }
    }
}

// MARK: - Walk scheduler

@MainActor
final class FolderSizer {
    static let shared = FolderSizer()
    /// A listing this long is stopped and replaced by operations/size (totals only, constant memory).
    /// (var: the self-test lowers it.)
    static var maxListed = 300_000

    struct Target: Hashable { let spec: String; let path: String }
    enum Event {
        case changed
        /// totalsOnly: the tree was too big to list, so only the target's own total is known (no subfolder numbers)
        case finished(Target, manual: Bool, record: FolderSizeRecord?, error: String?, totalsOnly: Bool)
    }

    final class Walk {
        let target: Target
        let rootID: String?
        /// Drive: leave shortcuts out (they'd count files twice). Off when the target itself is (inside) a shortcut.
        var skipShortcuts: Bool
        let manual: Bool
        let requestedAt = Date()
        var notBefore: Date
        var startedAt: Date?
        var jobid: Int?
        var listed = 0
        var cancelled = false
        /// The listing got too long: totals of the target only, via operations/size
        var sizeOnly = false
        init(target: Target, rootID: String?, skipShortcuts: Bool, manual: Bool, notBefore: Date) {
            self.target = target; self.rootID = rootID; self.skipShortcuts = skipShortcuts; self.manual = manual; self.notBefore = notBefore
        }
    }

    weak var engine: QueueEngine?
    var onEvent: ((Event) -> Void)?
    private(set) var queued: [Walk] = []
    private(set) var running: [Walk] = []
    private(set) var failures: [Target: String] = [:]
    private var failedAt: [Target: Date] = [:]
    /// rc job ids that were stopped because the user navigated away (self-test checks them with job/list)
    private(set) var stoppedJobIDs: [Int] = []
    private var pumpTimer: Timer?
    /// Snapshot / test hook: walks run but their results are withheld, so the "sizing" UI can be captured.
    private let hold = isTestDataDir && ProcessInfo.processInfo.environment["CLOUDFERRY_SIZES_HOLD"] != nil

    private init() {}

    /// Self-test hook: pretend a transfer is (not) running
    var testTransferring: Bool?
    /// A transfer is running or about to (queued, queue not paused). Automatic walks wait for it to end.
    var transferring: Bool {
        if let t = testTransferring { return t }
        guard let e = engine else { return false }
        return e.activeJob != nil || (!e.globalPaused && e.storageFullSince == nil && e.jobs.contains { $0.status == .queued })
    }
    var pending: [Walk] { running + queued }

    /// Not started because a transfer is running (automatic walks only)
    func isPausedForTransfer(_ w: Walk) -> Bool { w.startedAt == nil && !w.manual && transferring }

    /// Failed within the last 10 minutes: don't retry automatically on every listing (Retry / Calculate still work)
    func recentlyFailed(_ t: Target) -> Bool { failedAt[t].map { Date().timeIntervalSince($0) < 600 } ?? false }

    /// Ask for the sizes inside spec:path. Automatic requests start after a short pause (so clicking through
    /// folders doesn't start walks) and not while a transfer runs; manual ones ("Calculate size") go first.
    func request(_ t: Target, rootID: String?, skipShortcuts: Bool, manual: Bool) {
        if let w = pending.first(where: { $0.target == t }) {
            if manual && !w.manual, let i = queued.firstIndex(where: { $0 === w }) {
                queued.remove(at: i)    // upgrade: re-queue as manual (front of the line, no pause)
            } else { return }
        }
        let w = Walk(target: t, rootID: rootID, skipShortcuts: skipShortcuts, manual: manual,
                     notBefore: Date().addingTimeInterval(manual ? 0 : 0.35))
        if manual { queued.insert(w, at: 0) } else { queued.append(w) }
        failures[t] = nil; failedAt[t] = nil
        onEvent?(.changed)
        pump()
    }

    /// The user is now looking at spec:path. Stop automatic walks that no longer matter: anything that is not this
    /// folder, a folder above it (those still cover what's on screen) or one of its subfolders being sized on its
    /// own. Manual requests keep going.
    func focus(spec: String, path: String) {
        cancel { w in
            guard !w.manual else { return false }
            guard w.target.spec == spec else { return true }
            return !FolderWalkMath.isAncestorOrSelf(w.target.path, of: path) && FolderWalkMath.parent(w.target.path) != path
        }
    }

    func cancel(where pred: (Walk) -> Bool) {
        var changed = false
        queued.removeAll { w in
            guard pred(w) else { return false }
            w.cancelled = true; changed = true; return true
        }
        for w in running where !w.cancelled && pred(w) {
            w.cancelled = true; changed = true
            stopJob(w, navigation: true)
        }
        running.removeAll { $0.cancelled }
        if changed { onEvent?(.changed); pump() }
    }

    /// The walk that will (re)compute spec:path — the walk of that folder or of a folder above it
    func covering(spec: String, path: String) -> Walk? {
        pending.first { $0.target.spec == spec && FolderWalkMath.isAncestorOrSelf($0.target.path, of: path) }
    }

    private func stopJob(_ w: Walk, navigation: Bool) {
        guard let id = w.jobid, let client = engine?.client else { return }
        if navigation { stoppedJobIDs.append(id) }
        Task { _ = try? await client.call("job/stop", ["jobid": id], timeout: 10) }
    }

    /// Start whatever fits. Called on requests, when a walk ends, and on every engine tick (transfer started / ended).
    func pump() {
        guard engine?.client != nil else { return }
        let busy = transferring
        let limit = busy ? 1 : 2
        let now = Date()
        var started = false
        func eligible(_ w: Walk) -> Bool { w.notBefore <= now && (w.manual || !busy) }
        while running.count < limit, let i = queued.firstIndex(where: eligible) {
            let w = queued.remove(at: i)
            // Something else (a walk of a folder above) may have refreshed this since it was asked for
            if !w.manual, let r = FolderSizeStore.shared.lookup(spec: w.target.spec, path: w.target.path, id: w.rootID),
               r.computedAt > w.requestedAt, !r.isOutdated { continue }
            running.append(w)
            w.startedAt = now
            started = true
            Task { [weak self] in await self?.execute(w) }
        }
        pumpTimer?.invalidate(); pumpTimer = nil
        if running.count < limit, let next = queued.filter({ $0.manual || !busy }).map(\.notBefore).min() {
            let t = Timer(timeInterval: max(0.05, next.timeIntervalSince(now)), repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.pump() }
            }
            RunLoop.main.add(t, forMode: .common)
            pumpTimer = t
        }
        if started { onEvent?(.changed) }
    }

    private enum Outcome { case done(FolderWalkResult), failed(String), cancelled, tooBig }

    private func execute(_ w: Walk) async {
        guard let client = engine?.client else { finish(w, nil, L("后台服务未就绪", "Engine not ready")); return }
        var outcome = await runList(w, client)
        // Inside a Drive shortcut the path only exists when shortcuts are followed: try once more without skipping
        if case .failed(let err) = outcome, w.skipShortcuts, err.localizedCaseInsensitiveContains("directory not found"), !w.cancelled {
            w.skipShortcuts = false
            outcome = await runList(w, client)
        }
        if case .tooBig = outcome, !w.cancelled {
            w.sizeOnly = true
            onEvent?(.changed)
            outcome = await runSize(w, client)
        }
        switch outcome {
        case .done(let res): finish(w, res, nil)
        case .failed(let err): finish(w, nil, err)
        case .cancelled, .tooBig: break
        }
    }

    private func fsBase(_ w: Walk) -> String { w.target.spec + (w.skipShortcuts ? ",skip_shortcuts=true" : "") }

    /// Start an rc call with _async and wait for it; `progress` runs on every poll (stats of the job's group)
    private func runJob(_ w: Walk, _ client: RCClient, _ method: String, _ body: [String: Any],
                        progress: ((Int) -> Bool)? = nil) async -> Result<[String: Any], WalkStop> {
        var b = body; b["_async"] = true
        do {
            let r = try await client.call(method, b, timeout: 60)
            guard let id = (r["jobid"] as? NSNumber)?.intValue else { throw RcloneError.badResponse }
            w.jobid = id
            if w.cancelled { stopJob(w, navigation: true); return .failure(.cancelled) }
            onEvent?(.changed)
            let deadline = Date().addingTimeInterval(4 * 3600)
            var wait: UInt64 = 150_000_000
            while !w.cancelled {
                try? await Task.sleep(nanoseconds: wait)
                wait = min(wait * 2, 500_000_000)
                if w.cancelled { return .failure(.cancelled) }
                if Date() > deadline {
                    stopJob(w, navigation: false); return .failure(.error(L("超时（超过 4 小时）", "Timed out (over 4 hours)")))
                }
                if let st = try? await client.call("core/stats", ["group": "job/\(id)"], timeout: 10),
                   let n = (st["listed"] as? NSNumber)?.intValue, n != w.listed {
                    w.listed = n
                    if !w.cancelled { onEvent?(.changed) }
                    if let progress, !progress(n) { stopJob(w, navigation: false); return .failure(.tooBig) }
                }
                let s = try await client.call("job/status", ["jobid": id], timeout: 300)
                guard (s["finished"] as? Bool) == true else { continue }
                if w.cancelled { return .failure(.cancelled) }
                guard (s["success"] as? Bool) == true, let out = s["output"] as? [String: Any] else {
                    return .failure(.error((s["error"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "?"))
                }
                return .success(out)
            }
            return .failure(.cancelled)
        } catch {
            return .failure(w.cancelled ? .cancelled : .error(error.localizedDescription))
        }
    }
    private enum WalkStop: Error { case cancelled, tooBig, error(String) }

    private func runList(_ w: Walk, _ client: RCClient) async -> Outcome {
        let body: [String: Any] = [
            "fs": fsBase(w) + ":", "remote": w.target.path,
            "opt": ["recurse": true, "noModTime": true, "noMimeType": true],
            "_config": ["UseListR": true, "Checkers": transferring ? 2 : 4],
        ]
        switch await runJob(w, client, "operations/list", body, progress: { $0 <= Self.maxListed }) {
        case .success(let out):
            let res = await Self.aggregateOffMain(out, root: w.target.path)
            while hold && !w.cancelled { try? await Task.sleep(nanoseconds: 300_000_000) }
            return w.cancelled ? .cancelled : .done(res)
        case .failure(.cancelled): return .cancelled
        case .failure(.tooBig): return .tooBig
        case .failure(.error(let e)): return .failed(e)
        }
    }

    /// Totals of the target only (no per-subfolder numbers), for trees too big to hold as one listing
    private func runSize(_ w: Walk, _ client: RCClient) async -> Outcome {
        let fs = fsBase(w) + ":" + w.target.path
        switch await runJob(w, client, "operations/size", ["fs": fs, "_config": ["UseListR": true, "Checkers": transferring ? 2 : 4]]) {
        case .success(let out):
            let a = FolderAgg(bytes: (out["bytes"] as? NSNumber)?.int64Value ?? 0, files: (out["count"] as? NSNumber)?.intValue ?? 0,
                              sizeless: (out["sizeless"] as? NSNumber)?.intValue ?? 0)
            return .done(FolderWalkResult(root: w.target.path, dirs: [w.target.path: a], ids: [:], entries: a.files, finishedAt: Date()))
        case .failure(.cancelled): return .cancelled
        case .failure(.tooBig): return .failed("?")
        case .failure(.error(let e)): return .failed(e)
        }
    }

    /// Summing a big walk (hundreds of thousands of entries) must not block the UI
    nonisolated private static func aggregateOffMain(_ out: [String: Any], root: String) async -> FolderWalkResult {
        FolderWalkMath.aggregate((out["list"] as? [[String: Any]]) ?? [], root: root)
    }

    private func finish(_ w: Walk, _ res: FolderWalkResult?, _ err: String?) {
        running.removeAll { $0 === w }
        var rec: FolderSizeRecord?
        if let res {
            FolderSizeStore.shared.store(res, spec: w.target.spec, rootID: w.rootID, startedAt: w.startedAt ?? w.requestedAt)
            rec = FolderSizeStore.shared.lookup(spec: w.target.spec, path: w.target.path, id: w.rootID)
            failures[w.target] = nil; failedAt[w.target] = nil
        } else if let err {
            failures[w.target] = err; failedAt[w.target] = Date()
            engine?.addLog(.warn, L("计算文件夹大小失败：", "Couldn't calculate folder sizes: ") + "\(w.target.spec):\(w.target.path) — \(err)")
        }
        onEvent?(.finished(w.target, manual: w.manual, record: rec, error: res == nil ? (err ?? "?") : nil, totalsOnly: w.sizeOnly))
        pump()
    }
}

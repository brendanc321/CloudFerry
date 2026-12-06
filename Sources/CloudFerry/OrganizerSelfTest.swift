import AppKit

// Self-test for Organize: CLOUDFERRY_SELFTEST_ORGANIZE=<alias remote> with CLOUDFERRY_SECTION=organize, a test data
// dir and a temporary RCLONE_CONFIG only (never ~/.config). The alias must point into a temporary folder: the test
// writes its own fixtures there (duplicates under other names / folders, junk, nested empty folders, dated photos
// and videos with a sidecar and a name clash, big files, files to rename), scans, checks every tool's numbers,
// runs duplicates → trash, junk → trash, empty folders → trash, sort by date and a batch rename, and checks the
// files on disk after each. Also the pure helpers (probable duplicates, keep rules, time parsing, rename
// conflicts / swaps). CLOUDFERRY_SNAPSHOT_ORGANIZE=<dir>: PNGs of the page, the duplicates sheet and the
// sort-by-date preview. Prints ORGANIZE_OK / ORGANIZE_FAIL and exits.

@MainActor
enum OrganizerSelfTest {
    private static var started = false

    static func startIfRequested(_ vc: OrganizerVC) {
        let env = ProcessInfo.processInfo.environment
        guard isTestDataDir, !started, let remote = env["CLOUDFERRY_SELFTEST_ORGANIZE"],
              let cfg = env["RCLONE_CONFIG"], !cfg.hasPrefix(NSHomeDirectory() + "/.config") else { return }
        started = true
        Task { await run(vc, remote: remote, snaps: env["CLOUDFERRY_SNAPSHOT_ORGANIZE"]) }
    }

    // MARK: Fixtures

    private struct Fixture {
        let root: URL
        func url(_ rel: String) -> URL { root.appendingPathComponent(rel) }
        func write(_ rel: String, _ data: Data, _ date: Date? = nil) {
            let u = url(rel)
            try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: u)
            if let date { try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: u.path) }
        }
        func dir(_ rel: String) { try? FileManager.default.createDirectory(at: url(rel), withIntermediateDirectories: true) }
        func exists(_ rel: String) -> Bool { FileManager.default.fileExists(atPath: url(rel).path) }
        func data(_ rel: String) -> Data? { try? Data(contentsOf: url(rel)) }
        /// Everything under _CloudFerry-trash (relative to the stamp folders)
        func trashed() -> Set<String> {
            let t = url(OrgPath.localTrash)
            var out = Set<String>()
            for stamp in (try? FileManager.default.contentsOfDirectory(atPath: t.path)) ?? [] {
                let base = t.appendingPathComponent(stamp)
                if let e = FileManager.default.enumerator(atPath: base.path) { while let p = e.nextObject() as? String { out.insert(p) } }
            }
            return out
        }
    }

    private static func bytes(_ n: Int, seed: UInt8) -> Data {
        var d = Data(count: n)
        d.withUnsafeMutableBytes { raw in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var x = UInt32(seed) &* 2654435761 &+ 12345
            for i in 0..<n { x = x &* 1103515245 &+ 12345; p[i] = UInt8(truncatingIfNeeded: x >> 16) }
        }
        return d
    }

    private static func day(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12) -> Date {
        Calendar.current.date(from: DateComponents(year: y, month: m, day: d, hour: h))!
    }

    private static func build(_ f: Fixture) {
        let x = bytes(300_000, seed: 1), y = bytes(1_200_000, seed: 2)
        f.write("Photos/A/IMG_0001.JPG", x, day(2025, 1, 10))
        f.write("Backup/IMG_0001 copy.JPG", x, day(2025, 3, 1))
        f.write("Backup/old/IMG_0001.JPG", x, day(2025, 6, 1))
        f.write("clips/C0001.MP4", y, day(2025, 2, 2))
        f.write("Archive/C0001.MP4", y, day(2024, 12, 24))
        f.write("Photos/.DS_Store", bytes(6_148, seed: 3))
        f.write("Backup/._IMG_0001 copy.JPG", bytes(4_096, seed: 4))
        f.write("Docs/Thumbs.db", bytes(2_000, seed: 5))
        f.write("Docs/desktop.ini", bytes(120, seed: 6))
        f.write("Docs/report.pdf", bytes(50_000, seed: 7))
        f.write(".Spotlight-V100/Store-V2/a.db", bytes(9_000, seed: 8))
        f.write(".Spotlight-V100/Store-V2/b.db", bytes(9_001, seed: 9))
        f.write("OnlyJunk/.DS_Store", bytes(6_148, seed: 10))
        f.dir("Empty1")
        f.dir("Nested/a/b/c")
        f.write("Nested/a/keep.txt", bytes(1_000, seed: 11))
        f.dir("Deep/x/y")
        f.write("Big/master.mov", bytes(8_000_000, seed: 12))
        f.write("Big/raw.braw", bytes(6_000_000, seed: 13))
        f.write("Camera Roll/IMG_1001.JPG", bytes(80_000, seed: 14), day(2026, 11, 3, 10))
        f.write("Camera Roll/IMG_1002.JPG", bytes(80_001, seed: 15), day(2026, 11, 3, 11))
        f.write("Camera Roll/IMG_1003.HEIC", bytes(80_002, seed: 16), day(2026, 11, 4, 9))
        f.write("Camera Roll/C0005.MP4", bytes(400_000, seed: 17), day(2026, 12, 1, 18))
        f.write("Camera Roll/C0005M01.XML", bytes(3_000, seed: 18), day(2026, 12, 1, 18))
        f.write("Camera Roll/notes.txt", bytes(500, seed: 19), day(2026, 10, 1))
        f.write("Camera Roll/2026.11.03/IMG_1002.JPG", bytes(70_000, seed: 20), day(2026, 11, 3, 11))
        f.write("Rename/a.txt", bytes(101, seed: 21))
        f.write("Rename/b.txt", bytes(102, seed: 22))
        f.write("Rename/c.txt", bytes(103, seed: 23))
        f.write("Rename/keep.md", bytes(104, seed: 24))
    }

    // MARK: Run

    static func run(_ vc: OrganizerVC, remote: String, snaps: String?) async {
        let engine = vc.engine
        let store = vc.store
        var log: [String] = [], fails: [String] = []
        func check(_ ok: Bool, _ what: String) { if !ok { fails.append(what) } }
        func wait(_ secs: Double, _ cond: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(secs)
            while Date() < end { if cond() { return true }; try? await Task.sleep(nanoseconds: 100_000_000) }
            return cond()
        }
        func finish() -> Never {
            let ok = fails.isEmpty
            FileHandle.standardError.write(Data(((ok ? "ORGANIZE_OK " : "ORGANIZE_FAIL ") + log.joined(separator: " ")
                + (ok ? "" : " failures=[" + fails.joined(separator: "; ") + "]") + "\n").utf8))
            engine.shutdown()
            exit(ok ? 0 : 1)
        }
        func scanAndWait(_ label: String) async -> OrganizerStore.Analysis? {
            let before = store.resultsVersion
            store.startScan()
            guard await wait(90, { store.scanning == nil && store.analysis != nil && store.resultsVersion != before }) else {
                fails.append("\(label): scan timeout (\(store.scanError ?? "-"))"); return nil
            }
            return store.analysis
        }
        /// After an action the cached scan is updated and re-analysed in the background
        func settled(_ v: Int, _ done: @escaping (OrganizerStore.Analysis) -> Bool = { _ in true }) async -> OrganizerStore.Analysis? {
            _ = await wait(10, { store.resultsVersion != v && store.analysis.map(done) == true })
            return store.analysis
        }

        guard await wait(30, { engine.ready && engine.remote(named: remote) != nil }) else { fails.append("engine not ready"); finish() }
        guard let rootPath = await engine.localPath(remote: remote, path: ""),
              rootPath.hasPrefix("/private/tmp/") || rootPath.hasPrefix("/tmp/") || rootPath.hasPrefix(NSTemporaryDirectory()),
              !rootPath.hasPrefix("/Volumes") else { fails.append("remote is not an alias into a temporary folder"); finish() }
        let f = Fixture(root: URL(fileURLWithPath: rootPath))
        build(f)
        var changes: [[String]] = []
        let obs = NotificationCenter.default.addObserver(forName: .cfCloudChanged, object: nil, queue: .main) { n in
            changes.append(n.userInfo?["subtrees"] as? [String] ?? [])
        }
        defer { NotificationCenter.default.removeObserver(obs) }

        pureChecks(check)

        // 1) Scan the whole drive
        store.setScope(remote: remote, path: "")
        if let snaps, let w = vc.view.window, let cv = w.contentView {
            // the page before the first scan
            try? FileManager.default.createDirectory(atPath: snaps, withIntermediateDirectories: true)
            w.setContentSize(NSSize(width: 1180, height: 960))
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            render(cv, "\(snaps)/organize-unscanned-\(Loc.current.rawValue).png")
        }
        guard let a = await scanAndWait("scan1") else { finish() }
        check(!(store.current?.items.contains { OrgPath.isInLocalTrash($0.path) } ?? true), "scan includes the trash folder")
        check(a.dups.count == 2, "dup groups \(a.dups.count)")
        check(a.dupTrashCount == 3, "dup extra copies \(a.dupTrashCount)")
        check(a.allDupReclaim == 2 * 300_000 + 1_200_000, "dup reclaim \(a.allDupReclaim)")
        check(a.dups.allSatisfy { !$0.probable }, "local files have checksums")
        let keeps = Set(a.dups.map { $0.files[$0.keep].path })
        check(keeps == ["Photos/A/IMG_0001.JPG", "Archive/C0001.MP4"], "keep oldest \(keeps)")
        check(a.junk.count == 6, "junk \(a.junk.count): \(a.junk.map(\.path))")
        check(a.junk.contains { $0.path == ".Spotlight-V100" && $0.isDir }, "junk folder")
        check(a.junkBytes == 6_148 * 2 + 4_096 + 2_000 + 120 + 9_000 + 9_001, "junk bytes \(a.junkBytes)")
        check(a.empty.count == 6 && a.emptyTop == 3, "empty \(a.empty.count)/\(a.emptyTop): \(a.empty.map(\.path))")
        let depths = a.empty.map { OrgPath.depth($0.path) }
        check(depths.first == 4 && depths == depths.sorted(by: >), "empty deepest first \(depths)")
        check(a.large.first?.path == "Big/master.mov", "largest \(a.large.first?.path ?? "-")")
        let video = a.kinds[OrgKind.video.rawValue].bytes, photo = a.kinds[OrgKind.photo.rawValue].bytes
        check(video == 2 * 1_200_000 + 8_000_000 + 6_000_000 + 400_000, "video bytes \(video)")
        check(photo > 0 && photo < video, "photo bytes \(photo)")
        check(a.topFolders.first?.path == "Big", "top folder \(a.topFolders.first?.path ?? "-")")
        log.append("scan=\(store.current?.items.count ?? 0) quota=\(engine.quotas[remote]?.total ?? -1)")

        // Snapshots of the page, the duplicates sheet and the sort-by-date preview (before anything changes)
        if let snaps { await snapshots(vc, to: snaps, remote: remote) }

        // 2) A folder inside the scanned scope reuses the scan
        store.setScope(remote: remote, path: "Backup")
        check(store.current?.scope == "Backup" && store.current?.items.count == 4, "subset \(store.current?.items.count ?? -1)")
        // inside Backup only the two copies there are duplicates of each other
        check(await wait(5, { store.analysis?.dups.count == 1 && store.analysis?.dups.first?.files.count == 2 }), "subset dups \(store.analysis?.dups.count ?? -1)")
        store.setScope(remote: remote, path: "")
        guard await wait(5, { store.analysis?.dups.count == 2 }) else { fails.append("back to root"); finish() }

        // Browse open at the top of the same cloud: Organize's changes must reach it without a manual refresh
        let root = vc.view.window?.contentViewController as? RootSplitVC
        root?.selectSection(.browse)
        let browse = root?.currentVC as? BrowseVC
        browse?.reveal(remote: remote, path: "")
        check(await wait(20, { browse?.testLoaded == true && browse?.testEntries.contains { $0.name == ".Spotlight-V100" } == true }), "browse listing")
        root?.selectSection(.organize)

        // 3) Duplicates → trash (keep oldest)
        var v = store.resultsVersion
        let dupItems = a.dups.flatMap(\.toTrash)
        let r1 = await store.trash(dupItems, remote: remote, what: "Duplicates")
        check(r1.done == 3 && r1.failed.isEmpty, "dup trash \(r1.done) \(r1.failed)")
        check(f.exists("Photos/A/IMG_0001.JPG") && f.exists("Archive/C0001.MP4"), "kept copies")
        check(!f.exists("Backup/IMG_0001 copy.JPG") && !f.exists("Backup/old/IMG_0001.JPG") && !f.exists("clips/C0001.MP4"), "dups gone")
        let t1 = f.trashed()
        check(t1.contains("Backup/IMG_0001 copy.JPG") && t1.contains("clips/C0001.MP4"), "dups in trash folder \(t1.sorted().prefix(6))")
        guard let a2 = await settled(v, { $0.dups.isEmpty }) else { fails.append("after dups"); finish() }
        check(a2.dups.isEmpty, "dups left \(a2.dups.count)")
        check(a2.empty.contains { $0.path == "clips" } && a2.empty.contains { $0.path == "Backup/old" }, "emptied by dups \(a2.empty.map(\.path))")

        // 4) Junk → trash
        v = store.resultsVersion
        let r2 = await store.trash(a2.junk, remote: remote, what: "Junk")
        check(r2.done == 6 && r2.failed.isEmpty, "junk trash \(r2.done) \(r2.failed)")
        check(!f.exists(".Spotlight-V100") && !f.exists("Photos/.DS_Store") && !f.exists("Docs/Thumbs.db") && !f.exists("OnlyJunk/.DS_Store"), "junk gone")
        check(f.exists("Docs/report.pdf"), "report kept")
        check(f.trashed().contains(".Spotlight-V100/Store-V2/a.db"), "junk folder in trash")
        check(await wait(20, { browse?.testLoaded == true && browse?.testEntries.contains { $0.name == ".Spotlight-V100" } == false }), "browse saw the junk go")
        guard let a3 = await settled(v, { $0.junk.isEmpty }) else { fails.append("after junk"); finish() }
        check(a3.junk.isEmpty, "junk left")
        let expectEmpty: Set<String> = ["Empty1", "Nested/a/b/c", "Nested/a/b", "Deep", "Deep/x", "Deep/x/y", "clips", "Backup", "Backup/old", "OnlyJunk"]
        check(Set(a3.empty.map(\.path)) == expectEmpty, "empty after junk \(a3.empty.map(\.path).sorted())")
        check(a3.emptyTop == 6, "empty top \(a3.emptyTop)")

        // 5) Empty folders → trash (deepest first; rmdir refuses anything not empty)
        v = store.resultsVersion
        f.write("Deep/x/new-file.txt", bytes(10, seed: 30))   // arrived after the scan: Deep and Deep/x must stay
        let r3 = await store.trash(a3.empty, remote: remote, what: "Empty folders", emptyFolders: true)
        check(r3.done == 8 && r3.failed.count == 2, "empty trash \(r3.done) failed=\(r3.failed)")
        check(!f.exists("Empty1") && !f.exists("Nested/a/b") && !f.exists("Backup") && !f.exists("clips") && !f.exists("OnlyJunk") && !f.exists("Deep/x/y"), "empties gone")
        check(f.exists("Deep/x/new-file.txt") && f.exists("Nested/a/keep.txt"), "non-empty kept")
        check(f.trashed().contains("Nested/a/b/c"), "empty folder in trash")
        try? FileManager.default.removeItem(at: f.url("Deep"))   // tidy: not part of what follows
        _ = await settled(v)

        // 6) Sort by date (Camera Roll): 4 move, 1 name clash, notes.txt stays (photos & videos only)
        let sheet = OrgSortByDateSheet(engine: engine, remote: remote, folder: "Camera Roll")
        vc.presentAsSheet(sheet)
        guard await wait(20, { !sheet.loading && !sheet.plan.isEmpty }) else { fails.append("sort plan"); finish() }
        let plan = sheet.plan
        check(plan.count == 5, "plan \(plan.map { "\($0.item.name)>\($0.folder)" })")
        check(plan.filter { $0.conflict != nil }.map(\.item.name) == ["IMG_1002.JPG"], "plan conflict")
        check(plan.first { $0.item.name == "C0005M01.XML" }?.sidecarOf == "C0005.MP4", "sidecar")
        check(plan.first { $0.item.name == "IMG_1003.HEIC" }?.folder == "2026.11.04", "date folder")
        check(!plan.contains { $0.item.name == "notes.txt" }, "notes stays")
        let r4 = await sheet.execute()
        check(r4.done == 4 && r4.failed.isEmpty, "sort move \(r4.done) \(r4.failed)")
        check(f.exists("Camera Roll/2026.11.03/IMG_1001.JPG") && f.exists("Camera Roll/2026.11.04/IMG_1003.HEIC")
              && f.exists("Camera Roll/2026.12.01/C0005.MP4") && f.exists("Camera Roll/2026.12.01/C0005M01.XML"), "sorted files")
        check(f.exists("Camera Roll/IMG_1002.JPG") && f.data("Camera Roll/2026.11.03/IMG_1002.JPG")?.count == 70_000, "clash untouched")
        check(f.exists("Camera Roll/notes.txt"), "notes untouched")
        _ = await wait(20, { !sheet.loading })
        check(sheet.plan.count == 1, "replan after move \(sheet.plan.count)")
        sheet.dismiss(nil)

        // 7) Batch rename: prefix + numbering; a clash is flagged; then run it
        guard let list = await engine.listPath(remote: remote, path: "Rename") else { fails.append("list Rename"); finish() }
        let txt = list.filter { $0.ext == "txt" }
        let rn = BatchRenameVC(engine: engine, spec: remote, entries: txt.sorted { $0.name < $1.name }, siblings: list.map(\.name))
        vc.presentAsSheet(rn)
        var o = RenameOptions(); o.find = "b"; o.replace = "a"
        rn.setOptions(o)
        check(rn.rows.first { $0.entry.name == "b.txt" }?.conflict != nil, "clash with existing a.txt")
        o = RenameOptions(); o.prefix = "Trip_"; o.numbering = .after; o.start = 1; o.padding = 2; o.separator = "_"
        rn.setOptions(o)
        check(rn.rows.map(\.newName) == ["Trip_a_01.txt", "Trip_b_02.txt", "Trip_c_03.txt"], "rename preview \(rn.rows.map(\.newName))")
        let r5 = await rn.execute()
        check(r5.done == 3 && r5.failed.isEmpty, "rename \(r5.done) \(r5.failed)")
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: f.url("Rename").path)) ?? [])
        check(names == ["Trip_a_01.txt", "Trip_b_02.txt", "Trip_c_03.txt", "keep.md"], "renamed on disk \(names.sorted())")
        rn.dismiss(nil)

        // 8) A fresh scan agrees with the updated cache
        guard let a6 = await scanAndWait("scan2") else { finish() }
        check(a6.dups.isEmpty && a6.junk.isEmpty, "rescan dups/junk \(a6.dups.count)/\(a6.junk.count)")
        check(a6.empty.isEmpty, "rescan empty \(a6.empty.map(\.path))")
        check(store.current?.items.contains { $0.path == "Rename/Trip_b_02.txt" } == true, "rescan sees renames")

        // 8b) Duplicates / Large files are checked again right before they go: what changed since the scan stays
        let one = bytes(50_000, seed: 40), two = bytes(60_000, seed: 41)
        f.write("Verify/a/one.bin", one, day(2025, 1, 1)); f.write("Verify/b/one.bin", one, day(2025, 1, 2)); f.write("Verify/c/one.bin", one, day(2025, 1, 3))
        f.write("Verify/d/two.bin", two, day(2025, 1, 1)); f.write("Verify/e/two.bin", two, day(2025, 1, 2))
        f.write("Verify/big.bin", bytes(9_000_000, seed: 42))
        f.dir("Verify/e/empty"); f.dir("Verify/x-empty")
        guard let av = await scanAndWait("verify scan") else { finish() }
        guard let g1 = av.dups.first(where: { $0.files.first?.name == "one.bin" }), let g2 = av.dups.first(where: { $0.files.first?.name == "two.bin" }),
              let big = av.large.first, big.path == "Verify/big.bin", g1.files.count == 3 else { fails.append("verify fixtures \(av.dups.map { $0.files.map(\.path) })"); finish() }
        let g1go = g1.toTrash, g1keep = g1.files[g1.keep], g2go = g2.toTrash, g2keep = g2.files[g2.keep]
        f.write(g1go[0].path, bytes(50_000, seed: 43))                    // edited since: same size, other content
        try? FileManager.default.removeItem(at: f.url(g2keep.path))      // the copy that should stay is gone
        f.write(big.path, bytes(9_000_000, seed: 44))                     // replaced by a new version
        var kept: [String: OrgItem] = [:]
        for it in g1go { kept[it.path] = g1keep }
        for it in g2go { kept[it.path] = g2keep }
        let rv = await store.trash(g1go + g2go, remote: remote, what: "Duplicates", check: .duplicates(kept: kept))
        check(rv.done == 1 && Set(rv.changed) == Set([g1go[0].path] + g2go.map(\.path)) && rv.failed.isEmpty,
              "verify dups done=\(rv.done) changed=\(rv.changed) failed=\(rv.failed)")
        check(f.exists(g1go[0].path) && !f.exists(g1go[1].path) && f.exists(g1keep.path) && g2go.allSatisfy { f.exists($0.path) }, "verify dups on disk")
        check(store.current?.isStale == true, "stale after a changed duplicate")
        check(await wait(3, { !vc.testReviewEnabled && vc.testStaleBanner }), "stale: review off + banner")
        if let snaps, let cv = vc.view.window?.contentView {
            if let sv = vc.view as? NSScrollView { sv.contentView.scroll(to: .zero); sv.reflectScrolledClipView(sv.contentView) }
            try? await Task.sleep(nanoseconds: 600_000_000)
            render(cv, "\(snaps)/organize-stale-\(Loc.current.rawValue).png")
        }
        let rl = await store.trash([big], remote: remote, what: "Large files", check: .unchanged)
        check(rl.done == 0 && rl.changed == [big.path] && f.exists(big.path), "verify large \(rl.done) \(rl.changed)")

        // 8c) A rescan clears it; a transfer in the queue keeps Organize away from its folders
        guard await scanAndWait("verify rescan") != nil else { finish() }
        let cleared = await wait(3, { vc.testReviewEnabled && !vc.testStaleBanner })
        check(store.current?.isStale != true && cleared, "rescan clears stale")
        var job = TransferJob(sourceFs: "\(remote):Verify/e", sourceLabel: "x", destFs: NSTemporaryDirectory() + "cf-organize-selftest-none",
                              destLabel: "", direction: .download, presetName: "t", settings: engine.settings)
        job.status = .paused
        engine.jobs.append(job)
        let items = store.current?.items ?? []
        if let eFile = items.first(where: { $0.path == "Verify/e/two.bin" }), let vDir = items.first(where: { $0.path == "Verify" }),
           let aFile = items.first(where: { $0.path == "Verify/a/one.bin" }), let bigNow = items.first(where: { $0.path == "Verify/big.bin" }) {
            let rb = await store.trash([eFile, vDir, aFile], remote: remote, what: "Busy")
            check(rb.done == 1 && Set(rb.busy) == ["Verify/e/two.bin", "Verify"] && f.exists("Verify/e/two.bin") && !f.exists("Verify/a/one.bin"),
                  "busy trash done=\(rb.done) busy=\(rb.busy)")
            let rm = await store.move([(eFile, "Verify/e2/two.bin"), (bigNow, "Verify/e/big.bin")], remote: remote, what: "Busy")
            check(rm.done == 0 && rm.busy.count == 2 && f.exists("Verify/big.bin") && !f.exists("Verify/e2"), "busy move done=\(rm.done) busy=\(rm.busy)")
        } else { fails.append("busy fixtures") }
        let emptySheet = OrgListSheet(engine: engine, remote: remote, tool: .empty)
        vc.presentAsSheet(emptySheet)
        check(await wait(5, { emptySheet.shownPaths.contains("Verify/x-empty") }) && !emptySheet.shownPaths.contains("Verify/e/empty"),
              "busy folder left out of empty folders \(emptySheet.shownPaths)")
        emptySheet.dismiss(nil)
        engine.jobs.removeAll { $0.id == job.id }

        // 8d) Stale when an upload into the scope finishes, or Browse changes something there (not Shared with me)
        guard await scanAndWait("stale rescan") != nil else { finish() }
        var done = TransferJob(sourceFs: "/private/tmp/cf-organize-selftest-src", sourceLabel: "x", destFs: "\(remote):Verify/a",
                               destLabel: "", direction: .upload, presetName: "t", settings: engine.settings)
        done.status = .completed; done.finishedAt = Date()
        engine.jobs.append(done)
        check(await wait(5, { store.current?.isStale == true }), "stale after a finished upload")
        engine.jobs.removeAll { $0.id == done.id }
        guard await scanAndWait("stale rescan 2") != nil else { finish() }
        store.noteBrowseChange(spec: remote + ",shared_with_me=true", dirs: ["Verify"], subtrees: [])
        check(store.current?.isStale != true, "shared-with-me change ignored")
        store.noteBrowseChange(spec: remote, dirs: ["Verify/x-empty"], subtrees: [])
        check(store.current?.isStale == true, "stale after a Browse change")

        // 8e) Batch rename never replaces anything; a swap whose first half fails gives the names back
        f.write("Rename2/p.txt", bytes(201, seed: 50)); f.write("Rename2/m.txt", bytes(202, seed: 51)); f.write("Rename2/n.txt", bytes(203, seed: 52))
        guard let l2 = await engine.listPath(remote: remote, path: "Rename2"),
              let ep = l2.first(where: { $0.name == "p.txt" }), let em = l2.first(where: { $0.name == "m.txt" }), let en = l2.first(where: { $0.name == "n.txt" })
        else { fails.append("list Rename2"); finish() }
        var rows = RenamePlanner.plan([ep], include: [true], siblings: l2.map(\.name), options: RenameOptions())
        rows[0].newName = "q.txt"
        f.write("Rename2/q.txt", bytes(204, seed: 53))                     // appeared after the preview was made
        let rq = await store.rename(RenamePlanner.steps(rows), spec: remote)
        check(rq.done == 0 && rq.failed == ["Rename2/p.txt"] && f.data("Rename2/q.txt") == bytes(204, seed: 53) && f.exists("Rename2/p.txt"),
              "rename onto an existing name done=\(rq.done) failed=\(rq.failed)")
        let lock = f.url("Rename2/m.txt").path
        try? FileManager.default.setAttributes([.immutable: true], ofItemAtPath: lock)   // m.txt can't be renamed
        var sw = RenamePlanner.plan([em, en], include: [true, true], siblings: l2.map(\.name), options: RenameOptions())
        sw[0].newName = "n.txt"; sw[1].newName = "m.txt"
        let rs = await store.rename(RenamePlanner.steps(sw), spec: remote)
        try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: lock)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: f.url("Rename2").path)) ?? []
        check(rs.done == 0 && Set(rs.failed) == ["Rename2/m.txt", "Rename2/n.txt"] && f.data("Rename2/m.txt") == bytes(202, seed: 51)
              && f.data("Rename2/n.txt") == bytes(203, seed: 52) && !left.contains { $0.hasPrefix(".cf-rename-") },
              "swap with a failed half done=\(rs.done) failed=\(rs.failed) left=\(left.sorted())")
        // and a swap that works
        let rs2 = await store.rename(RenamePlanner.steps(sw), spec: remote)
        check(rs2.done == 2 && rs2.failed.isEmpty && f.data("Rename2/n.txt") == bytes(202, seed: 51) && f.data("Rename2/m.txt") == bytes(203, seed: 52),
              "swap done=\(rs2.done) failed=\(rs2.failed)")
        log.append("verified=\(rv.changed.count + rl.changed.count) busy=2")
        // tidy: the steps below expect the top level as it was
        try? FileManager.default.removeItem(at: f.url("Verify")); try? FileManager.default.removeItem(at: f.url("Rename2"))

        // 9) A scan that grows too big stops, keeps what it has and says so (empty folders can't be judged then)
        OrganizerStore.maxItems = 8
        if let at = await scanAndWait("truncated") {
            check(store.current?.truncated == true && store.scanError != nil && at.empty.isEmpty, "truncated scan \(store.current?.items.count ?? -1)")
        }
        OrganizerStore.maxItems = 600_000
        _ = await scanAndWait("scan3")

        // 10) Trash size, then Empty Trash (permanent; only CloudFerry's own trash folder on this test cloud)
        store.refreshTrash(remote)
        check(await wait(10, { (store.trashBytes[remote] ?? 0) > 0 }), "trash size \(store.trashBytes[remote] ?? -1)")
        let emptied = await store.emptyTrash(remote)
        check(emptied && !f.exists(OrgPath.localTrash), "empty trash")
        check(changes.count >= 6 && changes[0].count == 3, "browse notifications \(changes.count)")
        let cacheFiles = (try? FileManager.default.contentsOfDirectory(atPath: AppPaths.supportDir.appendingPathComponent("organize").path)) ?? []
        check(!cacheFiles.isEmpty, "scan cache on disk")
        log.append("dups=3 junk=6 empty=\(r3.done) sorted=\(r4.done) renamed=\(r5.done) notifications=\(changes.count)")
        finish()
    }

    // MARK: Pure helpers

    private static func pureChecks(_ check: (Bool, String) -> Void) {
        func it(_ p: String, _ s: Int64, _ md5: String? = nil, _ t: Date? = nil, dir: Bool = false) -> OrgItem {
            OrgItem(path: p, size: s, isDir: dir, modTime: t, md5: md5, mime: nil, id: nil)
        }
        // probable duplicates (no checksum), Google Docs and empty files are skipped
        var items = [it("a/x.mov", 100), it("b/X.MOV", 100), it("c/x.mov", 101), it("d/y.txt", 0), it("e/y.txt", 0)]
        items.append(OrgItem(path: "f/doc", size: -1, isDir: false, modTime: nil, md5: nil, mime: "application/vnd.google-apps.document", id: nil))
        items.append(OrgItem(path: "g/doc", size: -1, isDir: false, modTime: nil, md5: nil, mime: "application/vnd.google-apps.document", id: nil))
        let d = OrgAnalysis.duplicates(items)
        check(d.count == 1 && d[0].probable && d[0].files.count == 2, "probable dups \(d.map { $0.files.map(\.path) })")
        // keep rules
        let t0 = Date(timeIntervalSince1970: 1_000), t1 = Date(timeIntervalSince1970: 2_000)
        let files = [it("deep/er/f.jpg", 5, "h", t0), it("f.jpg", 5, "h", t1)]
        check(OrgAnalysis.keepIndex(files, .oldest) == 0 && OrgAnalysis.keepIndex(files, .newest) == 1
              && OrgAnalysis.keepIndex(files, .shortestPath) == 1, "keep rules")
        // times
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime]
        let want = iso.date(from: "2026-12-05T17:59:43-05:00")!.timeIntervalSince1970 + 0.313869223
        check(abs((OrgTime.parse("2026-12-05T17:59:43.313869223-05:00")?.timeIntervalSince1970 ?? 0) - want) < 0.0001, "rfc3339")
        check(OrgTime.parse("2026-11-03T10:00:00Z")?.timeIntervalSince1970 == iso.date(from: "2026-11-03T10:00:00Z")?.timeIntervalSince1970, "rfc3339 Z")
        let exif = OrgAnalysis.parseExifTime("2026:12:05 14:03:22")
        let c = exif.map { Calendar.current.dateComponents([.year, .month, .day, .hour], from: $0) }
        check(c?.year == 2026 && c?.month == 12 && c?.day == 5 && c?.hour == 14, "exif time")
        check(OrgAnalysis.DateFolderFormat.yearMonth.folder(for: exif ?? Date()) == "2026/12", "year/month")
        // sidecars
        check(OrgAnalysis.sidecarMatches("c0001m01", "c0001", "C0001.MP4") && OrgAnalysis.sidecarMatches("img_1.cr3", "img_1", "IMG_1.CR3")
              && !OrgAnalysis.sidecarMatches("img_10", "img_1", "IMG_1.JPG"), "sidecar match")
        // empty folders: topmost
        let e = OrgAnalysis.emptyFolders([it("s", 0, dir: true), it("s/a", 0, dir: true), it("s/a/b", 0, dir: true), it("s/k", 0, dir: true), it("s/k/f", 1)], scope: "s")
        check(e.map(\.path) == ["s/a/b", "s/a"] && OrgAnalysis.topmostEmpty(e).map(\.path) == ["s/a"], "empty topmost \(e.map(\.path))")
        // rename: same new name twice, a swap goes through temporary names
        let ents = [RemoteEntry(name: "a.txt", path: "r/a.txt", size: 1, isDir: false, modTime: nil),
                    RemoteEntry(name: "b.txt", path: "r/b.txt", size: 1, isDir: false, modTime: nil)]
        var o = RenameOptions(); o.numbering = .replace; o.baseName = "x"; o.padding = 1; o.start = 1
        let dupe = RenamePlanner.plan(ents, include: [true, true], siblings: ["a.txt", "b.txt"], options: { var p = o; p.numbering = .none; p.find = "a"; p.replace = "b"; return p }())
        check(dupe[0].conflict != nil, "rename onto a staying name")
        let numbered = RenamePlanner.plan(ents, include: [true, true], siblings: ["a.txt", "b.txt"], options: o)
        check(numbered.map(\.newName) == ["x_1.txt", "x_2.txt"] && numbered.allSatisfy { $0.conflict == nil }, "numbered \(numbered.map(\.newName))")
        var swap = RenamePlanner.plan(ents, include: [true, true], siblings: ["a.txt", "b.txt"], options: RenameOptions())
        swap[0].newName = "b.txt"; swap[1].newName = "a.txt"
        let steps = RenamePlanner.steps(swap)
        check(steps.count == 4 && steps[0].to.hasPrefix(".cf-rename-") && steps[2].to == "b.txt" && steps[3].to == "a.txt", "swap steps")
        var dateOpt = RenameOptions(); dateOpt.datePosition = .before; dateOpt.compactDate = true
        let dated = RenamePlanner.newName(RemoteEntry(name: "clip.mov", path: "clip.mov", size: 1, isDir: false, modTime: OrgTime.parse("2026-12-05T12:00:00Z")), dateOpt, number: 1)
        check(dated.hasPrefix("2026120") && dated.hasSuffix(" clip.mov"), "date prefix \(dated)")
    }

    // MARK: Snapshots

    static func render(_ v: NSView, _ path: String) {
        v.layoutSubtreeIfNeeded()
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds), let out = v.bitmapImageRepForCachingDisplay(in: v.bounds),
              let ctx = NSGraphicsContext(bitmapImageRep: out) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        v.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            NSRect(origin: .zero, size: v.bounds.size).fill()
        }
        rep.draw(in: NSRect(origin: .zero, size: v.bounds.size), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
        try? out.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    private static func snapshots(_ vc: OrganizerVC, to dir: String, remote: String) async {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let lang = Loc.current.rawValue
        guard let w = vc.view.window else { return }
        w.setContentSize(NSSize(width: 1180, height: 960))
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        if let cv = w.contentView { render(cv, "\(dir)/organize-\(lang).png") }
        // the rest of the cards
        if let sv = vc.view as? NSScrollView, let doc = sv.documentView, let cv = w.contentView {
            doc.layoutSubtreeIfNeeded()
            sv.contentView.scroll(to: NSPoint(x: 0, y: max(0, doc.bounds.height - sv.contentView.bounds.height)))
            sv.reflectScrolledClipView(sv.contentView)
            try? await Task.sleep(nanoseconds: 400_000_000)
            render(cv, "\(dir)/organize-bottom-\(lang).png")
            sv.contentView.scroll(to: .zero); sv.reflectScrolledClipView(sv.contentView)
        }
        let dups = OrgDuplicatesSheet(engine: vc.engine, remote: remote)
        vc.presentAsSheet(dups)
        try? await Task.sleep(nanoseconds: 900_000_000)
        render(dups.view, "\(dir)/organize-duplicates-\(lang).png")
        dups.dismiss(nil)
        try? await Task.sleep(nanoseconds: 500_000_000)
        let sort = OrgSortByDateSheet(engine: vc.engine, remote: remote, folder: "Camera Roll")
        vc.presentAsSheet(sort)
        let end = Date().addingTimeInterval(15)
        while (sort.loading || sort.plan.isEmpty) && Date() < end { try? await Task.sleep(nanoseconds: 100_000_000) }
        try? await Task.sleep(nanoseconds: 500_000_000)
        render(sort.view, "\(dir)/organize-sortbydate-\(lang).png")
        sort.dismiss(nil)
        let list = OrgListSheet(engine: vc.engine, remote: remote, tool: .junk)
        vc.presentAsSheet(list)
        try? await Task.sleep(nanoseconds: 700_000_000)
        render(list.view, "\(dir)/organize-junk-\(lang).png")
        list.dismiss(nil)
        try? await Task.sleep(nanoseconds: 500_000_000)
        FileHandle.standardError.write(Data("ORGANIZE_SNAPSHOTS \(dir)\n".utf8))
    }
}

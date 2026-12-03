import AppKit

// Self-test for automatic folder sizes: CLOUDFERRY_SELFTEST_SIZES=<alias remote>, only with CLOUDFERRY_DATA_DIR and a
// temporary RCLONE_CONFIG (BrowseVC.startTestHooks checks both). Everything happens on local fake remotes.
//   Phase 1: walk math (Docs, duplicate folder names, shortcuts), store rules (walk/upload race → outdated, moved
//            subtrees dropped, newer records kept, path index after a reload), the planner (top of a cloud is never
//            walked as a whole; duplicates / shortcuts never requested), sums == du-style sums on disk for every
//            folder, persistence, selection stability, targeted invalidation (new folder, finished upload seen
//            through engine.uiChange) marking only the changed chain outdated, automatic walks waiting during a
//            transfer + "Calculate now", big folders held, the aged delete total, reveal (notification, file, gone).
//            With CLOUDFERRY_SELFTEST_SIZES_SLOW=<slow http remote>: navigating away stops the rc job (job/list), and
//            a listing that grows past FolderSizer.maxListed falls back to operations/size.
//   Phase 2 (CLOUDFERRY_SELFTEST_SIZES_PHASE=2, same data dir = a real relaunch): the cache came back from disk, a
//            reveal posted before the engine was ready still lands, and the numbers are on screen at once without
//            walking again.
// Prints SIZES_OK / SIZES_FAIL on stderr and exits.

extension BrowseVC {
    func runSizesSelfTest(remote: String, phase: Int, slow: String?) async {
        let t0 = Date()
        var log: [String] = []
        var fails: [String] = []
        func check(_ ok: Bool, _ what: String) { if !ok { fails.append(what) } }
        func finish() -> Never {
            let ok = fails.isEmpty
            let line = (ok ? "SIZES_OK " : "SIZES_FAIL ") + "phase=\(phase) " + log.joined(separator: " ")
                + (ok ? "" : " failures=[" + fails.joined(separator: "; ") + "]") + String(format: " t=%.1fs\n", Date().timeIntervalSince(t0))
            FileHandle.standardError.write(Data(line.utf8))
            FolderSizeStore.shared.flush(wait: true)
            engine.shutdown()
            exit(ok ? 0 : 1)
        }
        func wait(_ secs: Double, _ cond: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(secs)
            while Date() < end {
                if cond() { return true }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            return cond()
        }
        func pause(_ secs: Double) async { try? await Task.sleep(nanoseconds: UInt64(secs * 1e9)) }
        let store = FolderSizeStore.shared, sizer = FolderSizer.shared
        func rec(_ p: String, _ spec: String? = nil) -> FolderSizeRecord? { store.lookup(spec: spec ?? remote, path: p, id: nil) }
        func current(_ p: String) -> Bool { rec(p).map { !$0.isOutdated } ?? false }
        func idle(_ spec: String) -> Bool { sizer.pending.allSatisfy { $0.target.spec != spec } }
        func at(_ spec: String, _ p: String) -> Bool { testLoaded && testLocation?.spec == spec && testLocation?.path == p }
        func open(_ spec: String, _ p: String) async -> Bool {
            reveal(remote: spec, path: p)
            return await wait(30) { at(spec, p) }
        }
        /// List the open folder again (open() returns at once when we're already there)
        func relist() async -> Bool {
            var n = 0
            onTestListed = { _ in n += 1 }
            testReload()
            let ok = await wait(20) { n > 0 }
            onTestListed = nil
            return ok
        }
        let expectURL = AppPaths.supportDir.appendingPathComponent("sizes-selftest-expect.json")
        let markURL = AppPaths.supportDir.appendingPathComponent("sizes-selftest-watermark.txt")
        // Phase 2: ask for a folder right at launch, before the engine has listed its clouds (it must still land)
        let readyAtEarlyReveal = engine.ready
        var early: String?
        if phase == 2, let d = try? Data(contentsOf: expectURL), let e = try? JSONDecoder().decode([String: Int64].self, from: d) {
            early = e.keys.filter { !$0.isEmpty && !$0.contains("/") }.sorted().first
            if let early { NotificationCenter.default.post(name: .cfRevealInBrowse, object: nil, userInfo: ["remote": remote, "path": early]) }
        }

        guard await wait(30, { self.engine.ready && self.engine.remote(named: remote) != nil }) else { fails.append("engine not ready"); finish() }
        guard let base = await engine.localPath(remote: remote, path: "") else { fails.append("\(remote) is not an alias remote"); finish() }
        let fm = FileManager.default
        /// du-style: apparent sizes of every regular file under root/rel
        func du(_ rel: String, in root: String? = nil) -> (bytes: Int64, files: Int) {
            let top = root ?? base
            let url = URL(fileURLWithPath: rel.isEmpty ? top : top + "/" + rel)
            var b: Int64 = 0, n = 0
            if let en = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) {
                for case let f as URL in en {
                    let v = try? f.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    if v?.isRegularFile == true { b += Int64(v?.fileSize ?? 0); n += 1 }
                }
            }
            return (b, n)
        }
        func allDirs() -> [String] {
            var out: [String] = []
            if let en = fm.enumerator(atPath: base) {
                while let rel = en.nextObject() as? String {
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: base + "/" + rel, isDirectory: &isDir), isDir.boolValue { out.append(rel) }
                }
            }
            return out
        }
        func children(_ d: String, dirs wantDirs: Bool) -> [String] {
            ((try? fm.contentsOfDirectory(atPath: base + "/" + d)) ?? []).sorted().filter { n in
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: base + "/" + d + "/" + n, isDirectory: &isDir) && isDir.boolValue == wantDirs
            }
        }

        // ── Phase 2: after a relaunch ────────────────────────────────────────────────────────────────────
        if phase == 2 {
            guard let d = try? Data(contentsOf: expectURL), let expect = try? JSONDecoder().decode([String: Int64].self, from: d) else {
                fails.append("no phase-1 expectations"); finish()
            }
            // Straight from folder-sizes.json, before anything could walk
            let restored = expect.filter { rec($0.key)?.bytes == $0.value }.count
            check(restored == expect.count, "cache restored \(restored)/\(expect.count)")
            log.append("restored=\(restored)/\(expect.count)")
            // The upload watermark came back from disk too (a nil mark on the first engine tick would re-absorb old uploads)
            if let t = (try? String(contentsOf: markURL, encoding: .utf8)).flatMap(Double.init) {
                let got = store.uploadWatermark?.timeIntervalSinceReferenceDate ?? 0
                check(abs(got - t) < 0.01, "upload watermark restored (\(got) vs \(t))")
                log.append("watermark=\(abs(got - t) < 0.01)")
            } else { fails.append("no saved watermark") }
            // The reveal posted at launch landed, and that folder's number is there at once (opened by path)
            if let early {
                let landed = await wait(30) { at(remote, early) }
                check(landed, "reveal posted before the engine was ready (at \(String(describing: testLocation)))")
                check(testSizeStatus().contains(Format.bytes(expect[early] ?? -1)), "status after early reveal '\(testSizeStatus())'")
                log.append("earlyReveal=\(landed) engineReadyThen=\(readyAtEarlyReveal)")
            } else { fails.append("no top folder for the early reveal") }
            check(await open(remote, ""), "phase2 list")
            let top = expect.filter { !$0.key.isEmpty && !$0.key.contains("/") }
            let shown = top.filter { testSizeText($0.key) == Format.bytes($0.value) }.count
            check(shown == top.count, "shown at once \(shown)/\(top.count)")
            await pause(1)
            check(idle(remote), "walked again although the cache was fresh")
            log.append("shownInstantly=\(shown)/\(top.count) noRewalk=\(idle(remote))")
            finish()
        }

        // ── 0) Pure math ───────────────────────────────────────────────────────────────────────────────────
        // Docs (Size -1) count as sizeless; sizes the backend reports for folders are ignored
        let synth: [[String: Any]] = [
            ["Path": "A", "IsDir": true, "Size": 64, "ID": "idA"],
            ["Path": "A/x.bin", "IsDir": false, "Size": 100],
            ["Path": "A/B", "IsDir": true, "Size": -1],
            ["Path": "A/B/y.bin", "IsDir": false, "Size": 23],
            ["Path": "A/B/doc", "IsDir": false, "Size": -1],
            ["Path": "C", "IsDir": true],
            ["Path": "top.bin", "IsDir": false, "Size": 7],
        ]
        let agg = FolderWalkMath.aggregate(synth, root: "")
        let sub = FolderWalkMath.aggregate(synth.filter { ($0["Path"] as? String ?? "").hasPrefix("A/") }, root: "A")
        var mathOK = agg.dirs[""] == FolderAgg(bytes: 130, files: 3, sizeless: 1)
            && agg.dirs["A"] == FolderAgg(bytes: 123, files: 2, sizeless: 1)
            && agg.dirs["A/B"] == FolderAgg(bytes: 23, files: 1, sizeless: 1)
            && agg.dirs["C"] == FolderAgg() && agg.ids["A"] == "idA" && agg.ambiguous.isEmpty
            && sub.dirs["A"] == FolderAgg(bytes: 123, files: 2, sizeless: 1) && sub.dirs[""] == nil
        // Two folders named "D" (Drive allows it): neither they nor anything inside gets a number; the top stays exact
        let dup = FolderWalkMath.aggregate([
            ["Path": "D", "IsDir": true, "ID": "d1"], ["Path": "D", "IsDir": true, "ID": "d2"],
            ["Path": "D/E", "IsDir": true], ["Path": "D/E/f", "IsDir": false, "Size": 5], ["Path": "D/g", "IsDir": false, "Size": 6],
            ["Path": "K", "IsDir": true], ["Path": "K/h", "IsDir": false, "Size": 1],
        ], root: "")
        mathOK = mathOK && dup.ambiguous == ["D", "D/E"] && dup.dirs[""] == FolderAgg(bytes: 12, files: 3, sizeless: 0)
        // Shortcuts (composite ID) are left out of a folder's own files, like a walk with skip_shortcuts
        let own = FolderWalkMath.filesOnly([
            RemoteEntry(name: "a", path: "a", size: 10, isDir: false, modTime: nil),
            RemoteEntry(name: "s", path: "s", size: 99, isDir: false, modTime: nil, fileID: "short\ttarget"),
            RemoteEntry(name: "doc", path: "doc", size: -1, isDir: false, modTime: nil),
        ])
        mathOK = mathOK && own == FolderAgg(bytes: 10, files: 1, sizeless: 1)
        check(mathOK, "aggregate math (dup=\(dup.ambiguous.sorted()) own=\(own))")
        log.append("math=\(mathOK)")

        // ── 0b) Store rules on a throwaway spec ────────────────────────────────────────────────────────────
        do {
            let s = "__selftest_store__", now = Date()
            func r(_ p: String) -> FolderSizeRecord? { store.lookup(spec: s, path: p, id: nil) }
            let walk = FolderWalkResult(root: "", dirs: ["": FolderAgg(bytes: 30, files: 3), "A": FolderAgg(bytes: 20, files: 2),
                                                         "A/B": FolderAgg(bytes: 10, files: 1), "A/C": FolderAgg(bytes: 5, files: 1),
                                                         "Z": FolderAgg(bytes: 10, files: 1)],
                                        ids: [:], entries: 8, finishedAt: now)
            // A walk started at now-10; an upload into A/B finished at now-5 and A/C was moved away at now-4:
            // the walk can't have seen either, so A/B's chain is outdated and A/C is dropped. Z is untouched.
            store.invalidate(spec: s, dirs: ["A/B"], before: now.addingTimeInterval(-5))
            store.invalidate(spec: s, dirs: ["A"], subtrees: ["A/C"], before: now.addingTimeInterval(-4))
            store.store(walk, spec: s, rootID: nil, startedAt: now.addingTimeInterval(-10))
            let race = r("A/B")?.isOutdated == true && r("A")?.isOutdated == true && r("")?.isOutdated == true
                && r("A/C") == nil && r("Z")?.isOutdated == false && r("Z")?.computedAt == now.addingTimeInterval(-10)
            // A later walk (started now-2, after the changes) is current again
            store.store(walk, spec: s, rootID: nil, startedAt: now.addingTimeInterval(-2))
            let healed = r("A/B")?.isOutdated == false && r("")?.isOutdated == false && r("A/C")?.bytes == 5
            // An older walk never replaces a newer current number
            store.storeSingle(spec: s, path: "Z", id: nil, FolderAgg(bytes: 11, files: 1), at: now)
            store.store(walk, spec: s, rootID: nil, startedAt: now.addingTimeInterval(-60))
            let newerKept = r("Z")?.bytes == 11
            // Folders known by ID are found by path too (reveal / Recent backups), also after a reload from disk
            let idWalk = FolderWalkResult(root: "", dirs: ["": FolderAgg(bytes: 1, files: 1), "Q": FolderAgg(bytes: 1, files: 1)],
                                          ids: ["Q": "idQ"], entries: 2, finishedAt: now)
            store.store(idWalk, spec: s, rootID: nil, startedAt: now)
            store.reloadFromDisk()
            let indexed = r("Q")?.id == "idQ" && store.idForPath(spec: s, path: "Q") == "idQ"
                && store.lookup(spec: s, path: "Q", id: "otherID") == nil
            let ok = race && healed && newerKept && indexed
            check(ok, "store rules race=\(race) healed=\(healed) newerKept=\(newerKept) indexed=\(indexed)")
            log.append("storeRules=\(ok)")
        }

        // ── 1) Top of the cloud: each top folder walked on its own, the total derived (never one walk of "") ──
        var walked: [String] = []
        onTestSizerFinished = { t, _, _ in if t.spec == remote { walked.append(t.path) } }
        var sawProgress = ""
        guard await open(remote, "") else { fails.append("list root"); finish() }
        check(await wait(120) {
            let s = self.testSizeStatus()
            if sawProgress.isEmpty, s.contains(L("正在计算文件夹大小（", "Sizing ")) { sawProgress = s }
            return rec("") != nil && idle(remote)
        }, "walk root")
        let dirs = allDirs()
        var bad = 0
        for d in [""] + dirs {
            let want = du(d), got = rec(d)
            if got?.bytes != want.bytes || got?.files != want.files {
                bad += 1
                if bad <= 5 { fails.append("size '\(d)' got=\(got?.bytes ?? -1)/\(got?.files ?? -1) want=\(want.bytes)/\(want.files)") }
            }
        }
        let topDirs = testEntries.filter(\.isDir)
        check(!walked.contains(""), "the top was walked as a whole \(walked)")
        check(Set(walked).isSuperset(of: topDirs.map(\.path)), "every top folder walked \(walked.count)/\(topDirs.count)")
        // "Sizing 3 of 8 folders…" while it works
        let progressOK = sawProgress.range(of: L(#"（\d+ / \d+）"#, #"Sizing \d+ of \d+ folders"#), options: .regularExpression) != nil
        check(progressOK, "progress text '\(sawProgress)'")
        let shownOK = topDirs.allSatisfy { testSizeText($0.path) == Format.bytes(du($0.path).bytes) }
        check(shownOK, "sizes on screen")
        let total = du("")
        check(testSizeStatus().contains(Format.bytes(total.bytes)), "status total '\(testSizeStatus())'")
        log.append("folders=\(dirs.count + 1) mismatches=\(bad) total=\(total.bytes) files=\(total.files) walks=\(walked.count) rootWalked=\(walked.contains(""))")
        log.append("progress='\(sawProgress)'")
        onTestSizerFinished = nil

        // Delete confirmation names what goes and how much (everything at the top = the folder's total), not approximate
        let summary = deleteSummary(testEntries, drive: false)
        let named = testEntries.prefix(5).allSatisfy { summary.body.contains($0.name) }
        let more = testEntries.count > 5 ? summary.body.contains(L("还有 \(testEntries.count - 5) 项", "and \(testEntries.count - 5) more")) : true
        let delOK = named && more && summary.body.contains(Format.bytes(total.bytes)) && !summary.body.contains(L("至少", "At least"))
            && !summary.body.contains(L("合计约", "About"))
        check(delOK, "delete summary '\(summary.body.prefix(160))'")
        log.append("deleteSummary=\(delOK)")

        // Planner decisions (nothing is requested): duplicates and shortcuts never; at the top each folder on its own;
        // inside a folder with many unsized subfolders, one walk of that folder
        func dir(_ p: String, _ id: String? = nil) -> RemoteEntry {
            RemoteEntry(name: (p as NSString).lastPathComponent, path: p, size: 0, isDir: true, modTime: nil, fileID: id)
        }
        let planTop = testPlanTargets([dir("cf-plan-dup", "d1"), dir("cf-plan-dup", "d2"), dir("cf-plan-short", "s\tt"),
                                       dir("cf-plan-a"), dir("cf-plan-b")], at: "")
        let planIn = testPlanTargets(["a", "b", "c", "d"].map { dir("cf-plan-x/" + $0) }, at: "cf-plan-x")
        let planOK = Set(planTop) == ["cf-plan-a", "cf-plan-b"] && planIn == ["cf-plan-x"]
        check(planOK, "planner top=\(planTop) inside=\(planIn)")
        log.append("planner=\(planOK)")

        // ── 2) Persistence: write, forget, read back from disk ─────────────────────────────────────────────
        store.reloadFromDisk()
        let persisted = ([""] + dirs).allSatisfy { rec($0)?.bytes == du($0).bytes }
        check(persisted, "persist")
        log.append("persisted=\(persisted) records=\(store.count)")

        // ── 3) Selection follows the item (stable ID) through re-sorts, refresh, view switch, Up, Back ─────
        testSetGrid(false)
        testSort("name", ascending: true)
        guard topDirs.count >= 4 else { fails.append("tree too small"); finish() }
        let pick = topDirs.sorted { $0.name < $1.name }[2]
        testSelect(paths: [pick.path])
        let want = testSelectedIDs
        let idxName = testEntries.firstIndex { $0.path == pick.path } ?? -1
        var stable: [Bool] = []
        testSort("size", ascending: false); stable.append(testSelectedIDs == want)
        let idxSize = testEntries.firstIndex { $0.path == pick.path } ?? -1
        testSort("size", ascending: true); stable.append(testSelectedIDs == want)
        // sizes streaming in: a manual walk finishes and re-sorts while the item is selected
        sizer.request(.init(spec: remote, path: ""), rootID: nil, skipShortcuts: false, manual: true)
        _ = await wait(60) { idle(remote) }
        stable.append(testSelectedIDs == want)
        check(await relist(), "relist"); stable.append(testSelectedIDs == want)
        testSetGrid(true); stable.append(testSelectedIDs == want)
        testSort("size", ascending: false); stable.append(testSelectedIDs == want)
        testSort("name", ascending: true); stable.append(testSelectedIDs == want)
        testSetGrid(false); stable.append(testSelectedIDs == want)
        check(stable.allSatisfy { $0 }, "selection \(stable)")
        // Up selects the folder we came from; Back restores the selection we left
        check(await open(remote, pick.path), "open pick")
        let child = testEntries.first(where: \.isDir)
        if let child { testSelect(paths: [child.path]) }
        _ = await open(remote, child?.path ?? pick.path)
        testGoBack()
        _ = await wait(10) { at(remote, pick.path) }
        let backOK = child.map { testSelectedIDs == [$0.path] } ?? false
        testGoUp()
        _ = await wait(10) { at(remote, "") }
        let upOK = testSelectedIDs == [pick.path]
        check(backOK, "back restores selection"); check(upOK, "up selects child")
        log.append("selectionStable=\(stable.allSatisfy { $0 }) (row \(idxName)→\(idxSize)) back=\(backOK) up=\(upOK)")

        // ── 4) New folder: that folder and the ones above it become outdated (number kept); nothing else changes ──
        let parent = pick.path
        check(await open(remote, parent), "open parent")
        _ = await wait(30) { idle(remote) }
        let sibling = topDirs.first { $0.path != parent }!.path
        let siblingRec = rec(sibling)
        let childDir = testEntries.first(where: \.isDir)?.path
        let childRec = childDir.flatMap { rec($0) }
        let made = await createFolder("cf-size-test")
        let inv = made && rec(parent)?.isOutdated == true && rec("")?.isOutdated == true
            && siblingRec != nil && rec(sibling) == siblingRec && childDir.map { rec($0) == childRec && childRec?.isOutdated == false } ?? true
        check(inv, "new-folder invalidation parent=\(String(describing: rec(parent)?.isOutdated)) top=\(String(describing: rec("")?.isOutdated))")
        // Only the new folder is listed; the parent's total is derived again from its subfolders
        check(await wait(30) { current(parent) && rec(parent + "/cf-size-test") != nil && idle(remote) }, "re-walk after new folder")
        check(rec(parent)?.bytes == du(parent).bytes && rec(parent + "/cf-size-test")?.bytes == 0, "sizes after new folder")
        check(testSelectedIDs == [parent + "/cf-size-test"], "new folder selected")
        _ = await engine.deleteEntry(remote: remote, entry: RemoteEntry(name: "cf-size-test", path: parent + "/cf-size-test", size: 0, isDir: true, modTime: nil))
        testDidMutate(spec: remote, dirs: [parent], subtrees: [parent + "/cf-size-test"])
        check(rec(parent + "/cf-size-test") == nil, "deleted folder's number dropped")
        log.append("newFolderInvalidation=\(inv)")

        // ── 5) A finished upload makes exactly its destination chain outdated (seen via engine.uiChange) ─────
        let target = topDirs.first { $0.path != parent && $0.path != sibling && !children($0.path, dirs: true).isEmpty }?.path
            ?? topDirs.first { $0.path != parent && $0.path != sibling }!.path
        let deepDest = children(target, dirs: true).first.map { target + "/" + $0 } ?? target
        check(await open(remote, sibling), "open elsewhere")
        _ = await wait(60) { idle(remote) }
        let untouched = dirs.first { !FolderWalkMath.isAncestorOrSelf($0, of: deepDest) && !$0.hasPrefix(deepDest + "/") && rec($0) != nil } ?? sibling
        let untouchedRec = rec(untouched)
        let upDir = AppPaths.supportDir.appendingPathComponent("sizes-upload")
        try? fm.createDirectory(at: upDir, withIntermediateDirectories: true)
        let upFile = upDir.appendingPathComponent("cf-upload.bin")
        try? Data(repeating: 7, count: 12_345).write(to: upFile)
        engine.addUploadJobs(sources: [upFile], destRemote: remote, destPath: deepDest)
        let uploaded = await wait(90) {
            (self.engine.jobs + self.engine.history).contains { $0.sourceLabel == "cf-upload.bin" && $0.status == .completed && $0.finishedAt != nil }
        }
        check(uploaded, "upload finished")
        let marked = await wait(10) { rec(deepDest)?.isOutdated == true && rec(target)?.isOutdated == true && rec("")?.isOutdated == true }
        let kept = untouchedRec != nil && rec(untouched) == untouchedRec
        check(marked, "upload marked its destination chain outdated"); check(kept, "upload left other folders alone")
        log.append("uploadInvalidation=\(marked && kept)")

        // ── 6) While a transfer runs, automatic walks wait (numbers stay, "≈"); "Calculate now" runs them ──────
        sizer.testTransferring = true
        check(await open(remote, ""), "open root (transfer)")
        await pause(1.2)
        let heldText = testSizeText(target) ?? ""
        let heldStatus = testSizeStatus()
        let waiting = sizer.pending.contains { $0.target.spec == remote && $0.target.path == target && $0.startedAt == nil }
            && !sizer.running.contains { $0.target.spec == remote }
        check(heldText.hasPrefix("≈ "), "outdated number shown as ≈ '\(heldText)'")
        check(waiting, "automatic walk waits for the transfer")
        check(heldStatus.contains(L("传输结束后", "after the transfer")), "waiting status '\(heldStatus)'")
        testTapSizeAction()   // "Calculate now"
        let ranNow = await wait(60) { current(target) && current(deepDest) && idle(remote) }
        check(ranNow, "Calculate now during a transfer")
        sizer.testTransferring = nil
        sizer.pump()
        check(await wait(30) { current("") && idle(remote) }, "top current again")
        check(rec(deepDest)?.bytes == du(deepDest).bytes && rec(target)?.bytes == du(target).bytes && rec("")?.bytes == du("").bytes,
              "sizes include the upload")
        log.append("transferWait=\(waiting) heldText='\(heldText)' calculateNow=\(ranNow)")
        _ = await engine.deleteEntry(remote: remote, entry: RemoteEntry(name: "cf-upload.bin", path: deepDest + "/cf-upload.bin", size: 12_345, isDir: false, modTime: nil))
        testDidMutate(spec: remote, dirs: [deepDest])
        check(await wait(60) { current(target) && current("") && idle(remote) }, "re-walk after removing the upload")

        // ── 7) Very big folders keep their number (never re-walked automatically); the delete total says "about" ──
        let bigChild = sibling
        let old = Date().addingTimeInterval(-2 * 86_400)
        store.storeSingle(spec: remote, path: bigChild, id: nil, FolderAgg(bytes: 999, files: 60_000, sizeless: 0), at: old, outdated: true)
        check(await relist(), "relist (big)")
        await pause(1.2)
        let bigHeld = !sizer.pending.contains { $0.target.spec == remote && $0.target.path == bigChild }
        let bigText = testSizeText(bigChild) ?? ""
        let bigStatus = testSizeStatus()
        let bigEntry = testEntries.first { $0.path == bigChild }
        let bigDel = bigEntry.map { deleteSummary([$0], drive: false).body } ?? ""
        let delAged = bigDel.contains(L("合计约", "About")) && bigDel.contains(FolderWalkMath.age(old))
        check(bigHeld, "big folder walked automatically")
        check(bigText == "≈ " + Format.bytes(999), "big folder text '\(bigText)'")
        check(bigStatus.hasPrefix(L("合计约", "Total ≈")), "outdated total status '\(bigStatus)'")
        check(delAged, "aged delete total '\(bigDel.suffix(120))'")
        sizer.request(.init(spec: remote, path: bigChild), rootID: nil, skipShortcuts: false, manual: true)
        let bigFixed = await wait(60) { current(bigChild) && current("") && idle(remote) }
        check(bigFixed && rec(bigChild)?.bytes == du(bigChild).bytes, "manual walk refreshes the big folder")
        log.append("bigHeld=\(bigHeld) bigText='\(bigText)' agedDelete=\(delAged) bigFixed=\(bigFixed)")

        // ── 8) Slow remote: leaving stops the walk (job/stop → gone from job/list); huge listings → operations/size ──
        if let slow, engine.remote(named: slow) != nil, let client = engine.client,
           let slowBase = await engine.localPath(remote: slow, path: "") ?? ProcessInfo.processInfo.environment["CLOUDFERRY_SELFTEST_SIZES_SLOW_DIR"] {
            check(await open(slow, ""), "open slow")
            let gotJob = await wait(30) { sizer.running.contains { $0.target.spec == slow && !$0.target.path.isEmpty && $0.jobid != nil } }
            let w = sizer.running.first { $0.target.spec == slow && !$0.target.path.isEmpty && $0.jobid != nil }
            let jid = w?.jobid ?? -1, wpath = w?.target.path ?? ""
            check(gotJob, "slow walk started")
            // Going into that folder keeps its walk (it covers what's on screen)
            if gotJob {
                _ = await open(slow, wpath)
                check(sizer.running.contains { $0.jobid == jid }, "walk kept when going into its folder")
            }
            _ = await open(remote, "")
            check(sizer.stoppedJobIDs.contains(jid), "job/stop sent")
            var gone = false, errText = ""
            for _ in 0..<50 {
                if let l = try? await client.call("job/list", [:], timeout: 10) {
                    let running = (l["runningIds"] as? [NSNumber])?.map(\.intValue) ?? (l["jobids"] as? [NSNumber])?.map(\.intValue) ?? []
                    if !running.contains(jid) { gone = true; break }
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            if let st = try? await client.call("job/status", ["jobid": jid], timeout: 10) { errText = st["error"] as? String ?? "" }
            check(gone, "job \(jid) still running after job/stop")
            log.append("cancelled=\(gone) job=\(jid) error='\(errText.prefix(40))'")

            // A listing that grows past the limit is stopped and replaced by totals only
            let savedMax = FolderSizer.maxListed
            FolderSizer.maxListed = 15
            sizer.request(.init(spec: slow, path: ""), rootID: nil, skipShortcuts: false, manual: true)
            let big = sizer.pending.first { $0.target.spec == slow && $0.target.path.isEmpty }
            let sizedOnly = await wait(180) { !sizer.pending.contains { $0 === big } }
            FolderSizer.maxListed = savedMax
            let want = du("", in: slowBase)
            let got = rec("", slow)
            let fallbackOK = sizedOnly && big?.sizeOnly == true && got?.bytes == want.bytes && got?.files == want.files
            check(fallbackOK, "size-only fallback sizeOnly=\(String(describing: big?.sizeOnly)) got=\(got?.bytes ?? -1)/\(got?.files ?? -1) want=\(want.bytes)/\(want.files) err=\(sizer.failures[.init(spec: slow, path: "")] ?? "")")
            log.append("sizeOnlyFallback=\(fallbackOK) listedAtStop=\(big?.listed ?? -1)")
        } else {
            log.append("slow=skipped")
        }

        // ── 9) Other pages reveal a place through the notification (RootSplitVC observer → BrowseVC.reveal) ──
        if let d = topDirs.first(where: { !children($0.path, dirs: false).isEmpty }), let file = children(d.path, dirs: false).first {
            NotificationCenter.default.post(name: .cfRevealInBrowse, object: nil, userInfo: ["remote": remote, "path": d.path, "select": file])
            let revealed = await wait(20) { at(remote, d.path) && self.testSelectedIDs == [d.path + "/" + file] }
            check(revealed, "reveal via notification (at \(String(describing: testLocation)), selected \(testSelectedIDs))")
            // "remote:path" form, as stored in job destinations
            _ = await open(remote, "")
            NotificationCenter.default.post(name: .cfRevealInBrowse, object: nil, userInfo: ["remote": remote + ":" + d.path])
            let revealed2 = await wait(20) { at(remote, d.path) }
            check(revealed2, "reveal with remote:path")
            // A file path: its folder opens with the file selected
            _ = await open(remote, "")
            NotificationCenter.default.post(name: .cfRevealInBrowse, object: nil, userInfo: ["remote": remote, "path": d.path + "/" + file])
            let revealedFile = await wait(20) { at(remote, d.path) && self.testSelectedIDs == [d.path + "/" + file] }
            check(revealedFile, "reveal a file (at \(String(describing: testLocation)), selected \(testSelectedIDs))")
            // Gone (moved / deleted backup folder): the nearest folder that still exists, with a note
            _ = await open(remote, "")
            NotificationCenter.default.post(name: .cfRevealInBrowse, object: nil, userInfo: ["remote": remote, "path": d.path + "/cf-gone/deeper"])
            let revealedGone = await wait(30) { at(remote, d.path) && self.testBanner.contains("deeper") }
            check(revealedGone, "reveal a missing folder (at \(String(describing: testLocation)), banner '\(testBanner)')")
            log.append("reveal=\(revealed && revealed2) file=\(revealedFile) gone=\(revealedGone)")
        } else {
            fails.append("reveal: no folder with files")
        }

        // Final state for phase 2: everything current and equal to the disk
        _ = await open(remote, "")
        check(await wait(90) { ([""] + dirs).allSatisfy { current($0) } && idle(remote) }, "final walk")
        var expect: [String: Int64] = [:]
        for d in [""] + dirs { expect[d] = du(d).bytes }
        let finalOK = expect.allSatisfy { rec($0.key)?.bytes == $0.value }
        check(finalOK, "final sizes")
        // Time passes after the last upload: the mark moves past it. Phase 2 checks it survives the relaunch.
        let mark = Date()
        store.setUploadWatermark(mark)
        store.flush(wait: true)
        try? JSONEncoder().encode(expect).write(to: expectURL)
        try? String(mark.timeIntervalSinceReferenceDate).write(to: markURL, atomically: true, encoding: .utf8)
        finish()
    }
}

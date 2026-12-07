import AppKit

// CLOUDFERRY_SELFTEST_NAMING=<remote> (test data directory + temporary RCLONE_CONFIG only), with
// CLOUDFERRY_SELFTEST_REMOTE_DIR=<that remote's local folder> and CLOUDFERRY_FAKE_DRIVES=<an existing folder> (a fake SSD).
// 1. Where files and folders land for every layout setting (no transfers).
// 2. Each same-name rule on real uploads of a file and a folder into a cloud folder that already holds different
//    files with those names; card tasks always move the old file aside.
// 3. Optional CLOUDFERRY_SNAPSHOT_NAMING=<dir>: PNGs of the Settings card.
// Prints NAMING_OK / NAMING_FAIL and exits.
@MainActor
enum UploadNamingSelfTest {
    static func run(engine: QueueEngine) {
        Task { @MainActor in await go(engine) }
    }

    private static func go(_ engine: QueueEngine) async {
        let env = ProcessInfo.processInfo.environment
        var log: [String] = [], fails: [String] = []
        func check(_ ok: Bool, _ what: String) { if !ok { fails.append(what) } }
        func finish() -> Never {
            let ok = fails.isEmpty
            FileHandle.standardError.write(Data(((ok ? "NAMING_OK " : "NAMING_FAIL ") + log.joined(separator: " ")
                + (ok ? "" : " failures=[" + fails.joined(separator: "; ") + "]") + "\n").utf8))
            engine.shutdown()
            exit(ok ? 0 : 1)
        }
        func wait(_ secs: Double, _ cond: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(secs)
            while Date() < end { if cond() { return true }; try? await Task.sleep(nanoseconds: 100_000_000) }
            return cond()
        }
        guard isTestDataDir, let remote = env["CLOUDFERRY_SELFTEST_NAMING"], let remoteDir = env["CLOUDFERRY_SELFTEST_REMOTE_DIR"],
              let ssd = FakeCards.driveRoots.first, FileManager.default.fileExists(atPath: ssd.path) else {
            fails.append("needs CLOUDFERRY_SELFTEST_REMOTE_DIR and an existing CLOUDFERRY_FAKE_DRIVES folder"); finish()
        }
        guard await wait(30, { engine.ready && engine.remote(named: remote) != nil }) else { fails.append("engine not ready"); finish() }

        let fm = FileManager.default
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cf-naming-\(ProcessInfo.processInfo.processIdentifier)")
        try? fm.removeItem(at: tmp)
        func write(_ u: URL, _ text: String) {
            try? fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: u)
        }
        func read(_ path: String) -> String? { (try? String(contentsOfFile: path, encoding: .utf8))?.trimmingCharacters(in: .newlines) }

        // ---- 1. Placement --------------------------------------------------------------------------------------
        let dateBefore = IngestPrefs.dateStyle
        IngestPrefs.dateStyle = .dot
        let now = QueueEngine.dayDate("2026-11-25") ?? Date()
        let macFile = tmp.appendingPathComponent("mac/clip.mp4"); write(macFile, "mac")
        let macFolder = tmp.appendingPathComponent("mac/Shots"); write(macFolder.appendingPathComponent("a.mp4"), "a")
        let ssdFolder = ssd.appendingPathComponent("Project/Final")
        let ssdFile = ssdFolder.appendingPathComponent("clip.mp4"); write(ssdFile, "ssd")
        check(SourceVolume.of(ssdFile)?.isExternal == true, "fake SSD not external")
        func place(_ u: URL, chosen: Bool) -> QueueEngine.UploadPlacement {
            var isDir: ObjCBool = false
            _ = fm.fileExists(atPath: u.path, isDirectory: &isDir)
            return engine.uploadPlacement(of: u, single: !isDir.boolValue, volume: SourceVolume.of(u), destRemote: remote,
                                          base: "Backup", intoChosenFolder: chosen, now: now)
        }
        func expect(_ u: URL, chosen: Bool, _ want: String, _ what: String) {
            let got = place(u, chosen: chosen).rel
            check(got == want, "\(what): \(got.isEmpty ? "(direct)" : got) ≠ \(want.isEmpty ? "(direct)" : want)")
        }
        let d = "2026.11.25", drive = ssd.lastPathComponent + "_" + d
        UploadNaming.chosenLayout = .direct
        expect(macFile, chosen: true, "", "picked/direct mac file")
        expect(ssdFile, chosen: true, "", "picked/direct ssd file")
        expect(ssdFolder, chosen: true, "Final", "picked/direct ssd folder")
        UploadNaming.chosenLayout = .daily
        expect(ssdFile, chosen: true, d, "picked/daily ssd file")
        expect(macFolder, chosen: true, d + "/Shots", "picked/daily mac folder")
        UploadNaming.chosenLayout = .direct
        UploadNaming.quickLayout = .direct
        expect(ssdFile, chosen: false, "", "quick/direct ssd file")
        expect(ssdFolder, chosen: false, "Final", "quick/direct ssd folder")
        UploadNaming.quickLayout = .daily
        expect(ssdFile, chosen: false, d, "quick/daily ssd file")
        expect(macFolder, chosen: false, d + "/Shots", "quick/daily mac folder")
        UploadNaming.quickLayout = .driveDate
        UploadNaming.keepDrivePath = true
        expect(ssdFile, chosen: false, drive + "/Project/Final", "quick/drive keep file")
        expect(ssdFolder, chosen: false, drive + "/Project/Final", "quick/drive keep folder")
        expect(macFile, chosen: false, "", "quick/drive mac file")
        let whole = place(ssd, chosen: false)
        check(whole.rel == drive && whole.label == ssd.lastPathComponent && whole.driveFolder == drive, "whole drive: \(whole)")
        UploadNaming.keepDrivePath = false
        expect(ssdFile, chosen: false, drive, "quick/drive flat file")
        expect(ssdFolder, chosen: false, drive + "/Final", "quick/drive flat folder")
        UploadNaming.keepDrivePath = true
        IngestPrefs.dateStyle = .dash
        expect(ssdFile, chosen: false, ssd.lastPathComponent + "_2026-11-25/Project/Final", "date style follows Card backups")
        IngestPrefs.dateStyle = .dot
        // Before 1.6.1 there was only the DriveName_date switch
        Prefs.removeObject(forKey: "cf.upload.quickLayout")
        Prefs.set(false, forKey: "cf.datedCardFolders")
        check(UploadNaming.quickLayout == .direct, "legacy switch off → direct")
        Prefs.set(true, forKey: "cf.datedCardFolders")
        check(UploadNaming.quickLayout == .driveDate, "legacy switch on → DriveName_date")
        log.append("placement=ok")

        // ---- 2. Same-name rules ------------------------------------------------------------------------------
        let replacedRoot = (remoteDir as NSString).appendingPathComponent(QueueEngine.replacedFolder)
        func replacedCopies(_ rel: String) -> [String] {
            ((fm.enumerator(atPath: replacedRoot)?.allObjects as? [String]) ?? []).filter { $0.hasSuffix(rel) }
        }
        UploadNaming.chosenLayout = .direct
        for mode in ConflictMode.allCases {
            UploadNaming.conflict = mode
            let dest = "Conf-\(mode.rawValue)"
            let destDir = (remoteDir as NSString).appendingPathComponent(dest)
            write(URL(fileURLWithPath: destDir + "/clip.mp4"), "old")
            write(URL(fileURLWithPath: destDir + "/Shots/a.mp4"), "old")
            let src = tmp.appendingPathComponent("src-\(mode.rawValue)")
            write(src.appendingPathComponent("clip.mp4"), "new \(mode.rawValue) — longer than the old one")
            write(src.appendingPathComponent("Shots/a.mp4"), "new \(mode.rawValue) — longer than the old one")
            let before = Set(engine.jobs.map(\.id))
            engine.addUploadJobs(sources: [src.appendingPathComponent("clip.mp4"), src.appendingPathComponent("Shots")],
                                 destRemote: remote, destPath: dest, intoChosenFolder: true)
            let mine = engine.jobs.filter { !before.contains($0.id) }.map(\.id)
            check(mine.count == 2, "\(mode.rawValue): \(mine.count) task(s) queued")
            func status(_ id: UUID) -> JobStatus? { (engine.jobs.first { $0.id == id } ?? engine.history.first { $0.id == id })?.status }
            let done = await wait(60) { mine.allSatisfy { [.completed, .failed].contains(status($0) ?? .queued) } }
            check(done && mine.allSatisfy { status($0) == .completed }, "\(mode.rawValue): tasks \(mine.map { status($0)?.rawValue ?? "-" })")
            let newText = "new \(mode.rawValue) — longer than the old one"
            let file = read(destDir + "/clip.mp4"), inFolder = read(destDir + "/Shots/a.mp4")
            let listing = ((fm.enumerator(atPath: destDir)?.allObjects as? [String]) ?? []).filter { !$0.hasSuffix("/") }.sorted()
            switch mode {
            case .moveAside:
                check(file == newText && inFolder == newText, "moveAside: new files not in place")
                let a = replacedCopies(dest + "/clip.mp4"), b = replacedCopies(dest + "/Shots/a.mp4")
                check(a.count == 1 && b.count == 1 && read(replacedRoot + "/" + a[0]) == "old" && read(replacedRoot + "/" + b[0]) == "old",
                      "moveAside: old files not in \(QueueEngine.replacedFolder) (\(a) \(b))")
            case .renameOld:
                check(file == newText && inFolder == newText, "renameOld: new files not in place")
                let olds = listing.filter { $0.contains(" (old ") }
                check(olds.count == 2 && olds.allSatisfy { read(destDir + "/" + $0) == "old" && $0.hasSuffix(").mp4") },
                      "renameOld: old copies \(olds)")
            case .overwrite:
                check(file == newText && inFolder == newText, "overwrite: new files not in place")
                check(listing.filter { $0.hasSuffix(".mp4") }.count == 2 && replacedCopies(dest + "/clip.mp4").isEmpty, "overwrite: extra copies \(listing)")
            case .skip:
                check(file == "old" && inFolder == "old", "skip: cloud copies changed (\(file ?? "-"), \(inFolder ?? "-"))")
            }
            log.append("\(mode.rawValue)=ok")
        }
        // Card tasks always keep the old file; config keys per rule
        UploadNaming.conflict = .overwrite
        var cardJob = TransferJob(sourceFs: "/Volumes/X/DCIM", sourceLabel: "X", destFs: "\(remote):Shoot/Cam A", destLabel: "Shoot",
                                  direction: .upload, presetName: "t", settings: engine.settings)
        cardJob.cardFolder = "Shoot/Cam A"
        check(engine.conflictMode(for: cardJob) == .moveAside, "card task not forced to move aside")
        var plain = cardJob; plain.cardFolder = nil
        check(engine.conflictMode(for: plain) == .overwrite, "plain upload doesn't follow the setting")
        let down = TransferJob(sourceFs: "\(remote):a", sourceLabel: "a", destFs: "/tmp/x", destLabel: "x",
                               direction: .download, presetName: "t", settings: engine.settings)
        check(engine.conflictMode(for: down) == nil, "downloads have no same-name rule")
        for (mode, key) in [(ConflictMode.moveAside, "BackupDir"), (.renameOld, "Suffix"), (.skip, "IgnoreExisting")] {
            UploadNaming.conflict = mode
            var c: [String: Any] = [:]
            engine.applyConflictRule(&c, for: plain)
            check(c[key] != nil, "\(mode.rawValue) sets \(key)")
        }
        UploadNaming.conflict = .moveAside
        log.append("rules=ok")

        // ---- 3. Settings card PNGs -------------------------------------------------------------------------------
        if let dir = env["CLOUDFERRY_SNAPSHOT_NAMING"] {
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            func shoot(_ name: String) async {
                let vc = SettingsVC(engine: engine)
                let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
                w.isReleasedWhenClosed = false   // ARC owns it; closing must not release it a second time
                w.contentViewController = vc
                w.setContentSize(NSSize(width: 960, height: 900))
                w.orderBack(nil)
                try? await Task.sleep(nanoseconds: 500_000_000)
                func find(_ v: NSView) -> NSView? {
                    if v.identifier?.rawValue == "upload-naming-card" { return v }
                    for s in v.subviews { if let f = find(s) { return f } }
                    return nil
                }
                guard let card = find(vc.view) else { fails.append("card not found"); w.close(); return }
                card.layoutSubtreeIfNeeded()
                if let rep = card.bitmapImageRepForCachingDisplay(in: card.bounds),
                   let out = card.bitmapImageRepForCachingDisplay(in: card.bounds),
                   let ctx = NSGraphicsContext(bitmapImageRep: out) {
                    card.cacheDisplay(in: card.bounds, to: rep)
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = ctx
                    card.effectiveAppearance.performAsCurrentDrawingAppearance {
                        NSColor.windowBackgroundColor.setFill()
                        NSRect(origin: .zero, size: card.bounds.size).fill()
                    }
                    rep.draw(in: NSRect(origin: .zero, size: card.bounds.size), from: .zero, operation: .sourceOver,
                             fraction: 1, respectFlipped: true, hints: nil)
                    NSGraphicsContext.restoreGraphicsState()
                    try? out.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
                }
                check(card.bounds.width > 400 && card.bounds.height > 200, "card size \(card.bounds.size)")
                w.close()
            }
            await shoot("naming-default")
            UploadNaming.chosenLayout = .daily; UploadNaming.quickLayout = .direct; UploadNaming.conflict = .renameOld
            let st = engine.settings
            var im = st; im.immutable = true; engine.settings = im
            await shoot("naming-changed")
            engine.settings = st
            UploadNaming.chosenLayout = .direct; UploadNaming.quickLayout = .driveDate; UploadNaming.conflict = .moveAside
            log.append("png=ok")
        }
        IngestPrefs.dateStyle = dateBefore
        try? fm.removeItem(at: tmp)
        finish()
    }
}

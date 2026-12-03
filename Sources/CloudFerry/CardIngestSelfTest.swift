import AppKit

// CLOUDFERRY_SELFTEST_INGEST: card ingest checks against fake cards (CLOUDFERRY_FAKE_CARDS folders) and a local
// alias "cloud" (CLOUDFERRY_SELFTEST_REMOTE + CLOUDFERRY_SELFTEST_REMOTE_DIR). Prints INGEST_OK / INGEST_FAIL on stderr.

extension QueueEngine {
    /// Fill an empty fake card folder with a Sony XAVC layout: clips, M01.XML sidecars, junk.
    nonisolated static func makeFakeSonyCard(_ root: URL, serial: String, model: String = "ILME-FX3", day: String, clips: Int, seed: UInt8) {
        let fm = FileManager.default
        let clip = root.appendingPathComponent("PRIVATE/M4ROOT/CLIP")
        try? fm.createDirectory(at: clip, withIntermediateDirectories: true)
        try? fm.createDirectory(at: root.appendingPathComponent("PRIVATE/M4ROOT/THMBNL"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: root.appendingPathComponent(".Spotlight-V100"), withIntermediateDirectories: true)
        for i in 1...clips {
            let name = String(format: "C%04d", i)
            var d = Data(repeating: seed, count: 40_000 + i * 1000)
            d[0] = UInt8(i)
            fm.createFile(atPath: clip.appendingPathComponent(name + ".MP4").path, contents: d)
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <NonRealTimeMeta xmlns="urn:schemas-professionalDisc:nonRealTimeMeta:ver.2.20" lastUpdate="\(day)T10:00:00+08:00">
            \t<Duration value="250"/>
            \t<CreationDate value="\(day)T1\(i % 10):03:11+08:00"/>
            \t<Device manufacturer="Sony" modelName="\(model)" serialNo="\(serial)"/>
            </NonRealTimeMeta>
            """
            fm.createFile(atPath: clip.appendingPathComponent(name + "M01.XML").path, contents: Data(xml.utf8))
            fm.createFile(atPath: root.appendingPathComponent("PRIVATE/M4ROOT/THMBNL/\(name)T01.JPG").path, contents: Data(count: 2000))
        }
        for junk in [".DS_Store", "._PRIVATE", ".Spotlight-V100/store.db", "PRIVATE/M4ROOT/CLIP/._C0001.MP4", "PRIVATE/.DS_Store"] {
            fm.createFile(atPath: root.appendingPathComponent(junk).path, contents: Data("junk".utf8))
        }
    }

    func runIngestSelfTest(err: (String) -> Void) async {
        let env = ProcessInfo.processInfo.environment
        var fails: [String] = []
        var checks = 0
        func check(_ ok: Bool, _ what: String) { checks += 1; if !ok { fails.append(what) } }
        let fm = FileManager.default

        // 1. Naming templates
        let day = QueueEngine.dayDate("2026-11-25")!
        func r(_ p: String, _ ds: DateStyle = .dot, project: String = "", shoot: String = "", camera: String = "", card: String = "A002") -> String {
            NamingTemplate(pattern: p, dateStyle: ds).render(ShootNaming(date: day, project: project, shoot: shoot, camera: camera, card: card))
        }
        let def = NamingTemplate.defaultPattern
        check(r(def, project: "Brand Film", camera: "Cam A") == "2026.11.25 Brand Film/Cam A", "tpl default")
        check(r(def, project: "Brand Film", shoot: "Interview", camera: "Cam A") == "2026.11.25 Brand Film/Interview/Cam A", "tpl shoot group")
        check(r(def, camera: "Cam A") == "2026.11.25/Cam A", "tpl empty project")
        check(r(def, project: "Brand Film") == "2026.11.25 Brand Film", "tpl empty camera")
        check(r(def, project: "2026.10.23 Client Series", camera: "Cam A") == "2026.10.23 Client Series/Cam A", "tpl dated project keeps its date")
        check(r(NamingTemplate.projectFirstPattern, project: "2026.10.23 Client Series", shoot: "Brand Film", camera: "Cam A")
              == "2026.10.23 Client Series/2026.11.25 Brand Film/Cam A", "tpl owner layout")
        check(r(NamingTemplate.classicPattern, .dash) == "A002_2026-11-25", "tpl classic")
        check(r(def, .dash, project: "X", camera: "C") == "2026-11-25 X/C", "date dash")
        check(r(def, .compact, project: "X", camera: "C") == "20261125 X/C", "date compact")
        check(r("{date}[ {camera}]", camera: "") == "2026.11.25", "optional group dropped")
        check(r("{date}[ - {camera}]", camera: "B") == "2026.11.25 - B", "optional group kept")
        check(r(def, project: "A/B: C", camera: "Cam A") == "2026.11.25 A-B- C/Cam A", "sanitize")
        check(NamingTemplate(pattern: "{date} {foo}", dateStyle: .dot).unknownTokens == ["foo"], "unknown token")
        check(NamingTemplate(pattern: def, dateStyle: .dot).cameraIsLeaf && !NamingTemplate(pattern: NamingTemplate.classicPattern, dateStyle: .dot).cameraIsLeaf, "cameraIsLeaf")

        // 2. Junk paths, Sony XML
        check(JunkFiles.isJunkPath("PRIVATE/._C0001.MP4") && JunkFiles.isJunkPath(".Spotlight-V100/a") && !JunkFiles.isJunkPath("PRIVATE/M4ROOT/CLIP/C0001.MP4"), "junk paths")
        let x = CardScanner.parseSonyXML(#"<NonRealTimeMeta><CreationDate value="2026-11-25T14:03:11+08:00"/><Device manufacturer="Sony" modelName="ILME-FX3" serialNo="5012345"/></NonRealTimeMeta>"#)
        check(x.creation == "2026-11-25T14:03:11+08:00" && x.model == "ILME-FX3" && x.serial == "5012345", "sony xml")

        // 3. Card format recognition from top-level names only
        let tmp = AppPaths.supportDir.appendingPathComponent("ingest-formats")
        try? fm.removeItem(at: tmp)
        for (name, sub) in [("sony", "PRIVATE/M4ROOT"), ("dcim", "DCIM/100MSDCF"), ("canon", "CONTENTS/CLIPS001"), ("xd", "XDROOT/Clip"), ("tm", "Backups.backupdb"), ("plain", "Projects")] {
            try? fm.createDirectory(at: tmp.appendingPathComponent(name).appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        func fmt(_ n: String) -> CardFormat? {
            let u = tmp.appendingPathComponent(n)
            return CardScanner.format(root: u, topNames: Set((try? fm.contentsOfDirectory(atPath: u.path)) ?? []))
        }
        check(fmt("sony") == .sonyXAVC && fmt("dcim") == .dcim && fmt("canon") == .canonCinema && fmt("xd") == .sonyXDCAM && fmt("plain") == nil, "formats")
        check(CardScanner.isTimeMachine(topNames: ["Backups.backupdb"]) && !CardScanner.isTimeMachine(topNames: ["DCIM"]), "time machine")
        for (name, sub) in [("p2", "CONTENTS/CLIP"), ("p2", "CONTENTS/VIDEO"), ("pana", "PRIVATE/PANA_GRP"), ("red", "A001_C001_1125AB.RDM")] {
            try? fm.createDirectory(at: tmp.appendingPathComponent(name).appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        try? fm.createDirectory(at: tmp.appendingPathComponent("bmd"), withIntermediateDirectories: true)
        fm.createFile(atPath: tmp.appendingPathComponent("bmd/A001_11251423_C001.braw").path, contents: Data([1]))
        check(fmt("p2") == .panasonicP2 && fmt("pana") == .panasonic && fmt("red") == .red && fmt("bmd") == .blackmagic, "more formats")
        // macOS's "don't use for Time Machine" marker on a camera card: still a camera card (and junk, never uploaded)
        func cls(_ n: String, extra: Set<String> = [], roles: [String] = []) -> VolumeKind {
            let u = tmp.appendingPathComponent(n)
            let names = Set((try? fm.contentsOfDirectory(atPath: u.path)) ?? []).union(extra)
            return VolumeClassifier.classify(u, topNames: names, ownBundleVolume: nil, fake: false, isDiskImage: { false }, roles: { roles }).0
        }
        check(cls("sony", extra: [JunkFiles.timeMachineOptOut]) == .cameraCard && cls("plain", extra: [JunkFiles.timeMachineOptOut]) == .drive,
              "donotpresent marker is not Time Machine")
        check(cls("tm") == .timeMachine && cls("plain", roles: ["Backup"]) == .timeMachine && cls("plain", extra: ["2026-11-25-143011.backup"]) == .timeMachine
              && cls("plain", roles: ["Data"]) == .drive && cls("sony", roles: ["Backup"]) == .cameraCard, "time machine kinds")
        check(JunkFiles.isJunkPath(JunkFiles.timeMachineOptOut) && QueueEngine.junkRules.contains(JunkFiles.timeMachineOptOut), "donotpresent is junk")
        try? fm.removeItem(at: tmp)

        // 3b. Legacy "CardName_date folders = off" migrates once; the drives toggle never changes the card layout afterwards
        for k in ["cf.namingTemplate", "cf.ingestMigrated", "cf.datedCardFolders"] { Prefs.removeObject(forKey: k) }
        Prefs.set(false, forKey: "cf.datedCardFolders")
        check(IngestPrefs.pattern == "{card}", "legacy migration → {card}")
        Prefs.removeObject(forKey: "cf.namingTemplate")
        check(IngestPrefs.pattern == NamingTemplate.defaultPattern, "migration runs once")
        datedCardFolders = false
        check(IngestPrefs.pattern == NamingTemplate.defaultPattern, "drives toggle leaves card layout alone")
        datedCardFolders = true

        // 4. Fake cards: content, scan, listed as camera cards
        guard let remote = env["CLOUDFERRY_SELFTEST_REMOTE"], let remoteDir = env["CLOUDFERRY_SELFTEST_REMOTE_DIR"],
              FakeCards.roots.count >= 4 else {
            err("INGEST_FAIL setup: needs CLOUDFERRY_FAKE_CARDS (4 folders), CLOUDFERRY_SELFTEST_REMOTE, CLOUDFERRY_SELFTEST_REMOTE_DIR\n")
            return
        }
        let roots = FakeCards.roots
        let serials = ["5012345", "5099999", "5012345", "5077777"]
        for (i, root) in roots.prefix(4).enumerated() where ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).isEmpty {
            QueueEngine.makeFakeSonyCard(root, serial: serials[i], day: i == 1 ? "2026-11-24" : "2026-11-25", clips: 3, seed: UInt8(10 + i))
        }
        let facts = CardScanner.scan(root: roots[0])
        check(facts.clipCount == 3 && facts.primaryDay == "2026-11-25" && facts.cameraSerial == "5012345" && facts.fromXML, "scan facts \(facts)")
        volumeKindCache = [:]   // the fake cards were just filled in
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in scanVolumes { c.resume() } }
        let vols = externalVolumes.filter { $0.isCameraCard && FakeCards.isFake($0.url) }
        check(vols.count >= 4 && vols.allSatisfy { $0.format == .sonyXAVC && $0.uuid?.hasPrefix("FAKE-") == true }, "fake cards listed (\(vols.count))")
        guard vols.count >= 4 else { err("INGEST_FAIL fake cards not listed: \(fails)\n"); return }
        let byRoot = Dictionary(uniqueKeysWithValues: vols.map { ($0.url.standardizedFileURL.path, $0) })
        let v = roots.prefix(4).compactMap { byRoot[$0.path] }
        guard v.count == 4 else { err("INGEST_FAIL fake card order\n"); return }

        // 5. Dropped items: inside a card → import sheet (items), elsewhere → normal upload
        let inside = v[1].url.appendingPathComponent("PRIVATE/M4ROOT/CLIP/C0003.MP4")
        let split = cardSources(for: [inside, URL(fileURLWithPath: remoteDir)])
        check(split.cards.count == 1 && split.cards[0].items == [inside] && split.rest.count == 1, "drop split")
        let whole = cardSources(for: [v[1].url, inside])
        check(whole.cards.count == 1 && whole.cards[0].items == nil, "drop whole card wins")

        // 6. Never offer + insert flow
        IngestPrefs.askOnInsert = true
        setNeverOffer(v[0], true)
        newlyMounted = nil
        volumeDidMount(v[0].url)
        check(newlyMounted == nil && CardImportPanel.shared == nil, "never offer")
        setNeverOffer(v[0], false)
        volumeDidMount(v[0].url)
        check(newlyMounted?.identity == v[0].identity && CardImportPanel.shared != nil, "insert opens sheet")
        CardImportPanel.shared?.close()
        newlyMounted = nil

        // 7. Real local→local backup through the import sheet: 3 cards, card 3 is the same camera as card 1 → Card 2
        IngestPrefs.pattern = NamingTemplate.defaultPattern
        IngestPrefs.dateStyle = .dot
        // An existing folder with different capitalisation must be reused
        try? fm.createDirectory(atPath: remoteDir + "/拍摄/2026.11.25 Brand Film", withIntermediateDirectories: true)
        let before = Set(jobs.map { $0.id })
        CardImportPanel.open(engine: self, cards: Array(v.prefix(3)).map { CardSource($0) }, focus: false)
        guard let panel = CardImportPanel.shared else { err("INGEST_FAIL sheet did not open\n"); return }
        panel.vc.setDestination(remote: remote, root: "拍摄")
        panel.vc.setFields(date: day, project: "brand film", shoot: "", cameras: ["Cam A", "Cam B", "Cam A"])
        for _ in 0..<60 where !panel.vc.isPreviewSettled { try? await Task.sleep(nanoseconds: 200_000_000) }
        panel.vc.recompute()
        let base = "\(remote):拍摄/2026.11.25 Brand Film/"
        let want = [base + "Cam A/", base + "Cam B/", base + "Cam A/Card 2/"]
        check(panel.vc.previewPaths == want, "preview \(panel.vc.previewPaths)")
        panel.vc.start()
        let sheetJobs = jobs.filter { !before.contains($0.id) }
        check(sheetJobs.count == 3 && sheetJobs.allSatisfy { $0.wholeCard == true && $0.isWholeCardBackup && $0.project == "brand film" && $0.shootDate == "2026-11-25" },
              "sheet jobs \(sheetJobs.map { ($0.destFs, $0.wholeCard ?? false) })")
        check(CardImportPanel.shared == nil, "sheet closed after start")
        await waitJobs(sheetJobs.map { $0.id })
        let dest = remoteDir + "/拍摄/2026.11.25 Brand Film"
        let a = fm.contents(atPath: dest + "/Cam A/PRIVATE/M4ROOT/CLIP/C0001.MP4")
        let c = fm.contents(atPath: dest + "/Cam A/Card 2/PRIVATE/M4ROOT/CLIP/C0001.MP4")
        check(a != nil && c != nil && a != c, "two C0001.MP4 kept apart")
        check(fm.fileExists(atPath: dest + "/Cam B/PRIVATE/M4ROOT/CLIP/C0003M01.XML"), "card 2 structure kept")
        let landed = (fm.enumerator(atPath: dest)?.allObjects as? [String]) ?? []
        check(!landed.contains { JunkFiles.isJunkPath($0) }, "junk excluded \(landed.filter { JunkFiles.isJunkPath($0) })")
        for id in sheetJobs.map({ $0.id }) {
            for _ in 0..<80 where verifyingJobs.contains(id) || !(job(id)?.verified ?? false) { try? await Task.sleep(nanoseconds: 250_000_000) }
        }
        check(sheetJobs.allSatisfy { job($0.id)?.verified == true }, "sheet jobs verified")
        check(lastBackup(of: v[0])?.cardFolder == "\(remote):拍摄/2026.11.25 Brand Film/Cam A", "lastBackup card 1")

        // 8. Re-insert: same card → same folder (incremental), shared fields prefilled
        CardImportPanel.open(engine: self, cards: [CardSource(v[0])], focus: false)
        if let p = CardImportPanel.shared {
            for _ in 0..<60 where !p.vc.isPreviewSettled { try? await Task.sleep(nanoseconds: 200_000_000) }
            p.vc.recompute()
            check(p.vc.previewPaths == [base + "Cam A/"], "re-insert prefill \(p.vc.previewPaths)")
            check(p.vc.naming.project == "brand film" && QueueEngine.dayKey(p.vc.naming.date) == "2026-11-25", "re-insert shared fields")
            p.close()
        } else { check(false, "re-insert sheet") }
        check(resolveCardFolder(remote: remote, base: "拍摄/2026.11.25 Brand Film/Cam A", uuid: v[0].uuid, cameraLeaf: true).index == 1, "same card reuses folder")
        check(resolveCardFolder(remote: remote, base: "拍摄/2026.11.25 Brand Film/Cam A", uuid: "OTHER", cameraLeaf: true).path
              == "拍摄/2026.11.25 Brand Film/Cam A/Card 3", "third card → Card 3")
        // Camera body memory: card 3 has the same serial as card 1
        check(IngestPrefs.cameraNames["serial:ILME-FX3#5012345"] == "Cam A", "camera serial remembered")

        // 9. Classic naming collision → _2
        let cls = resolveCardFolder(remote: remote, base: "B/A002_2026-11-25", uuid: "U1", cameraLeaf: false,
                                    pending: [("\(remote):B/A002_2026-11-25", "U0")])
        check(cls.path == "B/A002_2026-11-25_2", "classic _2")

        // 10. Partial selection: card-root-relative includeFiles, junk dropped, never "safe to format"
        let partialBefore = Set(jobs.map { $0.id })
        var spec = CardJobSpec(root: v[3].url, name: v[3].name, uuid: v[3].uuid,
                               naming: ShootNaming(date: day, project: "Partial Test", shoot: "", camera: "Cam P", card: v[3].name))
        spec.selection = CardSelection(wholeCard: false, relativePaths: ["PRIVATE/M4ROOT/CLIP/C0002.MP4", "PRIVATE/M4ROOT/CLIP/C0002M01.XML",
                                                                         "PRIVATE/M4ROOT/CLIP/._C0001.MP4"], fileCount: 3, totalBytes: 1, summary: "")
        addCardJobs([spec], remote: remote, root: "拍摄")
        let pj = jobs.filter { !partialBefore.contains($0.id) }
        check(pj.count == 1 && pj[0].includeFiles == ["PRIVATE/M4ROOT/CLIP/C0002.MP4", "PRIVATE/M4ROOT/CLIP/C0002M01.XML"]
              && pj[0].sourceFs == v[3].url.path && !pj[0].isWholeCardBackup, "partial job \(pj.map { $0.includeFiles ?? [] })")
        // Busy card can't be ejected
        var ejectErr: String? = nil
        ejectVolume(v[3]) { ejectErr = $0 }
        check(ejectErr != nil, "busy card not ejected")
        await waitJobs(pj.map { $0.id })
        let pdest = remoteDir + "/拍摄/2026.11.25 Partial Test/Cam P/PRIVATE/M4ROOT/CLIP"
        let pfiles = ((try? fm.contentsOfDirectory(atPath: pdest)) ?? []).sorted()
        check(pfiles == ["C0002.MP4", "C0002M01.XML"], "partial files \(pfiles)")
        for _ in 0..<80 where pj.contains(where: { verifyingJobs.contains($0.id) }) { try? await Task.sleep(nanoseconds: 250_000_000) }
        check(lastBackup(of: v[3]) == nil && lastPartialBackup(of: v[3]) != nil, "partly backed up only")

        // 11. Safety net: a different file already in the cloud is moved to _CloudFerry-replaced, not lost
        let bdest = remoteDir + "/拍摄/2026.11.25 Replace Test/Cam R/PRIVATE/M4ROOT/CLIP"
        try? fm.createDirectory(atPath: bdest, withIntermediateDirectories: true)
        fm.createFile(atPath: bdest + "/C0001.MP4", contents: Data("an older, different file".utf8))
        var s2 = settings
        s2.immutable = false
        var rspec = CardJobSpec(root: v[2].url, name: v[2].name, uuid: "REPLACE-TEST",
                                naming: ShootNaming(date: day, project: "Replace Test", shoot: "", camera: "Cam R", card: v[2].name))
        rspec.selection = .everything
        let presetBefore = selectedPresetID, immutableBefore = settings.immutable
        let rid = addCardJobs([rspec], remote: remote, root: "拍摄", settings: s2, presetName: "Test")
        unbindSyntheticCard(rid)
        check(job(rid.first ?? UUID())?.presetName == "Test" && job(rid.first ?? UUID())?.settings.immutable == false
              && selectedPresetID == presetBefore && settings.immutable == immutableBefore, "per-job settings")
        await waitJobs(rid)
        let moved = (fm.enumerator(atPath: remoteDir + "/" + QueueEngine.replacedFolder)?.allObjects as? [String] ?? [])
            .filter { $0.hasSuffix("Replace Test/Cam R/PRIVATE/M4ROOT/CLIP/C0001.MP4") }
        let kept = moved.first.flatMap { fm.contents(atPath: remoteDir + "/" + QueueEngine.replacedFolder + "/" + $0) }
        check(kept == Data("an older, different file".utf8), "replaced file kept (\(moved))")
        check(fm.contents(atPath: bdest + "/C0001.MP4") == fm.contents(atPath: v[2].url.path + "/PRIVATE/M4ROOT/CLIP/C0001.MP4"), "card version uploaded")

        // 12. Eject a (fake) card once nothing needs it
        for _ in 0..<80 where isVolumeBusy(v[3]) { try? await Task.sleep(nanoseconds: 250_000_000) }
        var ejected: String?? = .none
        ejectVolume(v[3]) { ejected = .some($0) }
        for _ in 0..<40 where externalVolumes.contains(where: { $0.identity == v[3].identity }) { try? await Task.sleep(nanoseconds: 100_000_000) }
        check(ejected == .some(nil) && !externalVolumes.contains { $0.identity == v[3].identity }, "eject")

        // 13. Ownership: folder names compare case-insensitively; cards without an ID rely on the cloud check
        var hk = TransferJob(sourceFs: "/y", sourceLabel: "y", destFs: "\(remote):M/Brand Film/Cam A", destLabel: "", direction: .upload,
                             presetName: "p", settings: settings)
        hk.status = .completed; hk.cardFolder = hk.destFs; hk.volumeUUID = "UUID-A"
        var hn = TransferJob(sourceFs: "/x", sourceLabel: "x", destFs: "\(remote):N/Cam A", destLabel: "", direction: .upload, presetName: "p", settings: settings)
        hn.status = .completed; hn.cardFolder = hn.destFs
        jobs.append(hk); jobs.append(hn)
        check(resolveCardFolder(remote: remote, base: "M/brand film/Cam A", uuid: "UUID-B", cameraLeaf: true).path == "M/brand film/Cam A/Card 2",
              "owner match ignores case")
        check(resolveCardFolder(remote: remote, base: "M/BRAND FILM/Cam A", uuid: "UUID-A", cameraLeaf: true).index == 1, "same card, other case")
        check(resolveCardFolder(remote: remote, base: "N/Cam A", uuid: nil, cameraLeaf: true).index == 1, "no-ID card reuses a matching folder")
        check(resolveCardFolder(remote: remote, base: "N/Cam A", uuid: nil, cameraLeaf: true, isForeign: { $0.hasSuffix("N/Cam A") }).index == 2,
              "no-ID card avoids a clashing folder")
        check(resolveCardFolder(remote: remote, base: "N/Cam A", uuid: nil, cameraLeaf: true, pending: [("\(remote):n/cam a", nil)]).index == 2,
              "same batch never shares a folder")
        jobs.removeAll { $0.id == hk.id || $0.id == hn.id }
        check(QueueEngine.cloudClashes(cloud: ["A/C1.MP4": 5, "A/C2.MP4": 7, "Card 2/A/C1.MP4": 9], card: ["A/C1.MP4": 5, "A/C2.MP4": 8]) == ["A/C2.MP4"],
              "cloud clash compare")

        // 14. A camera folder already in the cloud with another card's clips (no history) → Card 2; Return waits for the check
        let foreignDir = remoteDir + "/拍摄/2026.11.25 Foreign/Cam A/PRIVATE/M4ROOT/CLIP"
        try? fm.createDirectory(atPath: foreignDir, withIntermediateDirectories: true)
        fm.createFile(atPath: foreignDir + "/C0001.MP4", contents: Data("clip from some other card".utf8))
        let fBefore = Set(jobs.map { $0.id })
        if case .files(let m) = await listCardFolder(remote: remote, path: "拍摄/2026.11.25 Foreign/Cam A") {
            check(m == ["PRIVATE/M4ROOT/CLIP/C0001.MP4": 25], "cloud listing is folder-relative \(m)")
        } else { check(false, "cloud listing") }
        check(CardScanner.scan(root: v[0].url).files["PRIVATE/M4ROOT/CLIP/C0001.MP4"] != nil, "card files are root-relative")
        CardImportPanel.open(engine: self, cards: [CardSource(v[0])], focus: false)
        if let p = CardImportPanel.shared {
            p.vc.setDestination(remote: remote, root: "拍摄")
            p.vc.setFields(date: day, project: "Foreign", shoot: "", cameras: ["Cam A"])
            p.vc.start()      // pressed immediately: must wait for the cloud check instead of merging
            check(p.vc.isStartPending || CardImportPanel.shared == nil, "start waits for cloud check")
            for _ in 0..<100 where CardImportPanel.shared != nil { try? await Task.sleep(nanoseconds: 200_000_000) }
            check(CardImportPanel.shared == nil, "sheet started after the check")
        } else { check(false, "foreign sheet") }
        let fj = jobs.filter { !fBefore.contains($0.id) }
        check(fj.count == 1 && fj.first?.cardFolder == "\(remote):拍摄/2026.11.25 Foreign/Cam A/Card 2", "foreign folder → Card 2 \(fj.map { $0.cardFolder ?? "-" })")
        await waitJobs(fj.map { $0.id })
        check(fm.contents(atPath: foreignDir + "/C0001.MP4") == Data("clip from some other card".utf8)
              && fm.fileExists(atPath: remoteDir + "/拍摄/2026.11.25 Foreign/Cam A/Card 2/PRIVATE/M4ROOT/CLIP/C0001.MP4"), "foreign clips untouched")
        // A folder that holds this card's own files (history lost) is reused: incremental
        let compatDir = remoteDir + "/拍摄/2026.11.25 Compatible/Cam B/PRIVATE/M4ROOT/CLIP"
        try? fm.createDirectory(atPath: compatDir, withIntermediateDirectories: true)
        try? fm.copyItem(atPath: v[1].url.path + "/PRIVATE/M4ROOT/CLIP/C0001.MP4", toPath: compatDir + "/C0001.MP4")
        CardImportPanel.open(engine: self, cards: [CardSource(v[1])], focus: false)
        if let p = CardImportPanel.shared {
            p.vc.setDestination(remote: remote, root: "拍摄")
            p.vc.setFields(date: day, project: "Compatible", shoot: "", cameras: ["Cam B"])
            for _ in 0..<60 where !p.vc.isPreviewSettled { try? await Task.sleep(nanoseconds: 200_000_000) }
            p.vc.recompute()
            check(p.vc.previewPaths == ["\(remote):拍摄/2026.11.25 Compatible/Cam B/"], "own files in cloud → reuse \(p.vc.previewPaths)")
            p.close()
        } else { check(false, "compatible sheet") }
        // --immutable refusing to replace a same-named file is a clear failure, not an endless retry
        var s3 = settings; s3.immutable = true
        let iid = addCardJobs([CardJobSpec(root: v[0].url, name: v[0].name, uuid: "IMM-TEST",
                                           naming: ShootNaming(date: day, project: "Foreign", shoot: "", camera: "Cam A", card: v[0].name))],
                              remote: remote, root: "拍摄", settings: s3, presetName: "Imm")
        unbindSyntheticCard(iid)
        await waitJobs(iid)
        let ij = job(iid.first ?? UUID())
        check(ij?.status == .failed && (ij?.error ?? "").contains("immutable file modified"), "name clash fails clearly (\(ij?.status.rawValue ?? "-"))")

        // 15. Sheet behaviour: more clips dropped from the same card merge; Choose… waits for the picker; Back up all = cards only
        let c2 = v[1].url.appendingPathComponent("PRIVATE/M4ROOT/CLIP/C0002.MP4"), c3 = v[1].url.appendingPathComponent("PRIVATE/M4ROOT/CLIP/C0003.MP4")
        CardImportPanel.open(engine: self, cards: cardSources(for: [c2]).cards, focus: false)
        CardImportPanel.open(engine: self, cards: cardSources(for: [c3]).cards, focus: false)
        if let p = CardImportPanel.shared {
            check(p.vc.rows.count == 1 && p.vc.rows[0].source.items?.map { $0.lastPathComponent } == ["C0002.MP4", "C0003.MP4"], "second drop merges")
            p.close()
        } else { check(false, "drop sheet") }
        CardImportPanel.open(engine: self, cards: [CardSource(v[2])], focus: false)
        if let p = CardImportPanel.shared {
            p.vc.setDestination(remote: remote, root: "拍摄")
            p.vc.setMode(row: 0, choose: true)
            p.vc.recompute()
            check(p.vc.rows[0].isAwaitingChoice && !p.vc.isStartEnabled && !p.vc.rows[0].isIncluded, "choose waits for the picker")
            for _ in 0..<60 where p.vc.rows[0].isAwaitingChoice { try? await Task.sleep(nanoseconds: 200_000_000) }
            check(!p.vc.rows[0].isAwaitingChoice, "picker answered")
            p.close()
        } else { check(false, "choose sheet") }
        setNeverOffer(v[0], true)
        check(!offerableCards.contains { $0.identity == v[0].identity } && offerableCards.contains { $0.identity == v[1].identity }, "back up all skips muted")
        setNeverOffer(v[0], false)

        // 16. Re-inserted card with footage from a later day: keep the remembered date, but point out the newer day
        let late = v[0].url.appendingPathComponent("PRIVATE/M4ROOT/CLIP")
        fm.createFile(atPath: late.appendingPathComponent("C0009.MP4").path, contents: Data(repeating: 9, count: 30_000))
        fm.createFile(atPath: late.appendingPathComponent("C0009M01.XML").path,
                      contents: Data(#"<NonRealTimeMeta><CreationDate value="2026-11-27T10:00:00+08:00"/><Device manufacturer="Sony" modelName="ILME-FX3" serialNo="5012345"/></NonRealTimeMeta>"#.utf8))
        CardImportPanel.open(engine: self, cards: [CardSource(v[0])], focus: false)
        if let p = CardImportPanel.shared {
            for _ in 0..<60 where !p.vc.isPreviewSettled { try? await Task.sleep(nanoseconds: 200_000_000) }
            check(QueueEngine.dayKey(p.vc.naming.date) == "2026-11-25" && p.vc.newerDayOffered == "2026-11-27", "newer footage offered (\(p.vc.newerDayOffered ?? "-"))")
            p.close()
        } else { check(false, "newer-day sheet") }

        if fails.isEmpty {
            err("INGEST_OK checks=\(checks)\n")
        } else {
            err("INGEST_FAIL \(fails.count)/\(checks): " + fails.joined(separator: " ; ") + "\n")
        }
    }

    private func job(_ id: UUID) -> TransferJob? { jobs.first { $0.id == id } ?? history.first { $0.id == id } }

    private func waitJobs(_ ids: [UUID]) async {
        for _ in 0..<240 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            let st = ids.compactMap { job($0)?.status }
            if st.count == ids.count, st.allSatisfy({ $0 == .completed || $0 == .failed || $0 == .canceled }) { break }
        }
        for id in ids where job(id)?.status != .completed {
            FileHandle.standardError.write(Data("INGEST job \(id) status=\(job(id)?.status.rawValue ?? "-") err=\(job(id)?.error ?? "-")\n".utf8))
        }
    }

    /// v1.4 merge: these specs use a made-up card UUID on a real (fake) card folder, so no mounted card ever matches it.
    /// Unbind them from the jobs card tracking (which would wait for card "REPLACE-TEST" forever) before the queue starts them.
    private func unbindSyntheticCard(_ ids: [UUID]) {
        for id in ids { if let i = jobs.firstIndex(where: { $0.id == id }) { jobs[i].volumeRoot = nil } }
    }
}

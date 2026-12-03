import AppKit

// MARK: - Test tooling for the card content picker (no rclone, no network, never touches /Volumes except CFTEST_ images)
//
//   CLOUDFERRY_SELFTEST_PICKER=<new empty dir>   builds five fake cards there (Sony XAVC, Canon DCIM, Panasonic P2,
//                                                mixed formats, 20,000 files) and runs the full suite
//                                                -> "PICKER_OK ..." / "PICKER_FAIL ..."
//   CLOUDFERRY_SELFTEST_PICKER=<card folder>     generic checks on any folder (junk, sidecars, partition, sorting)
//   CLOUDFERRY_SNAPSHOT_PICKER=<out dir>         renders the picker sheet in several states to PNGs
//       + CLOUDFERRY_PICKER_CARD=<card folder>   (required) the card to show
//       + CLOUDFERRY_PICKER_SCAN_CARD=<folder>   (optional) a big card for the "scanning" shot
//   CLOUDFERRY_MAKE_FAKE_CARDS=<dir>             only build the fake cards
// All of them require CLOUDFERRY_DATA_DIR (test preferences suite). Combine with CLOUDFERRY_LANG / CLOUDFERRY_THEME.

enum CardPickerLab {
    static func runIfRequested() {
        let env = ProcessInfo.processInfo.environment
        let selftest = env["CLOUDFERRY_SELFTEST_PICKER"], snap = env["CLOUDFERRY_SNAPSHOT_PICKER"], make = env["CLOUDFERRY_MAKE_FAKE_CARDS"]
        guard selftest != nil || snap != nil || make != nil else { return }
        guard isTestDataDir else { err("PICKER_FAIL set CLOUDFERRY_DATA_DIR to a test folder first\n"); exit(2) }
        // Never touch real cards: only test folders, or disk images the test made itself (volume name CFTEST_…).
        let paths = [selftest, snap, make, env["CLOUDFERRY_PICKER_CARD"], env["CLOUDFERRY_PICKER_SCAN_CARD"]]
        for p in paths.compactMap({ $0 }) where isOnRealVolume(p) {
            err("PICKER_FAIL refusing to use \(p): test folders must not be under /Volumes (except CFTEST_ disk images)\n"); exit(2)
        }
        MainActor.assumeIsolated {
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.prohibited)
            AppTheme.apply()
            if let make { makeFixtures(URL(fileURLWithPath: make)); err("FAKE_CARDS_OK \(make)\n"); exit(0) }
            if let selftest { exit(runSelfTest(URL(fileURLWithPath: selftest)) ? 0 : 1) }
            if let snap, let card = env["CLOUDFERRY_PICKER_CARD"] {
                snapshots(to: URL(fileURLWithPath: snap), card: URL(fileURLWithPath: card),
                          scanCard: env["CLOUDFERRY_PICKER_SCAN_CARD"].map { URL(fileURLWithPath: $0) })
                exit(0)
            }
            err("PICKER_FAIL CLOUDFERRY_SNAPSHOT_PICKER needs CLOUDFERRY_PICKER_CARD\n"); exit(2)
        }
    }

    static func err(_ s: String) { FileHandle.standardError.write(Data(s.utf8)) }

    /// True for anything on a mounted volume other than a CFTEST_ test image: symlinks resolved, case ignored
    /// (APFS is case-insensitive), and the /System/Volumes/Data/Volumes spelling of /Volumes covered too.
    static func isOnRealVolume(_ p: String) -> Bool {
        let path = resolveLinks(p).lowercased()
        for base in volumeRoots where path == base || path.hasPrefix(base + "/") {
            return !path.dropFirst(base.count + 1).hasPrefix("cftest_")
        }
        return false
    }
    private static let volumeRoots = ["/volumes", "/system/volumes/data/volumes"]

    /// Follows symbolic links one component at a time (dangling ones too, unlike resolvingSymlinksInPath), and stops
    /// as soon as the path reaches a volume root, so nothing inside /Volumes is ever looked at.
    static func resolveLinks(_ p: String) -> String {
        var comps = (URL(fileURLWithPath: p).standardizedFileURL.path as NSString).pathComponents
        var out = "/"
        var i = 1, hops = 0
        while i < comps.count {
            if volumeRoots.contains(out.lowercased()) { return (out as NSString).appendingPathComponent(comps[i...].joined(separator: "/")) }
            let next = (out as NSString).appendingPathComponent(comps[i])
            if hops < 40, let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: next) {
                hops += 1
                let target = dest.hasPrefix("/") ? dest : (out as NSString).appendingPathComponent(dest)
                comps = (URL(fileURLWithPath: target).standardizedFileURL.path as NSString).pathComponents + comps[(i + 1)...]
                out = "/"; i = 1
                continue
            }
            out = next; i += 1
        }
        return out
    }

    // MARK: run-loop helpers

    @MainActor static func spin(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: min(end, Date().addingTimeInterval(0.01))) }
    }
    @MainActor @discardableResult
    static func wait(_ timeout: TimeInterval, _ cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { return false }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        return true
    }
    /// Hosts the view in an off-screen window so the outline really lays out and creates (only) visible rows.
    @MainActor static func host(_ v: NSView, size: NSSize) -> NSWindow {
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        w.contentView = container
        v.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(v)
        NSLayoutConstraint.activate([
            v.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            v.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            v.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            v.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
        ])
        container.layoutSubtreeIfNeeded()
        return w
    }

    // MARK: fake cards

    static func localDate(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min)) ?? Date()
    }

    static func makeFixtures(_ dir: URL) {
        let fm = FileManager.default
        func put(_ card: URL, _ rel: String, bytes: Int, date: Date? = nil, text: String? = nil) {
            let u = card.appendingPathComponent(rel)
            try? fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = text.map { Data($0.utf8) } ?? Data(count: bytes)
            fm.createFile(atPath: u.path, contents: data, attributes: date.map { [.modificationDate: $0] })
        }
        // Sony XAVC card: 40 clips over two shooting days (camera clock in the XML), all copied on Nov 30 (file dates).
        let sony = dir.appendingPathComponent("cf-sony")
        let copied = localDate(2026, 11, 30, 10, 0)
        for i in 1...40 {
            let c = String(format: "C%04d", i)
            let day = i <= 25 ? 24 : 25
            let hh = 9 + (i * 7) / 60, mm = (i * 7) % 60
            let stamp = String(format: "2026-11-%02dT%02d:%02d:31+08:00", day, hh, mm)
            put(sony, "PRIVATE/M4ROOT/CLIP/\(c).MP4", bytes: 1000 * i, date: copied)
            put(sony, "PRIVATE/M4ROOT/CLIP/\(c)M01.XML", bytes: 0, date: copied, text: """
                <?xml version="1.0" encoding="UTF-8"?>
                <NonRealTimeMeta xmlns="urn:schemas-professionalDisc:nonRealTimeMeta:ver.2.20" lastUpdate="\(stamp)">
                \t<Duration value="250"/>
                \t<CreationDate value="\(stamp)"/>
                \t<Device manufacturer="Sony" modelName="ILCE-7SM3" serialNo="5012345"/>
                </NonRealTimeMeta>
                """)
            put(sony, "PRIVATE/M4ROOT/THMBNL/\(c)T01.JPG", bytes: 500, date: copied)
            put(sony, "PRIVATE/M4ROOT/SUB/\(c)S03.MP4", bytes: 200 * i, date: copied)
        }
        put(sony, "PRIVATE/M4ROOT/MEDIAPRO.XML", bytes: 0, date: copied, text: "<MediaProfile/>")
        put(sony, "PRIVATE/M4ROOT/STATUS.BIN", bytes: 64, date: copied)
        put(sony, "PRIVATE/M4ROOT/CUEUP.XML", bytes: 0, date: copied, text: "<CueUpInfo/>")
        for f in ["AVIN0001.BNP", "AVIN0001.INP", "AVIN0001.INT", "PRV00001.BIN"] { put(sony, "AVF_INFO/\(f)", bytes: 128, date: copied) }
        for i in 1...5 {
            let n = String(format: "DSC%05d", i)
            put(sony, "DCIM/100MSDCF/\(n).ARW", bytes: 4000 + i, date: localDate(2026, 11, 24, 12, i))
            put(sony, "DCIM/100MSDCF/\(n).JPG", bytes: 1500 + i, date: localDate(2026, 11, 24, 12, i))
        }
        put(sony, "notes.txt", bytes: 0, date: localDate(2026, 11, 25, 12, 0), text: "shot list")
        for j in [".DS_Store", "PRIVATE/M4ROOT/CLIP/._C0001.MP4", ".Spotlight-V100/Store-V2/x/store.db", ".fseventsd/fseventsd-uuid",
                  ".Trashes/501/C9999.MP4", "System Volume Information/IndexerVolumeGuid", ".apdisk", "DCIM/100MSDCF/Thumbs.db",
                  "desktop.ini", ".TemporaryItems/folders.501/tmp"] { put(sony, j, bytes: 77) }

        // Canon photo card: CR3 + JPG over three days, XMP sidecars for the first ten, Canon catalog + DPOF index.
        let canon = dir.appendingPathComponent("cf-canon")
        for i in 1...60 {
            let n = String(format: "IMG_%04d", i)
            let d = localDate(2026, 10, 1 + (i - 1) / 20, 10, (i - 1) % 20)
            put(canon, "DCIM/100CANON/\(n).CR3", bytes: 3000 + i, date: d)
            put(canon, "DCIM/100CANON/\(n).JPG", bytes: 1000 + i, date: d)
            if i <= 10 { put(canon, "DCIM/100CANON/\(n).XMP", bytes: 0, date: d, text: "<x:xmpmeta/>") }
        }
        put(canon, "DCIM/CANONMSC/M0100.CTG", bytes: 256)
        put(canon, "MISC/AUTPRINT.MRK", bytes: 0, text: "[HDR]")
        for j in ["DCIM/100CANON/._IMG_0001.CR3", ".DS_Store", ".Trashes/501/IMG_9999.JPG"] { put(canon, j, bytes: 50) }

        // Panasonic P2: three clips, each = VIDEO MXF + 4 AUDIO MXF tracks + CLIP XML + ICON BMP (+ a voice memo for
        // clip 2), proxies with .BIN metadata, a stray icon without a clip, LASTCLIP.TXT. File dates all say Nov 30;
        // the shooting dates are only in the clip XML (element form).
        let p2 = dir.appendingPathComponent("cf-p2")
        for (n, id) in ["0001H7", "0002H7", "0003H7"].enumerated() {
            let stamp = n < 2 ? "2026-10-05T1\(4 + n):03:12+09:00" : "2026-10-06T09:41:00+09:00"
            put(p2, "CONTENTS/VIDEO/\(id).MXF", bytes: 9000 + n, date: copied)
            for t in 0..<4 { put(p2, "CONTENTS/AUDIO/\(id)0\(t).MXF", bytes: 700 + t, date: copied) }
            put(p2, "CONTENTS/CLIP/\(id).XML", bytes: 0, date: copied, text: """
                <?xml version="1.0" encoding="UTF-8" standalone="no" ?>
                <P2Main xmlns="urn:schemas-Professional-Plug-in:P2:ClipMetadata:v3.1">
                \t<ClipContent><ClipName>\(id)</ClipName><GlobalClipID>060A2B340101010501010D4313000000</GlobalClipID>
                \t<ClipMetadata><Access><Creator>CAM</Creator><CreationDate>\(stamp)</CreationDate>
                \t<LastUpdateDate>\(stamp)</LastUpdateDate></Access>
                \t<Device><Manufacturer>Panasonic</Manufacturer><SerialNo.>F9TCA0045</SerialNo.><ModelName>AG-HPX250</ModelName></Device>
                \t</ClipMetadata></ClipContent>
                </P2Main>
                """)
            put(p2, "CONTENTS/ICON/\(id).BMP", bytes: 300, date: copied)
            put(p2, "CONTENTS/PROXY/\(id).MP4", bytes: 400 + n, date: copied)
            put(p2, "CONTENTS/PROXY/\(id).BIN", bytes: 40, date: copied)
        }
        put(p2, "CONTENTS/VOICE/0002H700.WAV", bytes: 250, date: copied)
        put(p2, "CONTENTS/ICON/0009ZZ.BMP", bytes: 300, date: copied)
        put(p2, "LASTCLIP.TXT", bytes: 0, date: copied, text: "0003H7")
        put(p2, ".DS_Store", bytes: 60)

        // Mixed formats: GoPro chapters, Insta360 dual-lens, Canon XF clip folders, CinemaDNG and ARRIRAW frame
        // folders, XDCAM EX, RED, Leica DNG stills (not a sequence), Windows-spelled junk.
        let mixed = dir.appendingPathComponent("cf-mixed")
        let shot = localDate(2026, 10, 2, 10, 15)
        for f in ["GX010123.MP4", "GX020123.MP4", "GX030123.MP4", "GX010123.THM", "GL010123.LRV", "GL020123.LRV", "GL030123.LRV",
                  "GX010124.MP4", "GX010124.THM", "GL010124.LRV", "GOPR0050.MP4", "GP010050.MP4", "GOPR0050.THM", "GOPR0051.JPG"] {
            put(mixed, "DCIM/100GOPRO/\(f)", bytes: 1000, date: shot)
        }
        for f in ["VID_20261002_101500_00_007.insv", "VID_20261002_101500_10_007.insv", "LRV_20261002_101500_01_007.lrv",
                  "IMG_20261002_102000_00_008.insp", "IMG_20261002_102000_10_008.insp"] {
            put(mixed, "DCIM/Camera01/\(f)", bytes: 800, date: shot)
        }
        for f in ["AA0001/AA000101.MXF", "AA0001/AA000102.MXF", "AA0001/AA0001.XML", "AA0001/AA0001.CPF",
                  "AA0002/AA000201.MXF", "AA0002/AA0002.XML"] {
            put(mixed, "CONTENTS/CLIPS001/\(f)", bytes: 600, date: shot, text: f.hasSuffix(".XML") ? "<ClipInfo/>" : nil)
        }
        put(mixed, "CONTENTS/CLIPS001/INDEX.MIF", bytes: 32, date: shot)
        for i in 0..<30 { put(mixed, "BMPCC/A001_10021530_C001/A001_10021530_C001_\(String(format: "%06d", i)).dng", bytes: 100, date: shot) }
        put(mixed, "BMPCC/A001_10021530_C001/A001_10021530_C001.wav", bytes: 500, date: shot)
        for i in 1...5 { put(mixed, "ARRI/A001C001_261002_R1AB/A001C001_261002_R1AB.\(String(format: "%07d", i)).ari", bytes: 100, date: shot) }
        put(mixed, "BPAV/CLPR/408_0001_01/408_0001_01.MP4", bytes: 2000, date: shot)
        put(mixed, "BPAV/CLPR/408_0001_01/408_0001_01M01.XML", bytes: 0, date: shot,
            text: "<NonRealTimeMeta><CreationDate value=\"2026-10-03T08:00:00-04:00\"/><Device manufacturer=\"Sony\" modelName=\"PMW-EX1\" serialNo=\"77\"/></NonRealTimeMeta>")
        for f in ["408_0001_01I01.PPN", "408_0001_01R01.BIM", "408_0001_01C01.SMI"] { put(mixed, "BPAV/CLPR/408_0001_01/\(f)", bytes: 50, date: shot) }
        for f in ["TAKR/408_0001/408_0001M01.XML", "TAKR/408_0001/408_0001.SMI", "MEDIAPRO.XML", "CUEUP.XML"] {
            put(mixed, "BPAV/\(f)", bytes: 0, date: shot, text: "<x/>")
        }
        for f in ["A001_C002_1002XY_001.R3D", "A001_C002_1002XY_002.R3D", "A001_C002_1002XY.RMD"] {
            put(mixed, "RED/A001_C002_1002XY.RDC/\(f)", bytes: 900, date: shot)
        }
        for f in ["L1000001.DNG", "L1000002.DNG"] { put(mixed, "DCIM/100LEICA/\(f)", bytes: 700, date: shot) }
        for j in [".ds_store", "DCIM/100GOPRO/Desktop.ini", "DCIM/Camera01/THUMBS.DB", "DCIM/100GOPRO/._GX010123.MP4"] { put(mixed, j, bytes: 33) }

        // 20,000 files: 200 folders × (40 JPG + 20 DNG + 20 MP4 + 20 same-stem XML), ten shooting days.
        let big = dir.appendingPathComponent("cf-20k")
        for f in 0..<200 {
            let folder = "DCIM/\(100 + f)MEDIA"
            try? fm.createDirectory(at: big.appendingPathComponent(folder), withIntermediateDirectories: true)
            let base = localDate(2026, 9, 1 + f / 20, 8, 0)
            for i in 0..<40 { put(big, "\(folder)/IMG_\(String(format: "%04d", i)).JPG", bytes: 900 + i, date: base.addingTimeInterval(Double(i) * 60)) }
            for i in 0..<20 { put(big, "\(folder)/RAW_\(String(format: "%04d", i)).DNG", bytes: 2000 + i, date: base.addingTimeInterval(Double(i) * 60)) }
            for i in 0..<20 {
                let c = "CLIP_\(String(format: "%04d", i))"
                put(big, "\(folder)/\(c).MP4", bytes: 5000 + i, date: base.addingTimeInterval(Double(i) * 90))
                put(big, "\(folder)/\(c).XML", bytes: 0, date: base, text: "<clip/>")
            }
        }
    }

    // MARK: self-test

    @MainActor final class Checker {
        var failures: [String] = []
        func check(_ ok: Bool, _ what: @autoclosure () -> String) { if !ok { failures.append(what()) } }
    }

    @MainActor static func runSelfTest(_ dir: URL) -> Bool {
        let fm = FileManager.default
        let contents = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        let isFixtureDir = contents.isEmpty || Set(["cf-sony", "cf-canon", "cf-p2", "cf-mixed", "cf-20k"]).isSubset(of: Set(contents))
        if !isFixtureDir {
            let c = Checker()
            let info = genericChecks(card: dir, c)
            if c.failures.isEmpty { err("PICKER_OK card=\(dir.lastPathComponent) \(info)\n"); return true }
            err("PICKER_FAIL " + c.failures.prefix(12).joined(separator: " | ") + "\n"); return false
        }
        if contents.isEmpty {
            let t0 = Date()
            makeFixtures(dir)
            err("picker: built fake cards in \(String(format: "%.1f", Date().timeIntervalSince(t0))) s\n")
        }
        let c = Checker()
        let sonyInfo = genericChecks(card: dir.appendingPathComponent("cf-sony"), c)
        sonyChecks(dir.appendingPathComponent("cf-sony"), c)
        restoreChecks(dir.appendingPathComponent("cf-sony"), c)
        let canonInfo = genericChecks(card: dir.appendingPathComponent("cf-canon"), c)
        canonChecks(dir.appendingPathComponent("cf-canon"), c)
        let p2Info = genericChecks(card: dir.appendingPathComponent("cf-p2"), c)
        p2Checks(dir.appendingPathComponent("cf-p2"), c)
        let mixedInfo = genericChecks(card: dir.appendingPathComponent("cf-mixed"), c)
        mixedChecks(dir.appendingPathComponent("cf-mixed"), c)
        let bigInfo = bigChecks(dir.appendingPathComponent("cf-20k"), c)
        if c.failures.isEmpty {
            err("PICKER_OK sony[\(sonyInfo)] canon[\(canonInfo)] p2[\(p2Info)] mixed[\(mixedInfo)] big[\(bigInfo)]\n")
            return true
        }
        err("PICKER_FAIL " + c.failures.prefix(15).joined(separator: " | ") + (c.failures.count > 15 ? " | …" : "") + "\n")
        return false
    }

    /// Opens a picker on the card, waits for the scan and returns it (with a hosting window kept alive by the caller).
    @MainActor static func openPicker(_ card: URL, _ c: Checker, timeout: TimeInterval = 60) -> (CardContentPickerView, NSWindow, Int)? {
        let p = CardContentPickerView(root: card)
        var changes = 0
        p.onChange = { _ in changes += 1 }
        let w = host(p, size: NSSize(width: 760, height: 560))
        guard wait(timeout, { !p.isScanning }), p.scan != nil else {
            c.check(false, "\(card.lastPathComponent): scan did not finish (\(p.lastError ?? "timeout"))"); return nil
        }
        p.layoutSubtreeIfNeeded()
        return (p, w, changes)
    }

    /// Checks that hold for any card.
    @MainActor static func genericChecks(card: URL, _ c: Checker) -> String {
        let name = card.lastPathComponent
        guard let (p, w, _) = openPicker(card, c), let scan = p.scan, let model = p.model else { return "no scan" }
        defer { w.close() }
        var changes = 0
        p.onChange = { _ in changes += 1 }

        // Oracle: an independent walk that skips junk by last path component.
        var disk = Set<String>()
        func walk(_ u: URL, _ rel: String) {
            for n in (try? FileManager.default.contentsOfDirectory(atPath: u.path)) ?? [] where !CardClassifier.isJunk(n) {
                let child = u.appendingPathComponent(n)
                let r = rel.isEmpty ? n : rel + "/" + n
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue { walk(child, r) }
                else if (try? child.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true { disk.insert(r) }
            }
        }
        walk(card, "")
        let scanned = Set(scan.files.map(\.path))
        c.check(scanned == disk, "\(name): scan≠disk missing=\(Array(disk.subtracting(scanned).prefix(3))) extra=\(Array(scanned.subtracting(disk).prefix(3)))")
        func junkFree(_ paths: [String]) -> Bool {
            paths.allSatisfy { !$0.split(separator: "/").contains { CardClassifier.isJunk(String($0)) } }
        }
        c.check(junkFree(scan.files.map(\.path)), "\(name): junk in scan")
        // Every file has exactly one owner: one item or the card index.
        var owners = [Int](repeating: 0, count: scan.files.count)
        for it in scan.items { for f in it.files { owners[f] += 1 } }
        for f in scan.indexFiles { owners[f] += 1 }
        c.check(owners.allSatisfy { $0 == 1 }, "\(name): files not partitioned (\(owners.filter { $0 != 1 }.count) bad)")

        // Default = whole card.
        let s0 = p.selection
        c.check(s0.wholeCard && s0.relativePaths.isEmpty && s0.fileCount == scan.files.count && s0.totalBytes == scan.totalBytes,
                "\(name): default not whole card (\(s0.fileCount)/\(scan.files.count))")
        // Nothing.
        p.selectNone()
        c.check(!p.selection.wholeCard && p.selection.relativePaths.isEmpty && p.selection.fileCount == 0 && p.selection.isEmpty,
                "\(name): select none")
        let indexPaths = Set(scan.indexFiles.map { scan.files[$0].path })
        var sizeByPath: [String: Int64] = [:]
        for f in scan.files { sizeByPath[f.path] = f.size }
        for m in CardContentPickerView.Mode.allCases {
            p.setMode(m)
            guard let first = p.roots.first else { c.check(scan.items.isEmpty, "\(name): \(m) has no roots"); continue }
            let before = p.selection
            c.check(before.isEmpty, "\(name): \(m) mode switch changed the selection")
            p.toggle(first)
            let s = p.selection
            var expect = Set<String>()
            for i in first.items { for f in scan.items[i].files { expect.insert(scan.files[f].path) } }
            expect.formUnion(indexPaths)
            let whole = first.items.count == scan.items.count
            if whole {
                c.check(s.wholeCard && s.relativePaths.isEmpty, "\(name): \(m) first group = everything but not wholeCard")
            } else {
                c.check(!s.wholeCard, "\(name): \(m) partial says wholeCard")
                c.check(Set(s.relativePaths) == expect, "\(name): \(m) paths ≠ group files + index (\(s.relativePaths.count) vs \(expect.count))")
                c.check(s.relativePaths == s.relativePaths.sorted(), "\(name): \(m) paths not sorted")
                c.check(Set(s.relativePaths).count == s.relativePaths.count, "\(name): \(m) duplicate paths")
                c.check(junkFree(s.relativePaths), "\(name): \(m) junk selected")
                c.check(s.fileCount == s.relativePaths.count, "\(name): \(m) fileCount")
                let bytes = s.relativePaths.reduce(Int64(0)) { $0 + (sizeByPath[$1] ?? 0) }
                c.check(s.totalBytes == bytes, "\(name): \(m) totalBytes \(s.totalBytes) ≠ \(bytes)")
                // The compact form describes exactly the same files, and restoring from it gives the same choice.
                c.check(expand(s.compactPaths, scan) == Set(s.relativePaths), "\(name): \(m) compactPaths ≠ relativePaths \(s.compactPaths.prefix(6))")
                c.check(s.compactPaths == s.compactPaths.sorted() && s.compactPaths.count <= s.relativePaths.count, "\(name): \(m) compactPaths order")
                p.restore(relativePaths: s.compactPaths)
                c.check(p.selection == s, "\(name): \(m) restore(compactPaths) changed the selection")
            }
            c.check(p.checkState(first) == .on, "\(name): \(m) group checkbox not on after toggle")
            // Switching mode keeps the choice.
            let keep = p.selection
            for other in CardContentPickerView.Mode.allCases where other != m {
                p.setMode(other)
                c.check(p.selection == keep, "\(name): switching \(m)→\(other) changed the selection")
            }
            p.setMode(m)
            p.selectNone()
        }
        // Filter: only matching items, selection untouched.
        p.selectAll()
        c.check(p.selection.wholeCard && model.isEverything, "\(name): select all")
        if let probe = scan.items.first {
            p.setMode(.type)
            p.setFilter(probe.name)
            let leaves = p.roots.flatMap { $0.children }.filter(\.isItem)
            c.check(!leaves.isEmpty && leaves.allSatisfy {
                if case .item(let i) = $0.kind { return scan.items[i].primaryPath.localizedCaseInsensitiveContains(probe.name) || scan.items[i].name.localizedCaseInsensitiveContains(probe.name) }
                return false
            }, "\(name): filter shows non-matching items")
            c.check(p.selection.wholeCard, "\(name): filtering changed the selection")
            p.setFilter("")
        }
        c.check(changes > 0, "\(name): onChange never called")
        return "files=\(scan.files.count) items=\(scan.items.count) index=\(scan.indexFiles.count) junk=\(scan.junkCount) scan=\(String(format: "%.2f", scan.elapsed))s"
    }

    /// Files described by a compact selection ("FOLDER/" = every file inside it).
    @MainActor static func expand(_ compact: [String], _ scan: CardScan) -> Set<String> {
        let folders = compact.filter { $0.hasSuffix("/") }
        let files = Set(compact.filter { !$0.hasSuffix("/") })
        return Set(scan.files.map(\.path).filter { p in files.contains(p) || folders.contains { p.hasPrefix($0) } })
    }

    @MainActor static func node(_ roots: [CardPickerNode], _ title: String) -> CardPickerNode? {
        for r in roots {
            if r.title == title { return r }
            if let n = node(r.children, title) { return n }
        }
        return nil
    }

    @MainActor static func sonyChecks(_ card: URL, _ c: Checker) {
        guard let (p, w, _) = openPicker(card, c), let scan = p.scan else { return }
        defer { w.close() }
        let byKind = Dictionary(grouping: scan.items, by: \.kind).mapValues(\.count)
        c.check(byKind[.video] == 40 && byKind[.raw] == 5 && byKind[.photo] == 5 && byKind[.proxy] == 40 && byKind[.other] == 1,
                "sony: kinds \(byKind)")
        c.check(scan.files.count == 178, "sony: files \(scan.files.count) ≠ 178")
        c.check(scan.indexFiles.count == 7, "sony: index files \(scan.indexFiles.count) ≠ 7")
        c.check(scan.devices == ["ILCE-7SM3 #5012345"], "sony: devices \(scan.devices)")
        c.check(!scan.files.contains { $0.path.contains("C9999") }, "sony: media inside .Trashes was scanned")
        // Every clip carries its XML and thumbnail; proxies are separate.
        for it in scan.items where it.kind == .video {
            let stem = (it.name as NSString).deletingPathExtension
            let paths = Set(it.files.map { scan.files[$0].path })
            c.check(paths == ["PRIVATE/M4ROOT/CLIP/\(stem).MP4", "PRIVATE/M4ROOT/CLIP/\(stem)M01.XML", "PRIVATE/M4ROOT/THMBNL/\(stem)T01.JPG"],
                    "sony: \(it.name) files \(paths.sorted())")
        }
        // One clip, chosen through the filter: the clip, its sidecars and the card index — nothing else.
        p.setMode(.type)
        p.selectNone()
        p.setFilter("C0007")
        c.check(p.roots.map(\.title) == [CardMediaKind.video.title, CardMediaKind.proxy.title], "sony: filter roots \(p.roots.map(\.title))")
        if let clip = p.roots.first?.children.first { p.toggle(clip) }
        let expect = ["AVF_INFO/AVIN0001.BNP", "AVF_INFO/AVIN0001.INP", "AVF_INFO/AVIN0001.INT", "AVF_INFO/PRV00001.BIN",
                      "PRIVATE/M4ROOT/CLIP/C0007.MP4", "PRIVATE/M4ROOT/CLIP/C0007M01.XML", "PRIVATE/M4ROOT/CUEUP.XML",
                      "PRIVATE/M4ROOT/MEDIAPRO.XML", "PRIVATE/M4ROOT/STATUS.BIN", "PRIVATE/M4ROOT/THMBNL/C0007T01.JPG"]
        c.check(p.selection.relativePaths == expect, "sony: single clip paths \(p.selection.relativePaths)")
        c.check(!p.selection.wholeCard && p.selection.itemCount == 1 && p.selection.days == ["2026-11-24"], "sony: single clip meta")
        p.setFilter("")
        // Proxies off: everything else stays.
        p.selectAll()
        if let proxies = p.roots.first(where: { $0.title == CardMediaKind.proxy.title }) { p.toggle(proxies) }
        c.check(!p.selection.wholeCard && p.selection.fileCount == 178 - 40 && !p.selection.relativePaths.contains { $0.contains("/SUB/") },
                "sony: proxies off \(p.selection.fileCount)")
        // Shooting days come from the clip XML (file dates all say Nov 30); proxies follow their clip.
        p.selectAll()
        p.setMode(.day)
        let days = p.roots.map { node -> String in if case .day(let k) = node.kind { return k }; return "?" }
        c.check(days == ["2026-11-24", "2026-11-25"], "sony: days \(days)")
        c.check(p.roots.map(\.items.count) == [60, 31], "sony: day sizes \(p.roots.map(\.items.count))")
        if p.roots.count == 2 {
            p.toggle(p.roots[1])
            let s = p.selection
            c.check(!s.wholeCard && s.relativePaths.contains("PRIVATE/M4ROOT/CLIP/C0025.MP4") && !s.relativePaths.contains("PRIVATE/M4ROOT/CLIP/C0026.MP4")
                    && s.relativePaths.contains("PRIVATE/M4ROOT/SUB/C0025S03.MP4") && !s.relativePaths.contains("PRIVATE/M4ROOT/SUB/C0026S03.MP4")
                    && !s.relativePaths.contains("notes.txt") && s.days == ["2026-11-24"], "sony: day 2 off")
            c.check(s.summary == L("25 个片段、10 张照片 · 1 天 · \(CardPickerFormat.bytes(s.totalBytes))", "25 clips, 10 photos · 1 day · \(CardPickerFormat.bytes(s.totalBytes))"),
                    "sony: summary “\(s.summary)”")
        }
        // Folder view: chains collapse, THMBNL (sidecars only) and AVF_INFO (index only) are hidden.
        p.selectAll()
        p.setMode(.folder)
        c.check(p.roots.map(\.title) == ["DCIM  ›  100MSDCF", "PRIVATE  ›  M4ROOT", "notes.txt"], "sony: folder roots \(p.roots.map(\.title))")
        c.check(node(p.roots, "PRIVATE  ›  M4ROOT")?.children.map(\.title) == ["CLIP", "SUB"], "sony: M4ROOT children")
        c.check(p.selection.summary.hasPrefix(L("整张卡", "Whole card")), "sony: whole-card summary “\(p.selection.summary)”")
        // Space bar toggles the selected rows.
        if let clipFolder = node(p.roots, "CLIP") {
            let row = p.outline.row(forItem: clipFolder)
            p.outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            p.outline.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                     context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)!)
            c.check(p.checkState(clipFolder) == .off && !p.selection.wholeCard, "sony: space did not untick")
        }
        // Restoring an earlier choice by paths.
        p.restore(relativePaths: ["PRIVATE/M4ROOT/CLIP/C0003.MP4", "DCIM/100MSDCF/DSC00002.ARW"])
        c.check(p.selection.itemCount == 2 && p.selection.relativePaths.contains("PRIVATE/M4ROOT/CLIP/C0003M01.XML"), "sony: restore")
    }

    @MainActor static func canonChecks(_ card: URL, _ c: Checker) {
        guard let (p, w, _) = openPicker(card, c), let scan = p.scan else { return }
        defer { w.close() }
        let byKind = Dictionary(grouping: scan.items, by: \.kind).mapValues(\.count)
        c.check(byKind[.raw] == 60 && byKind[.photo] == 60 && byKind.count == 2, "canon: kinds \(byKind)")
        c.check(scan.files.count == 132, "canon: files \(scan.files.count)")
        p.setMode(.type)
        p.selectNone()
        if let raw = p.roots.first(where: { $0.title == CardMediaKind.raw.title }) { p.toggle(raw) }
        let s = p.selection
        c.check(s.fileCount == 72 && !s.relativePaths.contains { $0.hasSuffix(".JPG") } && s.relativePaths.contains("DCIM/100CANON/IMG_0003.XMP")
                && s.relativePaths.contains("DCIM/CANONMSC/M0100.CTG") && s.relativePaths.contains("MISC/AUTPRINT.MRK"),
                "canon: RAW only \(s.fileCount)")
        p.selectAll()
        p.setMode(.day)
        c.check(p.roots.count == 3 && p.roots.allSatisfy { $0.items.count == 40 }, "canon: days \(p.roots.map(\.items.count))")
        p.setMode(.folder)
        c.check(p.roots.map(\.title) == ["DCIM  ›  100CANON"], "canon: folder roots \(p.roots.map(\.title))")
        // Natural order: IMG_0002 before IMG_0010.
        if let photos = node(p.roots, "DCIM  ›  100CANON")?.children.map(\.title) {
            c.check(photos.prefix(3) == ["IMG_0001.CR3", "IMG_0001.JPG", "IMG_0002.CR3"], "canon: order \(photos.prefix(3))")
        }
    }

    /// Restoring earlier choices (before and after the scan), the compact form, filter-scoped Select all / none,
    /// and rescan keeping a partial choice.
    @MainActor static func restoreChecks(_ card: URL, _ c: Checker) {
        guard let (p, w, _) = openPicker(card, c), let scan = p.scan else { return }
        defer { w.close() }
        p.setMode(.type)
        // A partial choice: proxies off.
        if let proxies = p.roots.first(where: { $0.title == CardMediaKind.proxy.title }) { p.toggle(proxies) }
        let partial = p.selection
        c.check(partial.compactPaths == ["AVF_INFO/", "DCIM/", "PRIVATE/M4ROOT/CLIP/", "PRIVATE/M4ROOT/CUEUP.XML",
                                         "PRIVATE/M4ROOT/MEDIAPRO.XML", "PRIVATE/M4ROOT/STATUS.BIN", "PRIVATE/M4ROOT/THMBNL/", "notes.txt"],
                "restore: compact form \(partial.compactPaths)")
        // Whole card comes back as whole card (an empty path list must not mean "nothing").
        p.selectNone()
        p.restore(relativePaths: [])
        c.check(p.selection.wholeCard, "restore: [] did not restore the whole card")
        p.selectNone()
        p.restore(.everything)
        c.check(p.selection.wholeCard, "restore: .everything did not restore the whole card")
        p.selectNone()
        p.restore(CardSelection(wholeCard: true, relativePaths: [], fileCount: 178, totalBytes: 1, summary: "old"))
        c.check(p.selection.wholeCard, "restore: earlier whole-card selection")
        // Partial choices round-trip, from the full list and from the compact form.
        p.restore(partial)
        c.check(p.selection == partial, "restore: partial selection did not round-trip")
        p.selectAll()
        p.restore(relativePaths: partial.compactPaths)
        c.check(p.selection == partial, "restore: compact form did not round-trip")
        p.selectAll()
        p.restore(relativePaths: partial.relativePaths)
        c.check(p.selection == partial, "restore: path list did not round-trip")
        // Paths that match nothing on this card fall back to the whole card.
        p.selectNone()
        p.restore(relativePaths: ["SOMEWHERE/ELSE/C0001.MP4", "GONE/"])
        c.check(p.selection.wholeCard, "restore: unmatched paths should mean whole card")
        // An explicit "nothing" stays nothing.
        p.restore(CardSelection(wholeCard: false, relativePaths: [], fileCount: 0, totalBytes: 0, summary: ""))
        c.check(p.selection.isEmpty, "restore: empty selection")

        // Select all / none act on what the filter shows; hidden items keep their state.
        p.selectAll()
        p.setFilter("C0007")
        p.selectNone()
        let s = p.selection
        c.check(!s.wholeCard && s.itemCount == scan.items.count - 2 && !s.relativePaths.contains("PRIVATE/M4ROOT/CLIP/C0007.MP4")
                && !s.relativePaths.contains("PRIVATE/M4ROOT/SUB/C0007S03.MP4") && s.relativePaths.contains("PRIVATE/M4ROOT/CLIP/C0008.MP4"),
                "filter: select none touched hidden items (\(s.itemCount) of \(scan.items.count))")
        p.selectAll()
        c.check(p.selection.wholeCard, "filter: select all (shown) did not bring the two back")
        p.setFilter("/C000")   // CLIP/C0001…C0009 and SUB/C0001S03…C0009S03 (not DSC00001)
        p.selectNone()
        c.check(p.selection.itemCount == scan.items.count - 18, "filter: select none on 18 shown items (\(p.selection.itemCount))")
        p.setFilter("")
        p.selectNone()
        c.check(p.selection.isEmpty, "filter: select none without a filter")

        // Restores requested before the scan finishes are applied when it does.
        for (what, apply, ok) in [
            ("[]", { (v: CardContentPickerView) in v.restore(relativePaths: []) }, { (s: CardSelection) in s.wholeCard }),
            ("partial", { (v: CardContentPickerView) in v.restore(partial) }, { (s: CardSelection) in s == partial }),
            ("compact", { (v: CardContentPickerView) in v.restore(relativePaths: partial.compactPaths) }, { (s: CardSelection) in s == partial }),
            ("nothing", { (v: CardContentPickerView) in v.restore(CardSelection(wholeCard: false, relativePaths: [], fileCount: 0, totalBytes: 0, summary: "")) },
             { (s: CardSelection) in s.isEmpty }),
        ] as [(String, (CardContentPickerView) -> Void, (CardSelection) -> Bool)] {
            let v = CardContentPickerView(root: card)
            apply(v)
            let hw = host(v, size: NSSize(width: 760, height: 560))
            c.check(wait(30) { !v.isScanning } && ok(v.selection), "restore before scan (\(what)): \(v.selection.summary)")
            hw.close()
        }

        // Rescan keeps a partial choice; consumers hear about the whole-card interim state.
        p.restore(partial)
        var heard: [CardSelection] = []
        p.onChange = { heard.append($0) }
        p.rescan()
        c.check(p.isScanning && p.selection.wholeCard && heard.first?.wholeCard == true, "rescan: interim selection not whole card / not published")
        c.check(wait(30) { !p.isScanning } && p.selection == partial && heard.last == partial, "rescan: partial choice lost (\(p.selection.summary))")
    }

    @MainActor static func p2Checks(_ card: URL, _ c: Checker) {
        guard let (p, w, _) = openPicker(card, c), let scan = p.scan else { return }
        defer { w.close() }
        let byKind = Dictionary(grouping: scan.items, by: \.kind).mapValues(\.count)
        c.check(byKind == [.video: 3, .proxy: 3], "p2: kinds \(byKind) (audio tracks must not be separate clips)")
        c.check(scan.indexFiles.map { scan.files[$0].path } == ["CONTENTS/ICON/0009ZZ.BMP", "LASTCLIP.TXT"],
                "p2: index \(scan.indexFiles.map { scan.files[$0].path })")
        c.check(scan.devices == ["AG-HPX250 #F9TCA0045"], "p2: devices \(scan.devices)")
        for it in scan.items where it.kind == .video {
            let id = String(it.name.prefix(6))
            var want: Set<String> = ["CONTENTS/VIDEO/\(id).MXF", "CONTENTS/CLIP/\(id).XML", "CONTENTS/ICON/\(id).BMP"]
            for t in 0..<4 { want.insert("CONTENTS/AUDIO/\(id)0\(t).MXF") }
            if id == "0002H7" { want.insert("CONTENTS/VOICE/0002H700.WAV") }
            c.check(Set(it.files.map { scan.files[$0].path }) == want && it.primaryPath == "CONTENTS/VIDEO/\(id).MXF",
                    "p2: \(it.name) files \(it.files.map { scan.files[$0].path })")
            c.check(it.hasCameraDate && it.dayKey == (id == "0003H7" ? "2026-10-06" : "2026-10-05"), "p2: \(it.name) day \(it.dayKey)")
        }
        for it in scan.items where it.kind == .proxy {
            c.check(it.files.count == 2 && it.files.contains { scan.files[$0].path.hasSuffix(".BIN") }, "p2: proxy \(it.name) files")
        }
        // One P2 clip = its video, 4 audio tracks, XML, icon + the card index. Nothing else.
        p.setMode(.type)
        p.selectNone()
        p.setFilter("0001H7")
        if let clip = p.roots.first(where: { $0.title == CardMediaKind.video.title })?.children.first { p.toggle(clip) }
        p.setFilter("")
        let expect = ["CONTENTS/AUDIO/0001H700.MXF", "CONTENTS/AUDIO/0001H701.MXF", "CONTENTS/AUDIO/0001H702.MXF", "CONTENTS/AUDIO/0001H703.MXF",
                      "CONTENTS/CLIP/0001H7.XML", "CONTENTS/ICON/0001H7.BMP", "CONTENTS/ICON/0009ZZ.BMP", "CONTENTS/VIDEO/0001H7.MXF", "LASTCLIP.TXT"]
        c.check(p.selection.relativePaths == expect, "p2: single clip paths \(p.selection.relativePaths)")
        // Day view: the proxy follows its clip's camera date.
        p.selectAll()
        p.setMode(.day)
        c.check(p.roots.map(\.items.count) == [4, 2], "p2: day sizes \(p.roots.map(\.items.count))")
    }

    @MainActor static func mixedChecks(_ card: URL, _ c: Checker) {
        // An unreadable folder: reported, never offered.
        let fm = FileManager.default
        let locked = card.appendingPathComponent("LOCKED")
        try? fm.createDirectory(at: locked, withIntermediateDirectories: true)
        fm.createFile(atPath: locked.appendingPathComponent("secret.MP4").path, contents: Data(count: 10))
        try? fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? fm.removeItem(at: locked)
        }
        guard let (p, w, _) = openPicker(card, c), let scan = p.scan else { return }
        defer { w.close() }
        c.check(scan.unreadable == ["LOCKED"], "mixed: unreadable \(scan.unreadable)")
        // (The ._ AppleDouble file may already be hidden by the Foundation enumerator on APFS, so 3 or 4.)
        c.check(scan.junkCount >= 3 && !scan.files.contains { $0.path.lowercased().hasSuffix(".ds_store") || $0.path.lowercased().hasSuffix(".ini")
                                                               || $0.path.lowercased().hasSuffix("thumbs.db") },
                "mixed: case-variant junk listed (junk=\(scan.junkCount))")
        func item(_ name: String) -> CardItem? { scan.items.first { $0.name == name } }
        func names(_ it: CardItem?) -> [String] { (it?.files ?? []).map { (scan.files[$0].path as NSString).lastPathComponent } }
        let expectations: [(String, CardMediaKind, Int, Int)] = [   // name, kind, files, parts
            ("GX010123.MP4", .video, 7, 3), ("GX010124.MP4", .video, 3, 1), ("GOPR0050.MP4", .video, 3, 2), ("GOPR0051.JPG", .photo, 1, 1),
            ("VID_20261002_101500_00_007.insv", .video, 3, 2), ("IMG_20261002_102000_00_008.insp", .photo, 2, 2),
            ("AA0001", .video, 4, 2), ("AA0002", .video, 2, 1), ("A001_10021530_C001", .video, 31, 30),
            ("A001C001_261002_R1AB", .video, 5, 5), ("408_0001_01", .video, 5, 1), ("A001_C002_1002XY.RDC", .video, 3, 2),
            ("L1000001.DNG", .raw, 1, 1), ("L1000002.DNG", .raw, 1, 1),
        ]
        for (name, kind, nFiles, parts) in expectations {
            let it = item(name)
            c.check(it?.kind == kind && it?.files.count == nFiles && it?.parts == parts,
                    "mixed: \(name) kind=\(String(describing: it?.kind)) files=\(names(it)) parts=\(it?.parts ?? 0)")
        }
        c.check(scan.items.count == expectations.count, "mixed: \(scan.items.count) items, expected \(expectations.count): \(scan.items.map(\.name))")
        c.check(item("A001_10021530_C001")?.primaryPath.hasSuffix("_000000.dng") == true, "mixed: CinemaDNG main file")
        c.check(item("408_0001_01")?.dayKey == "2026-10-03" && scan.devices == ["PMW-EX1 #77"], "mixed: XDCAM EX date/device")
        let index = Set(scan.indexFiles.map { scan.files[$0].path })
        c.check(index == ["BPAV/CUEUP.XML", "BPAV/MEDIAPRO.XML", "BPAV/TAKR/408_0001/408_0001.SMI", "BPAV/TAKR/408_0001/408_0001M01.XML",
                          "CONTENTS/CLIPS001/INDEX.MIF"], "mixed: index \(index.sorted())")
    }

    /// 20,000 files: timing, a responsive main thread during the scan, and a virtualized list.
    @MainActor static func bigChecks(_ card: URL, _ c: Checker) -> String {
        final class Gap: @unchecked Sendable { var max: TimeInterval = 0; var last = Date() }
        let gap = Gap()
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            let now = Date(); gap.max = Swift.max(gap.max, now.timeIntervalSince(gap.last)); gap.last = now
        }
        RunLoop.main.add(timer, forMode: .default)
        let t0 = Date()
        guard let (p, w, _) = openPicker(card, c), let scan = p.scan, let model = p.model else { timer.invalidate(); return "no scan" }
        let ready = Date().timeIntervalSince(t0)
        timer.invalidate()
        let maxGap = gap.max
        defer { w.close() }
        c.check(scan.files.count == 20_000 && scan.items.count == 16_000, "big: files \(scan.files.count) items \(scan.items.count)")
        c.check(ready < 15, "big: scan took \(ready) s")
        c.check(maxGap < 0.25, "big: main thread blocked \(Int(maxGap * 1000)) ms during scan")
        func time(_ f: () -> Void) -> TimeInterval { let t = Date(); f(); return Date().timeIntervalSince(t) }
        var worstMode: TimeInterval = 0
        for m in CardContentPickerView.Mode.allCases {
            let t = time { p.setMode(m); p.layoutSubtreeIfNeeded() }
            worstMode = max(worstMode, t)
        }
        c.check(worstMode < 0.6, "big: mode switch \(worstMode) s")
        p.setMode(.type)
        guard let photos = p.roots.first(where: { $0.title == CardMediaKind.photo.title }) else { c.check(false, "big: no photo group"); return "" }
        c.check(photos.items.count == 8000, "big: photos \(photos.items.count)")
        let tExpand = time { p.outline.expandItem(photos); p.layoutSubtreeIfNeeded(); p.outline.displayIfNeeded() }
        var rowViews = 0
        p.outline.enumerateAvailableRowViews { _, _ in rowViews += 1 }
        c.check(p.outline.numberOfRows > 8000 && rowViews < 120, "big: not virtualized (rows \(p.outline.numberOfRows), views \(rowViews))")
        let tToggle = time { p.toggle(photos) }
        c.check(!p.selection.wholeCard && p.selection.fileCount == 12_000, "big: photos off \(p.selection.fileCount)")
        let tAll = time { p.selectAll() }
        let tNone = time { p.selectNone() }
        let tGroup = time { p.toggle(photos) }
        c.check(p.selection.fileCount == 8000, "big: photos only \(p.selection.fileCount)")
        let tFilter = time { p.setFilter("CLIP_001"); p.layoutSubtreeIfNeeded() }
        c.check(p.roots.count == 1 && p.roots[0].items.count == 2000, "big: filter \(p.roots.map(\.items.count))")
        let worstOp = [tToggle, tAll, tNone, tGroup].max() ?? 0
        c.check(worstOp < 0.2 && tFilter < 0.6 && tExpand < 0.6, "big: slow ops toggle=\(tToggle) all=\(tAll) none=\(tNone) group=\(tGroup) filter=\(tFilter) expand=\(tExpand)")
        _ = model
        func ms(_ t: TimeInterval) -> String { "\(Int((t * 1000).rounded()))ms" }
        return "files=20000 ready=\(String(format: "%.2f", ready))s scan=\(String(format: "%.2f", scan.elapsed))s mainMaxStall=\(ms(maxGap)) " +
            "modeSwitch=\(ms(worstMode)) expand8000=\(ms(tExpand)) rowViews=\(rowViews) toggle8000=\(ms(tToggle)) " +
            "selectAll=\(ms(tAll)) filter=\(ms(tFilter))"
    }

    // MARK: snapshots

    @MainActor static func render(_ v: NSView, to url: URL) {
        v.layoutSubtreeIfNeeded()
        v.displayIfNeeded()
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds),
              let out = v.bitmapImageRepForCachingDisplay(in: v.bounds),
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
        try? out.representation(using: .png, properties: [:])?.write(to: url)
    }

    @MainActor static func snapshots(to dir: URL, card: URL, scanCard: URL?) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suffix = "\(Loc.current.rawValue)-\(AppTheme.current.rawValue)"
        let size = NSSize(width: Double(ProcessInfo.processInfo.environment["CLOUDFERRY_PICKER_W"] ?? "") ?? 760,
                          height: Double(ProcessInfo.processInfo.environment["CLOUDFERRY_PICKER_H"] ?? "") ?? 580)
        func sheet(_ root: URL) -> (CardPickerSheetVC, NSWindow) {
            let vc = CardPickerSheetVC(root: root, cardName: root.lastPathComponent)
            let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.contentViewController = vc
            w.setContentSize(size)
            return (vc, w)
        }
        func shot(_ vc: CardPickerSheetVC, _ name: String) {
            spin(0.35)
            render(vc.view, to: dir.appendingPathComponent("picker-\(name)-\(suffix).png"))
        }
        // 1. scanning (slowed down on purpose so the state can be captured)
        CardContentScanner.debugPausePer200Files = 0.04
        let (scanVC, scanW) = sheet(scanCard ?? card)
        spin(1.2)
        shot(scanVC, "scanning")
        scanVC.picker.cancelScan()
        wait(10) { !scanVC.picker.isScanning }
        shot(scanVC, "stopped")
        scanW.close()
        CardContentScanner.debugPausePer200Files = 0

        // 2. the card in each mode
        let (vc, w) = sheet(card)
        let p = vc.picker
        wait(60) { !p.isScanning }
        p.setMode(.type)
        shot(vc, "type")
        // partial: proxies off, video expanded with two clips unticked
        if let proxies = p.roots.first(where: { $0.title == CardMediaKind.proxy.title }) { p.toggle(proxies) }
        if let video = p.roots.first {
            p.outline.expandItem(video)
            for n in video.children.dropFirst(1).prefix(2) { p.toggle(n) }
        }
        shot(vc, "partial")
        p.setMode(.day)
        if let first = p.roots.first { p.outline.expandItem(first) }
        shot(vc, "day")
        p.setMode(.folder)
        shot(vc, "folder")
        p.setMode(.type)
        p.setFilter("C001")
        shot(vc, "filter")
        p.setFilter("")
        p.selectNone()
        shot(vc, "none")
        w.close()
        err("PICKER_SNAPSHOT_DONE \(dir.path) \(suffix)\n")
    }
}

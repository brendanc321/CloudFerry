import AppKit
import DiskArbitration
import IOKit

// Card ingest (v1.4): shoot naming templates, camera-card recognition, per-card memory and the
// engine side of the card import sheet. UI lives in CardImportSheet.swift.

// MARK: - Volume kinds and card formats

/// What a mounted volume is. Only `.cameraCard` and `.drive` are ever listed in the app.
enum VolumeKind: String, Sendable {
    case cameraCard, drive, diskImage, network, timeMachine, appBundle
}

/// Camera card layouts recognised from top-level folder names only.
enum CardFormat: String, Codable, Sendable {
    case sonyXAVC, sonyXDCAM, canonCinema, avchd, dcim, panasonicP2, panasonic, red, blackmagic
    var label: String {
        switch self {
        case .sonyXAVC: return "Sony XAVC"
        case .sonyXDCAM: return "Sony XDCAM"
        case .canonCinema: return "Canon Cinema"
        case .avchd: return "AVCHD"
        case .dcim: return L("相机 DCIM", "Camera DCIM")
        case .panasonicP2: return "Panasonic P2"
        case .panasonic: return "Panasonic"
        case .red: return "RED"
        case .blackmagic: return "Blackmagic"
        }
    }
    /// Where the clips live on this kind of card (shown in the path preview)
    var clipFolder: String? {
        switch self {
        case .sonyXAVC: return "PRIVATE/M4ROOT/CLIP"
        case .sonyXDCAM: return "XDROOT/Clip"
        case .canonCinema: return "CONTENTS/CLIPS001"
        case .avchd: return "PRIVATE/AVCHD"
        case .dcim: return "DCIM"
        case .panasonicP2: return "CONTENTS/VIDEO"
        case .panasonic: return "PRIVATE/PANA_GRP"
        case .red, .blackmagic: return nil
        }
    }
}

// MARK: - Junk files (nonisolated helpers)

enum JunkFiles {
    static let dirNames: Set<String> = [".Spotlight-V100", ".Trashes", ".fseventsd", ".TemporaryItems",
                                        ".DocumentRevisions-V100", "$RECYCLE.BIN", "System Volume Information"]
    static func isJunkName(_ n: String) -> Bool {
        n == ".DS_Store" || n.hasPrefix("._") || n == ".apdisk" || n == "Thumbs.db" || n == "desktop.ini"
            || n == timeMachineOptOut
    }
    /// macOS writes this to a drive's root when you decline to use it for Time Machine. It says the drive is
    /// NOT a backup disk (camera cards often carry it), and it's never worth uploading.
    static let timeMachineOptOut = ".com.apple.timemachine.donotpresent"
    /// A card-root-relative path is junk when its file name is junk or any folder on the way is a system folder.
    static func isJunkPath(_ rel: String) -> Bool {
        let parts = rel.split(separator: "/").map(String.init)
        guard let last = parts.last else { return true }
        if isJunkName(last) { return true }
        return parts.dropLast().contains { dirNames.contains($0) }
    }
}

// MARK: - Shoot naming

/// The values a card's cloud folder is built from.
struct ShootNaming: Equatable {
    var date: Date
    var project: String = ""
    var shoot: String = ""
    var camera: String = ""
    var card: String = ""
}

enum DateStyle: String, CaseIterable {
    case dash, dot, compact
    var format: String {
        switch self { case .dash: return "yyyy-MM-dd"; case .dot: return "yyyy.MM.dd"; case .compact: return "yyyyMMdd" }
    }
    func string(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = format; f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: d)
    }
}

/// Folder-name template: tokens {date} {project} {shoot} {camera} {card}; `[...]` is an optional group that
/// disappears when a token inside it is empty; `/` makes subfolders.
struct NamingTemplate: Equatable {
    var pattern: String
    var dateStyle: DateStyle

    static let tokens: Set<String> = ["date", "project", "shoot", "camera", "card"]
    static let defaultPattern = "{date} {project}/[{shoot}/]{camera}"
    static let projectFirstPattern = "{project}/{date}[ {shoot}]/{camera}"
    static let classicPattern = "{card}_{date}"

    struct Preset { let id: String; let title: String; let pattern: String; let dateStyle: DateStyle? }
    static var presets: [Preset] { [
        Preset(id: "default", title: L("日期 项目 / 子场次 / 机位", "Date Project / Shoot / Camera"), pattern: defaultPattern, dateStyle: nil),
        Preset(id: "project", title: L("项目 / 日期 子场次 / 机位", "Project / Date Shoot / Camera"), pattern: projectFirstPattern, dateStyle: nil),
        Preset(id: "classic", title: L("经典：卡名_日期", "Classic: CardName_date"), pattern: classicPattern, dateStyle: .dash),
    ] }

    private enum Piece { case lit(String), tok(String), open, close, slash }

    private var pieces: [Piece] {
        var out: [Piece] = []
        var buf = ""
        var inGroup = false
        var i = pattern.startIndex
        func flush() { if !buf.isEmpty { out.append(.lit(buf)); buf = "" } }
        while i < pattern.endIndex {
            let c = pattern[i]
            let next = pattern.index(after: i)
            if c == "{", let close = pattern[next...].firstIndex(of: "}") {
                let name = String(pattern[next..<close])
                if Self.tokens.contains(name) { flush(); out.append(.tok(name)); i = pattern.index(after: close); continue }
            }
            if c == "[", !inGroup, pattern[next...].contains("]") { flush(); out.append(.open); inGroup = true; i = next; continue }
            if c == "]", inGroup { flush(); out.append(.close); inGroup = false; i = next; continue }
            if c == "/" { flush(); out.append(.slash); i = next; continue }
            buf.append(c); i = next
        }
        flush()
        if inGroup { out.append(.close) }
        return out
    }

    /// Tokens used in each raw folder level of the pattern
    private var tokensPerLevel: [Set<String>] {
        var levels: [Set<String>] = [[]]
        for p in pieces {
            switch p {
            case .slash: levels.append([])
            case .tok(let t): levels[levels.count - 1].insert(t)
            default: break
            }
        }
        return levels
    }

    /// The last folder level is a camera folder (a second card for the same camera goes to "<camera>/Card 2").
    var cameraIsLeaf: Bool { tokensPerLevel.last?.contains("camera") ?? false }
    var usesToken: (String) -> Bool { { t in tokensPerLevel.contains { $0.contains(t) } } }
    /// "{foo}" placeholders that aren't real tokens (shown as a warning in Settings)
    var unknownTokens: [String] {
        guard let re = try? NSRegularExpression(pattern: #"\{([^{}/]*)\}"#) else { return [] }
        let ns = pattern as NSString
        return re.matches(in: pattern, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range(at: 1)) }.filter { !Self.tokens.contains($0) }
    }

    static func startsWithDate(_ s: String) -> Bool {
        s.trimmingCharacters(in: .whitespaces).range(of: #"^\d{4}[-._ ]?\d{2}[-._ ]?\d{2}(\D|$)"#, options: .regularExpression) != nil
    }

    static func sanitize(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
        t = t.components(separatedBy: .newlines).joined(separator: " ").replacingOccurrences(of: "\t", with: " ")
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// Relative folder path for these values, e.g. "2026.11.25 Brand Film/Cam A". May be empty.
    func render(_ v: ShootNaming) -> String {
        let ps = pieces
        // A level that holds {date} next to a project/shoot that already starts with a date doesn't repeat the date
        // ("2026.10.23 Client Series", not "2026.11.25 2026.10.23 Client Series").
        var dropDate = Set<Int>()
        for (lvl, toks) in tokensPerLevel.enumerated() where toks.contains("date") {
            if (toks.contains("project") && Self.startsWithDate(v.project)) || (toks.contains("shoot") && Self.startsWithDate(v.shoot)) {
                dropDate.insert(lvl)
            }
        }
        func value(_ t: String, level: Int) -> String {
            switch t {
            case "date": return dropDate.contains(level) ? "" : dateStyle.string(v.date)
            case "project": return Self.sanitize(v.project)
            case "shoot": return Self.sanitize(v.shoot)
            case "camera": return Self.sanitize(v.camera)
            case "card": return Self.sanitize(v.card)
            default: return ""
            }
        }
        var out = ""
        var group: String? = nil
        var groupDropped = false
        var level = 0
        for p in ps {
            switch p {
            case .open: group = ""; groupDropped = false
            case .close:
                if let g = group, !groupDropped { out += g }
                group = nil
            case .slash:
                level += 1
                if group != nil { group! += "/" } else { out += "/" }
            case .lit(let s):
                if group != nil { group! += s } else { out += s }
            case .tok(let t):
                let val = value(t, level: level)
                if group != nil { if val.isEmpty { groupDropped = true }; group! += val } else { out += val }
            }
        }
        return Self.clean(out)
    }

    /// Tidy each folder level: collapse spaces, trim separators left over by empty tokens, drop empty levels.
    static func clean(_ s: String) -> String {
        let trim = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-_·,"))
        return s.split(separator: "/", omittingEmptySubsequences: false).map { part -> String in
            let collapsed = part.split(whereSeparator: { $0 == " " }).joined(separator: " ")
            return collapsed.trimmingCharacters(in: trim)
        }.filter { !$0.isEmpty }.joined(separator: "/")
    }
}

// MARK: - What's on a card (background scan; only while the import sheet is open)

struct CardFacts: Equatable, Sendable {
    var fileCount = 0
    var totalBytes: Int64 = 0
    var clipCount = 0
    var photoCount = 0
    /// recording day (yyyy-MM-dd) → number of clips/photos
    var dayCounts: [String: Int] = [:]
    var cameraModel: String? = nil
    var cameraSerial: String? = nil
    var fromXML = false
    var truncated = false
    /// Card-root-relative path → size of every file that would be uploaded (capped), to compare with a cloud folder
    var files: [String: Int64] = [:]

    /// The day most clips were recorded (ties → the earlier day)
    var primaryDay: String? {
        dayCounts.max { a, b in a.value != b.value ? a.value < b.value : a.key > b.key }?.key
    }
    /// Memory key for this camera body (Sony XML <Device modelName serialNo>)
    var cameraKey: String? {
        guard let s = cameraSerial, !s.isEmpty else { return nil }
        return "serial:" + (cameraModel ?? "") + "#" + s
    }
    var cameraLabel: String? {
        guard let m = cameraModel, !m.isEmpty else { return nil }
        if let s = cameraSerial, !s.isEmpty { return "\(m) · #\(s)" }
        return m
    }
    func summary() -> String {
        var parts: [String] = []
        if clipCount > 0 { parts.append((clipCount == 1 ? L("1 个片段", "1 clip") : L("\(clipCount) 个片段", "\(clipCount) clips"))) }
        if photoCount > 0 { parts.append((photoCount == 1 ? L("1 张照片", "1 photo") : L("\(photoCount) 张照片", "\(photoCount) photos"))) }
        if parts.isEmpty { parts.append((fileCount == 1 ? L("1 个文件", "1 file") : L("\(fileCount) 个文件", "\(fileCount) files"))) }
        if dayCounts.count > 1 { parts.append(L("\(dayCounts.count) 天", "\(dayCounts.count) days")) }
        parts.append(Format.bytes(totalBytes))
        return parts.joined(separator: " · ")
    }
}

enum CardScanner {
    static let videoExts: Set<String> = ["mp4", "mov", "mxf", "mts", "m2ts", "avi", "mkv", "insv", "braw", "r3d", "crm", "m4v"]
    static let photoExts: Set<String> = ["jpg", "jpeg", "arw", "cr2", "cr3", "nef", "raf", "dng", "orf", "rw2", "heic", "heif", "hif", "tif", "tiff", "png", "srw", "pef"]

    /// Camera layout from top-level folder names (plus a stat of one well-known subfolder). Never reads files.
    static func format(root: URL, topNames: Set<String>) -> CardFormat? {
        let fm = FileManager.default
        func has(_ rel: String) -> Bool { fm.fileExists(atPath: root.appendingPathComponent(rel).path) }
        if topNames.contains("PRIVATE") && has("PRIVATE/M4ROOT") { return .sonyXAVC }
        if topNames.contains("XDROOT") || (topNames.contains("PRIVATE") && has("PRIVATE/XDROOT")) { return .sonyXDCAM }
        if topNames.contains("CONTENTS") && (has("CONTENTS/CLIPS001") || has("CONTENTS/CLIPS002")) { return .canonCinema }
        if topNames.contains("CONTENTS") && has("CONTENTS/CLIP") && has("CONTENTS/VIDEO") { return .panasonicP2 }
        if topNames.contains("PRIVATE") && has("PRIVATE/PANA_GRP") { return .panasonic }
        if topNames.contains("AVCHD") || (topNames.contains("PRIVATE") && has("PRIVATE/AVCHD")) { return .avchd }
        // RED: reel folders like "A001_C001_1125AB.RDM"; Blackmagic: clips at the root ("A001_11251423_C001.braw")
        if topNames.contains(where: { $0.uppercased().hasSuffix(".RDM") }) { return .red }
        if topNames.contains(where: { $0.lowercased().hasSuffix(".braw") || isBlackmagicClipName($0) }) { return .blackmagic }
        if topNames.contains("DCIM") { return .dcim }
        return nil
    }

    static func isBlackmagicClipName(_ n: String) -> Bool {
        n.range(of: #"^[A-Z]\d{3}_\d{8}_C\d{3}.*\.(mov|braw|mxf)$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Time Machine destinations: HFS+ "Backups.backupdb", or APFS snapshot folders ("2026-11-25-143011.backup").
    /// (APFS backup disks are also recognised by their volume role, see VolumeClassifier.) Camera layouts are
    /// checked first, so a card is never mistaken for a backup disk.
    static func isTimeMachine(topNames: Set<String>) -> Bool {
        if topNames.contains("Backups.backupdb") { return true }
        return topNames.contains { $0.range(of: #"^\d{4}-\d{2}-\d{2}-\d{6}\.(backup|previous|inprogress|interrupted)$"#, options: .regularExpression) != nil }
    }

    /// Metadata-only walk of the card: sizes, mtimes, and the head of Sony XML sidecars (recording date, camera serial).
    static func scan(root: URL, isCancelled: @Sendable () -> Bool = { false }) -> CardFacts {
        var f = CardFacts()
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                      options: [.skipsPackageDescendants], errorHandler: { _, _ in true }) else { return f }
        let dayFmt = DateFormatter(); dayFmt.dateFormat = "yyyy-MM-dd"; dayFmt.locale = Locale(identifier: "en_US_POSIX")
        // The enumerator may spell the root differently ("/private/tmp" vs "/tmp", firmlinks): take the prefix from the
        // first top-level item it returns, so card-root-relative paths are always right
        var prefix: String? = nil
        func rel(_ u: URL) -> String? {
            let p = u.path
            if prefix == nil, en.level == 1 { prefix = u.deletingLastPathComponent().path + "/" }
            guard let pre = prefix, p.hasPrefix(pre) else { return nil }
            return String(p.dropFirst(pre.count))
        }
        var xmlDays: [String: Int] = [:], mtimeDays: [String: Int] = [:]
        var xmlRead = 0, n = 0
        for case let u as URL in en {
            n += 1
            if prefix == nil, en.level == 1 { prefix = u.deletingLastPathComponent().path + "/" }
            if n % 256 == 0 && isCancelled() { break }
            if n > 80_000 { f.truncated = true; break }
            let name = u.lastPathComponent
            guard let rv = try? u.resourceValues(forKeys: Set(keys)) else { continue }
            if rv.isDirectory == true {
                if JunkFiles.dirNames.contains(name) || name.hasPrefix(".") { en.skipDescendants() }
                continue
            }
            guard rv.isRegularFile == true, !JunkFiles.isJunkName(name) else { continue }
            f.fileCount += 1
            f.totalBytes += Int64(rv.fileSize ?? 0)
            if f.files.count < 60_000, let r = rel(u) { f.files[r] = Int64(rv.fileSize ?? 0) }
            let ext = (name as NSString).pathExtension.lowercased()
            // Thumbnails (Sony THMBNL) and proxies (Sony SUB) aren't extra clips or photos
            let parent = u.deletingLastPathComponent().lastPathComponent.uppercased()
            let auxiliary = parent == "THMBNL" || parent == "SUB" || parent == "THUMBNAIL"
            if videoExts.contains(ext) { if !auxiliary { f.clipCount += 1 } }
            else if photoExts.contains(ext) { if !auxiliary { f.photoCount += 1 } }
            else {
                if ext == "xml", name.uppercased().hasSuffix("M01.XML"), xmlRead < 800, let s = readHead(u, 16_384) {
                    xmlRead += 1
                    let x = parseSonyXML(s)
                    if let d = x.creation, d.count >= 10 { xmlDays[String(d.prefix(10)), default: 0] += 1 }
                    if f.cameraSerial == nil, x.serial != nil { f.cameraModel = x.model; f.cameraSerial = x.serial }
                    else if f.cameraModel == nil { f.cameraModel = x.model }
                }
                continue
            }
            if !auxiliary, let m = rv.contentModificationDate { mtimeDays[dayFmt.string(from: m), default: 0] += 1 }
        }
        f.fromXML = !xmlDays.isEmpty
        f.dayCounts = xmlDays.isEmpty ? mtimeDays : xmlDays
        return f
    }

    static func readHead(_ u: URL, _ max: Int) -> String? {
        guard let h = try? FileHandle(forReadingFrom: u) else { return nil }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: max) else { return nil }
        return String(decoding: d, as: UTF8.self)
    }

    /// Sony NonRealTimeMeta XML: <CreationDate value="2026-11-25T14:03:11+08:00"/>, <Device modelName="ILME-FX3" serialNo="5012345"/>.
    /// The date part is the camera's local date (what the shooter saw), so it's taken as written.
    static func parseSonyXML(_ s: String) -> (creation: String?, model: String?, serial: String?) {
        func first(_ pattern: String) -> String? {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), m.numberOfRanges > 1,
                  let r = Range(m.range(at: 1), in: s) else { return nil }
            let v = String(s[r]).trimmingCharacters(in: .whitespaces)
            return v.isEmpty ? nil : v
        }
        let device = first(#"(<Device\b[^>]*>)"#) ?? ""
        func attr(_ name: String) -> String? {
            guard let re = try? NSRegularExpression(pattern: name + #"\s*=\s*"([^"]*)""#),
                  let m = re.firstMatch(in: device, range: NSRange(device.startIndex..., in: device)),
                  let r = Range(m.range(at: 1), in: device) else { return nil }
            let v = String(device[r]).trimmingCharacters(in: .whitespaces)
            return v.isEmpty ? nil : v
        }
        return (first(#"<CreationDate\b[^>]*\bvalue\s*=\s*"([^"]+)""#), attr("modelName"), attr("serialNo"))
    }
}

// MARK: - Volume classification (runs off the main thread)

enum VolumeClassifier {
    /// Disk images (installer DMGs, sparse bundles) via DiskArbitration: device model "Disk Image" or protocol "Virtual Interface".
    static func isDiskImage(_ url: URL) -> Bool {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL) else { return false }
        func check(_ d: DADisk) -> Bool {
            guard let desc = DADiskCopyDescription(d) as? [String: Any] else { return false }
            let model = (desc[kDADiskDescriptionDeviceModelKey as String] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            let proto = (desc[kDADiskDescriptionDeviceProtocolKey as String] as? String) ?? ""
            return model == "Disk Image" || proto == "Virtual Interface"
        }
        if check(disk) { return true }
        if let whole = DADiskCopyWholeDisk(disk), check(whole) { return true }
        return false
    }

    /// APFS volume roles from the I/O registry ("Data", "System", "Backup" for Time Machine disks…). Metadata only.
    static func apfsRoles(_ url: URL) -> [String] {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL) else { return [] }
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return [] }
        defer { IOObjectRelease(media) }
        let v = IORegistryEntryCreateCFProperty(media, "Role" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (v as? [String]) ?? []
    }

    /// Reads only top-level names. `fake` = a test folder from GIGAFERRY_FAKE_CARDS (always a camera card).
    static func classify(_ url: URL, ownBundleVolume: URL?, fake: Bool) -> (VolumeKind, CardFormat?) {
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [])
        return classify(url, topNames: names, ownBundleVolume: ownBundleVolume, fake: fake,
                        isDiskImage: { isDiskImage(url) }, roles: { apfsRoles(url) })
    }

    /// The decision itself (testable without real disks). A camera layout always wins over the Time Machine
    /// heuristics, so a card carrying ".com.apple.timemachine.donotpresent" (or anything else) stays a card.
    static func classify(_ url: URL, topNames names: Set<String>, ownBundleVolume: URL?, fake: Bool,
                         isDiskImage: () -> Bool, roles: () -> [String]) -> (VolumeKind, CardFormat?) {
        if fake { return (.cameraCard, CardScanner.format(root: url, topNames: names)) }
        if let own = ownBundleVolume, own.standardizedFileURL.path == url.standardizedFileURL.path { return (.appBundle, nil) }
        if isDiskImage() { return (.diskImage, nil) }
        if let f = CardScanner.format(root: url, topNames: names) { return (.cameraCard, f) }
        if roles().contains("Backup") || CardScanner.isTimeMachine(topNames: names) { return (.timeMachine, nil) }
        return (.drive, nil)
    }
}

// MARK: - Fake cards for tests (GIGAFERRY_FAKE_CARDS=<dir1>:<dir2>, honoured only with GIGAFERRY_DATA_DIR)

enum FakeCards {
    static let roots: [URL] = {
        guard isTestDataDir, let s = ProcessInfo.processInfo.environment["GIGAFERRY_FAKE_CARDS"], !s.isEmpty else { return [] }
        return s.split(separator: ":").map { URL(fileURLWithPath: String($0), isDirectory: true).standardizedFileURL }
    }()
    /// Fake cards "ejected" during this run
    nonisolated(unsafe) static var ejected = Set<String>()

    static func uuid(for root: URL) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in root.standardizedFileURL.path.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        let hex = String(h, radix: 16, uppercase: true)
        return "FAKE-" + String(repeating: "0", count: max(0, 16 - hex.count)) + hex
    }
    static func isFake(_ url: URL) -> Bool { roots.contains { $0.path == url.standardizedFileURL.path } }
    static func isFakeDrive(_ url: URL) -> Bool { driveRoots.contains { $0.path == url.standardizedFileURL.path } }
    /// Test runs: folders in GIGAFERRY_FAKE_DRIVES behave like an external SSD that isn't a camera card.
    /// Create them before launch (URL standardisation of /private/tmp paths depends on the folder existing).
    static let driveRoots: [URL] = {
        guard isTestDataDir, let s = ProcessInfo.processInfo.environment["GIGAFERRY_FAKE_DRIVES"], !s.isEmpty else { return [] }
        return s.split(separator: ":").map { URL(fileURLWithPath: String($0), isDirectory: true).standardizedFileURL }
    }()
    static func card(containing url: URL) -> SourceVolume? {
        guard !roots.isEmpty || !driveRoots.isEmpty else { return nil }
        let p = url.standardizedFileURL.path
        for r in roots + driveRoots where !ejected.contains(r.path) && (p == r.path || p.hasPrefix(r.path + "/")) {
            return SourceVolume(rootURL: r, name: r.lastPathComponent, uuid: uuid(for: r), isExternal: true)
        }
        return nil
    }
    /// Fake cards as volumes (64 GB cards, used = size of the folder)
    static func volumes() -> [VolumeInfo] {
        (roots + driveRoots).filter { !ejected.contains($0.path) && FileManager.default.fileExists(atPath: $0.path) }.map { r in
            var used: Int64 = 0
            if let e = FileManager.default.enumerator(at: r, includingPropertiesForKeys: [.fileSizeKey]) {
                for case let u as URL in e { used += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            }
            let total = max(Int64(64_000_000_000), used)
            return VolumeInfo(url: r, name: r.lastPathComponent, isRemovable: true, total: total, free: total - used, uuid: uuid(for: r))
        }
    }
}

// MARK: - Preferences: template, recents, per-card memory

struct CardMemory: Codable, Equatable {
    var day: String          // yyyy-MM-dd
    var project: String
    var shoot: String
    var camera: String
    var remote: String
    var root: String
    var folder: String?      // resolved "remote:path" of the card folder
    var at: Date
}

@MainActor
enum IngestPrefs {
    static var pattern: String {
        get {
            migrateLegacyIfNeeded()
            if let s = Prefs.string(forKey: "cf.namingTemplate"), !s.trimmingCharacters(in: .whitespaces).isEmpty { return s }
            return NamingTemplate.defaultPattern
        }
        set { Prefs.set(newValue, forKey: "cf.namingTemplate"); NotificationCenter.default.post(name: .cfNamingChanged, object: nil) }
    }
    static var dateStyle: DateStyle {
        get { Prefs.string(forKey: "cf.namingDateStyle").flatMap(DateStyle.init(rawValue:)) ?? .dot }
        set { Prefs.set(newValue.rawValue, forKey: "cf.namingDateStyle"); NotificationCenter.default.post(name: .cfNamingChanged, object: nil) }
    }
    static var template: NamingTemplate { NamingTemplate(pattern: pattern, dateStyle: dateStyle) }

    /// One-time migration from 1.3: if "CardName_date folders" had been switched off, cards keep going into a folder
    /// named after the card ("{card}"). Runs once (flag cf.ingestMigrated), so the 1.4 setting for other external
    /// drives (same key, cf.datedCardFolders) never changes the card layout afterwards.
    static func migrateLegacyIfNeeded() {
        guard !Prefs.bool(forKey: "cf.ingestMigrated") else { return }
        Prefs.set(true, forKey: "cf.ingestMigrated")
        if Prefs.string(forKey: "cf.namingTemplate") == nil, (Prefs.object(forKey: "cf.datedCardFolders") as? Bool) == false {
            Prefs.set("{card}", forKey: "cf.namingTemplate")
        }
    }

    static var askOnInsert: Bool {
        get { (Prefs.object(forKey: "cf.askShootName") as? Bool) ?? true }
        set { Prefs.set(newValue, forKey: "cf.askShootName") }
    }
    static var autoEject: Bool {
        get { (Prefs.object(forKey: "cf.autoEject") as? Bool) ?? false }
        set { Prefs.set(newValue, forKey: "cf.autoEject") }
    }

    // Drives the user chose never to be offered (volume UUID, or "name:<name>")
    static var neverOffer: [String: String] {   // key → display name
        get { (Prefs.dictionary(forKey: "cf.neverOffer") as? [String: String]) ?? [:] }
        set { Prefs.set(newValue, forKey: "cf.neverOffer") }
    }

    enum RecentKind: String { case project, shoot, camera }
    static func recents(_ k: RecentKind) -> [String] { Prefs.stringArray(forKey: "cf.recent." + k.rawValue) ?? [] }
    static func remember(_ value: String, _ k: RecentKind) {
        let v = value.trimmingCharacters(in: .whitespaces)
        guard !v.isEmpty else { return }
        var list = recents(k).filter { $0.caseInsensitiveCompare(v) != .orderedSame }
        list.insert(v, at: 0)
        Prefs.set(Array(list.prefix(12)), forKey: "cf.recent." + k.rawValue)
    }

    static var cardMemory: [String: CardMemory] {
        get {
            guard let d = Prefs.data(forKey: "cf.cardMemory"),
                  let m = try? JSONDecoder().decode([String: CardMemory].self, from: d) else { return [:] }
            return m
        }
        set {
            // keep the 200 most recent cards
            let kept = newValue.sorted { $0.value.at > $1.value.at }.prefix(200)
            if let d = try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })) {
                Prefs.set(d, forKey: "cf.cardMemory")
            }
        }
    }
    /// camera body / card → camera name ("serial:ILME-FX3#5012345" → "Cam A", "card:<uuid>" → "Cam B")
    static var cameraNames: [String: String] {
        get { (Prefs.dictionary(forKey: "cf.cameraNames") as? [String: String]) ?? [:] }
        set { Prefs.set(newValue, forKey: "cf.cameraNames") }
    }
    static func forgetAll() {
        for k in ["cf.cardMemory", "cf.cameraNames", "cf.recent.project", "cf.recent.shoot", "cf.recent.camera"] { Prefs.removeObject(forKey: k) }
    }
}

extension Notification.Name {
    static let cfNamingChanged = Notification.Name("cfNamingChanged")
    // .cfShowOnboarding is declared once, in OnboardingView.swift
}

// MARK: - What the import sheet asks the engine to queue

struct CardJobSpec {
    var root: URL
    var name: String
    var uuid: String?
    var naming: ShootNaming
    var selection: CardSelection = .everything
    /// Items dropped from inside the card (partial backup that keeps the card's folder structure)
    var items: [URL]? = nil
    /// Already-rendered folder under the root (the sheet matches spellings with existing Drive folders)
    var relativeFolder: String? = nil
    var cameraKey: String? = nil
    /// Cloud folders ("remote:path", see QueueEngine.folderKey) the sheet found already holding different files with the
    /// same names (another card, another computer): never merge into them
    var foreignFolders: Set<String> = []
}

// MARK: - Engine

extension QueueEngine {
    /// Comparison key for cloud folders: Drive names are effectively case-insensitive and macOS may hand us
    /// decomposed Unicode, so "Brand Film" and "brand film" are the same folder.
    nonisolated static func folderKey(_ fs: String) -> String { fs.precomposedStringWithCanonicalMapping.lowercased() }

    /// UUIDs (nil = unknown) of the cards whose backups already use this card folder ("remote:path").
    func cardFolderOwners(_ fs: String) -> [String?] {
        let key = Self.folderKey(fs)
        var out: [String?] = []
        for j in jobs + history where j.direction == .upload {
            if let cf = j.cardFolder {
                if Self.folderKey(cf) == key { out.append(j.volumeUUID) }
                continue
            }
            let d = Self.folderKey(j.destFs)
            if d == key { out.append(j.volumeUUID); continue }
            if d.hasPrefix(key + "/") {
                // ".../Cam A/Card 2/..." belongs to another card, not to ".../Cam A"
                let rest = String(d.dropFirst(key.count + 1))
                if rest.range(of: #"^card \d+(/|$)"#, options: .regularExpression) != nil { continue }
                out.append(j.volumeUUID)
            }
        }
        return out
    }

    /// Per-card uniqueness: the same card (UUID) reuses its folder (incremental); a different card that would land in the
    /// same folder goes to "<camera>/Card 2" (or "<name>_2" when the last level isn't a camera), so two Sony cards that
    /// both start at C0001.MP4 never overwrite each other. Folder names are always English so they don't depend on the UI language.
    /// - pending: folders already planned for other cards in the same batch (always someone else's).
    /// - isForeign: for a folder Gigaferry has no record of (or only records without a card ID), whether the cloud copy
    ///   already holds different files with the same names, i.e. another card's clips (checked by the import sheet).
    func resolveCardFolder(remote: String, base: String, uuid: String?, cameraLeaf: Bool,
                           pending: [(fs: String, uuid: String?)] = [],
                           isForeign: (String) -> Bool = { _ in false }) -> (path: String, index: Int) {
        for n in 1..<100 {
            let cand = n == 1 ? base : (cameraLeaf ? base + "/Card \(n)" : base + "_\(n)")
            let fs = "\(remote):" + cand
            let key = Self.folderKey(fs)
            if pending.contains(where: { Self.folderKey($0.fs) == key }) { continue }
            let owners = cardFolderOwners(fs)
            if let uuid, !owners.isEmpty, owners.allSatisfy({ $0 == uuid }) { return (cand, n) }   // this card again: incremental
            // Nobody we know of (or only cards without an ID): free unless the cloud already has other files there
            if owners.isEmpty || (uuid == nil && owners.allSatisfy({ $0 == nil })) {
                if isForeign(fs) { continue }
                return (cand, n)
            }
        }
        return (base + "_" + String(UUID().uuidString.prefix(4)), 0)
    }

    /// What is already in a cloud card folder (recursive, metadata only). Used by the import sheet to spot another card's
    /// clips in a folder Gigaferry didn't create.
    enum CloudFolderState { case missing, files([String: Int64]), failed }
    func listCardFolder(remote: String, path: String) async -> CloudFolderState {
        guard let client else { return .failed }
        do {
            let resp = try await client.call("operations/list",
                ["fs": "\(remote):", "remote": path, "opt": ["recurse": true, "filesOnly": true, "noModTime": true, "noMimeType": true]],
                timeout: 120)
            // "Path" is relative to the remote's root: make it relative to the card folder
            let base = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let pre = base.isEmpty ? "" : base + "/"
            var out: [String: Int64] = [:]
            for e in (resp["list"] as? [[String: Any]]) ?? [] {
                guard let p = e["Path"] as? String else { continue }
                let r = p.hasPrefix(pre) ? String(p.dropFirst(pre.count)) : p
                out[r] = (e["Size"] as? NSNumber)?.int64Value ?? -1
            }
            return .files(out)
        } catch {
            let s = "\(error)".lowercased()
            return s.contains("not found") ? .missing : .failed
        }
    }

    /// Does the cloud folder hold a different file at the same path as one on the card? (Card files are card-root-relative.)
    nonisolated static func cloudClashes(cloud: [String: Int64], card: [String: Int64]) -> [String] {
        var out: [String] = []
        for (p, size) in cloud where size >= 0 {
            if let mine = card[p], mine != size { out.append(p) }
        }
        return out.sorted()
    }

    /// Queue backups for cards named in the import sheet. Returns the new job ids.
    @discardableResult
    func addCardJobs(_ specs: [CardJobSpec], remote: String, root: String,
                     settings override: TransferSettings? = nil, presetName: String? = nil) -> [UUID] {
        let tpl = IngestPrefs.template
        let base = root.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        var ids: [UUID] = []
        var summary: [String] = []
        var memory = IngestPrefs.cardMemory
        var cams = IngestPrefs.cameraNames
        let fm = FileManager.default
        var batch: [(fs: String, uuid: String?)] = []
        for spec in specs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: spec.root.path, isDirectory: &isDir), isDir.boolValue else {
                addLog(.warn, L("储存卡已不在：", "Card is no longer mounted: ") + spec.name)
                continue
            }
            var rel = spec.relativeFolder ?? tpl.render(spec.naming)
            if rel.isEmpty { rel = NamingTemplate(pattern: NamingTemplate.classicPattern, dateStyle: .dash).render(spec.naming) }
            let foreign = Set(spec.foreignFolders.map(Self.folderKey))
            let (folder, _) = resolveCardFolder(remote: remote, base: Self.join(base, rel), uuid: spec.uuid,
                                                cameraLeaf: tpl.cameraIsLeaf && !spec.naming.camera.isEmpty,
                                                pending: batch, isForeign: { foreign.contains(Self.folderKey($0)) })
            let folderFs = "\(remote):" + folder
            let day = Self.dayKey(spec.naming.date)
            func nonEmpty(_ s: String) -> String? { let t = s.trimmingCharacters(in: .whitespaces); return t.isEmpty ? nil : t }
            func make(_ source: String, _ label: String, _ dest: String) -> TransferJob {
                var j = TransferJob(sourceFs: source, sourceLabel: label, destFs: "\(remote):" + dest, destLabel: destLabel(spec: remote, path: dest),
                                    direction: .upload, presetName: presetName ?? selectedPresetName, settings: override ?? settings)
                j.volumeName = spec.name; j.volumeUUID = spec.uuid
                // v1.4 merge: tie the task to this card like every other card task (jobs: mount path, capacity,
                // last seen), so pulling the card mid-upload waits for it and a check finds it again
                bindCard(&j, volumeRoot: spec.root)
                j.shootDate = day; j.project = nonEmpty(spec.naming.project); j.shoot = nonEmpty(spec.naming.shoot)
                j.camera = nonEmpty(spec.naming.camera); j.cardFolder = folderFs
                return j
            }
            var added = 0
            probeCardAccess(spec.root)   // ask macOS for access to the card now (jobs: Privacy prompt up front)
            if let items = spec.items, !items.isEmpty {
                for url in items {
                    var d: ObjCBool = false
                    guard fm.fileExists(atPath: url.path, isDirectory: &d) else { continue }
                    let relInVol = Self.relativePath(of: url, under: spec.root)
                    let single = !d.boolValue
                    var j = make(url.path, relInVol.isEmpty ? spec.name : (single ? url.lastPathComponent : spec.name + "/" + relInVol),
                                 Self.join(folder, single ? (relInVol as NSString).deletingLastPathComponent : relInVol))
                    j.isSingleFile = single
                    j.wholeCard = relInVol.isEmpty
                    jobs.append(j); ids.append(j.id); added += 1
                }
            } else if spec.selection.wholeCard {
                var j = make(spec.root.path, spec.name, folder)
                j.isSingleFile = false; j.wholeCard = true
                jobs.append(j); ids.append(j.id); added += 1
            } else {
                // Card-root-relative paths, source = the card root, so PRIVATE/M4ROOT/CLIP is kept under the camera folder
                let paths = spec.selection.relativePaths.filter { !JunkFiles.isJunkPath($0) }
                if !paths.isEmpty {
                    var j = make(spec.root.path, L("\(spec.name) · 选中的 \(paths.count) 个文件", "\(spec.name) · \(paths.count) selected files"), folder)
                    j.includeFiles = paths; j.isSingleFile = false; j.wholeCard = false
                    jobs.append(j); ids.append(j.id); added += 1
                }
            }
            guard added > 0 else { continue }
            batch.append((folderFs, spec.uuid))
            summary.append("\(spec.name) → \(folder)")
            let cam = spec.naming.camera.trimmingCharacters(in: .whitespaces)
            if let u = spec.uuid {
                memory[u] = CardMemory(day: day, project: spec.naming.project.trimmingCharacters(in: .whitespaces),
                                       shoot: spec.naming.shoot.trimmingCharacters(in: .whitespaces), camera: cam,
                                       remote: remote, root: base, folder: folderFs, at: Date())
                if !cam.isEmpty { cams["card:" + u] = cam }
            }
            if let k = spec.cameraKey, !cam.isEmpty { cams[k] = cam }
            IngestPrefs.remember(spec.naming.project, .project)
            IngestPrefs.remember(spec.naming.shoot, .shoot)
            IngestPrefs.remember(cam, .camera)
        }
        IngestPrefs.cardMemory = memory
        IngestPrefs.cameraNames = cams
        if !ids.isEmpty {
            addLog(.info, L("已加入 \(ids.count) 个储存卡备份任务：", "Queued \(ids.count) card backup task(s): ") + summary.joined(separator: " · "))
            coalesceQueuedFileJobs()
            scheduleSave()
        }
        return ids
    }

    /// Safety net for uploads (always for cards; for other uploads per Settings → Same name already in the cloud):
    /// anything an upload would replace in the cloud is moved to "<remote>:_Gigaferry-replaced/<time>/<destination>"
    /// instead of being lost (rclone --backup-dir, outside the destination).
    func backupDir(for job: TransferJob) -> String? {
        guard job.direction == .upload, !job.destIsLocal,
              let c = job.destFs.firstIndex(of: ":") else { return nil }
        let name = String(job.destFs[..<c])
        // A Shared drive keeps its full spec, so the safety folder sits in the same drive (rclone needs the same config
        // for --backup-dir). Other parameterised specs (Shared with me, opened links) don't get one.
        guard RemoteSpec.teamDrive(name) != nil || !name.contains(",") else { return nil }
        let path = String(job.destFs[job.destFs.index(after: c)...]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !path.isEmpty, !([Self.replacedFolder] + Self.earlierReplacedFolders).contains(where: { path.hasPrefix($0) }) else { return nil }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
        return fsWithBackendParams("\(name):\(Self.replacedFolder)/\(f.string(from: Date()))/\(path)", settings: job.settings)
    }
    /// Folder at the top of the cloud for replaced files ("safety copies").
    nonisolated static let replacedFolder = "_Gigaferry-replaced"
    /// The same folder under the app's name before the rename: never backed up into, never touched.
    nonisolated static let earlierReplacedFolders = ["_CloudFerry-replaced"]

    /// Average speed of the last few uploads (for the sheet's ETA); nil when there's no history yet
    var recentUploadSpeed: Double? {
        let s = history.filter { $0.direction == .upload && $0.status == .completed && $0.doneBytes > 500_000_000 }
            .prefix(6).compactMap { $0.averageSpeed }
        guard !s.isEmpty else { return nil }
        return s.reduce(0, +) / Double(s.count)
    }

    /// Latest completed upload that backed up only part of this card ("Partly backed up")
    func lastPartialBackup(of vol: VolumeInfo) -> TransferJob? {
        let all = (history + jobs).filter { $0.direction == .upload && $0.status == .completed && !$0.isWholeCardBackup }
        let matches = all.filter { j in
            if let u = vol.uuid, let ju = j.volumeUUID { return u == ju }
            return j.volumeName == vol.name && j.volumeUUID == nil
        }
        return matches.max { ($0.finishedAt ?? $0.createdAt) < ($1.finishedAt ?? $1.createdAt) }
    }

    // MARK: Never offer / eject

    private func neverOfferKey(_ v: VolumeInfo) -> String { v.uuid ?? "name:" + v.name }
    func isNeverOffered(_ v: VolumeInfo) -> Bool { IngestPrefs.neverOffer[neverOfferKey(v)] != nil }
    func setNeverOffer(_ v: VolumeInfo, _ on: Bool) {
        var m = IngestPrefs.neverOffer
        m[neverOfferKey(v)] = on ? v.name : nil
        IngestPrefs.neverOffer = m
        if on, newlyMounted?.identity == v.identity { newlyMounted = nil }
        addLog(.info, (on ? L("以后不再提示备份：", "Won't offer to back up: ") : L("恢复提示备份：", "Will offer to back up again: ")) + v.name)
        objectWillChange.send()
    }

    /// A queued, running, paused or verifying task still needs this card
    func isVolumeBusy(_ v: VolumeInfo) -> Bool {
        let root = v.url.standardizedFileURL.path
        return jobs.contains { j in
            let uses = (v.uuid != nil && j.volumeUUID == v.uuid) || (j.sourceIsLocal && (j.sourceFs == root || j.sourceFs.hasPrefix(root + "/")))
            return uses && (!j.status.isFinal || verifyingJobs.contains(j.id))
        }
    }

    /// The latest whole-card backup of this card has been verified
    func isVerified(_ v: VolumeInfo) -> Bool { lastBackup(of: v)?.latestCheckPassed ?? false }

    /// Eject off the main thread. Completion gets an error message, or nil on success.
    func ejectVolume(_ v: VolumeInfo, completion: @escaping (String?) -> Void) {
        if isVolumeBusy(v) { completion(L("还有任务在用这张卡。", "A task still needs this card.")); return }
        if FakeCards.isFake(v.url) {
            FakeCards.ejected.insert(v.url.standardizedFileURL.path)
            addLog(.success, L("已推出（测试卡）：", "Ejected (test card): ") + v.name)
            if newlyMounted?.identity == v.identity { newlyMounted = nil }
            scanVolumes()
            completion(nil); return
        }
        // Test runs may only eject the disk images they created themselves
        if isTestDataDir && !v.name.hasPrefix("CFTEST_") { completion("not allowed in test runs"); return }
        let url = v.url, name = v.name
        DispatchQueue.global(qos: .userInitiated).async {
            var err: String? = nil
            do { try NSWorkspace.shared.unmountAndEjectDevice(at: url) } catch { err = error.localizedDescription }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    if let err { self?.addLog(.error, L("推出失败：", "Couldn't eject: ") + name + " — " + err)
                    } else { self?.addLog(.success, L("已推出：", "Ejected: ") + name) }
                    completion(err)
                }
            }
        }
    }

    /// Called when a check passes: optionally eject the card once its whole-card backup is verified.
    func cardBackupVerified(_ id: UUID) {
        guard IngestPrefs.autoEject, let j = jobs.first(where: { $0.id == id }) ?? history.first(where: { $0.id == id }),
              j.direction == .upload, j.isWholeCardBackup, let u = j.volumeUUID,
              let v = externalVolumes.first(where: { $0.uuid == u }), !isVolumeBusy(v) else { return }
        ejectVolume(v) { [weak self] err in
            guard err == nil else { return }
            if !isTestDataDir {
                self?.notify(L("已校验并推出", "Verified and ejected"), v.name + L(" 可以拔出了", " can be removed"))
            }
        }
    }

    // MARK: Volume scanning

    /// Mounted volumes worth listing, metadata only. Test runs (GIGAFERRY_DATA_DIR) never look at the owner's
    /// drives: only disk images named CFTEST_… and the fake cards.
    nonisolated static func mountedVolumeCandidates() -> [VolumeInfo] {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsLocalKey,
                                      .volumeIsInternalKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeUUIDStringKey]
        let env = ProcessInfo.processInfo.environment
        // Test runs never look at the Mac's real drives: only the fake cards, plus their own CFTEST_ disk images when a
        // suite opts in (onboard / jobs / live). v1.4 merge: ingest's CFTEST_ filter + the jobs/onboard opt-in guard.
        if isTestDataDir, env["GIGAFERRY_TEST_SCAN_VOLUMES"] == nil, env["GIGAFERRY_SELFTEST_CARDS"] == nil,
           env["GIGAFERRY_VOLUME_FILTER"] == nil { return FakeCards.volumes() }
        var urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: isTestDataDir ? [] : keys,
                                                         options: [.skipHiddenVolumes]) ?? []
        if isTestDataDir { urls = urls.filter { $0.lastPathComponent.hasPrefix("CFTEST_") } }
        if let only = env["GIGAFERRY_VOLUME_FILTER"], !only.isEmpty { urls = urls.filter { $0.lastPathComponent.hasPrefix(only) } }
        var out: [VolumeInfo] = []
        for u in urls {
            guard u.path != "/", let rv = try? u.resourceValues(forKeys: Set(keys)) else { continue }
            let removable = (rv.volumeIsRemovable ?? false) || (rv.volumeIsEjectable ?? false)
            let isExternal = removable || !(rv.volumeIsInternal ?? true)
            guard isExternal, rv.volumeIsLocal ?? true else { continue }   // network shares are never offered
            out.append(VolumeInfo(url: u, name: rv.volumeName ?? u.lastPathComponent, isRemovable: removable,
                                  total: Int64(rv.volumeTotalCapacity ?? 0), free: Int64(rv.volumeAvailableCapacity ?? 0),
                                  uuid: rv.volumeUUIDString))
        }
        return out + FakeCards.volumes()
    }

    /// A drive was mounted (after classification): offer camera cards, open the naming sheet if asked to.
    func volumeDidMount(_ url: URL?) {
        guard let url, let vol = externalVolumes.first(where: { $0.url.standardizedFileURL.path == url.standardizedFileURL.path }) else { return }
        addLog(.info, L("检测到外接设备：", "Detected drive: ") + vol.name + (vol.format.map { " · " + $0.label } ?? ""))
        guard autoDetectVolumes, vol.isCameraCard, !isNeverOffered(vol) else { return }
        newlyMounted = vol
        if !isTestDataDir {
            var text = vol.name + L("，可在 Gigaferry 一键备份", " — back it up in Gigaferry")
            if let last = lastBackup(of: vol) {
                text = vol.name + L("（\(Format.relative(last.finishedAt))备份过）", " (backed up \(Format.relative(last.finishedAt)))")
            }
            notify(L("检测到储存卡", "Camera card detected"), text)
        }
        if IngestPrefs.askOnInsert {
            // Shown without taking keyboard focus: someone typing in another app must not start a backup with Return.
            // Clicking the sheet (or the notification) makes it active.
            CardImportPanel.open(engine: self, cards: [CardSource(vol)], focus: false)
        }
    }

    /// Cards offered by "Back up all…" / ⌘K: camera cards the user hasn't muted (other drives are backed up one by one)
    var offerableCards: [VolumeInfo] { externalVolumes.filter { $0.isCameraCard && !isNeverOffered($0) } }
}

/// One card offered in the import sheet.
struct CardSource {
    var root: URL
    var name: String
    var uuid: String?
    var total: Int64
    var used: Int64
    var format: CardFormat?
    /// Items dropped from inside the card (nil = the card itself)
    var items: [URL]? = nil
    var identity: String { uuid ?? "path:" + root.standardizedFileURL.path }

    init(_ v: VolumeInfo, items: [URL]? = nil) {
        root = v.url; name = v.name; uuid = v.uuid; total = v.total; used = v.used; format = v.format; self.items = items
    }
    init(_ s: SourceVolume, volume: VolumeInfo?, items: [URL]?) {
        root = s.rootURL; name = s.name; uuid = s.uuid
        total = volume?.total ?? 0; used = volume?.used ?? 0; format = volume?.format; self.items = items
    }
}

extension QueueEngine {
    /// Split dropped / opened items: anything that is a card (or a whole external volume) or lives on a camera card goes
    /// through the import sheet; the rest is returned for the usual upload path.
    func cardSources(for urls: [URL]) -> (cards: [CardSource], rest: [URL]) {
        var cards: [String: CardSource] = [:]
        var order: [String] = []
        var rest: [URL] = []
        for u in urls {
            guard let sv = SourceVolume.of(u), sv.isExternal else { rest.append(u); continue }
            let vol = externalVolumes.first { ($0.uuid != nil && $0.uuid == sv.uuid) || $0.url.standardizedFileURL.path == sv.rootURL.standardizedFileURL.path }
            let isRoot = u.standardizedFileURL.path == sv.rootURL.standardizedFileURL.path
            // Items inside a drive that isn't a camera card keep the old behaviour
            guard isRoot || vol?.isCameraCard == true else { rest.append(u); continue }
            let key = sv.uuid ?? sv.rootURL.path
            if cards[key] == nil { cards[key] = CardSource(sv, volume: vol, items: isRoot ? nil : []); order.append(key) }
            if isRoot { cards[key]?.items = nil }
            else if cards[key]?.items != nil { cards[key]?.items?.append(u) }
        }
        return (order.compactMap { cards[$0] }, rest)
    }

    /// Uploads into a cloud folder picked elsewhere (Browse page): cards and clips from a card open the import sheet
    /// pointed at that folder; returns the other items for the usual upload path.
    func sendCardsToSheet(_ urls: [URL], remote: String, root: String) -> [URL] {
        let (cards, rest) = cardSources(for: urls)
        if !cards.isEmpty { CardImportPanel.open(engine: self, cards: cards, remote: remote, root: root) }
        return rest
    }
}

extension QueueEngine {
    /// "2026-11-25" → noon of that day (local time), so time zones never shift the date
    static func dayDate(_ s: String) -> Date? {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.date(from: s + " 12:00")
    }

    /// Tests: GIGAFERRY_FAKE_INSERT=<fake card folder name|all> fires the "card inserted" flow once at launch.
    func offerFakeInsertIfRequested() {
        guard isTestDataDir, let want = ProcessInfo.processInfo.environment["GIGAFERRY_FAKE_INSERT"], !want.isEmpty else { return }
        for r in FakeCards.roots where want == "all" || r.lastPathComponent == want {
            volumeDidMount(r)
        }
    }
}

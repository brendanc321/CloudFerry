import Foundation

// MARK: - Card content scanning and classification (used by CardContentPickerView)
//
// Pure model code: no AppKit, runs on a background queue. The scan walks the card once with prefetched
// size/date keys, drops system junk, groups every file into a selectable "item" (a clip/photo plus its parts and
// sidecars) or a card-level index file, and pre-sorts everything so the picker never sorts on the main thread.
// Not grouped (each file is its own item): AVCHD clips split across 00000/00001.MTS (only the binary playlist knows),
// and Panasonic/Canon stills-camera video split at 4 GB on FAT32 cards (consecutive file numbers, no shared key).

/// What kind of media an item is (one group per kind in the "By type" view).
enum CardMediaKind: Int, CaseIterable, Sendable {
    case video, raw, photo, audio, proxy, other

    var title: String {
        switch self {
        case .video: return L("视频", "Video")
        case .raw: return L("RAW 照片", "RAW photos")
        case .photo: return L("照片", "Photos")
        case .audio: return L("音频", "Audio")
        case .proxy: return L("代理文件", "Proxies")
        case .other: return L("其他文件", "Other files")
        }
    }
    var symbol: String {
        switch self {
        case .video: return "film"
        case .raw: return "camera.aperture"
        case .photo: return "photo"
        case .audio: return "waveform"
        case .proxy: return "film.stack"
        case .other: return "doc"
        }
    }
    /// "40 clips" / "40 个片段"
    func count(_ n: Int) -> String {
        let s = CardPickerFormat.int(n)
        switch self {
        case .video: return (n == 1 ? L("1 个片段", "1 clip") : L("\(s) 个片段", "\(s) clips"))
        case .raw, .photo: return (n == 1 ? L("1 张照片", "1 photo") : L("\(s) 张照片", "\(s) photos"))
        case .audio: return (n == 1 ? L("1 个音频", "1 recording") : L("\(s) 个音频", "\(s) recordings"))
        case .proxy: return (n == 1 ? L("1 个代理", "1 proxy") : L("\(s) 个代理", "\(s) proxies"))
        case .other: return (n == 1 ? L("1 个文件", "1 file") : L("\(s) 个文件", "\(s) files"))
        }
    }
}

/// One file on the card (junk already removed).
struct CardFile: Sendable {
    let path: String      // card-root-relative, e.g. "PRIVATE/M4ROOT/CLIP/C0001.MP4"
    let size: Int64
    let date: Date?       // content modification date
}

/// One selectable thing: a clip / photo / recording plus the sidecars that travel with it.
struct CardItem: Sendable {
    let name: String          // display name (file name, or the folder name for one-clip-per-folder formats)
    let primaryPath: String   // relative path of the main file
    let folder: String        // relative folder the item is listed under ("" = card root)
    let ext: String           // upper-case extension of the main file
    var kind: CardMediaKind
    var files: [Int]          // indices into CardScan.files: main file first, then parts and sidecars
    var sidecarExts: [String] // upper-case extensions of the sidecars ("XML", "JPG", ...)
    var bytes: Int64 = 0
    var date: Date            // shooting time as wall-clock time on this Mac (camera clock when the XML has it)
    var dayKey: String        // shooting day "yyyy-MM-dd" (camera's local day when the XML has it)
    var hasCameraDate = false // date came from the clip's own metadata (Sony / P2 XML CreationDate)
    /// Files of one recording that share the main file's extension: GoPro chapters, RED spans, Insta360 lenses,
    /// CinemaDNG / ARRIRAW frames. 1 for an ordinary clip or photo.
    var parts = 1
}

/// Immutable result of one card scan.
final class CardScan: @unchecked Sendable {
    let root: URL
    let files: [CardFile]
    let items: [CardItem]
    /// Card-level index files (MEDIAPRO.XML, AVF_INFO, CANONMSC, AVCHD playlists...): always included
    /// whenever anything is selected, so editors (Resolve, Catalyst Browse) can still read the card structure.
    let indexFiles: [Int]
    /// All file indices sorted by path (String <), so a selection's path list never needs sorting.
    let fileOrder: [Int]
    /// Item indices in natural path order (C2 before C10) and in shooting-time order.
    let itemsByPath: [Int]
    let itemsByDate: [Int]
    let junkCount: Int
    let junkBytes: Int64
    /// Folders the scan couldn't read (relative paths). A partial selection can't include anything in them.
    let unreadable: [String]
    let totalBytes: Int64
    /// Camera models found in clip XML (Sony <Device modelName serialNo>, P2 <ModelName>), e.g. "ILCE-7SM3 #5012345".
    let devices: [String]
    let elapsed: TimeInterval
    /// Folder table (index 0 = card root ""): parents always come before their children. Used to describe a
    /// selection compactly ("this whole folder") and to restore one.
    let dirs: [String]
    let dirParent: [Int]          // -1 for the root
    let dirIndex: [String: Int]
    let fileDir: [Int]            // folder of each file
    let dirTotal: [Int]           // files in each folder, recursively

    init(root: URL, files: [CardFile], items: [CardItem], indexFiles: [Int], fileOrder: [Int], itemsByPath: [Int],
         itemsByDate: [Int], junkCount: Int, junkBytes: Int64, unreadable: [String], devices: [String], elapsed: TimeInterval,
         dirs: [String], dirParent: [Int], dirIndex: [String: Int], fileDir: [Int], dirTotal: [Int]) {
        self.root = root; self.files = files; self.items = items; self.indexFiles = indexFiles
        self.fileOrder = fileOrder; self.itemsByPath = itemsByPath; self.itemsByDate = itemsByDate
        self.junkCount = junkCount; self.junkBytes = junkBytes; self.unreadable = unreadable
        self.totalBytes = files.reduce(0) { $0 + $1.size }
        self.devices = devices; self.elapsed = elapsed
        self.dirs = dirs; self.dirParent = dirParent; self.dirIndex = dirIndex; self.fileDir = fileDir; self.dirTotal = dirTotal
    }

    var dayKeys: [String] { Array(Set(items.map(\.dayKey))).sorted() }
}

// MARK: - Formatting (decimal units, like Finder and card labels: a 256 GB card reads 256 GB)

enum CardPickerFormat {
    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .decimal
        f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        f.isAdaptive = true
        return f
    }()
    private static let intFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: "en_US")   // "20,000" in both languages
        return f
    }()
    /// Date formatters are costly to create and rows are configured while scrolling: cache per language + format.
    nonisolated(unsafe) private static var dateFormatters: [String: DateFormatter] = [:]
    private static let cacheLock = NSLock()
    private static func formatter(template: String? = nil, fixed: String? = nil) -> DateFormatter {
        let key = "\(Loc.current.rawValue)|\(template ?? "")|\(fixed ?? "")"
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let f = dateFormatters[key] { return f }
        let f = DateFormatter()
        if let fixed { f.locale = Locale(identifier: "en_GB"); f.dateFormat = fixed }
        else { f.locale = Loc.appleLocale; f.setLocalizedDateFormatFromTemplate(template ?? "") }
        dateFormatters[key] = f
        return f
    }

    static func bytes(_ b: Int64) -> String {
        if b <= 0 { return "0 B" }
        if b < 1000 { return "\(b) B" }
        return byteFormatter.string(fromByteCount: b)
    }
    static func int(_ n: Int) -> String { intFormatter.string(from: NSNumber(value: n)) ?? "\(n)" }
    /// "Mon, Nov 24, 2026" / "2026年11月24日 周一"
    static func day(_ key: String) -> String {
        guard let d = dayDate(key) else { return key }
        return formatter(template: "EEEdMMMy").string(from: d)
    }
    static func dayDate(_ key: String) -> Date? {
        let p = key.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3 else { return nil }
        return Calendar.current.date(from: DateComponents(year: p[0], month: p[1], day: p[2], hour: 12))
    }
    static func time(_ d: Date, seconds: Bool = false) -> String {
        formatter(fixed: seconds ? "HH:mm:ss" : "HH:mm").string(from: d)
    }
    /// "24 Nov  10:22" / "11月24日  10:22"
    static func dayTime(_ d: Date) -> String {
        formatter(template: "MMMd").string(from: d) + "  " + time(d)
    }
}

// MARK: - Background scanner

final class CardContentScanner: @unchecked Sendable {
    struct Progress: Sendable {
        var files: Int
        var bytes: Int64
        /// 0…1 when the card is a whole volume (bytes found / bytes used on the volume), else nil.
        var fraction: Double?
    }
    enum Outcome: Sendable {
        case done(CardScan)
        case cancelled
        case failed(String)
    }

    /// Test hook only (snapshots of the "scanning" state): pause this long after every 200 files.
    nonisolated(unsafe) static var debugPausePer200Files: TimeInterval = 0

    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }

    /// Scans on a background queue. Both callbacks run on the main queue.
    func start(root: URL, progress: @escaping @Sendable (Progress) -> Void, completion: @escaping @Sendable (Outcome) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = self.run(root: root, progress: progress)
            DispatchQueue.main.async { completion(outcome) }
        }
    }

    /// Synchronous scan (background queue or tests).
    func run(root: URL, progress: (@Sendable (Progress) -> Void)? = nil) -> Outcome {
        let t0 = Date()
        let fm = FileManager.default
        let rootPath = root.standardizedFileURL.path
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootPath, isDirectory: &isDir), isDir.boolValue else {
            return .failed(L("找不到这个文件夹，可能已经被推出。", "This folder can't be found. It may have been ejected."))
        }
        do { _ = try fm.contentsOfDirectory(atPath: rootPath) } catch {
            return .failed((error as NSError).localizedDescription)
        }

        // Progress fraction: only when the root is a whole volume (bytes found vs. bytes used on the volume).
        var usedOnVolume: Int64?
        if let rv = try? root.resourceValues(forKeys: [.volumeURLKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey]),
           let vol = rv.volume, vol.standardizedFileURL.path == rootPath,
           let total = rv.volumeTotalCapacity, let free = rv.volumeAvailableCapacity, total > free {
            usedOnVolume = Int64(total - free)
        }

        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let keySet = Set(keys)
        let errors = ErrorBox()
        let base = URL(fileURLWithPath: rootPath, isDirectory: true)
        guard let en = fm.enumerator(at: base, includingPropertiesForKeys: keys, options: [], errorHandler: { url, _ in
            errors.add(url.path); return true
        }) else { return .failed(L("无法读取这张卡。", "Couldn't read this card.")) }

        // The enumerator may report the root in another spelling (/tmp vs /private/tmp, resolved symlinks):
        // take the prefix from the first URL it returns.
        let spellings = [base.path, root.path, root.resolvingSymlinksInPath().path, "/private" + rootPath]
            .map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        var prefix = spellings[0]
        var prefixKnown = false
        var entries: [CardFile] = []
        entries.reserveCapacity(4096)
        var junkCount = 0, junkBytes: Int64 = 0, found: Int64 = 0
        var lastReport = Date.distantPast
        var n = 0
        while true {
            let next: URL? = autoreleasepool { en.nextObject() as? URL }
            guard let url = next else { break }
            n += 1
            if n % 200 == 0 {
                if isCancelled { return .cancelled }
                if Self.debugPausePer200Files > 0 { Thread.sleep(forTimeInterval: Self.debugPausePer200Files) }
                if let progress, Date().timeIntervalSince(lastReport) > 0.1 {
                    lastReport = Date()
                    let p = Progress(files: entries.count, bytes: found,
                                     fraction: usedOnVolume.map { min(0.99, Double(found) / Double(max($0, 1))) })
                    DispatchQueue.main.async { progress(p) }
                }
            }
            let name = url.lastPathComponent
            if !prefixKnown {
                prefixKnown = true
                prefix = spellings.first { url.path.hasPrefix($0) } ?? (url.deletingLastPathComponent().path + "/")
            }
            let rv = try? url.resourceValues(forKeys: keySet)
            let isDirectory = rv?.isDirectory ?? false
            if CardClassifier.isJunk(name) {
                if isDirectory {
                    en.skipDescendants()
                    junkCount += 1
                } else {
                    junkCount += 1; junkBytes += Int64(rv?.fileSize ?? 0)
                }
                continue
            }
            guard !isDirectory, rv?.isRegularFile ?? false else { continue }   // folders, symlinks, sockets...
            let full = url.path
            guard full.hasPrefix(prefix) else { continue }
            let rel = String(full.dropFirst(prefix.count))
            let size = Int64(rv?.fileSize ?? 0)
            found += size
            entries.append(CardFile(path: rel, size: size, date: rv?.contentModificationDate))
        }
        if isCancelled { return .cancelled }
        let unreadable = errors.paths.compactMap { p -> String? in
            if let s = spellings.first(where: { p.hasPrefix($0) }) { return String(p.dropFirst(s.count)) }
            return spellings.contains(p + "/") ? "" : nil
        }
        guard let scan = CardClassifier.build(root: base, files: entries, junkCount: junkCount, junkBytes: junkBytes,
                                              unreadable: unreadable, started: t0, isCancelled: { self.isCancelled })
        else { return .cancelled }
        return .done(scan)
    }

    private final class ErrorBox: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ p: String) { lock.lock(); if list.count < 1000 { list.append(p) }; lock.unlock() }
        var paths: [String] { lock.lock(); defer { lock.unlock() }; return list }
    }
}

// MARK: - Classification

enum CardClassifier {
    // System junk: never shown, never selected (matched on the last path component only, ignoring case: cards are
    // FAT/exFAT and Windows writes "Desktop.ini", "THUMBS.DB"...).
    static let junkNames: Set<String> = [".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems", ".DS_Store",
                                         "System Volume Information", ".apdisk", "Thumbs.db", "desktop.ini",
                                         ".DocumentRevisions-V100", "$RECYCLE.BIN"]
    private static let junkLower: Set<String> = Set(junkNames.map { $0.lowercased() })
    static func isJunk(_ name: String) -> Bool {
        name.hasPrefix("._") || junkLower.contains(name.lowercased())
    }

    static let videoExts: Set<String> = ["MP4", "MOV", "MXF", "MTS", "M2TS", "M2T", "AVI", "BRAW", "R3D", "CRM", "MKV", "M4V",
                                         "INSV", "360", "3GP", "WEBM", "MPG", "MPEG", "DV", "VOB", "ARI", "MTS2"]
    static let rawExts: Set<String> = ["ARW", "SR2", "SRF", "CR2", "CR3", "CRW", "NEF", "NRW", "DNG", "RAF", "ORF", "RW2",
                                       "PEF", "SRW", "3FR", "IIQ", "X3F", "GPR", "ERF", "MRW", "RWL", "FFF", "MOS", "KDC"]
    static let photoExts: Set<String> = ["JPG", "JPEG", "HEIC", "HEIF", "HIF", "PNG", "TIF", "TIFF", "INSP", "WEBP", "GIF"]
    static let audioExts: Set<String> = ["WAV", "BWF", "MP3", "AAC", "M4A", "AIF", "AIFF", "FLAC", "OGG", "OPUS", "RF64", "WMA"]
    /// Files that belong to a clip/photo with the same stem rather than being a choice of their own.
    static let sidecarExts: Set<String> = ["XML", "XMP", "THM", "LRF", "LRV", "SRT", "SIDECAR", "CPI", "AAE", "RMD", "BIM",
                                           "CIF", "BMP", "PPN", "SMI", "KLV", "TXT"]
    /// Card-level index files, matched by name.
    static let indexNames: Set<String> = ["MEDIAPRO.XML", "CUEUP.XML", "DISCMETA.XML", "STATUS.BIN", "INDEX.BDM", "MOVIEOBJ.BDM",
                                          "INDEX.MIF", "LASTCLIP.TXT", "NC_FLLST.DAT", "AUTPRINT.MRK", "SONYCARD.IND"]
    static let indexExts: Set<String> = ["CTG", "BDM", "MPL", "BNP", "INP", "INT", "MIF", "IND"]
    /// Folder names whose (non-media) contents are card structure, wherever they are.
    static let indexDirs: Set<String> = ["AVF_INFO", "CANONMSC"]
    /// Camera structure roots: leftover non-media files under these are treated as card index files.
    static let structureDirs: Set<String> = ["M4ROOT", "XDROOT", "BDMV", "AVCHD", "AVF_INFO", "CANONMSC", "CLIPINF", "BPAV"]
    /// Image-sequence frames (CinemaDNG, ARRIRAW, DPX/EXR/TIFF renders): a folder of them is one clip.
    static let frameExts: Set<String> = ["DNG", "ARI", "TIF", "TIFF", "EXR", "DPX", "CIN"]
    /// Panasonic P2: CONTENTS/{VIDEO,AUDIO,VOICE,ICON,CLIP,PROXY}/<6-character clip ID>…
    static let p2Dirs: Set<String> = ["VIDEO", "AUDIO", "VOICE", "ICON", "CLIP", "PROXY"]

    static func kind(ofExt e: String) -> CardMediaKind? {
        if videoExts.contains(e) { return .video }
        if rawExts.contains(e) { return .raw }
        if photoExts.contains(e) { return .photo }
        if audioExts.contains(e) { return .audio }
        return nil
    }

    /// Per-file facts used while grouping.
    private struct Info {
        let dir: String        // relative folder ("" = root)
        let name: String
        let stem: String       // upper-case, without extension
        let ext: String        // upper-case
        let dirComps: [String] // upper-case folder components
    }

    private static func info(_ path: String) -> Info {
        let slash = path.lastIndex(of: "/")
        let dir = slash.map { String(path[..<$0]) } ?? ""
        let name = slash.map { String(path[path.index(after: $0)...]) } ?? path
        let upper = name.uppercased()
        var stem = upper, ext = ""
        if let dot = upper.lastIndex(of: "."), dot != upper.startIndex {
            stem = String(upper[..<dot]); ext = String(upper[upper.index(after: dot)...])
        }
        let comps = dir.isEmpty ? [] : dir.uppercased().split(separator: "/").map(String.init)
        return Info(dir: dir, name: name, stem: stem, ext: ext, dirComps: comps)
    }

    private static func parentDir(_ dir: String) -> String {
        guard let s = dir.lastIndex(of: "/") else { return dir.isEmpty ? "\u{1}" : "" }
        return String(dir[..<s])
    }

    /// "C0001M01" -> "C0001" (Sony clip XML), "C0001T01" -> "C0001" (Sony thumbnail), "C0001S03" -> "C0001" (Sony proxy).
    private static func strip(_ stem: String, marker: Character) -> String? {
        let u = Array(stem)
        guard u.count > 3, u[u.count - 3] == marker, u[u.count - 2].isNumber, u[u.count - 1].isNumber else { return nil }
        return String(u[0..<(u.count - 3)])
    }

    private static func isIndex(_ f: Info) -> Bool {
        let upperName = f.name.uppercased()
        if indexNames.contains(upperName) { return true }
        if kind(ofExt: f.ext) != nil { return false }
        if indexExts.contains(f.ext) { return true }
        if f.dirComps.contains(where: { indexDirs.contains($0) }) { return true }
        // DCF "MISC" folder at the card root (print orders), AVCHD playlists/backups, Sony M4ROOT/GENERAL
        if f.dirComps.first == "MISC" { return true }
        if let i = f.dirComps.firstIndex(of: "BDMV"), f.dirComps.count > i + 1, ["PLAYLIST", "BACKUP"].contains(f.dirComps[i + 1]) { return true }
        if let i = f.dirComps.firstIndex(of: "M4ROOT"), f.dirComps.count > i + 1, f.dirComps[i + 1] == "GENERAL" { return true }
        if f.dirComps.last == "M4ROOT" || f.dirComps.last == "XDROOT" { return true }
        return false
    }

    private static func isProxy(_ f: Info) -> Bool {
        if f.dirComps.contains(where: { $0 == "PROXY" || $0 == "PROXIES" }) { return true }
        if f.dirComps.last == "SUB", strip(f.stem, marker: "S") != nil { return true }
        return false
    }

    /// "A001_C001_000123" -> "A001_C001", "A001C001_R1AB.0000001" -> "A001C001_R1AB"; nil without a frame number (4+ digits).
    static func sequenceBase(_ stem: String) -> String? {
        var s = Substring(stem)
        var digits = 0
        while let c = s.last, c.isASCII, c.isNumber { s = s.dropLast(); digits += 1 }
        guard digits >= 4 else { return nil }
        if let c = s.last, c == "_" || c == "." || c == "-" { s = s.dropLast() }
        return s.isEmpty ? nil : String(s)
    }

    /// Folders where the whole folder is one clip: RED .RDC, Canon XF (CONTENTS/CLIPSnnn/<clip>/), XDCAM EX
    /// (BPAV/CLPR/<clip>/) and image sequences (A001_C001/A001_C001_000000.DNG, 2+ frames named after their folder).
    private static func clipFolders(_ infos: [Info]) -> Set<String> {
        var out = Set<String>()
        var frames: [String: Int] = [:]
        for f in infos {
            guard let last = f.dirComps.last else { continue }
            let n = f.dirComps.count
            if last.hasSuffix(".RDC") { out.insert(f.dir); continue }
            if n >= 3, f.dirComps[n - 3] == "CONTENTS", f.dirComps[n - 2].hasPrefix("CLIPS") { out.insert(f.dir); continue }
            if n >= 2, f.dirComps[n - 2] == "CLPR" { out.insert(f.dir); continue }
            if frameExts.contains(f.ext), sequenceBase(f.stem) == last { frames[f.dir, default: 0] += 1 }
        }
        for (d, c) in frames where c >= 2 { out.insert(d) }
        return out
    }

    /// Panasonic P2 grouping key (".../CONTENTS" + clip ID) for files in CONTENTS/{VIDEO,AUDIO,...}. Audio tracks and
    /// voice memos carry a 2-digit track number after the clip ID (AUDIO/0001AB00.MXF … 0001AB03.MXF).
    private static func p2Key(_ f: Info) -> String? {
        let n = f.dirComps.count
        guard n >= 2, f.dirComps[n - 2] == "CONTENTS", let role = f.dirComps.last, p2Dirs.contains(role) else { return nil }
        var id = Substring(f.stem)
        if role == "AUDIO" || role == "VOICE", id.count >= 8, id.suffix(2).allSatisfy({ $0.isASCII && $0.isNumber }) {
            id = id.dropLast(2)
        }
        return parentDir(f.dir) + "\u{0}" + id
    }

    /// Several files that are one recording, side by side in one folder: GoPro chapters (GX010123 + GX020123,
    /// GOPR0123 + GP010123) and Insta360 dual-lens files (VID_…_00_001 + VID_…_10_001). Lower order = main file.
    private static func partKey(_ f: Info) -> (key: String, order: Int)? {
        let s = Array(f.stem)
        if s.count == 8 {
            let digits = { (r: ArraySlice<Character>) in r.allSatisfy { $0.isASCII && $0.isNumber } }
            if digits(s[2...]) {
                let p = String(s[0..<2]), chapter = Int(String(s[2..<4])) ?? 0, num = String(s[4...])
                if p == "GX" || p == "GH" { return (f.ext + "|GOPRO|" + p + num, chapter) }
                if p == "GP" { return (f.ext + "|GOPRO|GP" + num, chapter) }
            }
            if f.stem.hasPrefix("GOPR"), digits(s[4...]) { return (f.ext + "|GOPRO|GP" + String(s[4...]), 0) }
        }
        if f.stem.hasPrefix("VID_") || f.stem.hasPrefix("IMG_") {
            let p = f.stem.split(separator: "_", omittingEmptySubsequences: false)
            if p.count == 5, p[3] == "00" || p[3] == "10" {
                return (f.ext + "|I360|" + [p[0], p[1], p[2], p[4]].joined(separator: "_"), p[3] == "00" ? 0 : 1)
            }
        }
        return nil
    }

    // MARK: build

    static func build(root: URL, files: [CardFile], junkCount: Int, junkBytes: Int64, unreadable: [String],
                      started: Date = Date(), isCancelled: () -> Bool = { false }) -> CardScan? {
        let infos = files.map { info($0.path) }
        var items: [CardItem] = []
        var owner = [Int](repeating: -1, count: files.count)   // item index per file, -2 = index file
        var indexFiles: [Int] = []
        var sidecarCandidates: [Int] = []
        var leftovers: [Int] = []
        var folderGroups: [String: [Int]] = [:]   // one clip = one folder
        var p2Groups: [String: [Int]] = [:]       // one P2 clip = files in several CONTENTS subfolders
        var proxyOf: [Int: Int] = [:]             // proxy item -> its clip item, when known structurally

        let tz = TimeZone.current
        var dayCache: [Int: String] = [:]
        func dayKey(_ d: Date) -> String {
            let local = d.timeIntervalSince1970 + Double(tz.secondsFromGMT(for: d))
            let n = Int((local / 86400).rounded(.down))
            if let s = dayCache[n] { return s }
            let c = Calendar(identifier: .gregorian)
            var cal = c; cal.timeZone = tz
            let comps = cal.dateComponents([.year, .month, .day], from: d)
            let s = String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
            dayCache[n] = s
            return s
        }

        func newItem(_ i: Int, kind: CardMediaKind, name: String? = nil, folder: String? = nil) -> Int {
            let d = files[i].date ?? Date(timeIntervalSince1970: 0)
            items.append(CardItem(name: name ?? infos[i].name, primaryPath: files[i].path, folder: folder ?? infos[i].dir,
                                  ext: infos[i].ext, kind: kind, files: [i], sidecarExts: [], date: d, dayKey: dayKey(d)))
            owner[i] = items.count - 1
            return items.count - 1
        }
        /// Adds a file to an item: as another part of the same recording, or as a sidecar.
        func attach(_ j: Int, to it: Int, asPart: Bool) {
            items[it].files.append(j); owner[j] = it
            if asPart { items[it].parts += 1 }
            else if !items[it].sidecarExts.contains(infos[j].ext) { items[it].sidecarExts.append(infos[j].ext) }
        }

        // Pass 1: roles
        let wholeFolderClips = clipFolders(infos)
        var primaries: [(Int, CardMediaKind)] = []
        for i in files.indices {
            if i % 4096 == 0, isCancelled() { return nil }
            let f = infos[i]
            if wholeFolderClips.contains(f.dir) { folderGroups[f.dir, default: []].append(i); continue }
            if let key = p2Key(f) { p2Groups[key, default: []].append(i); continue }
            if isIndex(f) { owner[i] = -2; indexFiles.append(i); continue }
            if f.dirComps.last == "THMBNL" { sidecarCandidates.append(i); continue }
            if sidecarExts.contains(f.ext) { sidecarCandidates.append(i); continue }
            if let k = kind(ofExt: f.ext) {
                primaries.append((i, isProxy(f) && k == .video ? .proxy : k))
            } else {
                leftovers.append(i)
            }
        }

        // Pass 2: items for media files. Lookups by (folder, stem) and (parent folder, stem); RAW wins over JPEG
        // for a shared stem, and proxies never capture another file's sidecars. Chapters / lens files of one
        // recording join the first one (lowest chapter) as parts.
        var byDirStem: [String: Int] = [:]
        var byParentStem: [String: Int] = [:]
        func register(_ f: Info, _ it: Int) {
            let a = f.dir + "\u{0}" + f.stem
            if byDirStem[a] == nil { byDirStem[a] = it }
            let b = parentDir(f.dir) + "\u{0}" + f.stem
            if byParentStem[b] == nil { byParentStem[b] = it }
        }
        let rank: [CardMediaKind: Int] = [.video: 0, .raw: 1, .audio: 2, .photo: 3, .other: 4, .proxy: 5]
        let ordered: [(i: Int, k: CardMediaKind, part: (key: String, order: Int)?)] = primaries.map {
            ($0.0, $0.1, ($0.1 == .video || $0.1 == .photo) ? partKey(infos[$0.0]) : nil)
        }.sorted { a, b in
            (rank[a.k] ?? 9, a.part?.order ?? 0, a.i) < (rank[b.k] ?? 9, b.part?.order ?? 0, b.i)
        }
        var partHost: [String: Int] = [:]
        for p in ordered {
            let f = infos[p.i]
            if let pk = p.part, let host = partHost[f.dir + "\u{0}" + pk.key] {
                attach(p.i, to: host, asPart: true)
                register(f, host)
                continue
            }
            let it = newItem(p.i, kind: p.k)
            if let pk = p.part { partHost[f.dir + "\u{0}" + pk.key] = it }
            guard p.k != .proxy else { continue }
            register(f, it)
        }

        // One clip per folder (RED, Canon XF, XDCAM EX, image sequences), listed in the folder's parent.
        for (dir, list) in folderGroups.sorted(by: { $0.key < $1.key }) {
            if isCancelled() { return nil }
            let sorted = list.sorted { files[$0].path < files[$1].path }
            func mainRank(_ j: Int) -> Int {
                let e = infos[j].ext
                if e == "R3D" { return 0 }
                if videoExts.contains(e) { return 1 }
                if frameExts.contains(e) { return 2 }
                return kind(ofExt: e) != nil ? 3 : 4
            }
            let main = sorted.min { mainRank($0) < mainRank($1) } ?? sorted[0]   // min keeps the first of equals
            let dirName = dir.split(separator: "/").last.map(String.init) ?? dir
            let parent = parentDir(dir)
            let it = newItem(main, kind: .video, name: dirName, folder: parent == "\u{1}" ? "" : parent)
            for j in sorted where j != main { attach(j, to: it, asPart: infos[j].ext == infos[main].ext) }
            if let d = sorted.compactMap({ files[$0].date }).min() { items[it].date = d; items[it].dayKey = dayKey(d) }
        }

        // Panasonic P2: VIDEO/<id>.MXF is the clip; its audio tracks, voice memos, clip XML and icon travel with it.
        // The proxy (PROXY/<id>.MP4) stays a separate choice, with its own .BIN metadata.
        for (_, list) in p2Groups.sorted(by: { $0.key < $1.key }) {
            let sorted = list.sorted { files[$0].path < files[$1].path }
            func role(_ j: Int) -> String { infos[j].dirComps.last ?? "" }
            let video = sorted.first { role($0) == "VIDEO" && kind(ofExt: infos[$0].ext) != nil }
            let audio = sorted.first { (role($0) == "AUDIO" || role($0) == "VOICE") && kind(ofExt: infos[$0].ext) != nil }
            guard let main = video ?? audio else {
                for j in sorted { owner[j] = -2; indexFiles.append(j) }   // no media left (e.g. a stray icon): structure
                continue
            }
            let it = newItem(main, kind: video != nil ? .video : .audio)
            var proxyItem: Int?
            if let pm = sorted.first(where: { role($0) == "PROXY" && kind(ofExt: infos[$0].ext) == .video }) {
                let pit = newItem(pm, kind: .proxy)
                proxyItem = pit
                proxyOf[pit] = it
            }
            for j in sorted where owner[j] == -1 {
                attach(j, to: role(j) == "PROXY" ? (proxyItem ?? it) : it, asPart: false)
            }
        }

        // Pass 3: sidecars travel with their media.
        func lookup(_ f: Info, stems: [String]) -> Int? {
            for s in stems { if let it = byDirStem[f.dir + "\u{0}" + s] { return it } }
            let p = parentDir(f.dir)
            for s in stems { if let it = byParentStem[p + "\u{0}" + s] { return it } }
            return nil
        }
        for i in sidecarCandidates {
            let f = infos[i]
            var stems = [f.stem]
            if f.ext == "XML", let s = strip(f.stem, marker: "M") { stems.append(s) }           // C0001M01.XML
            if f.dirComps.last == "THMBNL", let s = strip(f.stem, marker: "T") { stems.append(s) } // THMBNL/C0001T01.JPG
            if let dot = f.stem.lastIndex(of: ".") { stems.append(String(f.stem[..<dot])) }       // IMG_0001.CR3.XMP
            if f.ext == "LRV", f.stem.hasPrefix("GL") {                                          // GoPro GL010100.LRV ↔ GX010100.MP4
                let rest = f.stem.dropFirst(2); stems += ["GX" + rest, "GH" + rest]
            }
            if f.stem.hasPrefix("LRV_") {                                                         // Insta360 LRV_…_01_001 ↔ VID_…_00_001
                var p = f.stem.split(separator: "_", omittingEmptySubsequences: false).map(String.init)
                if p.count == 5 { p[0] = "VID"; p[3] = "00"; stems.append(p.joined(separator: "_")) }
            }
            if let it = lookup(f, stems: stems) {
                attach(i, to: it, asPart: false)
            } else {
                leftovers.append(i)
            }
        }
        // Pass 4: anything else. Leftovers inside camera structure folders are card index files; elsewhere
        // they are plain files the user can pick ("Other files").
        for i in leftovers.sorted() {
            let f = infos[i]
            if f.dirComps.contains(where: { structureDirs.contains($0) }) || f.dirComps.first == "CONTENTS" {
                owner[i] = -2; indexFiles.append(i)
            } else {
                _ = newItem(i, kind: .other)
            }
        }
        if isCancelled() { return nil }

        // Pass 5: shooting date from clip XML, cheap (first 16 KB): Sony / XDCAM <CreationDate value="2026-11-24T10:22:31+08:00"/>,
        // P2 <CreationDate>2026-11-24T10:22:31+09:00</CreationDate>.
        var devices: [String] = []
        let wall = DateFormatter()
        wall.locale = Locale(identifier: "en_US_POSIX"); wall.timeZone = tz; wall.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        for it in items.indices where items[it].kind == .video {
            guard let x = items[it].files.dropFirst().first(where: { infos[$0].ext == "XML" && files[$0].size < 2_000_000 }) else { continue }
            if it % 256 == 0, isCancelled() { return nil }
            guard let head = readHead(root.appendingPathComponent(files[x].path), bytes: 16_384) else { continue }
            if let v = attribute(in: head, tag: "CreationDate", attr: "value") ?? element(in: head, tag: "CreationDate"),
               v.count >= 19, let d = wall.date(from: String(v.prefix(19))) {
                items[it].date = d
                items[it].dayKey = String(v.prefix(10))
                items[it].hasCameraDate = true
            }
            if let model = attribute(in: head, tag: "Device", attr: "modelName") ?? element(in: head, tag: "ModelName"), !model.isEmpty {
                let serial = attribute(in: head, tag: "Device", attr: "serialNo") ?? element(in: head, tag: "SerialNo.") ?? ""
                let label = serial.isEmpty ? model : "\(model) #\(serial)"
                if !devices.contains(label) { devices.append(label) }
            }
        }
        // Proxies take the shooting time of their clip (P2 PROXY/<id>.MP4, Sony SUB/C0001S03.MP4), so
        // "By shooting day" keeps them together.
        for it in items.indices where items[it].kind == .proxy {
            var main = proxyOf[it]
            if main == nil {
                let f = infos[items[it].files[0]]
                if let base = strip(f.stem, marker: "S") { main = byParentStem[parentDir(f.dir) + "\u{0}" + base] }
            }
            guard let main else { continue }
            items[it].date = items[main].date
            items[it].dayKey = items[main].dayKey
        }
        for it in items.indices { items[it].bytes = items[it].files.reduce(0) { $0 + files[$1].size } }

        // Folder table (for compact selections): parents before children.
        var dirIndex: [String: Int] = ["": 0]
        var dirs: [String] = [""]
        var dirParent: [Int] = [-1]
        func dirID(_ d: String) -> Int {
            if let x = dirIndex[d] { return x }
            let p = parentDir(d)
            let pid = dirID(p == "\u{1}" ? "" : p)
            dirs.append(d); dirParent.append(pid); dirIndex[d] = dirs.count - 1
            return dirs.count - 1
        }
        let fileDir = infos.map { dirID($0.dir) }
        var dirTotal = [Int](repeating: 0, count: dirs.count)
        for f in files.indices { var d = fileDir[f]; while d >= 0 { dirTotal[d] += 1; d = dirParent[d] } }

        // Orders (done here, off the main thread).
        let keys = items.map { naturalKey($0.primaryPath) }
        let byPath = items.indices.sorted { keys[$0].lexicographicallyPrecedes(keys[$1]) }
        var pathRank = [Int](repeating: 0, count: items.count)
        for (r, i) in byPath.enumerated() { pathRank[i] = r }
        let byDate = items.indices.sorted { a, b in
            items[a].date != items[b].date ? items[a].date < items[b].date : pathRank[a] < pathRank[b]
        }
        let paths = files.map(\.path)
        let fileOrder = files.indices.sorted { paths[$0] < paths[$1] }
        return CardScan(root: root, files: files, items: items, indexFiles: indexFiles.sorted { paths[$0] < paths[$1] },
                        fileOrder: fileOrder, itemsByPath: byPath, itemsByDate: byDate, junkCount: junkCount,
                        junkBytes: junkBytes, unreadable: unreadable, devices: devices,
                        elapsed: Date().timeIntervalSince(started),
                        dirs: dirs, dirParent: dirParent, dirIndex: dirIndex, fileDir: fileDir, dirTotal: dirTotal)
    }

    /// Sort key that orders "C2" before "C10" and ignores case: digit runs are zero-padded.
    static func naturalKey(_ s: String) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(s.utf8.count + 12)
        var digits: [UInt8] = []
        func flush() {
            guard !digits.isEmpty else { return }
            var start = 0
            while start < digits.count - 1, digits[start] == 48 { start += 1 }
            let n = digits.count - start
            if n < 12 { out.append(contentsOf: repeatElement(48, count: 12 - n)) }
            out.append(contentsOf: digits[start...])
            digits.removeAll(keepingCapacity: true)
        }
        for b in s.utf8 {
            if b >= 48 && b <= 57 { digits.append(b); continue }
            flush()
            out.append(b == 47 ? 1 : (b >= 97 && b <= 122 ? b - 32 : b))   // "/" sorts first: folder before its siblings
        }
        flush()
        return out
    }

    private static func readHead(_ url: URL, bytes: Int) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: bytes), !d.isEmpty else { return nil }
        return String(decoding: d, as: UTF8.self)
    }

    /// Text of the first <tag>text</tag> element (P2 clip XML style).
    static func element(in xml: String, tag: String) -> String? {
        guard let open = xml.range(of: "<" + tag + ">"),
              let close = xml.range(of: "</" + tag + ">", range: open.upperBound..<xml.endIndex) else { return nil }
        let v = xml[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }

    /// Value of attr in the first <tag ...> element (simple, attribute-order independent).
    static func attribute(in xml: String, tag: String, attr: String) -> String? {
        guard let open = xml.range(of: "<" + tag + " ") ?? xml.range(of: "<" + tag + "\t"),
              let close = xml.range(of: ">", range: open.upperBound..<xml.endIndex) else { return nil }
        let element = xml[open.upperBound..<close.lowerBound]
        guard let a = element.range(of: " " + attr + "=\"") ?? element.range(of: attr + "=\""),
              let end = element.range(of: "\"", range: a.upperBound..<element.endIndex) else { return nil }
        return String(element[a.upperBound..<end.lowerBound])
    }
}

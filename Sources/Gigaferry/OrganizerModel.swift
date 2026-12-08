import Foundation

// Organize (v1.5): the data model and every pure analysis behind the Organize page.
//
//   · One scan of a scope (a whole drive or a folder) yields OrgItems; paths are relative to the remote root,
//     exactly like Browse (so "Reveal in Browse" and Browse's caches line up).
//   · Everything here is nonisolated and side-effect free: the self-test checks it with synthetic items too.
//   · Nothing in this file talks to rclone; OrganizerStore.swift scans and acts.

/// One listed item. Sizes are -1 when the backend has none (Google Docs / Sheets / Slides).
struct OrgItem: Codable, Hashable {
    var path: String
    var size: Int64
    var isDir: Bool
    var modTime: Date?
    var md5: String?
    var mime: String?
    var id: String?

    enum CodingKeys: String, CodingKey { case path = "p", size = "s", isDir = "d", modTime = "t", md5 = "h", mime = "m", id = "i" }

    var name: String { path.lastIndex(of: "/").map { String(path[path.index(after: $0)...]) } ?? path }
    var parent: String { path.lastIndex(of: "/").map { String(path[..<$0]) } ?? "" }
    var ext: String { (name as NSString).pathExtension.lowercased() }
    /// Google-native documents have no bytes to download and no checksum
    var isGoogleDoc: Bool { (mime ?? "").hasPrefix("application/vnd.google-apps.") }
    var kind: OrgKind { OrgKind.of(name: name, mime: mime) }
    var asRemoteEntry: RemoteEntry {
        RemoteEntry(name: name, path: path, size: max(size, 0), isDir: isDir, modTime: modTime, fileID: id, mimeType: mime)
    }
}

/// What a file is, for the storage breakdown and the "photos & videos" filters
enum OrgKind: Int, CaseIterable {
    case video, photo, audio, document, archive, other

    var title: String {
        switch self {
        case .video: return L("视频", "Video")
        case .photo: return L("照片", "Photos")
        case .audio: return L("音频", "Audio")
        case .document: return L("文档", "Documents")
        case .archive: return L("压缩包", "Archives")
        case .other: return L("其他", "Other")
        }
    }
    var symbol: String {
        switch self {
        case .video: return "film"
        case .photo: return "photo"
        case .audio: return "waveform"
        case .document: return "doc.text"
        case .archive: return "archivebox"
        case .other: return "questionmark.square.dashed"
        }
    }

    static let videoExts: Set<String> = ["mp4", "mov", "m4v", "mxf", "avi", "mts", "m2ts", "mkv", "insv", "lrv", "braw", "r3d",
                                         "crm", "webm", "wmv", "mpg", "mpeg", "3gp", "vob", "dv", "ari", "hevc"]
    static let photoExts: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "gif", "webp", "cr3", "cr2", "crw",
                                         "arw", "srf", "sr2", "nef", "nrw", "raf", "dng", "orf", "rw2", "pef", "srw", "x3f",
                                         "3fr", "iiq", "psd", "psb", "bmp", "insp", "avif", "jxl", "exr"]
    static let audioExts: Set<String> = ["wav", "mp3", "aac", "m4a", "flac", "aif", "aiff", "ogg", "opus", "wma", "caf", "bwf"]
    static let documentExts: Set<String> = ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "key", "pages", "numbers", "txt",
                                            "rtf", "md", "csv", "odt", "ods", "odp", "fdx", "epub"]
    static let archiveExts: Set<String> = ["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "dmg", "iso", "sparseimage", "zst"]

    static func of(name: String, mime: String?) -> OrgKind {
        let ext = (name as NSString).pathExtension.lowercased()
        if videoExts.contains(ext) { return .video }
        if photoExts.contains(ext) { return .photo }
        if audioExts.contains(ext) { return .audio }
        if documentExts.contains(ext) { return .document }
        if archiveExts.contains(ext) { return .archive }
        let m = mime ?? ""
        if m.hasPrefix("video/") { return .video }
        if m.hasPrefix("image/") { return .photo }
        if m.hasPrefix("audio/") { return .audio }
        if m.hasPrefix("application/vnd.google-apps.") || m.hasPrefix("text/") { return .document }
        return .other
    }
}

/// Results of scanning one scope
struct OrgScan: Codable {
    var remote: String
    var scope: String            // "" = the whole drive
    var scannedAt: Date
    var items: [OrgItem]
    var truncated: Bool = false
    var isDrive: Bool = true
    /// Something changed in this scope after the scan that the scan doesn't know about (Browse, a finished
    /// transfer, a check before trashing): its lists can't be acted on until a rescan. Optional: older caches decode.
    var stale: Bool? = nil
    var isStale: Bool { stale == true }

    var files: [OrgItem] { items.filter { !$0.isDir } }

    /// The part of this scan under `sub` (a folder inside this scope): Organize can open a subfolder of a
    /// scanned scope without scanning again.
    func subset(_ sub: String) -> OrgScan? {
        guard OrgPath.isAncestorOrSelf(scope, of: sub) else { return nil }
        if sub == scope { return self }
        let prefix = sub + "/"
        var s = self
        s.scope = sub
        s.items = items.filter { $0.path.hasPrefix(prefix) }
        return s
    }
}

enum OrgPath {
    static func join(_ dir: String, _ name: String) -> String { dir.isEmpty ? name : dir + "/" + name }
    static func isAncestorOrSelf(_ a: String, of b: String) -> Bool { a.isEmpty || a == b || b.hasPrefix(a + "/") }
    /// The folder of trashed items on clouds without their own trash (local / alias remotes; used in tests)
    static let localTrash = "_Gigaferry-trash"
    /// The trash folder under the app's name before the rename: still never part of a scan.
    static let earlierLocalTrash = "_CloudFerry-trash"
    static func isInLocalTrash(_ p: String) -> Bool {
        [localTrash, earlierLocalTrash].contains { p == $0 || p.hasPrefix($0 + "/") }
    }
    static func depth(_ p: String) -> Int { p.isEmpty ? 0 : p.split(separator: "/").count }
}

// MARK: - Duplicates

enum KeepRule: Int, CaseIterable {
    case oldest, newest, shortestPath
    var title: String {
        switch self {
        case .oldest: return L("保留最早的一份", "Keep the oldest")
        case .newest: return L("保留最新的一份", "Keep the newest")
        case .shortestPath: return L("保留路径最短的一份", "Keep the shortest path")
        }
    }
}

struct DupGroup {
    var files: [OrgItem]
    /// Same name + size but no checksum to compare (some files / backends have none): only "probably" the same
    var probable: Bool
    var keep: Int = 0
    var included = true
    var size: Int64 { files.first?.size ?? 0 }
    var reclaim: Int64 { size * Int64(max(0, files.count - 1)) }
    var toTrash: [OrgItem] { files.enumerated().filter { $0.offset != keep }.map(\.element) }
}

enum OrgAnalysis {
    // MARK: Duplicates

    /// Groups of identical files: same MD5 + size, or (no checksum) same name + size marked "probably".
    /// Empty files, Google Docs and junk files are left out. Sorted by the space you'd get back.
    static func duplicates(_ items: [OrgItem], rule: KeepRule = .oldest) -> [DupGroup] {
        var byHash: [String: [OrgItem]] = [:]
        var byName: [String: [OrgItem]] = [:]
        for it in items where !it.isDir && it.size > 0 && !it.isGoogleDoc && !JunkFiles.isJunkPath(it.path) {
            if let h = it.md5, !h.isEmpty {
                byHash["\(h.lowercased()):\(it.size)", default: []].append(it)
            } else {
                byName["\(it.name.lowercased()):\(it.size)", default: []].append(it)
            }
        }
        var groups: [DupGroup] = []
        for (_, list) in byHash where list.count > 1 { groups.append(DupGroup(files: sortedCopies(list), probable: false)) }
        for (_, list) in byName where list.count > 1 { groups.append(DupGroup(files: sortedCopies(list), probable: true)) }
        for i in groups.indices { groups[i].keep = keepIndex(groups[i].files, rule) }
        return groups.sorted {
            if $0.reclaim != $1.reclaim { return $0.reclaim > $1.reclaim }
            return ($0.files.first?.path ?? "") < ($1.files.first?.path ?? "")
        }
    }

    private static func sortedCopies(_ list: [OrgItem]) -> [OrgItem] { list.sorted { $0.path < $1.path } }

    static func keepIndex(_ files: [OrgItem], _ rule: KeepRule) -> Int {
        guard !files.isEmpty else { return 0 }
        func t(_ i: OrgItem) -> Date { i.modTime ?? .distantFuture }
        let idx = Array(files.indices)
        switch rule {
        case .oldest:
            return idx.min { (t(files[$0]), files[$0].path.count, files[$0].path) < (t(files[$1]), files[$1].path.count, files[$1].path) } ?? 0
        case .newest:
            return idx.min { a, b in
                let ta = files[a].modTime ?? .distantPast, tb = files[b].modTime ?? .distantPast
                if ta != tb { return ta > tb }
                return (files[a].path.count, files[a].path) < (files[b].path.count, files[b].path)
            } ?? 0
        case .shortestPath:
            return idx.min { (files[$0].path.count, t(files[$0]), files[$0].path) < (files[$1].path.count, t(files[$1]), files[$1].path) } ?? 0
        }
    }

    // MARK: Large files

    static func largest(_ items: [OrgItem], limit: Int = 100) -> [OrgItem] {
        Array(items.filter { !$0.isDir && $0.size > 0 }.sorted { $0.size != $1.size ? $0.size > $1.size : $0.path < $1.path }.prefix(limit))
    }

    // MARK: Junk

    /// Junk to clear: whole system folders (.Spotlight-V100, .fseventsd, .Trashes…, the topmost one only) and
    /// junk files (.DS_Store, ._*, Thumbs.db, desktop.ini…) that aren't inside such a folder.
    static func junk(_ items: [OrgItem]) -> [OrgItem] {
        let junkDirs = items.filter { $0.isDir && JunkFiles.dirNames.contains($0.name) }.map(\.path)
        // topmost junk folders only (a .Trashes inside a .Spotlight-V100 goes with it)
        let tops = Set(junkDirs.filter { d in !junkDirs.contains { $0 != d && d.hasPrefix($0 + "/") } })
        func underTop(_ p: String) -> Bool { tops.contains { p.hasPrefix($0 + "/") } }
        var out = items.filter { tops.contains($0.path) && $0.isDir }
        out += items.filter { !$0.isDir && !underTop($0.path) && JunkFiles.isJunkName($0.name) }
        return out.sorted { $0.path < $1.path }
    }

    /// Size of a junk entry (a junk folder counts everything inside it)
    static func junkBytes(_ junk: [OrgItem], all: [OrgItem]) -> Int64 {
        let dirs = junk.filter(\.isDir).map(\.path)
        var total = junk.filter { !$0.isDir }.reduce(Int64(0)) { $0 + max(0, $1.size) }
        if !dirs.isEmpty {
            for it in all where !it.isDir && dirs.contains(where: { it.path.hasPrefix($0 + "/") }) { total += max(0, it.size) }
        }
        return total
    }

    // MARK: Empty folders

    /// Folders with no file anywhere below them (only empty subfolders, or nothing), deepest first.
    /// The scope folder itself is never listed.
    static func emptyFolders(_ items: [OrgItem], scope: String) -> [OrgItem] {
        var nonEmpty = Set<String>()
        for it in items where !it.isDir {
            var p = it.parent
            while !p.isEmpty, !nonEmpty.contains(p) {
                nonEmpty.insert(p)
                guard let s = p.lastIndex(of: "/") else { break }
                p = String(p[..<s])
            }
        }
        return items.filter { $0.isDir && $0.path != scope && !nonEmpty.contains($0.path) }
            .sorted { OrgPath.depth($0.path) != OrgPath.depth($1.path) ? OrgPath.depth($0.path) > OrgPath.depth($1.path) : $0.path < $1.path }
    }

    /// The empty folders that aren't inside another empty folder (what the user sees as "N folders")
    static func topmostEmpty(_ empty: [OrgItem]) -> [OrgItem] {
        let set = Set(empty.map(\.path))
        return empty.filter { e in
            var p = e.parent
            while !p.isEmpty { if set.contains(p) { return false }; p = (p as NSString).deletingLastPathComponent }
            return true
        }
    }

    // MARK: Overview

    struct KindTotal { let kind: OrgKind; var bytes: Int64; var count: Int }

    static func kinds(_ items: [OrgItem]) -> [KindTotal] {
        var t = OrgKind.allCases.map { KindTotal(kind: $0, bytes: 0, count: 0) }
        for it in items where !it.isDir {
            let k = it.kind.rawValue
            t[k].bytes += max(0, it.size); t[k].count += 1
        }
        return t
    }

    struct FolderTotal { let path: String; var bytes: Int64; var files: Int }

    /// The scope's direct subfolders by total size (everything inside counted), biggest first
    static func topFolders(_ items: [OrgItem], scope: String, limit: Int = 10) -> [FolderTotal] {
        let base = scope.isEmpty ? "" : scope + "/"
        var totals: [String: FolderTotal] = [:]
        for it in items {
            guard it.path.hasPrefix(base) else { continue }
            let rest = it.path.dropFirst(base.count)
            guard let slash = rest.firstIndex(of: "/") else {
                if it.isDir, totals[it.path] == nil { totals[it.path] = FolderTotal(path: it.path, bytes: 0, files: 0) }
                continue
            }
            let top = base + rest[..<slash]
            if !it.isDir {
                totals[top, default: FolderTotal(path: top, bytes: 0, files: 0)].bytes += max(0, it.size)
                totals[top, default: FolderTotal(path: top, bytes: 0, files: 0)].files += 1
            }
        }
        return Array(totals.values.sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.path < $1.path }.prefix(limit))
    }

    // MARK: Sort by date

    enum DateFolderFormat: Int, CaseIterable {
        case dots, dashes, yearMonth
        var pattern: String {
            switch self { case .dots: return "yyyy.MM.dd"; case .dashes: return "yyyy-MM-dd"; case .yearMonth: return "yyyy/MM" }
        }
        var example: String {
            switch self { case .dots: return "2026.12.05"; case .dashes: return "2026-12-05"; case .yearMonth: return "2026/12" }
        }
        func folder(for d: Date) -> String {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = .current
            f.dateFormat = pattern
            return f.string(from: d)
        }
    }

    enum DateSource { case captured, modified }

    struct DateMove {
        let item: OrgItem
        let date: Date
        let source: DateSource
        let folder: String           // date folder, relative to the sorted folder ("2026.12.05" or "2026/12")
        var dest: String             // full destination path
        var conflict: String? = nil
        var sidecarOf: String? = nil // name of the photo / video this file travels with
    }

    static let sidecarExts: Set<String> = ["xmp", "xml", "thm", "lrv", "srt", "aae", "lrf", "sidecar"]

    /// Moves of the loose photos / videos directly in `folder` into date subfolders.
    /// `existing`: every path already under the folder (to spot name clashes); `captured`: capture dates by file
    /// ID or path (Drive's photo metadata). Sidecars (XMP, XML, THM, LRV, SRT…) whose name starts with a moved
    /// file's base name go along. Nothing is ever overwritten: a clash is listed as a conflict and skipped.
    static func datePlan(_ children: [OrgItem], folder: String, format: DateFolderFormat, allFiles: Bool,
                         existing: Set<String>, captured: [String: Date] = [:]) -> [DateMove] {
        let files = children.filter { !$0.isDir && $0.parent == folder && !JunkFiles.isJunkName($0.name) && !$0.isGoogleDoc }
        func isMedia(_ i: OrgItem) -> Bool { let k = i.kind; return k == .photo || k == .video }
        var moves: [DateMove] = []
        var taken = existing.map { $0.lowercased() }.reduce(into: Set<String>()) { $0.insert($1) }
        var mediaBase: [(base: String, dest: String, folder: String, date: Date, source: DateSource, name: String)] = []
        let primary = files.filter { allFiles ? !sidecarExts.contains($0.ext) || !hasMediaPartner($0, files) : isMedia($0) }
        for f in primary.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
            let cap = f.id.flatMap { captured[$0] } ?? captured[f.path]
            guard let date = cap ?? f.modTime else { continue }
            let df = format.folder(for: date)
            let dest = OrgPath.join(OrgPath.join(folder, df), f.name)
            var m = DateMove(item: f, date: date, source: cap != nil ? .captured : .modified, folder: df, dest: dest)
            if taken.contains(dest.lowercased()) {
                m.conflict = L("「\(df)」里已经有同名文件", "A file with this name is already in “\(df)”")
            } else {
                taken.insert(dest.lowercased())
                if isMedia(f) { mediaBase.append(((f.name as NSString).deletingPathExtension.lowercased(), dest, df, date, m.source, f.name)) }
            }
            moves.append(m)
        }
        // Sidecars follow their photo / video (only the ones whose primary actually moves)
        let primaryPaths = Set(primary.map(\.path))
        for s in files where sidecarExts.contains(s.ext) && !primaryPaths.contains(s.path) {
            let base = (s.name as NSString).deletingPathExtension.lowercased()
            // C0001.MP4 ↔ C0001M01.XML / C0001.XML; IMG_1.CR3 ↔ IMG_1.xmp / IMG_1.CR3.xmp
            guard let partner = mediaBase.filter({ sidecarMatches(base, $0.base, $0.name) })
                .max(by: { $0.base.count < $1.base.count }) else { continue }
            let dest = OrgPath.join(OrgPath.join(folder, partner.folder), s.name)
            var m = DateMove(item: s, date: partner.date, source: partner.source, folder: partner.folder, dest: dest, sidecarOf: partner.name)
            if taken.contains(dest.lowercased()) {
                m.conflict = L("「\(partner.folder)」里已经有同名文件", "A file with this name is already in “\(partner.folder)”")
            } else { taken.insert(dest.lowercased()) }
            moves.append(m)
        }
        // sidecars next to their photo / video
        return moves.sorted { $0.item.name.localizedStandardCompare($1.item.name) == .orderedAscending }
    }

    private static func hasMediaPartner(_ s: OrgItem, _ files: [OrgItem]) -> Bool {
        let base = (s.name as NSString).deletingPathExtension.lowercased()
        return files.contains { f in
            let k = f.kind
            guard k == .photo || k == .video else { return false }
            return sidecarMatches(base, (f.name as NSString).deletingPathExtension.lowercased(), f.name)
        }
    }

    /// Sidecar base name ↔ media file: "c0001" / "c0001m01" (Sony XML) / "img_1.cr3" (IMG_1.CR3.xmp) belong to
    /// C0001.MP4 / IMG_1.CR3; "img_10" does not belong to IMG_1 (a digit can't continue the name).
    static func sidecarMatches(_ base: String, _ mediaBase: String, _ mediaName: String) -> Bool {
        if base == mediaBase || base == mediaName.lowercased() { return true }
        guard base.hasPrefix(mediaBase), let next = base.dropFirst(mediaBase.count).first else { return false }
        return !next.isNumber
    }

    /// Drive's photo capture time ("2026:12:05 14:03:22", EXIF style, local time)
    static func parseExifTime(_ s: String?) -> Date? {
        guard let s, s.count >= 19 else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f.date(from: String(s.prefix(19)))
    }
}

// MARK: - Batch rename

struct RenameOptions: Equatable {
    enum Numbering: Int, CaseIterable { case none, after, before, replace }
    enum DatePosition: Int, CaseIterable { case none, before, after }

    var find = ""
    var replace = ""
    var ignoreCase = true
    var prefix = ""
    var suffix = ""
    var numbering: Numbering = .none
    var start = 1
    var padding = 3
    var separator = "_"
    var baseName = ""             // used when numbering == .replace ("Trip" → Trip_001)
    var datePosition: DatePosition = .none
    var dateFormat: OrgAnalysis.DateFolderFormat = .dots
    var compactDate = false       // 20261205
}

enum RenamePlanner {
    struct Row {
        let entry: RemoteEntry
        var include: Bool
        var newName: String
        var conflict: String?
        var changed: Bool { newName != entry.name }
    }

    /// New names for `entries` (in this order; numbering counts only included items). The extension never changes.
    /// Conflicts: empty / invalid names, two items getting the same name, or a name another item in the folder
    /// already has (and keeps). Compared without case, as on a Mac.
    static func plan(_ entries: [RemoteEntry], include: [Bool], siblings: [String], options o: RenameOptions) -> [Row] {
        var rows: [Row] = []
        var n = o.start
        for (i, e) in entries.enumerated() {
            let inc = i < include.count ? include[i] : true
            guard inc else { rows.append(Row(entry: e, include: false, newName: e.name)); continue }
            rows.append(Row(entry: e, include: true, newName: newName(e, o, number: n)))
            n += 1
        }
        // Conflicts
        let renamedOld = Set(rows.filter { $0.include && $0.changed }.map { $0.entry.name.lowercased() })
        let staying = Set(siblings.map { $0.lowercased() }).subtracting(renamedOld)
            .union(rows.filter { !$0.include || !$0.changed }.map { $0.entry.name.lowercased() })
        var counts: [String: Int] = [:]
        for r in rows where r.include && r.changed { counts[r.newName.lowercased(), default: 0] += 1 }
        for i in rows.indices where rows[i].include && rows[i].changed {
            let nm = rows[i].newName
            let base = (nm as NSString).deletingPathExtension
            if nm.trimmingCharacters(in: .whitespaces).isEmpty || base.trimmingCharacters(in: .whitespaces).isEmpty {
                rows[i].conflict = L("名字是空的", "Empty name")
            } else if nm.contains("/") || nm.contains(":") {
                rows[i].conflict = L("名字里不能有 / 或 :", "Names can't contain / or :")
            } else if nm.count > 250 {
                rows[i].conflict = L("名字太长", "Name too long")
            } else if counts[nm.lowercased(), default: 0] > 1 {
                rows[i].conflict = L("和另一个新名字重复", "Same as another new name")
            } else if staying.contains(nm.lowercased()) {
                rows[i].conflict = L("文件夹里已经有这个名字", "Name already used in this folder")
            }
        }
        return rows
    }

    static func newName(_ e: RemoteEntry, _ o: RenameOptions, number: Int) -> String {
        let ext = e.isDir ? "" : (e.name as NSString).pathExtension
        var base = e.isDir || ext.isEmpty ? e.name : (e.name as NSString).deletingPathExtension
        if !o.find.isEmpty {
            base = base.replacingOccurrences(of: o.find, with: o.replace, options: o.ignoreCase ? [.caseInsensitive] : [])
        }
        let num = String(format: "%0\(max(1, min(o.padding, 8)))d", number)
        switch o.numbering {
        case .none: break
        case .after: base = base + o.separator + num
        case .before: base = num + o.separator + base
        case .replace: base = o.baseName.isEmpty ? num : o.baseName + o.separator + num
        }
        if o.datePosition != .none, let d = e.modTime {
            let ds = o.compactDate ? OrgAnalysis.DateFolderFormat.dashes.folder(for: d).replacingOccurrences(of: "-", with: "")
                                   : o.dateFormat.folder(for: d).replacingOccurrences(of: "/", with: "-")
            base = o.datePosition == .before ? ds + " " + base : base + " " + ds
        }
        base = o.prefix + base + o.suffix
        return ext.isEmpty ? base : base + "." + ext
    }

    /// Renames in an order that never collides: items whose new name is another item's current name go through a
    /// temporary name first. Each step renames `entry` (as it is named at that moment) to `to`.
    static func steps(_ rows: [Row]) -> [(entry: RemoteEntry, to: String)] {
        let go = rows.filter { $0.include && $0.changed && $0.conflict == nil }
        let current = Set(go.map { $0.entry.name.lowercased() })
        var first: [(RemoteEntry, String)] = [], second: [(RemoteEntry, String)] = []
        for (i, r) in go.enumerated() {
            if current.contains(r.newName.lowercased()) {
                let tmp = ".cf-rename-\(i)-" + r.entry.name
                first.append((r.entry, tmp))
                let parent = (r.entry.path as NSString).deletingLastPathComponent
                second.append((RemoteEntry(name: tmp, path: OrgPath.join(parent, tmp), size: r.entry.size, isDir: r.entry.isDir,
                                           modTime: r.entry.modTime, fileID: r.entry.fileID), r.newName))
            } else {
                first.append((r.entry, r.newName))
            }
        }
        return first + second
    }
}

import AppKit

// Browse → right-click → "Move to…": pick any folder of the same cloud in a tree (no matter how deep the current
// folder is), then a server-side move. Shared by drag-and-drop moves: same-named items already in the destination ask
// first (Keep Both / Replace / Skip), and a move inside one cloud can be undone with ⌘Z.

/// What to do with items whose names are already taken in the destination
enum MoveConflictChoice { case keepBoth, replace, skip }

@MainActor
enum MovePlan {
    /// Moved items whose name is already taken in the destination (an item that is already there itself doesn't count)
    static func collisions(_ items: [RemoteEntry], fromSpec: String, toSpec: String, toDir: String, existing: [RemoteEntry]) -> [RemoteEntry] {
        let taken = Set(existing.map(\.name))
        return items.filter { e in
            taken.contains(e.name) && !(fromSpec == toSpec && QueueEngine.join(toDir, e.name) == e.path)
        }
    }

    /// "clip.mp4" → "clip 2.mp4", "clip 3.mp4"…; folders "Takes" → "Takes 2". The first name not in `taken`.
    static func uniqueName(_ name: String, isDir: Bool, taken: Set<String>) -> String {
        let ns = name as NSString
        let ext = isDir || name.hasPrefix(".") && !name.dropFirst().contains(".") ? "" : ns.pathExtension
        var stem = ext.isEmpty ? name : ns.deletingPathExtension
        var n = 2
        // "clip 2" moved again becomes "clip 3", not "clip 2 2"
        if let r = stem.range(of: #" (\d+)$"#, options: .regularExpression), let k = Int(stem[r].dropFirst()), k < 10_000 {
            stem = String(stem[..<r.lowerBound]); n = k + 1
        }
        while true {
            let candidate = "\(stem) \(n)" + (ext.isEmpty ? "" : ".\(ext)")
            if !taken.contains(candidate) { return candidate }
            n += 1
        }
    }

    /// New names for Keep Both: every clashing item gets a free name (also free of the other new names)
    static func keepBothNames(_ clash: [RemoteEntry], moving: [RemoteEntry], existing: [RemoteEntry]) -> [String: String] {
        var taken = Set(existing.map(\.name)).union(moving.map(\.name))
        var out: [String: String] = [:]
        for e in clash {
            let n = uniqueName(e.name, isDir: e.isDir, taken: taken)
            taken.insert(n); out[e.path] = n
        }
        return out
    }

    /// Why these items can't go to `dest` (nil: they can). Same cloud only; a different cloud is a copy, not a move.
    static func refusal(moving items: [RemoteEntry], dest: String, sharedWithMeRoot: Bool) -> String? {
        if sharedWithMeRoot && dest.isEmpty { return L("「与我共享」本身不是文件夹", "“Shared with me” itself isn't a folder") }
        if items.contains(where: { $0.isDir && FolderWalkMath.isAncestorOrSelf($0.path, of: dest) }) {
            return L("不能把文件夹移到它自己里面", "A folder can't go inside itself")
        }
        if !items.isEmpty && items.allSatisfy({ FolderWalkMath.parent($0.path) == dest }) {
            return items.count == 1 ? L("已经在这个文件夹里", "It's already in this folder") : L("已经在这个文件夹里", "They're already in this folder")
        }
        return nil
    }
}

/// An undo manager whose Edit-menu titles follow CloudFerry's own language setting ("撤销移动" / "Undo Move"),
/// not the system's
final class CFUndoManager: UndoManager {
    private static func title(_ verb: String, _ name: String) -> String {
        guard !name.isEmpty else { return verb }
        return verb + ([.zh, .zhHant, .ja].contains(Loc.current) ? "" : " ") + name   // 撤销移动 / Undo Move
    }
    override func undoMenuTitle(forUndoActionName name: String) -> String {
        MainActor.assumeIsolated { name == L("移动", "Move") ? L("撤销移动", "Undo Move") : Self.title(L("撤销", "Undo"), name) }
    }
    override func redoMenuTitle(forUndoActionName name: String) -> String {
        MainActor.assumeIsolated { name == L("移动", "Move") ? L("重做移动", "Redo Move") : Self.title(L("重做", "Redo"), name) }
    }
}

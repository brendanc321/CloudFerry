import AppKit

// Self-test for drag-and-drop uploads from Finder into Browse: CLOUDFERRY_SELFTEST_DROP=<remote>, test data dir +
// temporary RCLONE_CONFIG only. Drops a temp file into the grid, waits for the upload to finish, drops again
// (the bug: the second drag was refused until relaunch); then the same in the list view.
// Prints DROP_OK / DROP_FAIL and exits.

/// A stand-in for a real Finder drag: same pasteboard contents, a point over the destination view.
final class FakeDragInfo: NSObject, NSDraggingInfo {
    let window: NSWindow?
    let point: NSPoint
    let pb: NSPasteboard
    let seq: Int
    init(window: NSWindow?, point: NSPoint, urls: [URL], seq: Int) {
        self.window = window; self.point = point; self.seq = seq
        pb = NSPasteboard(name: NSPasteboard.Name("com.cloudferry.test.drag.\(seq).\(UUID().uuidString)"))
        pb.clearContents()
        pb.writeObjects(urls.map { $0 as NSURL })
    }
    var draggingDestinationWindow: NSWindow? { window }
    var draggingSourceOperationMask: NSDragOperation { [.copy, .generic, .link] }
    var draggingLocation: NSPoint { point }
    var draggedImageLocation: NSPoint { point }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { pb }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { seq }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination: Bool = false
    var numberOfValidItemsForDrop: Int = 1
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}

extension BrowseVC {
    /// Deepest visible view under `p` (window coordinates) that accepts file drags, topmost subview first.
    /// Approximates which view AppKit would make the drag destination.
    static func fileDropTarget(in root: NSView, at p: NSPoint) -> NSView? {
        func visit(_ v: NSView) -> NSView? {
            if v.isHiddenOrHasHiddenAncestor || v.alphaValue < 0.01 { return nil }
            let local = v.convert(p, from: nil)
            guard v.bounds.contains(local) else { return nil }
            for s in v.subviews.reversed() { if let hit = visit(s) { return hit } }
            return v.registeredDraggedTypes.contains(.fileURL) ? v : nil
        }
        return visit(root)
    }

    func runDropSelfTest(remote: String) async {
        var log: [String] = [], fails: [String] = []
        func check(_ ok: Bool, _ what: String) { if !ok { fails.append(what) } }
        func wait(_ secs: Double, _ cond: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(secs)
            while Date() < end {
                if cond() { return true }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            return cond()
        }
        func finish() -> Never {
            let ok = fails.isEmpty
            FileHandle.standardError.write(Data(((ok ? "DROP_OK " : "DROP_FAIL ") + log.joined(separator: " ")
                + (ok ? "" : " failures=[" + fails.joined(separator: "; ") + "]") + "\n").utf8))
            engine.shutdown()
            exit(ok ? 0 : 1)
        }
        guard await wait(30, { self.engine.ready && self.engine.remote(named: remote) != nil }) else { fails.append("engine not ready"); finish() }
        reveal(remote: remote, path: "")
        guard await wait(30, { self.testLoaded && self.testLocation?.spec == remote }) else { fails.append("listing"); finish() }

        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cf-drop-\(ProcessInfo.processInfo.processIdentifier)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var seq = 9000
        var keep: [FakeDragInfo] = []   // AppKit keeps unretained references to the dragging info for a while
        let modes: [(String, Bool)] = ProcessInfo.processInfo.environment["CLOUDFERRY_DROP_MODES"] == "list" ? [("list", false)] : [("grid", true), ("list", false)]
        func step(_ m: String) { FileHandle.standardError.write(Data("DROP_TRACE \(m)\n".utf8)) }
        for (mode, grid) in modes {
            testSetGrid(grid)
            try? await Task.sleep(nanoseconds: 400_000_000)
            for round in 1...3 {
                seq += 1
                let f = dir.appendingPathComponent("\(mode)-\(round).txt")
                try? Data("drop \(mode) \(round)\n".utf8).write(to: f)
                guard let win = view.window, let content = win.contentView?.superview ?? win.contentView else { fails.append("no window"); finish() }
                let dest: NSView = testDropView
                let p = dest.convert(NSPoint(x: dest.bounds.midX, y: dest.bounds.maxY - 20), to: nil)
                let target = Self.fileDropTarget(in: content, at: p)
                let info = FakeDragInfo(window: win, point: p, urls: [f], seq: seq)
                keep.append(info)
                let before = engine.jobs.count
                step("\(mode)\(round) enter")
                let entered = target?.draggingEntered(info) ?? []
                step("updated")
                let updated = target?.draggingUpdated(info) ?? []
                step("prepare")
                let prepared = target?.prepareForDragOperation(info) ?? false
                step("perform")
                let performed = target?.performDragOperation(info) ?? false
                step("conclude")
                target?.concludeDragOperation(info)
                step("ended")
                target?.draggingEnded(info)
                step("waiting")
                let added = await wait(5) { self.engine.jobs.count > before }
                let name = target.map { String(describing: type(of: $0)) } ?? "nil"
                FileHandle.standardError.write(Data("DROP_STEP \(mode)\(round) target=\(target.map { String(describing: type(of: $0)) } ?? "nil") entered=\(entered.rawValue) performed=\(performed) added=\(added)\n".utf8))
                log.append("\(mode)\(round)=\(name):\(entered.rawValue)/\(updated.rawValue)/\(prepared ? 1 : 0)/\(performed ? 1 : 0)/\(added ? "queued" : "-")")
                check(target === dest, "\(mode) round \(round): drop target is \(name), not the \(mode)")
                check(entered.contains(.copy) && updated.contains(.copy), "\(mode) round \(round): drag refused (\(entered.rawValue)/\(updated.rawValue))")
                check(performed && added, "\(mode) round \(round): drop not queued")
                // Let the upload finish and the page refresh, as after a real drop
                let done = await wait(30) { self.engine.jobs.last.map { $0.status == .completed || $0.status == .failed } ?? false }
                check(done, "\(mode) round \(round): upload did not finish")
                // ...and the queue-finished summary (the run ends a few seconds after the queue goes quiet)
                _ = await wait(15) { self.engine.lastRun != nil && !self.engine.runInProgress }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                withExtendedLifetime(info) {}
                let banner = testBanner
                if round == 1 { log.append("banner='\(banner.prefix(40))'") }
            }
        }
        // A file deep inside an external SSD (not a camera card), dropped into a Browse folder, lands right in that
        // folder. 1.6.0 put it under "<drive>_<date>/Project/work/renders/final/" inside the folder.
        if let ssd = FakeCards.driveRoots.first, let win = view.window, let content = win.contentView?.superview ?? win.contentView {
            let deep = ssd.appendingPathComponent("Project/work/renders/final", isDirectory: true)
            try? FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
            let f = deep.appendingPathComponent("clip-final.mp4")
            try? Data("ssd clip\n".utf8).write(to: f)
            check(SourceVolume.of(f)?.isExternal == true, "fake SSD not seen as an external drive")
            let dest: NSView = testDropView
            let p = dest.convert(NSPoint(x: dest.bounds.midX, y: dest.bounds.maxY - 20), to: nil)
            let target = Self.fileDropTarget(in: content, at: p)
            seq += 1
            let info = FakeDragInfo(window: win, point: p, urls: [f], seq: seq)
            keep.append(info)
            let before = engine.jobs.count
            _ = target?.draggingEntered(info); _ = target?.draggingUpdated(info)
            _ = target?.prepareForDragOperation(info)
            let performed = target?.performDragOperation(info) ?? false
            target?.concludeDragOperation(info); target?.draggingEnded(info)
            let added = await wait(5) { self.engine.jobs.count > before }
            let want = remote + ":" + (testLocation?.path ?? "")
            let got = engine.jobs.last?.destFs ?? "-"
            log.append("ssd=\(got)")
            check(performed && added, "SSD drop not queued")
            check(got == want, "SSD drop went to \(got), not \(want)")
            check(await wait(30) { self.engine.jobs.last.map { $0.status == .completed || $0.status == .failed } ?? false },
                  "SSD upload did not finish")
            // Quick backup into the default folder (Transfers page / Dock) keeps the "<drive>_<date>" layout
            engine.addUploadJobs(sources: [f], destRemote: remote, destPath: "CloudFerry-Backup")
            let quick = engine.jobs.last?.destFs ?? "-"
            log.append("quick=\(quick)")
            check(quick.hasPrefix(remote + ":CloudFerry-Backup/" + ssd.lastPathComponent + "_") && quick.hasSuffix("/Project/work/renders/final"),
                  "quick backup layout changed: \(quick)")
            _ = await wait(30) { self.engine.jobs.last.map { $0.status == .completed || $0.status == .failed } ?? false }
        }
        try? FileManager.default.removeItem(at: dir)
        withExtendedLifetime(keep) {}
        finish()
    }
}

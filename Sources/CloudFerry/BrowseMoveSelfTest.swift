import AppKit

// Self-test for Browse → Move to…: CLOUDFERRY_SELFTEST_MOVETO=<remote> + CLOUDFERRY_SELFTEST_MOVETO_DIR=<the local
// folder that remote points at>; test data dir + temporary RCLONE_CONFIG only. Builds a deep folder whose files clash
// with a file and a folder in the destination, then checks: the menu item, the picker (opens at the current folder,
// refuses "here" and "inside itself", Move Here), Keep Both, ⌘Z undo and redo, Replace, Skip, recent destinations.
// Optional CLOUDFERRY_SNAPSHOT_MOVETO=<dir>: PNGs of the picker. Prints MOVETO_OK / MOVETO_FAIL and exits.

extension BrowseVC {
    func runMoveToSelfTest(remote: String, local: String, shots: String?) async {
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
            FileHandle.standardError.write(Data(((ok ? "MOVETO_OK " : "MOVETO_FAIL ") + log.joined(separator: " ")
                + (ok ? "" : " failures=[" + fails.joined(separator: "; ") + "]") + "\n").utf8))
            engine.shutdown()
            exit(ok ? 0 : 1)
        }
        let fm = FileManager.default
        let base = URL(fileURLWithPath: local)
        guard !local.isEmpty, fm.fileExists(atPath: local) else { fails.append("no local dir"); finish() }
        let finals = "Shoots/Finals", deep = finals + "/SSD_2026-12-06/Project/work/renders/final"
        func write(_ rel: String, _ text: String) {
            let u = base.appendingPathComponent(rel)
            try? fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: u)
        }
        func read(_ rel: String) -> String? { try? String(contentsOf: base.appendingPathComponent(rel), encoding: .utf8) }
        func exists(_ rel: String) -> Bool { fm.fileExists(atPath: base.appendingPathComponent(rel).path) }
        write(finals + "/x.mp4", "old x")
        write(finals + "/Takes/b.txt", "b")
        write(deep + "/x.mp4", "new x")
        write(deep + "/y.mp4", "y")
        write(deep + "/Takes/a.txt", "a")

        // ---- pure rules -------------------------------------------------------------------------------------------
        check(MovePlan.uniqueName("x.mp4", isDir: false, taken: ["x.mp4"]) == "x 2.mp4", "uniqueName x")
        check(MovePlan.uniqueName("x 2.mp4", isDir: false, taken: ["x.mp4", "x 2.mp4"]) == "x 3.mp4", "uniqueName x 2")
        check(MovePlan.uniqueName("Takes", isDir: true, taken: ["Takes", "Takes 2"]) == "Takes 3", "uniqueName folder")
        check(MovePlan.uniqueName("v1.2 final", isDir: true, taken: []) == "v1.2 final 2", "uniqueName dotted folder")
        check(MovePlan.uniqueName(".env", isDir: false, taken: []) == ".env 2", "uniqueName dotfile")
        check(MovePlan.uniqueName("a.tar.gz", isDir: false, taken: []) == "a.tar 2.gz", "uniqueName double ext")

        guard await wait(30, { self.engine.ready && self.engine.remote(named: remote) != nil }) else { fails.append("engine not ready"); finish() }
        reveal(remote: remote, path: deep)
        func loaded(_ names: Set<String>) async -> Bool {
            await wait(20) { self.testLoaded && self.testLocation?.path == deep && Set(self.testEntries.map(\.name)) == names }
        }
        guard await loaded(["x.mp4", "y.mp4", "Takes"]) else { fails.append("listing: \(testEntries.map(\.name))"); finish() }
        func select(_ names: [String]) { testSelect(paths: names.map { deep + "/" + $0 }) }

        select(["x.mp4", "y.mp4", "Takes"])
        check(testMenuTitles.contains(L("移动到…", "Move to…")), "menu has no Move to…: \(testMenuTitles)")
        let sel = testEntries
        check(MovePlan.refusal(moving: sel, dest: deep, sharedWithMeRoot: false) != nil, "current folder not refused")
        check(MovePlan.refusal(moving: sel, dest: deep + "/Takes/inner", sharedWithMeRoot: false) != nil, "inside itself not refused")
        check(MovePlan.refusal(moving: sel, dest: finals, sharedWithMeRoot: false) == nil, "Finals refused")
        check(MovePlan.refusal(moving: sel, dest: "", sharedWithMeRoot: true) != nil, "Shared with me root not refused")

        // ---- picker PNGs ------------------------------------------------------------------------------------------
        func shoot(_ name: String, _ v: NSView) {
            guard let dir = shots else { return }
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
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
            try? out.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
        }

        /// Right-click → Move to… → pick `dest` → Move Here; returns when the move is done
        func moveVia(picker dest: String, choice: MoveConflictChoice, shot: String? = nil, probe: Bool = false) async -> Bool {
            testMoveChoice = choice
            let before = testMovesFinished
            testMoveSelectedTo()
            guard await wait(10, { self.testMovePicker != nil }), let p = testMovePicker else { fails.append("no picker"); return false }
            guard await wait(15, { p.testSelectedPath == deep }) else { fails.append("picker opened at '\(p.testSelectedPath)'"); return false }
            if probe {
                check(!p.testChooseEnabled && !p.testRefusal.isEmpty, "current folder can be chosen")
                if let s = shot { try? await Task.sleep(nanoseconds: 300_000_000); shoot(s + "-here", p.view) }
                p.testReveal(deep + "/Takes")
                check(await wait(10) { p.testSelectedPath == deep + "/Takes" && !p.testChooseEnabled }, "a folder inside itself can be chosen")
                log.append("refusal='\(p.testRefusal)'")
            }
            p.testReveal(dest)
            guard await wait(10, { p.testSelectedPath == dest && p.testChooseEnabled }) else { fails.append("can't choose \(dest): '\(p.testRefusal)'"); return false }
            if let s = shot { try? await Task.sleep(nanoseconds: 300_000_000); shoot(s, p.view) }
            guard p.testChoose() else { fails.append("Move Here refused"); return false }
            return await wait(20) { self.testMovesFinished > before }
        }

        // ---- 1. Keep Both: x.mp4 and Takes clash -------------------------------------------------------------------
        var alertText = ""
        testOnConflictAlert = { a in
            alertText = a.messageText + " | " + a.buttons.map(\.title).joined(separator: "/")
            if let v = a.window.contentView { shoot("moveto-conflict", v) }
        }
        check(await moveVia(picker: finals, choice: .keepBoth, shot: "moveto-picker", probe: true), "keep-both move didn't finish")
        check(read(finals + "/x.mp4") == "old x" && read(finals + "/x 2.mp4") == "new x" && read(finals + "/y.mp4") == "y",
              "keep both files: \(String(describing: try? fm.contentsOfDirectory(atPath: base.appendingPathComponent(finals).path)))")
        check(read(finals + "/Takes/b.txt") == "b" && read(finals + "/Takes 2/a.txt") == "a", "keep both folder")
        check(!exists(deep + "/x.mp4") && !exists(deep + "/y.mp4") && !exists(deep + "/Takes"), "source not emptied")
        log.append("keepBoth='\(testBanner)'")
        check(alertText.contains("2") && alertText.contains(L("两个都留", "Keep Both")) && alertText.contains(L("跳过这些", "Skip These")), "conflict alert: \(alertText)")
        log.append("alert='\(alertText)'")
        testOnConflictAlert = nil

        // ---- 2. ⌘Z undo, redo, undo -------------------------------------------------------------------------------
        guard let um = view.window?.undoManager else { fails.append("no undo manager"); finish() }
        check(um.canUndo && um.undoMenuItemTitle == L("撤销移动", "Undo Move"), "undo title '\(um.undoMenuItemTitle)'")
        var b = testMovesFinished
        um.undo()
        check(await wait(20) { self.testMovesFinished > b }, "undo didn't finish")
        check(read(deep + "/x.mp4") == "new x" && read(deep + "/y.mp4") == "y" && read(deep + "/Takes/a.txt") == "a", "undo didn't put things back")
        check(read(finals + "/x.mp4") == "old x" && !exists(finals + "/x 2.mp4") && !exists(finals + "/y.mp4") && !exists(finals + "/Takes 2"),
              "undo left things in Finals")
        log.append("undo='\(testBanner)'")
        check(um.canRedo, "no redo")
        b = testMovesFinished
        um.redo()
        check(await wait(20) { self.testMovesFinished > b }, "redo didn't finish")
        check(read(finals + "/x 2.mp4") == "new x" && read(finals + "/Takes 2/a.txt") == "a" && !exists(deep + "/y.mp4"), "redo")
        b = testMovesFinished
        um.undo()
        check(await wait(20) { self.testMovesFinished > b }, "second undo didn't finish")
        check(read(deep + "/x.mp4") == "new x" && !exists(finals + "/x 2.mp4"), "second undo")

        // ---- 3. Replace (x.mp4) -------------------------------------------------------------------------------------
        guard await loaded(["x.mp4", "y.mp4", "Takes"]) else { fails.append("relist after undo: \(testEntries.map(\.name))"); finish() }
        select(["x.mp4"])
        check(await moveVia(picker: finals, choice: .replace, shot: "moveto-picker-recent"), "replace move didn't finish")
        check(read(finals + "/x.mp4") == "new x" && !exists(deep + "/x.mp4") && !exists(finals + "/x 2.mp4"), "replace")

        // ---- 4. Skip (Takes clashes, y.mp4 doesn't) ---------------------------------------------------------------
        guard await loaded(["y.mp4", "Takes"]) else { fails.append("relist after replace: \(testEntries.map(\.name))"); finish() }
        select(["y.mp4", "Takes"])
        check(await moveVia(picker: finals, choice: .skip), "skip move didn't finish")
        check(read(finals + "/y.mp4") == "y" && read(deep + "/Takes/a.txt") == "a" && !exists(finals + "/Takes 2") && read(finals + "/Takes/b.txt") == "b", "skip")
        log.append("skip='\(testBanner)'")

        check(DriveFolderPicker.recents(remote: remote, key: "cf.recentMoves.").first == finals, "recent destination not kept")
        check(DriveFolderPicker.recents(remote: remote).first != finals, "move destinations mixed into backup roots")
        testMoveChoice = nil
        finish()
    }
}

import AppKit

// Self-test for the video preview fallback: CLOUDFERRY_SELFTEST_PREVIEW=<alias remote>, test data dir + temporary
// RCLONE_CONFIG only (BrowseVC.startTestHooks checks both). The remote's root must hold:
//   playable.mov  – a real H.264 clip (should play, no fallback)
//   broken.mov    – random bytes (AVPlayerItem fails → poster fallback)
//   clip.mxf      – camera format AVFoundation can't open (straight to the fallback)
// CLOUDFERRY_SNAPSHOT_PREVIEW=<dir> also renders the panel for each case. Prints PREVIEW_OK / PREVIEW_FAIL and exits.

extension BrowseVC {
    func runPreviewSelfTest(remote: String, shots: String?) async {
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
            FileHandle.standardError.write(Data(((ok ? "PREVIEW_OK " : "PREVIEW_FAIL ") + log.joined(separator: " ")
                + (ok ? "" : " failures=[" + fails.joined(separator: "; ") + "]") + "\n").utf8))
            PreviewController.shared.close()
            engine.shutdown()
            exit(ok ? 0 : 1)
        }
        let pc = PreviewController.shared
        func shot(_ name: String) {
            guard let shots else { return }
            try? FileManager.default.createDirectory(atPath: shots, withIntermediateDirectories: true)
            pc.testRender(to: URL(fileURLWithPath: shots).appendingPathComponent("preview-\(name).png"))
        }
        guard await wait(30, { self.engine.ready && self.engine.remote(named: remote) != nil }) else { fails.append("engine not ready"); finish() }
        reveal(remote: remote, path: "")
        guard await wait(30, { self.testLoaded && self.testLocation?.spec == remote }) else { fails.append("listing"); finish() }
        func entry(_ n: String) -> RemoteEntry? { testEntries.first { $0.name == n } }
        guard let good = entry("playable.mov"), let bad = entry("broken.mov"), let mxf = entry("clip.mxf") else {
            fails.append("fixtures missing"); finish()
        }

        // 1) Unplayable camera format → poster view at once, with Download (no Drive button on a local remote)
        testOpenPreview(mxf)
        check(await wait(5) { pc.testState.fallback }, "mxf fallback")
        let st = pc.testState
        check(st.title == "clip.mxf", "mxf title '\(st.title)'")
        check(st.buttons.contains(L("下载…", "Download…")), "download button \(st.buttons)")
        check(st.barInset > 16, "traffic-light inset \(st.barInset)")
        log.append("mxf=fallback inset=\(Int(st.barInset)) buttons=\(st.buttons.count)")
        try? await Task.sleep(nanoseconds: 1_200_000_000)   // let the Quick Look poster arrive
        shot("mxf")

        // 2) A real clip plays (ready, no fallback)
        pc.testPreview(good)
        let ready = await wait(20) { pc.testState.ready }
        check(ready && !pc.testState.fallback, "playable clip ready")
        log.append("playable=\(ready ? "ready" : "not-ready")")

        // 3) Corrupt file: AVPlayerItem fails → fallback with the reason
        let t0 = Date()
        pc.testPreview(bad)
        let fell = await wait(25) { pc.testState.fallback }
        check(fell, "broken clip fallback")
        // The reason is our own wording in the app's language, not AVFoundation's English error text
        let note = pc.testState.note
        let localized = note.hasPrefix(L("这个视频没法在这里播放：", "This video can't play here: "))
            && !note.contains("Cannot") && !note.contains("Operation")
        check(localized, "broken note '\(note)'")
        check(pc.testState.title == "broken.mov", "broken title '\(pc.testState.title)'")
        log.append(String(format: "broken=%@ after=%.1fs", fell ? "fallback" : "stuck", Date().timeIntervalSince(t0)) + " note=\(localized)")
        try? await Task.sleep(nanoseconds: 800_000_000)
        shot("broken")
        finish()
    }
}

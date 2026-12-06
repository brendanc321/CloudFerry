import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

// Self-test for the photo & video viewer: CLOUDFERRY_SELFTEST_VIEWER=<alias remote>, test data dir + temporary
// RCLONE_CONFIG only (BrowseVC.startTestHooks checks both). The alias must point straight at a local folder
// (not LIVECONF). The test writes its own fixtures there when they're missing (no SEED needed):
//   exif.jpg (1200×800 with EXIF / GPS)  big.jpg (3000×2000)  small.png (800×600)  notes.txt   — ImageIO
//   clip.mov (640×360, 25 fps, 5 s, H.264 + AAC)                                                 — AVAssetWriter
// CLOUDFERRY_SNAPSHOT_VIEWER=<dir> saves viewer-photo / viewer-video / viewer-shortcuts PNGs.
// CLOUDFERRY_SELFTEST_VIEWER_FULLSCREEN=1 also goes full screen and back (visible on the screen, so opt-in).
// Prints VIEWER_OK / VIEWER_FAIL and exits.

extension BrowseVC {
    func runViewerSelfTest(remote: String, shots: String?) async {
        var log: [String] = [], fails: [String] = []
        func check(_ ok: Bool, _ what: @autoclosure () -> String) { if !ok { fails.append(what()) } }
        func wait(_ secs: Double, _ cond: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(secs)
            while Date() < end {
                if cond() { return true }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            return cond()
        }
        let pc = PreviewController.shared
        func finish() -> Never {
            let ok = fails.isEmpty
            FileHandle.standardError.write(Data(((ok ? "VIEWER_OK " : "VIEWER_FAIL ") + log.joined(separator: " ")
                + (ok ? "" : " failures=[" + fails.joined(separator: "; ") + "]") + "\n").utf8))
            pc.close()
            engine.shutdown()
            exit(ok ? 0 : 1)
        }
        func shot(_ name: String) {
            guard let shots else { return }
            try? FileManager.default.createDirectory(atPath: shots, withIntermediateDirectories: true)
            pc.testCapture(to: URL(fileURLWithPath: shots).appendingPathComponent("viewer-\(name).png"))
        }
        func time(_ p: AVPlayer) -> Double { p.currentTime().seconds }

        guard await wait(30, { self.engine.ready && self.engine.remote(named: remote) != nil }) else { fails.append("engine not ready"); finish() }
        guard let dir = await engine.localPath(remote: remote, path: "") else { fails.append("alias root (use a plain alias, not LIVECONF)"); finish() }
        guard Self.makeExifJPEG(at: dir + "/exif.jpg") else { fails.append("exif fixture"); finish() }
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir + "/big.jpg") { check(Self.makeTestImage(at: dir + "/big.jpg", w: 3000, h: 2000, type: .jpeg), "big.jpg fixture") }
        if !fm.fileExists(atPath: dir + "/small.png") { check(Self.makeTestImage(at: dir + "/small.png", w: 800, h: 600, type: .png), "small.png fixture") }
        if !fm.fileExists(atPath: dir + "/notes.txt") { fm.createFile(atPath: dir + "/notes.txt", contents: Data("not media\n".utf8)) }
        try? fm.createDirectory(atPath: dir + "/docs-only", withIntermediateDirectories: true)
        if !fm.fileExists(atPath: dir + "/docs-only/readme.txt") { fm.createFile(atPath: dir + "/docs-only/readme.txt", contents: Data("no media here\n".utf8)) }
        if !fm.fileExists(atPath: dir + "/clip.mov") {
            let ok = await Self.makeTestClip(at: URL(fileURLWithPath: dir + "/clip.mov"))
            check(ok, "clip.mov fixture")
        }
        pc.testSetPanels(info: false, film: true)
        reveal(remote: remote, path: "")
        guard await wait(30, { self.testLoaded && self.testLocation?.spec == remote }) else { fails.append("listing"); finish() }
        func entry(_ n: String) -> RemoteEntry? { testEntries.first { $0.name == n } }
        guard let exif = entry("exif.jpg"), let big = entry("big.jpg"), let small = entry("small.png"), let clip = entry("clip.mov"),
              entry("notes.txt") != nil else { fails.append("fixtures missing \(testEntries.map(\.name))"); finish() }

        // 1) Browse: More → Show only photos & videos, saying how many files it hides
        let others = testEntries.filter { !$0.isDir && !$0.isImage && !$0.isVideo }.count
        let hiddenNote = L("\(others) 个文件已隐藏", "\(others) hidden")
        testSetMediaOnly(true)
        let onlyMedia = entry("notes.txt") == nil && testEntries.allSatisfy { $0.isDir || $0.isImage || $0.isVideo } && entry("clip.mov") != nil
        let noteShown = testStatus.contains(hiddenNote)
        testSetMediaOnly(false)
        check(onlyMedia && entry("notes.txt") != nil, "media-only filter")
        check(others > 0 && noteShown && !testStatus.contains(hiddenNote), "hidden-files note (\(others), '\(testStatus)')")
        // A folder with only documents isn't "empty" while the filter is on
        reveal(remote: remote, path: "docs-only")
        if await wait(15, { self.testLoaded && self.testLocation?.path == "docs-only" }) {
            testSetMediaOnly(true)
            let t = testEmptyTitle
            if let shots, let w = view.window {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if let img = captureOwnWindow(w), let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) {
                    try? FileManager.default.createDirectory(atPath: shots, withIntermediateDirectories: true)
                    try? png.write(to: URL(fileURLWithPath: shots).appendingPathComponent("browse-mediaonly-empty.png"))
                }
            }
            testSetMediaOnly(false)
            check(t == L("这里没有照片或视频", "No photos or videos here"), "docs-only empty title '\(t)'")
            check(testEmptyTitle.isEmpty && testEntries.count == 1, "docs-only shown again (\(testEntries.count))")
        } else { fails.append("docs-only listing") }
        reveal(remote: remote, path: "")
        check(await wait(15) { self.testLoaded && self.testLocation?.path == "" }, "back to the root")
        log.append("filter=\(onlyMedia) hidden=\(noteShown)")

        // 2) Photo with EXIF: info panel fields + filmstrip
        testOpenPreview(exif)
        check(await wait(10) { pc.testZoom.hasImage && pc.testInfo["camera"] != nil }, "exif photo loaded")
        let files = testEntries.filter { !$0.isDir }
        let mediaFiles = files.filter { $0.isImage || $0.isVideo }
        let film = pc.testFilm
        check(film.count == mediaFiles.count && film.visible, "filmstrip count \(film.count)/\(mediaFiles.count) visible=\(film.visible)")
        check(film.current == mediaFiles.firstIndex { $0.name == "exif.jpg" }, "filmstrip current \(film.current)")
        let info = pc.testInfo
        let want = ["camera": "Canon EOS R5", "lens": "RF24-70mm F2.8 L IS USM", "focal": "50 mm", "aperture": "ƒ/2.8",
                    "shutter": "1/250 s", "iso": "ISO 400"]
        for (k, v) in want.sorted(by: { $0.key < $1.key }) where info[k] != v { fails.append("info \(k)='\(info[k] ?? "nil")'") }
        check(info["dimensions"]?.hasPrefix("1200 × 800") == true, "dimensions '\(info["dimensions"] ?? "nil")'")
        check(info["date"]?.contains("2024") == true, "date '\(info["date"] ?? "nil")'")
        check(info["location"]?.contains("48.85840° N") == true && info["location"]?.contains("2.29450° E") == true, "location '\(info["location"] ?? "nil")'")
        check(info["size"] != nil, "size")
        log.append("info=\(info.count)fields film=\(film.count)")
        pc.testSetPanels(info: true, film: true)
        check(pc.testInfoPanelRows >= info.count + 3, "info panel rows \(pc.testInfoPanelRows)")
        // Filmstrip thumbnails arrive lazily (visible cells only)
        let thumbKey = "\(remote):exif.jpg@film"
        check(await wait(6) { ThumbnailStore.shared.cached(thumbKey) != nil }, "filmstrip thumbnail")
        try? await Task.sleep(nanoseconds: 700_000_000)
        shot("photo")

        // 3) Big photo: 2400 px preview at "fit", 100 %, the original swapped in when zooming past fit
        pc.testSetPanels(info: false, film: true)
        pc.testPreview(big)
        check(await wait(10) { pc.testZoom.hasImage && pc.testTitle == "big.jpg" }, "big photo")
        var z = pc.testZoom
        check(z.fit && abs(z.magnification - z.fitMagnification) < 0.01, "fit at open (\(z.magnification) vs \(z.fitMagnification))")
        check(z.pixel == CGSize(width: 3000, height: 2000), "pixel size \(z.pixel)")
        check(!z.original && Int(z.imagePixels.width) == 2400, "preview first \(z.imagePixels)")
        check(abs(z.docSize.width - 3000 / z.scale) < 1, "doc size \(z.docSize) scale \(z.scale)")
        check(z.label.hasPrefix(L("适应窗口", "FIT")), "fit label '\(z.label)'")
        pc.testToggleFitActual()                           // = double-click
        z = pc.testZoom
        check(!z.fit && abs(z.magnification - 1) < 0.001 && z.label == "100%", "100% (\(z.magnification) '\(z.label)')")
        check(await wait(10) { pc.testZoom.original && Int(pc.testZoom.imagePixels.width) == 3000 }, "original swapped in \(pc.testZoom.imagePixels)")
        check(abs(pc.testZoom.magnification - 1) < 0.001, "zoom kept after swap \(pc.testZoom.magnification)")
        pc.testToggleFitActual()
        check(pc.testZoom.fit, "double-click back to fit")
        pc.testKey("=", code: 24, mods: .command)
        z = pc.testZoom
        check(!z.fit && z.magnification > z.fitMagnification * 1.2, "⌘+ (\(z.magnification))")
        pc.testKey("-", code: 27, mods: .command)
        pc.testKey("0", code: 29, mods: .command)
        check(pc.testZoom.fit, "⌘0 fits")
        pc.testKey("r", code: 15)
        check(pc.testZoom.pixel == CGSize(width: 2000, height: 3000) && pc.testZoom.fit, "R rotates \(pc.testZoom.pixel)")
        pc.testKey("R", code: 15, mods: .shift)
        check(pc.testZoom.pixel == CGSize(width: 3000, height: 2000), "⇧R rotates back")
        // Drive thumbnail with no pixel size in the listing: not "the original" (Original button / zoom still fetch it)
        if let thumb = ImageDecode.decode(URL(fileURLWithPath: dir + "/big.jpg"), maxPixel: 2400) {
            pc.testShowDriveThumbnail(thumb.image, known: .zero)
            let t0 = pc.testZoom
            check(!t0.original && t0.pixel == CGSize(width: 2400, height: 1600), "thumb without size isn't the original (\(t0.original) \(t0.pixel))")
            pc.testAdoptDriveSize(CGSize(width: 2000, height: 3000))        // files.get size, pre-rotation order
            let t1 = pc.testZoom
            check(!t1.original && t1.pixel == CGSize(width: 3000, height: 2000) && t1.fit, "Drive size adopted (\(t1.original) \(t1.pixel))")
            pc.testShowDriveThumbnail(thumb.image, known: CGSize(width: 2400, height: 1600))
            check(pc.testZoom.original, "thumb as big as the photo is the original")
        } else { fails.append("thumb fixture") }
        log.append("zoom=fit,100%,original,⌘+,⌘0,R")

        // 4) Clouds without thumbnails: the original comes through the local rclone, with progress, into the cache
        pc.testForceStream = true
        pc.testPreview(small)
        check(await wait(15) { pc.testZoom.hasImage && pc.testZoom.original && pc.testTitle == "small.png" }, "streamed original")
        check(pc.testProgressMax >= 0.999, "download progress \(pc.testProgressMax)")
        // Switching photos while an original downloads: the old download must not clear the new one's state
        pc.testPreview(big)
        _ = await wait(5) { pc.testZoom.loadingOriginal }
        pc.testPreview(exif)
        check(await wait(15) { pc.testTitle == "exif.jpg" && pc.testZoom.original && !pc.testZoom.loadingOriginal },
              "switch mid-download (\(pc.testZoom.original) loading=\(pc.testZoom.loadingOriginal) '\(pc.testToast)')")
        check(Int(pc.testZoom.imagePixels.width) == 1200 && pc.testToast.isEmpty, "exif original after switch \(pc.testZoom.imagePixels) '\(pc.testToast)'")
        pc.testPreview(small)
        _ = await wait(10) { pc.testZoom.original && pc.testTitle == "small.png" }
        let cached = (try? FileManager.default.contentsOfDirectory(atPath: PreviewController.originalCacheDir.path)) ?? []
        let cachedOK = cached.contains { n in
            n.hasPrefix("orig-") && n.hasSuffix(".png")
                && ((try? FileManager.default.attributesOfItem(atPath: PreviewController.originalCacheDir.appendingPathComponent(n).path)[.size] as? NSNumber)?.int64Value == small.size)
        }
        check(cachedOK, "original cached \(cached)")
        check(PreviewController.originalCacheDir.path.hasPrefix(AppPaths.supportDir.path), "test cache stays in the data dir")
        pc.testForceStream = false
        log.append("stream=\(cachedOK ? "cached" : "missing")")

        // 5) Video: info, timecode, J/K/L, frame step, in / out, clip export, frame grab, speed, volume
        let exportDir = AppPaths.supportDir.appendingPathComponent("viewer-export", isDirectory: true)
        try? FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        pc.testExportDir = exportDir
        Prefs.set(Float(0.3), forKey: "cf.viewerVolume")
        pc.testPreview(clip)
        check(await wait(20) { pc.testState.ready && pc.testFPS > 0 && pc.testVideoBarShown }, "clip ready")
        guard let p = pc.testPlayer else { fails.append("no player"); finish() }
        check(abs(p.volume - 0.3) < 0.01, "volume remembered \(p.volume)")
        p.pause()
        let vi = pc.testInfo
        check(vi["fps"] == "25 fps", "fps '\(vi["fps"] ?? "nil")'")
        check(vi["codec"] == "H.264", "codec '\(vi["codec"] ?? "nil")'")
        check(vi["dimensions"]?.hasPrefix("640 × 360") == true, "resolution '\(vi["dimensions"] ?? "nil")'")
        check(vi["duration"].map { $0.hasPrefix("00:00:05") || $0.hasPrefix("00:00:04.9") } == true, "duration '\(vi["duration"] ?? "nil")'")
        check(vi["bitrate"] != nil, "bitrate")
        check(vi["audio"]?.hasPrefix("AAC") == true, "audio '\(vi["audio"] ?? "nil")'")

        pc.testSeek(0.5)
        _ = await wait(3) { abs(time(p) - 0.5) < 0.01 }
        pc.testKey("k", code: 40); let k1 = p.rate
        pc.testKey("k", code: 40); let k2 = p.rate
        check(k1 == 1 && k2 == 0, "K play/pause \(k1) \(k2)")
        pc.testKey("l", code: 37); let l1 = p.rate
        pc.testKey("l", code: 37); let l2 = p.rate
        pc.testKey("l", code: 37); let l3 = p.rate
        pc.testKey("k", code: 40)
        check(l1 == 1 && l2 == 2 && l3 == 4, "L ladder \(l1) \(l2) \(l3) (fastForward=\(p.currentItem?.canPlayFastForward ?? false))")
        check(p.rate == 0, "K stops after L")
        pc.testSeek(3)
        _ = await wait(3) { abs(time(p) - 3) < 0.01 }
        let canReverse = p.currentItem?.canPlayReverse ?? false
        pc.testKey("j", code: 38)
        if canReverse {
            check(p.rate == -1, "J reverse rate \(p.rate)")
            p.pause()
        } else {
            check(await wait(3) { time(p) < 0.05 }, "J jumps back 5 s (t=\(time(p)))")
        }
        log.append("jkl=K\(k1)/\(k2) L\(l1)/\(l2)/\(l3) J=\(canReverse ? "reverse" : "-5s")")

        pc.testSeek(1)
        _ = await wait(3) { abs(time(p) - 1) < 0.001 }
        pc.testKey(String(UnicodeScalar(NSRightArrowFunctionKey)!), code: 124)
        check(await wait(3) { abs(time(p) - 1.04) < 0.005 }, "→ steps one frame (t=\(time(p)))")
        check(await wait(2) { pc.testTimecode == "00:00:01:01" }, "timecode '\(pc.testTimecode)'")
        pc.testKey(String(UnicodeScalar(NSLeftArrowFunctionKey)!), code: 123)
        check(await wait(3) { abs(time(p) - 1.0) < 0.005 }, "← steps back (t=\(time(p)))")

        // ⌘E with no in / out point: explains, never exports the whole camera file
        pc.testKey("e", code: 14, mods: .command)
        check(!pc.testExporting && pc.testToast == L("先按 I / O 设好入点和出点", "Mark in and out points first (I / O)"), "⌘E needs in/out ('\(pc.testToast)')")
        pc.testKey("i", code: 34)
        pc.testSeek(3)
        _ = await wait(3) { abs(time(p) - 3) < 0.001 }
        pc.testKey("o", code: 31)
        let io = pc.testInOut
        check(abs((io.inPoint ?? -9) - 1) < 0.01 && abs((io.outPoint ?? -9) - 3) < 0.01, "in/out \(String(describing: io.inPoint)) \(String(describing: io.outPoint))")
        check(io.label.contains("IN 00:00:01:00") && io.label.contains("OUT 00:00:03:00"), "in/out label '\(io.label)'")
        check(await wait(2) { pc.testTimecode == "00:00:03:00" }, "timecode at 3 s '\(pc.testTimecode)'")
        try? await Task.sleep(nanoseconds: 500_000_000)
        shot("video")

        pc.testKey("e", code: 14, mods: .command)
        check(await wait(40) { !pc.testExporting && pc.testLastExport != nil }, "clip export finished (\(pc.testLastExportError ?? pc.testToast))")
        var clipDur = -1.0
        if let u = pc.testLastExport, let d = try? await AVURLAsset(url: u).load(.duration) { clipDur = d.seconds }
        check(abs(clipDur - 2) <= 0.5, "exported clip duration \(clipDur)")
        log.append(String(format: "export=%.2fs", clipDur))
        // Not enough room on the destination: refuses up front
        pc.testFreeSpace = 1000
        pc.testKey("e", code: 14, mods: .command)
        check(!pc.testExporting && pc.testToast.hasPrefix(L("空间不够", "Not enough space")), "free-space check '\(pc.testToast)'")
        pc.testFreeSpace = nil
        // Cancel in the export toast
        pc.testKey("e", code: 14, mods: .command)
        check(pc.testExporting && pc.testToastCancellable, "export toast offers Cancel")
        if let shots { pc.testRender(to: URL(fileURLWithPath: shots).appendingPathComponent("viewer-export.png")) }   // synchronous: the export hasn't started yet
        pc.testCancelExport()
        check(await wait(10) { !pc.testExporting }, "cancel ends the export")
        check(pc.testLastExportError == "cancelled" && pc.testToast == L("已取消导出", "Export cancelled") && !pc.testToastCancellable,
              "export cancelled ('\(pc.testToast)' \(pc.testLastExportError ?? "nil"))")

        pc.testSeek(2)
        _ = await wait(3) { abs(time(p) - 2) < 0.001 }
        pc.testKey("s", code: 1, mods: .command)
        check(await wait(10) { pc.testLastFrame != nil }, "frame grab (\(pc.testToast))")
        var frameSize = ""
        if let u = pc.testLastFrame, let src = CGImageSourceCreateWithURL(u as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            frameSize = "\(props[kCGImagePropertyPixelWidth] ?? 0)x\(props[kCGImagePropertyPixelHeight] ?? 0)"
            check(CGImageSourceGetType(src) as String? == UTType.jpeg.identifier, "frame is JPEG")
        }
        check(frameSize == "640x360", "frame size '\(frameSize)'")
        log.append("frame=\(frameSize)")

        pc.testSetSpeed(2)                                  // 1.5×
        pc.testKey("k", code: 40)
        check(p.rate == 1.5, "speed menu 1.5× (rate \(p.rate))")
        pc.testKey("k", code: 40)
        pc.testSetSpeed(1)
        p.volume = 0.55
        check(await wait(2) { abs(Prefs.float(forKey: "cf.viewerVolume") - 0.55) < 0.01 }, "volume saved")

        // Loop between in (1 s) and out (3 s); ⇧→ jumps 10 s (clamped to the end)
        pc.testSetLoop(true)
        pc.testSeek(2.6)
        _ = await wait(3) { abs(time(p) - 2.6) < 0.01 }
        pc.testKey("k", code: 40)
        let looped = await wait(4) { time(p) < 2 && p.rate > 0 }
        pc.testKey("k", code: 40)
        pc.testSetLoop(false)
        check(looped, "loop in→out (t=\(time(p)))")
        pc.testSeek(1)
        _ = await wait(3) { abs(time(p) - 1) < 0.01 }
        pc.testKey(String(UnicodeScalar(NSRightArrowFunctionKey)!), code: 124, mods: .shift)
        check(await wait(3) { time(p) > 4.8 }, "⇧→ +10 s (t=\(time(p)))")
        // S on a cloud that isn't Google Drive: explains instead of failing silently
        pc.testKey("s", code: 1)
        check(pc.testToast == L("星标只适用于 Google Drive 里的文件", "Stars are for files on Google Drive"), "star toast '\(pc.testToast)'")

        pc.testKey("?", code: 44, mods: .shift)
        check(pc.testOverlayShown, "? shows the shortcuts")
        try? await Task.sleep(nanoseconds: 300_000_000)
        shot("shortcuts")
        pc.testKey("\u{1b}", code: 53)
        check(!pc.testOverlayShown && pc.isVisible, "Esc hides the sheet first")
        let before = pc.testTitle
        pc.testKey(String(UnicodeScalar(NSDownArrowFunctionKey)!), code: 125)
        check(pc.testTitle != before, "↓ next file")
        pc.testKey(String(UnicodeScalar(NSUpArrowFunctionKey)!), code: 126)
        check(pc.testTitle == before, "↑ previous file")

        // P: slideshow over the photos (from a video it starts with the next photo), every 3 s; P again stops it
        pc.testKey("p", code: 35)
        let first = pc.testTitle
        check(first.hasSuffix(".jpg") || first.hasSuffix(".png"), "slideshow starts on a photo ('\(first)')")
        let advanced = await wait(4.5) { pc.testTitle != first }
        let second = pc.testTitle
        pc.testKey("p", code: 35)
        try? await Task.sleep(nanoseconds: 3_400_000_000)
        check(advanced && (second.hasSuffix(".jpg") || second.hasSuffix(".png")) && pc.testTitle == second,
              "slideshow \(first) → \(second) → stopped at '\(pc.testTitle)'")
        log.append("slideshow=\(advanced)")

        if ProcessInfo.processInfo.environment["CLOUDFERRY_SELFTEST_VIEWER_FULLSCREEN"] != nil {
            pc.testKey("f", code: 3)
            let inFS = await wait(8) { pc.testFullScreen == true }
            pc.testKey("\u{1b}", code: 53)
            let outFS = await wait(8) { pc.testFullScreen == false }
            check(inFS && outFS && pc.isVisible, "full screen in=\(inFS) out=\(outFS)")
            // Space while in full screen: leaves full screen first, then closes
            pc.testKey("f", code: 3)
            let inFS2 = await wait(8) { pc.testFullScreen == true }
            pc.testKey(" ", code: 49)
            let closed = await wait(8) { !pc.isVisible && pc.testFullScreen == false }
            check(inFS2 && closed, "Space in full screen closes (in=\(inFS2) closed=\(closed))")
            log.append("fullscreen=\(inFS && outFS && closed)")
            finish()
        }
        pc.testKey(" ", code: 49)
        check(await wait(3) { !pc.isVisible }, "Space closes")
        finish()
    }

    /// Plain test card (bars + a circle) as JPEG / PNG
    static func makeTestImage(at path: String, w: Int, h: Int, type: UTType) -> Bool {
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        let bars: [(CGFloat, CGFloat, CGFloat)] = [(0.75, 0.75, 0.75), (0.75, 0.75, 0), (0, 0.75, 0.75), (0, 0.75, 0), (0.75, 0, 0.75), (0.75, 0, 0), (0, 0, 0.75)]
        for (i, c) in bars.enumerated() {
            ctx.setFillColor(CGColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1))
            ctx.fill(CGRect(x: CGFloat(i) * CGFloat(w) / 7, y: 0, width: CGFloat(w) / 7 + 1, height: CGFloat(h)))
        }
        ctx.setFillColor(CGColor(gray: 0.1, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: CGFloat(w) * 0.35, y: CGFloat(h) * 0.3, width: CGFloat(h) * 0.4, height: CGFloat(h) * 0.4))
        guard let cg = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, type.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }

    /// 5 s, 640×360, 25 fps H.264 with a 440 Hz AAC tone (video and audio interleaved frame by frame)
    static func makeTestClip(at url: URL, seconds: Int = 5) async -> Bool {
        let w = 640, h = 360, fps: Int32 = 25, rate = 48_000
        try? FileManager.default.removeItem(at: url)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return false }
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: Int(fps)]])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
        let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000])
        vIn.expectsMediaDataInRealTime = false; aIn.expectsMediaDataInRealTime = false
        guard writer.canAdd(vIn), writer.canAdd(aIn) else { return false }
        writer.add(vIn); writer.add(aIn)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)
        var asbd = AudioStreamBasicDescription(mSampleRate: Float64(rate), mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                               mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1,
                                               mBitsPerChannel: 16, mReserved: 0)
        var afmt: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                                       extensions: nil, formatDescriptionOut: &afmt)
        let perFrame = rate / Int(fps), total = seconds * Int(fps)
        func appendVideo(_ f: Int) -> Bool {
            // Bars with a white bar that moves every frame
            guard let pool = adaptor.pixelBufferPool else { return false }
            var pbOut: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOut)
            guard let pb = pbOut else { return false }
            CVPixelBufferLockBaseAddress(pb, [])
            if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: w, height: h, bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                for i in 0..<8 {
                    ctx.setFillColor(CGColor(srgbRed: CGFloat(i & 1), green: CGFloat((i >> 1) & 1), blue: CGFloat((i >> 2) & 1), alpha: 1))
                    ctx.fill(CGRect(x: i * w / 8, y: 0, width: w / 8 + 1, height: h))
                }
                ctx.setFillColor(CGColor(gray: 0.95, alpha: 1))
                ctx.fill(CGRect(x: (f * 5) % w, y: 0, width: 12, height: h))
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            return adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: fps))
        }
        func appendAudio(_ f: Int) -> Bool {
            // 1/25 s of a 440 Hz tone
            var samples = [Int16](repeating: 0, count: perFrame)
            for i in 0..<perFrame { samples[i] = Int16(sin(2 * .pi * 440 * Double(f * perFrame + i) / Double(rate)) * 8000) }
            var blockOut: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: perFrame * 2, blockAllocator: nil,
                                               customBlockSource: nil, offsetToData: 0, dataLength: perFrame * 2, flags: 0, blockBufferOut: &blockOut)
            guard let block = blockOut else { return false }
            _ = samples.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: perFrame * 2) }
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
                                            presentationTimeStamp: CMTime(value: CMTimeValue(f * perFrame), timescale: CMTimeScale(rate)),
                                            decodeTimeStamp: .invalid)
            var size = 2
            var sbOut: CMSampleBuffer?
            CMSampleBufferCreate(allocator: nil, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil, refcon: nil, formatDescription: afmt,
                                 sampleCount: perFrame, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                 sampleSizeArray: &size, sampleBufferOut: &sbOut)
            guard let sb = sbOut else { return false }
            return aIn.append(sb)
        }
        // Feed whichever input is ready (the writer interleaves; strict alternation stalls the video input)
        var vf = 0, af = 0, idle = 0
        while vf < total || af < total {
            var moved = false
            // Each input is marked finished as soon as it's done, or the writer keeps waiting to interleave
            if vf < total, vIn.isReadyForMoreMediaData {
                guard appendVideo(vf) else { return false }
                vf += 1; moved = true
                if vf == total { vIn.markAsFinished() }
            }
            if af < total, aIn.isReadyForMoreMediaData {
                guard appendAudio(af) else { return false }
                af += 1; moved = true
                if af == total { aIn.markAsFinished() }
            }
            if moved { idle = 0; continue }
            idle += 1
            if idle > 2500 { return false }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        await writer.finishWriting()
        return writer.status == .completed
    }

    /// 1200×800 JPEG with camera / lens / exposure / date / GPS, written with ImageIO
    static func makeExifJPEG(at path: String) -> Bool {
        let w = 1200, h = 800
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        for i in 0..<12 {
            ctx.setFillColor(CGColor(srgbRed: 0.1 + 0.06 * CGFloat(i), green: 0.35, blue: 0.9 - 0.06 * CGFloat(i), alpha: 1))
            ctx.fill(CGRect(x: i * 100, y: 0, width: 100, height: h))
        }
        ctx.setFillColor(CGColor(srgbRed: 0.18, green: 0.89, blue: 0.8, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 450, y: 250, width: 300, height: 300))
        guard let cg = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return false }
        let props: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Canon", kCGImagePropertyTIFFModel: "Canon EOS R5"] as [CFString: Any],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifLensModel: "RF24-70mm F2.8 L IS USM", kCGImagePropertyExifFocalLength: 50,
                                             kCGImagePropertyExifFNumber: 2.8, kCGImagePropertyExifExposureTime: 0.004,
                                             kCGImagePropertyExifISOSpeedRatings: [400],
                                             kCGImagePropertyExifDateTimeOriginal: "2024:06:15 14:30:00"] as [CFString: Any],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 48.8584, kCGImagePropertyGPSLatitudeRef: "N",
                                            kCGImagePropertyGPSLongitude: 2.2945, kCGImagePropertyGPSLongitudeRef: "E"] as [CFString: Any],
            kCGImageDestinationLossyCompressionQuality: 0.9,
        ]
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }
}

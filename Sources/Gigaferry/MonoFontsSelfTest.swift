import AppKit

// GIGAFERRY_SELFTEST_FONTS=1 → FONTS_OK / FONTS_FAIL, then exits (touches no data, settings or drives).
// Regression test for the welcome-tour crash (MonoFonts.swift). The crash scenario: other threads keep making and
// dropping monospaced fonts while the main thread asks for fonts and draws text with them, as the tour did.
//   A. the old way under that load: the plain AppKit call on the main thread, checked honestly. rawNils counts its
//      nil results; above zero means the race is live on this Mac right now (informational: it depends on timing).
//   1. the same size + weight gives the same kept font, and Theme.mono shares Typo.number's fonts;
//   2. kept fonts are exactly what AppKit makes (same font name and size; monospaced where asked);
//   3. a nil from the factory is retried, and when it never succeeds there's a non-nil fallback; a new size + weight
//      is really kept (one more kept font, the same object next time), and odd sizes are normalised;
//   B. the new way under the same load: Typo fonts on the main thread, drawn into a bitmap. None may be nil
//      (a nil font reads pointSize 0), and no new fonts may be kept while it runs.

@MainActor
enum MonoFontsSelfTest {
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock(); private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
        func add() { lock.lock(); n += 1; lock.unlock() }
    }

    nonisolated static let sizes: [CGFloat] = [8, 9, 9.5, 10, 10.5, 11, 11.5, 12]
    nonisolated static let weights: [NSFont.Weight] = [.regular, .medium, .semibold, .bold]
    nonisolated static func pick(_ i: Int) -> (CGFloat, NSFont.Weight, MonoFonts.Kind) {
        (sizes[i % sizes.count], weights[(i / sizes.count) % weights.count], i % 3 == 0 ? .digits : .mono)
    }

    /// Background threads that make and drop monospaced fonts through the plain AppKit call until stopped
    nonisolated private static func churn(threads: Int, nils: Counter) -> () -> Void {
        let stop = Flag(), done = DispatchSemaphore(value: 0)
        for t in 0..<threads {
            DispatchQueue.global(qos: .userInitiated).async {
                var i = t * 7
                while !stop.isSet {
                    autoreleasepool {
                        let (size, weight, kind) = pick(i)
                        if MonoFonts.appKit(size, weight, kind) == nil { nils.add() }
                    }
                    i += 1
                }
                done.signal()
            }
        }
        return { stop.set(); for _ in 0..<threads { done.wait() } }
    }

    static func run() -> Never {
        var fails: [String] = []
        var log: [String] = []
        func check(_ ok: Bool, _ what: String) { if !ok { fails.append(what) } }
        func finish() -> Never {
            let ok = fails.isEmpty
            FileHandle.standardError.write(Data(((ok ? "FONTS_OK " : "FONTS_FAIL ") + log.joined(separator: " ")
                + (ok ? "" : " failures=[" + fails.joined(separator: "; ") + "]") + "\n").utf8))
            exit(ok ? 0 : 1)
        }

        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 40, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { fails.append("no bitmap"); finish() }
        func draw(_ f: NSFont) {
            NSAttributedString(string: "C0007.MP4 · 4K", attributes: [.font: f, .foregroundColor: NSColor.secondaryLabelColor]).draw(at: .zero)
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx

        // A) The old way under load (before anything is kept)
        do {
            let bgNils = Counter(), stopChurn = churn(threads: 4, nils: bgNils)
            var calls = 0, rawNils = 0, i = 0
            let until = Date().addingTimeInterval(2)
            while Date() < until {
                autoreleasepool {
                    let (size, weight, kind) = pick(i)
                    if let f = MonoFonts.appKit(size, weight, kind) { draw(f) } else { rawNils += 1 }   // the old code drew the nil
                    calls += 1
                }
                i += 1
            }
            stopChurn()
            log.append("old: calls=\(calls) rawNils=\(rawNils) bgNils=\(bgNils.value)")
        }

        // 1) Kept fonts are reused
        check(Typo.osd(10, .medium) === Typo.osd(10, .medium), "osd font not reused")
        check(Typo.number(12) === Typo.number(12, .regular), "number font not reused")
        check(Theme.mono(12) === Typo.number(12), "Theme.mono and Typo.number differ")
        check(Typo.metric(29) === Typo.osd(29, .semibold), "metric and osd semibold differ")
        check(Typo.osd(10, .medium) !== Typo.osd(10, .semibold), "different weights share a font")

        // 2) Same fonts AppKit makes
        let cases: [(CGFloat, NSFont.Weight, MonoFonts.Kind)] = [
            (9.5, .medium, .mono), (10, .medium, .mono), (11.5, .medium, .mono), (10.5, .semibold, .mono), (11, .regular, .mono),
            (29, .semibold, .mono), (12, .regular, .digits), (11.5, .medium, .digits), (46, .semibold, .digits),
        ]
        for (size, weight, kind) in cases {
            let kept = MonoFonts.font(size, weight, kind)
            guard let plain = MonoFonts.make(size, weight, kind) else { fails.append("AppKit made no font for \(size)"); continue }
            check(kept.fontName == plain.fontName, "font name \(kept.fontName) ≠ \(plain.fontName) at \(size)")
            check(kept.pointSize == size, "size \(kept.pointSize) ≠ \(size)")
            if kind == .mono { check(kept.isFixedPitch, "not monospaced at \(size)") }
        }

        // 3) Retry, then fallback
        var calls = 0
        let flaky: MonoFonts.Factory = { s, w, k in calls += 1; return calls < 3 ? nil : MonoFonts.appKit(s, w, k) }
        check(MonoFonts.make(10, .medium, .mono, factory: flaky)?.pointSize == 10 && calls == 3, "retry: calls=\(calls)")
        calls = 0
        let broken: MonoFonts.Factory = { _, _, _ in calls += 1; return nil }
        check(MonoFonts.make(10, .medium, .mono, factory: broken, attempts: 4) == nil && calls == 4, "gives up: calls=\(calls)")
        check(MonoFonts.fallback(10, .medium, .mono).pointSize == 10 && MonoFonts.fallback(11, .semibold, .digits).pointSize == 11, "fallback size")

        // 3b) A new size + weight really is kept (a version that stopped keeping fonts would fail here), and odd sizes
        //     can't grow the set without bound
        let k0 = MonoFonts.keptCount
        let fresh = Typo.osd(13.25, .light)
        check(fresh.pointSize == 13.25 && MonoFonts.keptCount == k0 + 1, "new font not kept (\(k0) → \(MonoFonts.keptCount))")
        check(Typo.osd(13.25, .light) === fresh && Typo.osd(13.3, .light) === fresh && MonoFonts.keptCount == k0 + 1, "kept font not reused")
        check(MonoFonts.font(.nan, .light, .mono).pointSize == 12 && MonoFonts.font(-3, .light, .mono) === MonoFonts.font(.nan, .light, .mono),
              "odd sizes not normalised")

        // B) The new way under the same load
        let before = MonoFonts.keptCount
        for i in 0..<(sizes.count * weights.count * 3) { let (size, weight, kind) = pick(i); _ = MonoFonts.font(size, weight, kind) }
        let warmed = MonoFonts.keptCount
        let bgNils = Counter(), stopChurn = churn(threads: 4, nils: bgNils)
        var draws = 0, nilFonts = 0, i = 0
        let until = Date().addingTimeInterval(3)
        while Date() < until {
            autoreleasepool {
                let (size, weight, kind) = pick(i)
                let f = kind == .digits ? Typo.number(size, weight) : Typo.osd(size, weight)
                if f.pointSize != size { nilFonts += 1 } else { draw(f) }   // a nil font would read 0 here
                draws += 1
            }
            i += 1
        }
        stopChurn()
        check(nilFonts == 0, "\(nilFonts) nil fonts on the main thread")
        check(MonoFonts.keptCount == warmed, "kept fonts grew during the run: \(warmed) → \(MonoFonts.keptCount)")
        log.append("new: draws=\(draws) nilFonts=\(nilFonts) bgNils=\(bgNils.value) kept=\(before)→\(warmed)")
        finish()

    }
}

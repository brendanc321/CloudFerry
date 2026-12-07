import AppKit
import QuartzCore

// The illustration on each welcome-tour card (WelcomeTour.swift). Every element is a small view that draws itself,
// so snapshots and Reduce Motion show the finished picture; when motion is allowed, Core Animation plays a short
// entrance and a quiet loop on top (opacity / transform / a reveal mask only — nothing is re-laid out per frame).

/// One drawn element of an illustration
@MainActor
final class ArtSprite: NSView {
    private let drawer: @MainActor (NSRect) -> Void
    init(_ drawer: @escaping @MainActor (NSRect) -> Void) {
        self.drawer = drawer
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { drawer(bounds) }
}

@MainActor
final class TourArtView: NSView {
    enum Kind: CaseIterable { case speed, browse, share, accounts, organize, cards }
    let kind: Kind
    /// Design canvas, centred in the stage
    static let canvas = NSSize(width: 600, height: 190)
    private var items: [(ArtSprite, NSRect)] = []
    private var plans: [@MainActor (CFTimeInterval) -> Void] = []
    private(set) var running = false

    init(kind: Kind) {
        self.kind = kind
        super.init(frame: .zero)
        wantsLayer = true
        switch kind {
        case .speed: buildSpeed()
        case .browse: buildBrowse()
        case .share: buildShare()
        case .accounts: buildAccounts()
        case .organize: buildOrganize()
        case .cards: buildCards()
        }
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        let ox = ((bounds.width - Self.canvas.width) / 2).rounded(), oy = ((bounds.height - Self.canvas.height) / 2).rounded()
        for (s, r) in items { s.frame = r.offsetBy(dx: ox, dy: oy) }
    }

    /// Plays the entrance and the loop (nothing when `animated` is false: the still picture is the end state)
    func start(animated: Bool) {
        guard animated, !running else { return }
        running = true
        layoutSubtreeIfNeeded()
        let t0 = CACurrentMediaTime() + 0.05
        for p in plans { p(t0) }
    }
    func stop() {
        running = false
        for (s, _) in items { s.layer?.removeAllAnimations(); s.layer?.mask = nil }
    }

    @discardableResult
    private func sprite(_ r: NSRect, _ draw: @escaping @MainActor (NSRect) -> Void) -> ArtSprite {
        let s = ArtSprite(draw)
        addSubview(s)
        items.append((s, r))
        return s
    }

    // MARK: Motion helpers

    private static let ease = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)

    /// Fade + rise in
    private func enter(_ s: ArtSprite, delay: Double, dy: CGFloat = 8, dx: CGFloat = 0) {
        plans.append { [weak s] t0 in
            guard let l = s?.layer else { return }
            let o = CABasicAnimation(keyPath: "opacity"); o.fromValue = 0; o.toValue = 1
            let t = CABasicAnimation(keyPath: "transform")
            // Starts a little below (dy) / beside (dx) its place
            t.fromValue = NSValue(caTransform3D: CATransform3DMakeTranslation(dx, dy * Self.downSign(l), 0))
            t.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            let g = CAAnimationGroup(); g.animations = [o, t]
            g.duration = 0.55; g.timingFunction = Self.ease
            g.beginTime = t0 + delay; g.fillMode = .backwards
            l.add(g, forKey: "cf.enter")
        }
    }
    /// A repeating keyframe loop
    private func loop(_ s: ArtSprite, _ keyPath: String, _ values: [Any], _ times: [Double], cycle: Double, delay: Double = 0.6) {
        plans.append { [weak s] t0 in
            guard let l = s?.layer else { return }
            let a = CAKeyframeAnimation(keyPath: keyPath)
            a.values = values; a.keyTimes = times.map { NSNumber(value: $0) }
            a.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: max(1, values.count - 1))
            a.duration = cycle; a.repeatCount = .infinity
            a.beginTime = t0 + delay; a.fillMode = .backwards
            l.add(a, forKey: "cf.loop." + keyPath)
        }
    }
    /// Scale about the sprite's centre (view layers anchor at a corner)
    private func scaleLoop(_ s: ArtSprite, _ scales: [CGFloat], _ times: [Double], cycle: Double, delay: Double = 0.6) {
        plans.append { [weak s] t0 in
            guard let s, let l = s.layer else { return }
            let w = l.bounds.width, h = l.bounds.height
            let dx = w * (0.5 - l.anchorPoint.x), dy = h * (0.5 - l.anchorPoint.y)
            let values = scales.map { k -> NSValue in
                var t = CATransform3DMakeTranslation(dx, dy, 0)
                t = CATransform3DScale(t, k, k, 1)
                return NSValue(caTransform3D: CATransform3DTranslate(t, -dx, -dy, 0))
            }
            let a = CAKeyframeAnimation(keyPath: "transform")
            a.values = values; a.keyTimes = times.map { NSNumber(value: $0) }
            a.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: max(1, values.count - 1))
            a.duration = cycle; a.repeatCount = .infinity
            a.beginTime = t0 + delay; a.fillMode = .backwards
            l.add(a, forKey: "cf.scale")
        }
    }
    /// Reveal from the left with a mask (bars filling up); `fill` = share of the cycle spent filling
    private func revealLoop(_ s: ArtSprite, cycle: Double, fill: Double, delay: Double) {
        plans.append { [weak s] t0 in
            guard let l = s?.layer else { return }
            let m = CALayer()
            m.backgroundColor = NSColor.black.cgColor
            m.anchorPoint = .zero
            m.frame = l.bounds
            l.mask = m
            let w = l.bounds.width
            let a = CAKeyframeAnimation(keyPath: "bounds.size.width")
            a.values = [0, w, w]; a.keyTimes = [0, NSNumber(value: fill), 1]
            a.timingFunctions = [CAMediaTimingFunction(controlPoints: 0.35, 0.1, 0.25, 1), CAMediaTimingFunction(name: .linear)]
            a.duration = cycle; a.repeatCount = .infinity
            a.beginTime = t0 + delay; a.fillMode = .backwards
            m.add(a, forKey: "cf.reveal")
        }
    }
    private func shift(_ x: CGFloat, _ y: CGFloat) -> NSValue { NSValue(caTransform3D: CATransform3DMakeTranslation(x, y, 0)) }

    // MARK: 1 · Speed — parallel lanes filling up, a live meter

    private func buildSpeed() {
        let files = [("photo", "IMG_0412.HEIC"), ("film", "A001_C012.MOV"), ("photo", "IMG_0413.HEIC"), ("doc.richtext", "Script_v3.pdf"), ("film", "C0007.MP4")]
        let fracs: [CGFloat] = [1.0, 0.78, 0.92, 0.6, 0.86]
        let cycles = [2.3, 3.0, 2.6, 3.5, 2.8]
        let barW: CGFloat = 300
        for (i, f) in files.enumerated() {
            let y = CGFloat(4 + i * 37)
            let row = sprite(NSRect(x: 0, y: y, width: 340, height: 30)) { _ in
                Art.tile(NSRect(x: 0, y: 2, width: 26, height: 26), symbol: f.0, tint: Theme.accent)
                Art.text(f.1, at: NSPoint(x: 36, y: 1), font: Typo.osd(10.5, .medium), color: .secondaryLabelColor)
                Art.fill(NSRect(x: 36, y: 19, width: barW, height: 7), Theme.controlFill, cut: 2)
            }
            enter(row, delay: Double(i) * 0.07)
            let bar = sprite(NSRect(x: 36, y: y + 19, width: (barW * fracs[i]).rounded(), height: 7)) { r in
                Art.segments(r, color: Theme.accent)
            }
            revealLoop(bar, cycle: cycles[i], fill: 0.72, delay: 0.25 + Double(i) * 0.12)
            if fracs[i] >= 1 {
                let done = sprite(NSRect(x: 36 + barW - 14, y: y - 1, width: 14, height: 14)) { r in
                    Art.symbol("checkmark.circle.fill", in: r, size: 11, color: Theme.accent)
                }
                loop(done, "opacity", [0, 0, 1, 1, 0], [0, 0.7, 0.76, 0.96, 1], cycle: cycles[i], delay: 0.25)
            }
        }
        // Meter
        let meter = sprite(NSRect(x: 382, y: 2, width: 218, height: 186)) { _ in
            Art.osd("↑ " + L("上传", "Upload"), at: NSPoint(x: 2, y: 4), size: 10, color: .tertiaryLabelColor)
            let big = NSAttributedString(string: "118", attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 46, weight: .semibold), .foregroundColor: NSColor.labelColor])
            big.draw(at: NSPoint(x: 0, y: 16))
            Art.osd("MB/s", at: NSPoint(x: big.size().width + 6, y: 50), size: 11, color: Theme.accent)
            Art.fill(NSRect(x: 2, y: 128, width: 200, height: 1), Theme.hairline, cut: 0)
            let n = NSAttributedString(string: "32×", attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 22, weight: .semibold), .foregroundColor: Theme.accent])
            n.draw(at: NSPoint(x: 0, y: 140))
            Art.text(L("个文件同时传", "files at once"), at: NSPoint(x: n.size().width + 8, y: 148), font: .systemFont(ofSize: 12, weight: .medium), color: .secondaryLabelColor)
        }
        enter(meter, delay: 0.2, dy: 0, dx: 10)
        // LED level meter under the number
        let levels: [CGFloat] = [0.35, 0.5, 0.42, 0.66, 0.58, 0.8, 0.72, 0.9, 0.84, 1.0, 0.78, 0.92, 0.7, 0.86, 0.62, 0.74, 0.55, 0.68]
        for (i, k) in levels.enumerated() {
            let h = (40 * k).rounded()
            let b = sprite(NSRect(x: 384 + CGFloat(i) * 11, y: 118 - h, width: 7, height: h)) { r in
                Art.segments(r, color: Theme.accent.withAlphaComponent(0.35 + 0.6 * k), seg: 3, gap: 1.5, vertical: true)
            }
            let c = 1.1 + Double(i % 5) * 0.23
            loop(b, "opacity", [1, 0.45, 1], [0, 0.5, 1], cycle: c, delay: 0.4 + Double(i) * 0.05)
        }
    }

    // MARK: 2 · Browse — a Finder-like grid, Space opens a preview

    private func buildBrowse() {
        let win = sprite(NSRect(x: 0, y: 0, width: 372, height: 190)) { r in
            Art.fill(r, Theme.controlFill, cut: 9)
            for (i, c) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
                c.withAlphaComponent(0.75).setFill()
                NSBezierPath(ovalIn: NSRect(x: 12 + CGFloat(i) * 13, y: 9, width: 8, height: 8)).fill()
            }
            Art.text(L("我的云端硬盘", "My Drive") + "  ›  2026  ›  11.25", at: NSPoint(x: 62, y: 6), font: Typo.osd(10, .medium), color: .secondaryLabelColor)
            Art.fill(NSRect(x: 0, y: 26, width: r.width, height: 1), Theme.hairline, cut: 0)
        }
        enter(win, delay: 0)
        let items: [(String, String)] = [("folder", "Day 1"), ("photo", "IMG_0412"), ("video", "C0007.MP4"), ("photo", "IMG_0413"),
                                         ("folder", "Raw"), ("video", "A001_C012"), ("doc", "Notes.pdf"), ("photo", "IMG_0414")]
        for (i, it) in items.enumerated() {
            let col = i % 4, row = i / 4
            let selected = i == 2
            let s = sprite(NSRect(x: 16 + CGFloat(col) * 88, y: 38 + CGFloat(row) * 76, width: 76, height: 70)) { r in
                let box = NSRect(x: 0, y: 0, width: r.width, height: 48)
                Art.thumbnail(box, kind: it.0, seed: i)
                if selected { Art.stroke(box.insetBy(dx: -1.5, dy: -1.5), Theme.accent, cut: 6, width: 2) }
                let cap = NSRect(x: 0, y: 53, width: r.width, height: 15)
                if selected { Art.fill(cap.insetBy(dx: 2, dy: 0), Theme.accent, cut: 3) }
                Art.text(it.1, in: cap, font: Typo.osd(9.5, .medium), color: selected ? Theme.onAccent : .secondaryLabelColor, align: .center)
            }
            enter(s, delay: 0.08 + Double(i) * 0.04, dy: 6)
        }
        // Quick Look-style preview
        let preview = sprite(NSRect(x: 390, y: 4, width: 210, height: 142)) { r in
            Art.fill(r, NSColor(srgbRed: 0.06, green: 0.07, blue: 0.08, alpha: 1), cut: 9)
            let frame = NSRect(x: 8, y: 8, width: r.width - 16, height: 102)
            NSGradient(colors: [NSColor(srgbRed: 0.10, green: 0.32, blue: 0.36, alpha: 1), NSColor(srgbRed: 0.16, green: 0.14, blue: 0.24, alpha: 1)])?
                .draw(in: Art.chamfer(frame, 5), angle: -35)
            // A horizon and a sun, so it reads as footage
            NSColor(white: 1, alpha: 0.18).setFill()
            let hills = NSBezierPath()
            hills.move(to: NSPoint(x: frame.minX, y: frame.maxY)); hills.line(to: NSPoint(x: frame.minX, y: frame.maxY - 26))
            hills.curve(to: NSPoint(x: frame.midX, y: frame.maxY - 22), controlPoint1: NSPoint(x: frame.minX + 40, y: frame.maxY - 52), controlPoint2: NSPoint(x: frame.midX - 30, y: frame.maxY - 14))
            hills.curve(to: NSPoint(x: frame.maxX, y: frame.maxY - 40), controlPoint1: NSPoint(x: frame.midX + 40, y: frame.maxY - 34), controlPoint2: NSPoint(x: frame.maxX - 30, y: frame.maxY - 52))
            hills.line(to: NSPoint(x: frame.maxX, y: frame.maxY)); hills.close(); hills.fill()
            Art.symbol("play.circle.fill", in: NSRect(x: frame.midX - 16, y: frame.midY - 16, width: 32, height: 32), size: 28, color: NSColor(white: 1, alpha: 0.92))
            NSColor(white: 1, alpha: 0.18).setFill(); NSRect(x: 10, y: 118, width: r.width - 20, height: 2).fill()
            Theme.accent.setFill(); NSRect(x: 10, y: 118, width: (r.width - 20) * 0.38, height: 2).fill()
            Art.text("C0007.MP4 · 4K · 00:01:24", at: NSPoint(x: 10, y: 124), font: Typo.osd(9.5, .medium), color: NSColor(white: 1, alpha: 0.7))
        }
        loop(preview, "opacity", [0, 0, 1, 1, 0], [0, 0.22, 0.3, 0.9, 1], cycle: 4.2, delay: 0.5)
        scaleLoop(preview, [0.9, 0.9, 1, 1, 0.97], [0, 0.22, 0.32, 0.9, 1], cycle: 4.2, delay: 0.5)
        let key = sprite(NSRect(x: 440, y: 158, width: 110, height: 28)) { r in
            Art.fill(NSRect(x: 0, y: 2, width: r.width, height: r.height - 2), Theme.hairline, cut: 6)
            Art.fill(NSRect(x: 0, y: 0, width: r.width, height: r.height - 3), Theme.controlFillHover, cut: 6)
            Art.text("␣  " + L("空格", "Space").uppercased(), in: NSRect(x: 0, y: 6, width: r.width, height: 16), font: Typo.osd(10.5, .semibold), color: .labelColor, align: .center)
        }
        scaleLoop(key, [1, 1, 0.9, 1, 1], [0, 0.14, 0.19, 0.26, 1], cycle: 4.2, delay: 0.5)
    }

    // MARK: 3 · Sharing — a folder shared with people, Shared with me, a copied link

    private func buildShare() {
        let inbox = sprite(NSRect(x: 0, y: 10, width: 214, height: 112)) { r in
            Art.fill(r, Theme.controlFill, cut: 8)
            Art.tile(NSRect(x: 12, y: 12, width: 28, height: 28), symbol: "person.2.fill", tint: Theme.accent)
            Art.text(L("与我共享", "Shared with me"), in: NSRect(x: 48, y: 18, width: r.width - 56, height: 18), font: .systemFont(ofSize: 12.5, weight: .semibold), color: .labelColor)
            for (i, n) in ["Brief_final.pdf", "Moodboard.key", "Selects / 214"].enumerated() {
                let y = 52 + CGFloat(i) * 19
                Art.symbol(i == 2 ? "folder.fill" : "doc.fill", in: NSRect(x: 14, y: y, width: 14, height: 14), size: 10.5, color: .tertiaryLabelColor)
                Art.text(n, at: NSPoint(x: 34, y: y), font: Typo.osd(10, .medium), color: .secondaryLabelColor)
            }
        }
        enter(inbox, delay: 0, dy: 0, dx: -10)
        let link = sprite(NSRect(x: 0, y: 140, width: 262, height: 30)) { r in
            Art.fill(r, Theme.controlFill, cut: 7)
            Art.symbol("link", in: NSRect(x: 10, y: 8, width: 14, height: 14), size: 11.5, color: Theme.accent)
            Art.text("drive.google.com/drive/folders/1aF…", in: NSRect(x: 30, y: 8, width: r.width - 40, height: 14), font: Typo.osd(10, .medium), color: .secondaryLabelColor)
        }
        enter(link, delay: 0.15)
        let copied = sprite(NSRect(x: 270, y: 144, width: 90, height: 22)) { r in
            _ = Art.pill(at: NSPoint(x: 0, y: 0), text: L("已拷贝", "Copied"), tint: .systemGreen, symbol: "checkmark", height: r.height)
        }
        loop(copied, "opacity", [0, 0, 1, 1, 0], [0, 0.3, 0.36, 0.86, 1], cycle: 3.6, delay: 0.6)
        // Folder → people
        let lines = sprite(NSRect(x: 344, y: 0, width: 132, height: 190)) { r in
            let from = NSPoint(x: 0, y: 92)
            let path = NSBezierPath()
            for y in [31.0, 91.0, 151.0] as [CGFloat] {
                path.move(to: from)
                path.curve(to: NSPoint(x: r.width, y: y), controlPoint1: NSPoint(x: 60, y: from.y), controlPoint2: NSPoint(x: 70, y: y))
            }
            path.lineWidth = 1.5
            path.setLineDash([4, 4], count: 2, phase: 0)
            Theme.accent.withAlphaComponent(0.55).setStroke()
            path.stroke()
        }
        enter(lines, delay: 0.25, dy: 0)
        loop(lines, "opacity", [1, 0.45, 1], [0, 0.5, 1], cycle: 2.4, delay: 0.9)
        let folder = sprite(NSRect(x: 256, y: 48, width: 88, height: 88)) { r in
            Art.fill(r, Theme.accent.withAlphaComponent(0.14), cut: 12)
            Art.symbol("folder.fill.badge.person.crop", in: r, size: 36, color: Theme.accent)
        }
        scaleLoop(folder, [1, 1.04, 1], [0, 0.5, 1], cycle: 2.4, delay: 0.9)
        let people: [(String, NSColor, String)] = [("A", .systemPink, L("可编辑", "Editor")), ("M", .systemBlue, L("可查看", "Viewer")), ("K", .systemOrange, L("可查看", "Viewer"))]
        for (i, p) in people.enumerated() {
            let s = sprite(NSRect(x: 476, y: 14 + CGFloat(i) * 60, width: 124, height: 34)) { _ in
                Art.avatar(NSRect(x: 0, y: 0, width: 34, height: 34), letter: p.0, color: p.1)
                Art.text(p.2, at: NSPoint(x: 44, y: 9), font: .systemFont(ofSize: 12, weight: .medium), color: .secondaryLabelColor)
            }
            enter(s, delay: 0.35 + Double(i) * 0.12, dy: 0, dx: 12)
        }
    }

    // MARK: 4 · Accounts — several accounts (switching), Shared drives next to My Drive

    private func buildAccounts() {
        let accounts: [(String, NSColor, String, String)] = [("Y", .systemTeal, "you@gmail.com", "2.1 TB"), ("S", .systemIndigo, "you@studio.com", "8.4 TB"), ("A", .systemOrange, "you@agency.com", "640 GB")]
        for (i, a) in accounts.enumerated() {
            let s = sprite(NSRect(x: 0, y: 12 + CGFloat(i) * 58, width: 252, height: 46)) { r in
                Art.fill(r, Theme.controlFill, cut: 8)
                Art.avatar(NSRect(x: 10, y: 9, width: 28, height: 28), letter: a.0, color: a.1)
                Art.text(a.2, at: NSPoint(x: 48, y: 7), font: Typo.osd(11.5, .medium), color: .labelColor)
                Art.osd(L("我的云端硬盘", "My Drive") + " · " + a.3, at: NSPoint(x: 48, y: 26), size: 9, color: .tertiaryLabelColor)
            }
            enter(s, delay: Double(i) * 0.1, dy: 0, dx: -12)
        }
        let ring = sprite(NSRect(x: -3, y: 9, width: 258, height: 52)) { r in
            Art.stroke(r.insetBy(dx: 1, dy: 1), Theme.accent, cut: 9, width: 1.5)
            Art.symbol("checkmark.circle.fill", in: NSRect(x: r.width - 26, y: 17, width: 16, height: 16), size: 13, color: Theme.accent)
        }
        // "Switch in one click": the selection walks down the list and back
        plans.append { [weak ring] t0 in
            guard let l = ring?.layer else { return }
            let a = CAKeyframeAnimation(keyPath: "transform")
            let down = Self.downSign(l)
            a.values = [0, 0, 58, 58, 116, 116, 0].map { (y: CGFloat) in NSValue(caTransform3D: CATransform3DMakeTranslation(0, y * down, 0)) }
            a.keyTimes = [0, 0.22, 0.3, 0.55, 0.63, 0.9, 1]
            a.timingFunctions = Array(repeating: Self.ease, count: 6)
            a.duration = 6.5; a.repeatCount = .infinity
            a.beginTime = t0 + 0.8; a.fillMode = .backwards
            l.add(a, forKey: "cf.ring")
        }
        let head = sprite(NSRect(x: 290, y: 8, width: 310, height: 16)) { _ in
            Art.osd(L("共享云端硬盘", "Shared drives"), at: NSPoint(x: 0, y: 2), size: 10, color: Theme.accent)
        }
        enter(head, delay: 0.2, dy: 0)
        let drives: [(String, String, String)] = [("externaldrive.fill", L("我的云端硬盘", "My Drive"), "2.1 TB"), ("person.3.fill", L("市场部", "Marketing"), "4.8 TB"),
                                                  ("person.3.fill", L("后期制作", "Post-production"), "31 TB"), ("person.3.fill", L("归档", "Archive"), "12 TB")]
        for (i, d) in drives.enumerated() {
            let s = sprite(NSRect(x: 290, y: 32 + CGFloat(i) * 39, width: 310, height: 32)) { r in
                Art.fill(r, i == 0 ? Theme.accent.withAlphaComponent(0.12) : Theme.controlFill, cut: 6)
                Art.tile(NSRect(x: 6, y: 5, width: 22, height: 22), symbol: d.0, tint: i == 0 ? Theme.accent : .secondaryLabelColor)
                Art.text(d.1, in: NSRect(x: 38, y: 8, width: r.width - 110, height: 16), font: .systemFont(ofSize: 12, weight: .medium), color: .labelColor)
                Art.text(d.2, in: NSRect(x: r.width - 74, y: 9, width: 64, height: 14), font: Typo.osd(10, .medium), color: .tertiaryLabelColor, align: .right)
            }
            enter(s, delay: 0.3 + Double(i) * 0.08, dy: 0, dx: 12)
        }
    }
    /// +1 when a positive y translation moves the layer down on screen (its superlayers flip geometry), −1 otherwise
    static func downSign(_ l: CALayer) -> CGFloat {
        var flipped = false
        var cur = l.superlayer
        while let c = cur { if c.isGeometryFlipped { flipped.toggle() }; cur = c.superlayer }
        return flipped ? 1 : -1
    }

    // MARK: 5 · Organize — duplicates, big files, junk → Drive's Trash

    private func buildOrganize() {
        let rows: [(String, String, String, NSColor)] = [
            ("doc.on.doc", "IMG_0412.JPG", L("重复文件", "Duplicates") + " ×3", Theme.accent),
            ("film", "A001_C014.MOV", "48.2 GB", .systemOrange),
            ("doc", ".DS_Store", L("系统杂项", "Junk files"), .secondaryLabelColor),
        ]
        let cycle = 5.2
        for (i, row) in rows.enumerated() {
            let s = sprite(NSRect(x: 0, y: 14 + CGFloat(i) * 58, width: 336, height: 44)) { r in
                Art.fill(r, Theme.controlFill, cut: 8)
                Art.tile(NSRect(x: 9, y: 8, width: 28, height: 28), symbol: row.0, tint: row.3 == .secondaryLabelColor ? .secondaryLabelColor : row.3)
                Art.text(row.1, in: NSRect(x: 46, y: 14, width: 150, height: 16), font: Typo.osd(11.5, .medium), color: .labelColor)
                let w = Art.pillWidth(row.2, height: 20)
                _ = Art.pill(at: NSPoint(x: r.width - 10 - w, y: 12), text: row.2, tint: row.3, symbol: nil, height: 20)
            }
            enter(s, delay: Double(i) * 0.1)
            let a = 0.16 + Double(i) * 0.13
            loop(s, "transform", [shift(0, 0), shift(0, 0), shift(150, 0), shift(150, 0), shift(0, 0), shift(0, 0)],
                 [0, a, a + 0.1, 0.84, 0.85, 1], cycle: cycle, delay: 0.9)
            loop(s, "opacity", [1, 1, 0, 0, 0, 1], [0, a, a + 0.1, 0.84, 0.88, 1], cycle: cycle, delay: 0.9)
            let arrow = sprite(NSRect(x: 352, y: 26 + CGFloat(i) * 58, width: 60, height: 20)) { r in
                Art.symbol("chevron.forward.2", in: NSRect(x: 0, y: 0, width: 20, height: r.height), size: 12, color: .tertiaryLabelColor)
                Art.symbol("chevron.forward.2", in: NSRect(x: 22, y: 0, width: 20, height: r.height), size: 12, color: NSColor.tertiaryLabelColor.withAlphaComponent(0.4))
            }
            enter(arrow, delay: 0.3 + Double(i) * 0.1, dy: 0, dx: -6)
        }
        let trash = sprite(NSRect(x: 436, y: 22, width: 128, height: 112)) { r in
            Art.fill(r, Theme.controlFill, cut: 12)
            Art.symbol("trash.fill", in: NSRect(x: 0, y: 12, width: r.width, height: 60), size: 40, color: Theme.accent)
            Art.text(L("回收站", "Trash"), in: NSRect(x: 0, y: 80, width: r.width, height: 18), font: .systemFont(ofSize: 12.5, weight: .semibold), color: .labelColor, align: .center)
        }
        scaleLoop(trash, [1, 1, 1.07, 1, 1.07, 1, 1.07, 1, 1], [0, 0.26, 0.3, 0.36, 0.43, 0.49, 0.56, 0.62, 1], cycle: cycle, delay: 0.9)
        let note = sprite(NSRect(x: 400, y: 146, width: 200, height: 30)) { r in
            Art.symbol("arrow.uturn.backward.circle", in: NSRect(x: 0, y: 7, width: 16, height: 16), size: 12, color: .secondaryLabelColor)
            Art.text(L("30 天内可恢复", "Restore within 30 days"), in: NSRect(x: 22, y: 7, width: r.width - 22, height: 16), font: .systemFont(ofSize: 11.5, weight: .medium), color: .secondaryLabelColor)
        }
        enter(note, delay: 0.5, dy: 0)
    }

    // MARK: 6 · Cards — card → Drive, checked, "safe to format"

    private func buildCards() {
        let card = sprite(NSRect(x: 30, y: 4, width: 104, height: 118)) { r in
            Art.fill(NSRect(x: 8, y: 0, width: 88, height: 88), Theme.controlFill, cut: 12)
            Art.symbol("sdcard.fill", in: NSRect(x: 8, y: 0, width: 88, height: 88), size: 38, color: .labelColor)
            Art.text("A001 · 256 GB", in: NSRect(x: 0, y: 96, width: r.width, height: 14), font: Typo.osd(10, .medium), color: .secondaryLabelColor, align: .center)
        }
        enter(card, delay: 0, dy: 0, dx: -10)
        let cloud = sprite(NSRect(x: 466, y: 4, width: 104, height: 118)) { r in
            Art.fill(NSRect(x: 8, y: 0, width: 88, height: 88), Theme.accent.withAlphaComponent(0.14), cut: 12)
            Art.symbol("cloud.fill", in: NSRect(x: 8, y: 0, width: 88, height: 88), size: 38, color: Theme.accent)
            Art.text("Google Drive", in: NSRect(x: 0, y: 96, width: r.width, height: 14), font: Typo.osd(10, .medium), color: .secondaryLabelColor, align: .center)
        }
        enter(cloud, delay: 0.1, dy: 0, dx: 10)
        for i in 0..<11 {
            let d = sprite(NSRect(x: 156 + CGFloat(i) * 26, y: 42, width: 10, height: 10)) { r in
                Theme.accent.setFill()
                Art.chamfer(r.insetBy(dx: 1.5, dy: 1.5), 2).fill()
            }
            loop(d, "opacity", [0.18, 1, 0.18], [0, 0.15, 0.5], cycle: 1.4, delay: 0.3 + Double(i) * 0.09)
        }
        let path = sprite(NSRect(x: 30, y: 128, width: 540, height: 14)) { r in
            Art.text("2026.11.25 Brand Film / Day 1 / Cam A", at: NSPoint(x: 0, y: 0), font: Typo.osd(10, .medium), color: .secondaryLabelColor)
            Art.text("100%", in: NSRect(x: r.width - 60, y: 0, width: 60, height: 14), font: Typo.osd(10, .semibold), color: Theme.accent, align: .right)
        }
        enter(path, delay: 0.2, dy: 0)
        _ = sprite(NSRect(x: 30, y: 146, width: 540, height: 9)) { r in Art.fill(r, Theme.controlFill, cut: 2) }
        let bar = sprite(NSRect(x: 30, y: 146, width: 540, height: 9)) { r in Art.segments(r, color: Theme.accent) }
        let cycle = 5.6
        revealLoop(bar, cycle: cycle, fill: 0.55, delay: 0.3)
        let verified = L("已校验 · 可放心格式化", "Verified · safe to format")
        let w = Art.pillWidth(verified, height: 24, symbol: true)
        let badge = sprite(NSRect(x: 570 - w, y: 164, width: w, height: 24)) { r in
            _ = Art.pill(at: .zero, text: verified, tint: .systemGreen, symbol: "checkmark.seal.fill", height: r.height)
        }
        loop(badge, "opacity", [0, 0, 1, 1, 0], [0, 0.57, 0.62, 0.95, 1], cycle: cycle, delay: 0.3)
        scaleLoop(badge, [0.9, 0.9, 1.04, 1, 1], [0, 0.57, 0.63, 0.68, 1], cycle: cycle, delay: 0.3)
    }
}

// MARK: - Drawing helpers (flipped coordinates; dynamic colours resolve for the view being drawn)

@MainActor
enum Art {
    static func chamfer(_ r: NSRect, _ c0: CGFloat) -> NSBezierPath {
        let c = min(c0, r.width / 3, r.height / 3)
        let p = NSBezierPath()
        guard c > 0 else { p.appendRect(r); return p }
        p.move(to: NSPoint(x: r.minX + c, y: r.minY))
        p.line(to: NSPoint(x: r.maxX - c, y: r.minY)); p.line(to: NSPoint(x: r.maxX, y: r.minY + c))
        p.line(to: NSPoint(x: r.maxX, y: r.maxY - c)); p.line(to: NSPoint(x: r.maxX - c, y: r.maxY))
        p.line(to: NSPoint(x: r.minX + c, y: r.maxY)); p.line(to: NSPoint(x: r.minX, y: r.maxY - c))
        p.line(to: NSPoint(x: r.minX, y: r.minY + c)); p.close()
        return p
    }
    static func fill(_ r: NSRect, _ color: NSColor, cut: CGFloat = 6) {
        color.setFill(); chamfer(r, cut).fill()
    }
    static func stroke(_ r: NSRect, _ color: NSColor, cut: CGFloat = 6, width: CGFloat = 1) {
        color.setStroke()
        let p = chamfer(r, cut); p.lineWidth = width; p.stroke()
    }
    /// SF Symbol in one colour, centred in the rect (template tinting keeps knock-outs like the ✓ in checkmark.circle.fill)
    static func symbol(_ name: String, in r: NSRect, size: CGFloat, color: NSColor, weight: NSFont.Weight = .medium) {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)
                ?? NSImage(systemSymbolName: "doc.fill", accessibilityDescription: nil),
              let img = base.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: weight)) else { return }
        let s = img.size
        let solid = color.usingColorSpace(.sRGB) ?? color   // resolve the dynamic colour for the view being drawn now
        let tinted = NSImage(size: s, flipped: false) { b in
            img.draw(in: b)
            solid.set()
            b.fill(using: .sourceAtop)
            return true
        }
        tinted.draw(in: NSRect(x: (r.midX - s.width / 2).rounded(), y: (r.midY - s.height / 2).rounded(), width: s.width, height: s.height),
                    from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
    static func text(_ s: String, at p: NSPoint, font: NSFont, color: NSColor) {
        NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color]).draw(at: p)
    }
    /// One line, truncated to the rect
    static func text(_ s: String, in r: NSRect, font: NSFont, color: NSColor, align: NSTextAlignment = .left) {
        let ps = NSMutableParagraphStyle(); ps.alignment = align; ps.lineBreakMode = .byTruncatingTail
        NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: ps])
            .draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
    /// Uppercase monospaced label with tracking (the app's OSD style)
    static func osd(_ s: String, at p: NSPoint, size: CGFloat, color: NSColor) {
        osdString(s, color: color, size: size).draw(at: p)
    }
    static func tile(_ r: NSRect, symbol: String, tint: NSColor) {
        fill(r, Theme.iconTile, cut: max(3, r.width * 0.2))
        self.symbol(symbol, in: r, size: r.width * 0.46, color: tint)
    }
    /// LED segments filling the rect (horizontal, or stacked bottom-up when vertical)
    static func segments(_ r: NSRect, color: NSColor, seg: CGFloat = 4, gap: CGFloat = 1.5, vertical: Bool = false) {
        color.setFill()
        if vertical {
            var y = r.maxY
            while y > r.minY + 0.5 {
                let h = min(seg, y - r.minY)
                NSRect(x: r.minX, y: y - h, width: r.width, height: h).fill()
                y -= seg + gap
            }
        } else {
            var x = r.minX
            while x < r.maxX - 0.5 {
                NSRect(x: x, y: r.minY, width: min(seg, r.maxX - x), height: r.height).fill()
                x += seg + gap
            }
        }
    }
    private static func pillFont(_ height: CGFloat) -> NSFont { .systemFont(ofSize: height >= 24 ? 11.5 : 11, weight: .semibold) }
    static func pillWidth(_ text: String, height: CGFloat, symbol: Bool = false) -> CGFloat {
        let w = NSAttributedString(string: text, attributes: [.font: pillFont(height)]).size().width
        return ceil(w + 20 + (symbol ? 16 : 0))
    }
    /// Tinted capsule; returns its width
    static func pill(at p: NSPoint, text: String, tint: NSColor, symbol: String?, height: CGFloat) -> CGFloat {
        let w = pillWidth(text, height: height, symbol: symbol != nil)
        let r = NSRect(x: p.x, y: p.y, width: w, height: height)
        fill(r, tint.withAlphaComponent(0.16), cut: 5)
        var x = r.minX + 10
        if let symbol {
            self.symbol(symbol, in: NSRect(x: x, y: r.minY, width: 12, height: height), size: 10.5, color: tint, weight: .bold)
            x += 16
        }
        let f = pillFont(height)
        let s = NSAttributedString(string: text, attributes: [.font: f, .foregroundColor: tint])
        s.draw(at: NSPoint(x: x, y: r.minY + (height - s.size().height) / 2))
        return w
    }
    static func avatar(_ r: NSRect, letter: String, color: NSColor) {
        color.withAlphaComponent(0.9).setFill()
        NSBezierPath(ovalIn: r).fill()
        let s = NSAttributedString(string: letter, attributes: [.font: NSFont.systemFont(ofSize: r.height * 0.44, weight: .bold), .foregroundColor: NSColor.white])
        let z = s.size()
        s.draw(at: NSPoint(x: r.midX - z.width / 2, y: r.midY - z.height / 2))
    }
    /// A file thumbnail in the Browse grid: folders and documents as icons, photos and videos as little pictures
    static func thumbnail(_ r: NSRect, kind: String, seed: Int) {
        switch kind {
        case "folder":
            fill(r, Theme.iconTile, cut: 6)
            symbol("folder.fill", in: r, size: 24, color: Theme.accent)
        case "doc":
            fill(r, Theme.iconTile, cut: 6)
            symbol("doc.text.fill", in: r, size: 22, color: .secondaryLabelColor)
        default:
            let palettes: [(NSColor, NSColor)] = [
                (NSColor(srgbRed: 0.93, green: 0.62, blue: 0.38, alpha: 1), NSColor(srgbRed: 0.45, green: 0.30, blue: 0.52, alpha: 1)),
                (NSColor(srgbRed: 0.30, green: 0.62, blue: 0.78, alpha: 1), NSColor(srgbRed: 0.12, green: 0.25, blue: 0.40, alpha: 1)),
                (NSColor(srgbRed: 0.44, green: 0.72, blue: 0.52, alpha: 1), NSColor(srgbRed: 0.16, green: 0.32, blue: 0.30, alpha: 1)),
            ]
            let p = palettes[seed % palettes.count]
            NSGradient(colors: [p.0, p.1])?.draw(in: chamfer(r, 6), angle: -70)
            NSColor(white: 1, alpha: 0.22).setFill()
            let hill = NSBezierPath()
            hill.move(to: NSPoint(x: r.minX + 6, y: r.maxY)); hill.line(to: NSPoint(x: r.minX + r.width * 0.42, y: r.minY + r.height * 0.45))
            hill.line(to: NSPoint(x: r.minX + r.width * 0.62, y: r.minY + r.height * 0.7)); hill.line(to: NSPoint(x: r.minX + r.width * 0.78, y: r.minY + r.height * 0.55))
            hill.line(to: NSPoint(x: r.maxX - 6, y: r.maxY)); hill.close(); hill.fill()
            if kind == "video" {
                symbol("play.fill", in: r, size: 13, color: NSColor(white: 1, alpha: 0.9))
                text("4K", at: NSPoint(x: r.minX + 5, y: r.minY + 3), font: Typo.osd(8, .bold), color: NSColor(white: 1, alpha: 0.85))
            } else {
                NSColor(white: 1, alpha: 0.75).setFill()
                NSBezierPath(ovalIn: NSRect(x: r.maxX - 18, y: r.minY + 7, width: 8, height: 8)).fill()
            }
        }
    }
}

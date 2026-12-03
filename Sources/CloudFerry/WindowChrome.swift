import AppKit

// MARK: - Window chrome (v1.4)
//
// macOS 26+ look (Finder / Notes style): one floating Liquid Glass sidebar panel, the red/yellow/green
// window buttons sit inside it with even padding, and everything below them is laid out from the real
// button geometry instead of hard-coded offsets.
//
// How it works:
//  • An empty NSToolbar gives the titlebar the system's toolbar height, so AppKit itself places the
//    window buttons at the toolbar position (≈19 pt from the top-left) — exactly where a sidebar panel
//    inset 8 pt from the window edges wants them. No private view-hierarchy tweaking.
//  • The toolbar is empty, so the page area must not lose space to it: the content pane's safe area is
//    trimmed back to the height of a plain titlebar, so every page keeps its old position.
//  • The sidebar is a plain split item (not `sidebarWithViewController`): that stops AppKit from wrapping it
//    in a second, system-drawn glass column (which used to show as a darker strip plus a divider line
//    around our own panel). One backdrop is drawn behind both panes, so the panel floats over a seamless
//    background.
//  • Before macOS 26 nothing changes structurally: the classic full-height sidebar material stays.

@MainActor
enum WindowChrome {
    /// The floating glass panel (and everything that supports it) is only used on macOS 26+.
    static var usesFloatingSidebar: Bool {
        // CLOUDFERRY_CHROME_LEGACY=1 forces the pre-macOS-26 layout (lets the classic branch be checked on new systems)
        if ProcessInfo.processInfo.environment["CLOUDFERRY_CHROME_LEGACY"] != nil { return false }
        if #available(macOS 26.0, *) { return true }
        return false
    }

    /// Smallest window content size (also enforced by required constraints on the root view).
    static let minimumContentSize = NSSize(width: 960, height: 640)

    /// Sidebar split item holding priority. Above the pages' column-fill constraint (255, see makeVScroll) so
    /// no page can resize the sidebar, but well below 510 so dragging the divider and setPosition still work.
    static let sidebarHoldingPriority = NSLayoutConstraint.Priority(260)

    /// Gap between the floating panel and the window edges (when the window buttons leave room for it).
    static let panelInset: CGFloat = 8
    /// Minimum clearance between the window buttons and the panel's edge.
    static let buttonClearance: CGFloat = 8
    /// Space between the bottom of the window buttons and the brand block.
    static let brandGap: CGFloat = 14
    /// Brand offset from the panel top when the window buttons are not shown (full screen).
    static let brandTopWithoutButtons: CGFloat = 20
    /// Brand offset used before the window exists (replaced on the first layout pass).
    static let fallbackBrandTop: CGFloat = 44

    /// Adds the (empty) chrome toolbar. Call before the window is shown.
    static func install(on window: NSWindow) {
        guard usesFloatingSidebar else { return }
        let toolbar = NSToolbar(identifier: "CloudFerryChrome")
        toolbar.allowsUserCustomization = false
        toolbar.displayMode = .iconOnly
        if #available(macOS 15.0, *) { toolbar.allowsDisplayModeCustomization = false }
        window.toolbar = toolbar
        window.titlebarSeparatorStyle = .none
    }

    /// Union of the visible standard window buttons, in `view`'s coordinate space.
    /// nil when the window has no visible buttons (e.g. full screen with the titlebar hidden).
    static func titlebarControlsFrame(in view: NSView) -> NSRect? {
        // Full screen: the titlebar lives in a separate reveal window and the buttons are not over our content.
        guard let window = view.window, !window.styleMask.contains(.fullScreen) else { return nil }
        var union: NSRect?
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let b = window.standardWindowButton(type), b.window === window,
                  !b.isHiddenOrHasHiddenAncestor, b.alphaValue > 0.01, b.bounds.width > 0 else { continue }
            let r = view.convert(b.convert(b.bounds, to: nil), from: nil)
            union = union.map { $0.union(r) } ?? r
        }
        return union
    }

    /// Distance of `rect`'s top and bottom edges from the top of `view` (handles flipped views).
    static func verticalOffsets(of rect: NSRect, in view: NSView) -> (top: CGFloat, bottom: CGFloat) {
        view.isFlipped ? (rect.minY, rect.maxY) : (view.bounds.maxY - rect.maxY, view.bounds.maxY - rect.minY)
    }

    /// Height of a plain titlebar (no toolbar) for this window's style.
    static func plainTitlebarHeight(for window: NSWindow) -> CGFloat {
        var mask = window.styleMask
        mask.remove(.fullSizeContentView)
        let content = NSRect(x: 0, y: 0, width: 400, height: 400)
        return NSWindow.frameRect(forContentRect: content, styleMask: mask).height - content.height
    }

    // MARK: Pure geometry (unit-tested by CLOUDFERRY_SELFTEST_CHROME)

    /// Inset of the floating panel from the window's top/left/bottom edges.
    /// `controlsLeft` / `controlsTop` = distance of the window buttons from the window's left / top edge.
    /// Normally 8 pt; if the system ever puts the buttons closer to the corner, the panel moves out towards
    /// the window edge so the buttons never sit on its border.
    static func panelInset(controlsLeft: CGFloat?, controlsTop: CGFloat?) -> CGFloat {
        guard let l = controlsLeft, let t = controlsTop else { return panelInset }
        return max(0, min(panelInset, min(l, t) - buttonClearance - 2))
    }

    /// Brand top, measured from the panel top, given the window buttons' bottom edge measured from the
    /// same panel top (nil = no buttons visible).
    static func brandTop(controlsBottomInPanel: CGFloat?) -> CGFloat {
        guard let b = controlsBottomInPanel else { return brandTopWithoutButtons }
        return max(brandTopWithoutButtons, (b + brandGap).rounded())
    }

    /// How far a page must start below the top of the content pane so nothing sits under the window
    /// buttons. Only needed when the buttons float over the content (sidebar collapsed); scroll pages
    /// already start below the titlebar via their automatic content insets.
    static func pageTopClearance(sidebarCollapsed: Bool, pageIsScrollView: Bool,
                                 safeAreaTop: CGFloat, controlsBottom: CGFloat?) -> CGFloat {
        guard sidebarCollapsed, !pageIsScrollView, let bottom = controlsBottom else { return 0 }
        return max(safeAreaTop, bottom).rounded(.up)
    }
}

/// Split view whose divider is invisible: the floating panel already separates the sidebar from the page.
/// (The divider still works for resizing the sidebar.)
final class ChromeSplitView: NSSplitView {
    override var dividerColor: NSColor { .clear }
}

// MARK: - Self-test: CLOUDFERRY_SELFTEST_CHROME=1
//
// Lays the real window out at its default size and at the 960×640 minimum, with the sidebar expanded and
// collapsed, visits every page, and asserts:
//   • the window buttons sit inside the floating panel with ≥ 8 pt clearance from its edges (macOS 26+);
//   • the brand block starts ≥ 8 pt below the buttons and stays inside the panel;
//   • no visible text / control / image of the sidebar or the page comes within 8 pt of the buttons;
//   • the split divider is invisible (macOS 26+).
// Also checks the pure geometry helpers (incl. the full-screen case where the buttons are hidden).
// Prints CHROME_OK … or CHROME_FAIL … on stderr and exits.

@MainActor
enum ChromeSelfTest {
    static func run(window: NSWindow, root: RootSplitVC, engine: QueueEngine) {
        Task { @MainActor in
            var fails: [String] = []
            var notes: [String] = []
            func fail(_ s: String) { fails.append(s); FileHandle.standardError.write(Data("CHROME_CHECK_FAIL \(s)\n".utf8)) }
            func pause(_ ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }

            // 1) Pure geometry
            if WindowChrome.panelInset(controlsLeft: 19, controlsTop: 19) != 8 { fail("panelInset(19,19) != 8") }
            if WindowChrome.panelInset(controlsLeft: 12, controlsTop: 13) > 2 { fail("panelInset(12,13) should shrink to keep clearance") }
            if WindowChrome.panelInset(controlsLeft: 9, controlsTop: 9) != 0 { fail("panelInset(9,9) != 0") }
            if WindowChrome.brandTop(controlsBottomInPanel: nil) != WindowChrome.brandTopWithoutButtons { fail("brandTop(nil) — full screen fallback") }
            if WindowChrome.brandTop(controlsBottomInPanel: 25) != 39 { fail("brandTop(25) != 39") }
            if WindowChrome.pageTopClearance(sidebarCollapsed: false, pageIsScrollView: false, safeAreaTop: 32, controlsBottom: 33) != 0 { fail("clearance when expanded") }
            if WindowChrome.pageTopClearance(sidebarCollapsed: true, pageIsScrollView: true, safeAreaTop: 32, controlsBottom: 33) != 0 { fail("clearance for scroll pages") }
            if WindowChrome.pageTopClearance(sidebarCollapsed: true, pageIsScrollView: false, safeAreaTop: 32, controlsBottom: 33) != 33 { fail("clearance collapsed") }
            if WindowChrome.pageTopClearance(sidebarCollapsed: true, pageIsScrollView: false, safeAreaTop: 0, controlsBottom: nil) != 0 { fail("clearance full screen") }

            // 2) Live window
            window.orderFrontRegardless()
            await pause(1500)
            if WindowChrome.usesFloatingSidebar {
                if !(root.splitView is ChromeSplitView) || root.splitView.dividerColor.alphaComponent > 0.01 { fail("split divider is visible") }
                if window.toolbar == nil { fail("chrome toolbar missing") }
            }
            // 3) Size: no page and no sidebar state may take the window below 960×640, and no page may resize
            //    the window or the sidebar (pages used to fill their column at 750 and pulled the window narrower).
            //    Window widths from 1300 pt (expanded/collapsed/expanded again) are recorded in the notes.
            @MainActor func setContentSize(_ w: CGFloat, _ h: CGFloat) async {
                window.setFrame(window.frameRect(forContentRect: NSRect(origin: .zero, size: NSSize(width: w, height: h)))
                    .offsetBy(dx: window.frame.minX, dy: window.frame.minY), display: true)
                await pause(400)
            }
            @MainActor func assertMinimum(_ tag: String) {
                let f = window.frame.size, m = WindowChrome.minimumContentSize
                if f.width < m.width - 0.5 || f.height < m.height - 0.5 { fail("size: \(tag) window \(Int(f.width))x\(Int(f.height)) is below \(Int(m.width))x\(Int(m.height))") }
            }
            // Scroll pages (makeVScroll) still fill their column: min(maxWidth, document width − 2 × side). The fill
            // runs at 255 (see makeVScroll), so a column may only stay narrower because of a *required* cap inside
            // the page (e.g. a full-width caption with a ≤ 560 pt limit) — the same width it had before. A view
            // with horizontal hugging between 255 and 1000, or a width constraint in that range, would be a
            // regression (it used to lose against the old 750 fill), so a narrow column with one of those fails.
            var columnsChecked = 0
            var narrowColumns: [String] = []
            var columnWidths: [String] = []
            @MainActor func checkColumns(in page: NSView?, tag: String, report: (String) -> Void = { fail($0) }) {
                guard let page else { return }
                page.layoutSubtreeIfNeeded()
                for content in scrollColumns(in: page) {
                    guard let doc = content.superview, doc.bounds.width > 0 else { continue }
                    let maxW = content.constraints.first { $0.firstItem === content && $0.firstAttribute == .width
                        && $0.relation == .lessThanOrEqual && $0.secondItem == nil }?.constant ?? .greatestFiniteMagnitude
                    let want = min(maxW, doc.bounds.width - Theme.Page.side * 2)
                    columnsChecked += 1
                    columnWidths.append("\(tag)=\(Int(content.frame.width))")
                    guard content.frame.width < want - 1 else { continue }
                    // Narrow: relax every mid-priority (255–1000) horizontal limit in the column to 250 for one
                    // layout pass. If the column then grows, one of them was holding it → regression.
                    let before = content.frame.width
                    let (views, constraints) = midPriorityWidthLimits(in: content)
                    let savedHug = views.map { $0.contentHuggingPriority(for: .horizontal) }
                    let savedPri = constraints.map { $0.priority }
                    views.forEach { $0.setContentHuggingPriority(.defaultLow, for: .horizontal) }
                    constraints.forEach { $0.priority = .defaultLow }
                    page.layoutSubtreeIfNeeded()
                    let relaxed = content.frame.width
                    for (v, p) in zip(views, savedHug) { v.setContentHuggingPriority(p, for: .horizontal) }
                    for (c, p) in zip(constraints, savedPri) { c.priority = p }
                    page.layoutSubtreeIfNeeded()
                    if relaxed > before + 1 {
                        let names = views.map { "\(type(of: $0)) hugging \(Int($0.contentHuggingPriority(for: .horizontal).rawValue))" } + constraints.map { "\($0)" }
                        report("column: \(tag) content \(Int(before)) narrower than \(Int(want)) — grows to \(Int(relaxed)) without its mid-priority limits: \(names.prefix(3).joined(separator: "; "))")
                    } else {
                        narrowColumns.append("\(tag)=\(Int(before))/\(Int(want))")
                    }
                }
            }
            var widths: [String] = []
            var sidebarAt1300 = Set<Int>()
            for section in AppSection.allCases {
                await setContentSize(1300, 900)
                root.selectSection(section)
                await pause(450)
                let w1 = window.frame.width
                checkColumns(in: root.currentVC?.view, tag: "\(section.rawValue)@1300")
                sidebarAt1300.insert(Int(root.sidebarView.frame.width.rounded()))
                root.setSidebarCollapsed(true, animated: false)
                await pause(450)
                let w2 = window.frame.width
                assertMinimum("\(section.rawValue)/collapsed from 1300")
                root.setSidebarCollapsed(false, animated: false)
                await pause(300)
                widths.append("\(section.rawValue)=\(Int(w1))/\(Int(w2))/\(Int(window.frame.width))")
                // Neither the page nor collapsing/expanding the sidebar may change the window's width.
                if [w1, w2, window.frame.width].contains(where: { abs($0 - 1300) > 0.5 }) {
                    fail("size: \(section.rawValue) resized the window from 1300 (expanded/collapsed/expanded: \(Int(w1))/\(Int(w2))/\(Int(window.frame.width)))")
                }
                for collapsed in [false, true] {
                    root.setSidebarCollapsed(collapsed, animated: false)
                    await setContentSize(900, 600)   // below the minimum on purpose
                    window.contentView?.layoutSubtreeIfNeeded()
                    await pause(250)
                    assertMinimum("\(section.rawValue)/\(collapsed ? "collapsed" : "expanded")/asked 900x600")
                }
                root.setSidebarCollapsed(false, animated: false)
            }
            notes.append("[pull from 1300 expanded/collapsed/expanded] \(widths.joined(separator: ","))")
            if sidebarAt1300.count != 1 { fail("size: sidebar width changes between pages at 1300 pt: \(sidebarAt1300.sorted())") }
            // The column check itself must notice a mid-priority limit: plant a label that hugs at 300 across the
            // full width of a column, expect a report, then take it out again.
            await setContentSize(1300, 900)
            root.selectSection(.remotes)
            await pause(300)
            if let page = root.currentVC?.view, let column = scrollColumns(in: page).first {
                let probe = NSTextField(labelWithString: "probe")
                probe.setContentHuggingPriority(NSLayoutConstraint.Priority(300), for: .horizontal)
                column.addArrangedSubview(probe)
                pinWidth(probe, to: column)
                var caught: [String] = []
                checkColumns(in: page, tag: "planted") { caught.append($0) }
                probe.removeFromSuperview()
                page.layoutSubtreeIfNeeded()
                if caught.isEmpty { fail("column check missed a planted 300-hugging label (column \(Int(column.frame.width)))") }
                columnWidths.removeLast(); columnsChecked -= 1
                notes.append("[column check] planted limit caught=\(!caught.isEmpty)")
            } else { fail("column check: no column on Remotes") }
            // The sidebar keeps its width on every page, also at the minimum size, and its divider still moves.
            if WindowChrome.usesFloatingSidebar {
                var sidebarWidths = Set<Int>()
                var perPage: [String] = []
                for section in AppSection.allCases {
                    root.selectSection(section)
                    await setContentSize(960, 640)
                    sidebarWidths.insert(Int(root.sidebarView.frame.width.rounded()))
                    checkColumns(in: root.currentVC?.view, tag: "\(section.rawValue)@min")
                    perPage.append("\(section.rawValue)=\(Int(root.sidebarView.frame.width.rounded()))@\(Int(window.frame.width))")
                }
                notes.append("[sidebar@min] \(perPage.joined(separator: ","))")
                if sidebarWidths.count != 1 { fail("size: sidebar width changes between pages at the minimum size: \(sidebarWidths.sorted())") }
                root.selectSection(.history)   // a page that doesn't hold its column
                await setContentSize(1100, 700)
                root.splitView.setPosition(236, ofDividerAt: 0)
                await pause(300)
                let moved = root.sidebarView.frame.width
                root.splitView.setPosition(208, ofDividerAt: 0)
                await pause(300)
                if abs(moved - 236) > 1.5 || abs(root.sidebarView.frame.width - 208) > 1.5 {
                    fail("size: divider didn't move (236 → \(moved), 208 → \(root.sidebarView.frame.width))")
                }
                notes.append("[sidebar] widths=\(sidebarWidths.sorted()) divider=\(Int(moved))")
            }
            await setContentSize(1080, 760)

            let sizes: [(String, NSSize?)] = [("default", nil), ("min", window.minSize)]
            var checked = 0
            var bandControls = 0
            for (sizeName, size) in sizes {
                if let size { window.setFrame(NSRect(origin: window.frame.origin, size: size), display: true); await pause(500) }
                for collapsed in [false, true] {
                    root.setSidebarCollapsed(collapsed, animated: false)
                    await pause(500)
                    for section in AppSection.allCases {
                        root.selectSection(section)
                        // Some pages need more than 960 pt; re-apply the minimum so each page is checked at its smallest size.
                        if let size { window.setFrame(NSRect(origin: window.frame.origin, size: size), display: true) }
                        await pause(350)
                        window.contentView?.layoutSubtreeIfNeeded()
                        let tag = "\(sizeName)/\(collapsed ? "collapsed" : "expanded")/\(section.rawValue)"
                        guard let cv = window.contentView, let controls = WindowChrome.titlebarControlsFrame(in: cv) else {
                            fail("\(tag): window buttons not found"); continue
                        }
                        checked += 1
                        let keepOut = controls.insetBy(dx: -WindowChrome.buttonClearance, dy: -WindowChrome.buttonClearance)
                        if !collapsed {
                            let g = root.sidebarGeometry()
                            // Buttons must sit inside the panel (floating glass, or the full-height classic sidebar)
                            // with ≥ 8 pt to its left and top edges — never on its border.
                            let left = controls.minX - g.panel.minX, top = g.panel.maxY - controls.maxY
                            if left < 8 || top < 8 || !g.panel.contains(controls) {
                                fail("\(tag): buttons \(NSStringFromRect(controls)) vs panel \(NSStringFromRect(g.panel)) clearance left=\(left) top=\(top)")
                            }
                            if section == .transfers || (sizeName == "min" && section == .history) {
                                notes.append("[\(sizeName)/\(section.rawValue)] floating=\(WindowChrome.usesFloatingSidebar) window=\(Int(window.frame.width))x\(Int(window.frame.height)) buttons=\(fmt(controls)) panel=\(fmt(g.panel)) clearance=\(Int(left))/\(Int(top)) brandGap=\(Int(controls.minY - g.brand.maxY))")
                            }
                            if controls.minY - g.brand.maxY < 8 { fail("\(tag): brand too close to buttons (\(controls.minY - g.brand.maxY))") }
                            if !g.panel.contains(g.brand) { fail("\(tag): brand outside panel") }
                            for (name, r) in visibleLeaves(in: root.sidebarView) where r.intersects(keepOut) {
                                fail("\(tag): sidebar \(name) \(fmt(r)) within 8pt of buttons")
                            }
                        }
                        if let page = root.currentVC?.view {
                            for (name, r) in visibleLeaves(in: page) where r.intersects(keepOut) {
                                fail("\(tag): page \(name) \(fmt(r)) within 8pt of buttons")
                            }
                            // Controls that sit in the (taller) toolbar band must still get the clicks.
                            let band = window.frame.height - window.contentLayoutRect.height
                            if let frameView = cv.superview {
                                for c in visibleControls(in: page) {
                                    let r = c.convert(c.bounds, to: nil)
                                    guard window.frame.height - r.maxY < band else { continue }
                                    let p = NSPoint(x: r.midX, y: r.midY)
                                    let hit = frameView.hitTest(p)
                                    if !(hit.map { $0 === c || $0.isDescendant(of: c) } ?? false) {
                                        fail("\(tag): \(type(of: c)) at \(fmt(r)) in the titlebar band is not clickable (hit \(hit.map { String(describing: type(of: $0)) } ?? "nil"))")
                                    } else { bandControls += 1 }
                                }
                            }
                        }
                    }
                }
            }
            root.setSidebarCollapsed(false, animated: false)
            if window.minSize.height > 640.5 || window.minSize.width > 960.5 { fail("minimum window size grew to \(window.minSize)") }
            if checked == 0 { fail("nothing checked") }
            if columnsChecked == 0 { fail("no scroll-page columns found") }
            notes.append("[columns] checked=\(columnsChecked) cappedByRequired=\(narrowColumns.joined(separator: ",")) widths=\(columnWidths.joined(separator: ","))")
            let line = fails.isEmpty ? "CHROME_OK states=\(checked) bandControlsClickable=\(bandControls) " + notes.joined(separator: " ")
                                     : "CHROME_FAIL \(fails.count) failures; first: \(fails[0]) " + notes.joined(separator: " ")
            FileHandle.standardError.write(Data((line + "\n").utf8))
            engine.shutdown()
            exit(fails.isEmpty ? 0 : 1)
        }
    }

    private static func fmt(_ r: NSRect) -> String { "(\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height)))" }

    /// Visible, enabled controls inside `root` (buttons, fields, segmented controls…).
    static func visibleControls(in root: NSView) -> [NSControl] {
        var out: [NSControl] = []
        func walk(_ v: NSView) {
            if v.isHidden || v.alphaValue < 0.01 { return }
            if let c = v as? NSControl, c.isEnabled, !(c is NSTextField && !(c as! NSTextField).isEditable), c.bounds.width > 2 {
                out.append(c); return
            }
            for s in v.subviews { walk(s) }
        }
        walk(root)
        return out
    }

    /// The column stacks made by makeVScroll inside `root` (a vertical NSStackView directly in a scroll view's
    /// flipped document view). Hidden pages/tabs are skipped.
    static func scrollColumns(in root: NSView) -> [NSStackView] {
        var out: [NSStackView] = []
        func walk(_ v: NSView) {
            if v.isHidden { return }
            if let scroll = v as? NSScrollView, let doc = scroll.documentView as? FlippedView {
                out += doc.subviews.compactMap { $0 as? NSStackView }.filter { $0.orientation == .vertical && !$0.isHidden }
            }
            for s in v.subviews { walk(s) }
        }
        walk(root)
        return out
    }

    /// Views under `root` whose horizontal hugging sits between 255 and 1000 (exclusive), and installed
    /// horizontal constraints in that range — the only things (besides required caps) that can hold a column
    /// narrower than its 255 fill. Stack views (250 hugging) and system constraints are skipped.
    static func midPriorityWidthLimits(in root: NSView) -> (views: [NSView], constraints: [NSLayoutConstraint]) {
        var views: [NSView] = [], constraints: [NSLayoutConstraint] = []
        let horizontal: Set<NSLayoutConstraint.Attribute> = [.width, .leading, .trailing, .left, .right, .centerX]
        func walk(_ v: NSView) {
            if v.isHidden { return }
            let hug = v.contentHuggingPriority(for: .horizontal).rawValue
            if !(v is NSStackView), hug > 255, hug < 1000, v.intrinsicContentSize.width != NSView.noIntrinsicMetric { views.append(v) }
            for c in v.constraints where c.isActive && c.priority.rawValue > 255 && c.priority.rawValue < 1000
                && horizontal.contains(c.firstAttribute) && !(c.identifier ?? "").hasPrefix("NS") { constraints.append(c) }
            for s in v.subviews { walk(s) }
        }
        walk(root)
        return (views, constraints)
    }

    /// Visible "leaf" content (labels, controls, images) inside `root`, as window rects clipped to what is visible.
    static func visibleLeaves(in root: NSView) -> [(String, NSRect)] {
        var out: [(String, NSRect)] = []
        func walk(_ v: NSView, clip: NSRect) {
            if v.isHidden || v.alphaValue < 0.01 { return }
            var clip = clip
            if v is NSClipView { clip = clip.intersection(v.convert(v.bounds, to: nil)) }
            if clip.isEmpty { return }
            if v is NSControl || v is NSImageView {
                let r = v.convert(v.bounds, to: nil).intersection(clip)
                if r.width > 1, r.height > 1 {
                    var name = String(describing: type(of: v))
                    if let t = v as? NSTextField, !t.stringValue.isEmpty { name += "“\(t.stringValue.prefix(24))”" }
                    out.append((name, r))
                }
            }
            for s in v.subviews { walk(s, clip: clip) }
        }
        walk(root, clip: root.convert(root.bounds, to: nil))
        return out
    }
}

import AppKit

// Small building blocks for the Browse page (v1.4): drop targets with spring-loading, the size cell with its
// mini spinner, and compact relative ages for the sidebar.

/// Finder-style spring-loading: hovering a drag over a folder for a moment opens it.
@MainActor
final class SpringLoader {
    private var timer: Timer?
    private var action: (() -> Void)?

    func arm(after delay: TimeInterval = 0.8, _ fire: @escaping () -> Void) {
        guard timer == nil else { return }
        action = fire
        let t = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.timer = nil
                let a = self.action; self.action = nil
                a?()
            }
        }
        // Drags run the event-tracking run loop mode; .common includes it
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
    func cancel() { timer?.invalidate(); timer = nil; action = nil }
}

/// Shared drop-target plumbing for sidebar rows and breadcrumbs: highlight while a valid drag hovers,
/// spring-load after 0.8 s, and hand the drop to the Browse page.
@MainActor
final class DropTargetHelper {
    var validate: ((NSDraggingInfo) -> NSDragOperation)?
    var perform: ((NSDraggingInfo) -> Bool)?
    var spring: (() -> Void)?
    var onHighlight: ((Bool) -> Void)?
    private let loader = SpringLoader()

    static let types: [NSPasteboard.PasteboardType] = [.cfRemoteItem, .fileURL]

    func entered(_ s: NSDraggingInfo) -> NSDragOperation {
        let op = validate?(s) ?? []
        onHighlight?(!op.isEmpty)
        if !op.isEmpty, let spring { loader.arm { [weak self] in self?.onHighlight?(false); spring() } }
        return op
    }
    func updated(_ s: NSDraggingInfo) -> NSDragOperation { validate?(s) ?? [] }
    func exited() { onHighlight?(false); loader.cancel() }
    func performDrop(_ s: NSDraggingInfo) -> Bool {
        onHighlight?(false); loader.cancel()
        return perform?(s) ?? false
    }
}

/// A breadcrumb button that also accepts drops (move / upload into that folder) and spring-loads it open.
/// CFButton is final, so the drop handling lives in this wrapper.
final class CrumbDropView: NSView {
    let button: CFButton
    let drop = DropTargetHelper()
    private var dropping = false { didSet { needsDisplay = true } }

    init(_ b: CFButton) {
        button = b
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(b)
        NSLayoutConstraint.activate([
            b.leadingAnchor.constraint(equalTo: leadingAnchor), b.trailingAnchor.constraint(equalTo: trailingAnchor),
            b.topAnchor.constraint(equalTo: topAnchor), b.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        registerForDraggedTypes(DropTargetHelper.types)
        drop.onHighlight = { [weak self] on in self?.dropping = on }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        guard dropping else { return }
        Theme.accent.withAlphaComponent(0.24).setFill()
        chamferPath(bounds, cut: 5).fill()
    }
    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation { drop.entered(s) }
    override func draggingUpdated(_ s: NSDraggingInfo) -> NSDragOperation { drop.updated(s) }
    override func draggingExited(_ s: NSDraggingInfo?) { drop.exited() }
    override func draggingEnded(_ s: NSDraggingInfo) { drop.exited() }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool { drop.performDrop(s) }
}

/// List-view size column: right-aligned number plus a mini spinner while the folder is being sized.
final class BrowseSizeCell: NSTableCellView {
    let label = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let pending = NSTextField(labelWithString: "…")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.font = Typo.number(12)
        label.alignment = .right
        label.lineBreakMode = .byTruncatingHead
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spinner.style = .spinning; spinner.controlSize = .mini; spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        pending.font = Typo.number(12); pending.textColor = .tertiaryLabelColor
        pending.translatesAutoresizingMaskIntoConstraints = false
        pending.isHidden = true
        addSubview(label); addSubview(spinner); addSubview(pending)
        textField = label
        NSLayoutConstraint.activate([
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            spinner.trailingAnchor.constraint(equalTo: label.leadingAnchor, constant: -5),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 10), spinner.heightAnchor.constraint(equalToConstant: 10),
            pending.trailingAnchor.constraint(equalTo: label.leadingAnchor, constant: -3),
            pending.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// sizing: a walk will update this value. With Reduce Motion the spinner becomes a static "…".
    func set(_ text: String, sizing: Bool, dim: Bool, reduceMotion: Bool) {
        label.stringValue = text
        label.textColor = dim ? .tertiaryLabelColor : .secondaryLabelColor
        if sizing && !reduceMotion { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        pending.isHidden = !(sizing && reduceMotion)
    }
}

/// Plain list-view cell (Kind, Date Modified) with the text vertically centred like the Name and Size cells.
final class BrowseTextCell: NSTableCellView {
    let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)
        textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

enum BrowseFormat {
    /// Backup folders are named "CARD_2026-11-21" (or "CARD_2026-11-21_2"); the sidebar shows the age separately,
    /// so the date suffix is dropped there: "CARD".
    static func shortDestName(_ name: String) -> String {
        guard let r = name.range(of: #"_\d{4}-\d{2}-\d{2}(_\d+)?$"#, options: .regularExpression), r.lowerBound > name.startIndex
        else { return name }
        return String(name[..<r.lowerBound])
    }

    /// "CARD_2026-11-21" → "11-21", "CARD_2026-11-21_2" → "11-21 #2" (tells same-named cards apart)
    static func destDateTag(_ name: String) -> String? {
        guard let r = name.range(of: #"_\d{4}-(\d{2}-\d{2})(_(\d+))?$"#, options: .regularExpression) else { return nil }
        let s = String(name[r].dropFirst(6))          // "11-21" or "11-21_2"
        let parts = s.split(separator: "_")
        return parts.count > 1 ? "\(parts[0]) #\(parts[1])" : String(parts[0])
    }

    /// Sidebar-sized age: "now", "5m", "3h", "2d" / "刚刚", "5分钟前", "3小时前", "2天前"
    static func compactAge(_ d: Date?, now: Date = Date()) -> String {
        guard let d else { return "" }
        let s = max(0, now.timeIntervalSince(d))
        if s < 60 { return L("刚刚", "now") }
        if s < 3600 { return L("\(Int(s / 60))分钟前", "\(Int(s / 60))m") }
        if s < 86_400 { return L("\(Int(s / 3600))小时前", "\(Int(s / 3600))h") }
        return L("\(Int(s / 86_400))天前", "\(Int(s / 86_400))d")
    }

    /// "gdrive:Folder/Sub" → ("gdrive", "Folder/Sub"); nil for local paths
    static func splitFs(_ fs: String) -> (spec: String, path: String)? {
        guard !fs.hasPrefix("/"), let c = fs.firstIndex(of: ":") else { return nil }
        let spec = String(fs[..<c])
        guard !spec.isEmpty else { return nil }
        return (spec, String(fs[fs.index(after: c)...]).trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }
}

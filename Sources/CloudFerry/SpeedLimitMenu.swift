import AppKit
import Combine

// MARK: - Speed menu (v1.4)
//
// One menu, used in two places: the "Speed: Full ▾" control in the Transfers header and a "Speed" submenu in the
// menu-bar status menu. Full / 50 / 20 / 5 MB/s apply live (core/bwlimit); "Pause for 1 hour" / "Pause until 23:00"
// pause the queue and resume it by themselves. All of it is saved, so it survives a relaunch.

@MainActor
final class SpeedLimitMenu: NSObject, NSMenuDelegate {
    private let engine: QueueEngine
    private let openSettings: (() -> Void)?

    init(engine: QueueEngine, openSettings: (() -> Void)? = nil) {
        self.engine = engine
        self.openSettings = openSettings
    }

    /// A menu that rebuilds itself every time it opens (so the checkmarks are always current).
    static func makeMenu(engine: QueueEngine, openSettings: (() -> Void)? = nil) -> NSMenu {
        let c = SpeedLimitMenu(engine: engine, openSettings: openSettings)
        let m = OwningMenu(title: L("速度", "Speed"))
        m.controller = c      // the menu keeps its (weak) delegate alive for as long as the menu exists
        m.delegate = c
        c.fill(m)
        return m
    }

    /// "Speed ▸" item for the menu-bar status menu.
    static func statusMenuItem(engine: QueueEngine, openSettings: (() -> Void)? = nil) -> NSMenuItem {
        let it = NSMenuItem(title: L("速度", "Speed"), action: nil, keyEquivalent: "")
        it.image = NSImage(systemSymbolName: "speedometer", accessibilityDescription: nil)
        it.submenu = makeMenu(engine: engine, openSettings: openSettings)
        return it
    }

    func menuNeedsUpdate(_ menu: NSMenu) { fill(menu) }

    private func fill(_ m: NSMenu) {
        m.removeAllItems()
        let e = engine
        func add(_ title: String, symbol: String? = nil, checked: Bool = false, enabled: Bool = true, _ action: @escaping () -> Void) {
            let it = NSMenuItem(title: title, action: enabled ? #selector(MenuAction.fire) : nil, keyEquivalent: "")
            let a = MenuAction(action); it.target = a; it.representedObject = a
            if let symbol { it.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            it.state = checked ? .on : .off
            it.isEnabled = enabled
            m.addItem(it)
        }
        func header(_ t: String) {
            let it = NSMenuItem(title: t, action: nil, keyEquivalent: "")
            it.isEnabled = false
            m.addItem(it)
        }
        header(L("上传 / 下载速度", "Upload / download speed"))
        add(L("全速", "Full speed"), checked: e.speedLimitMBps == nil) { e.setSpeedLimit(nil) }
        for mb in QueueEngine.speedMenuLimits {
            add(Format.speed(mb * 1_000_000), checked: e.speedLimitMBps == mb) { e.setSpeedLimit(mb) }
        }
        if let sched = BandwidthSchedule.parse(e.settings.bwLimit), !e.settings.bwLimit.trimmingCharacters(in: .whitespaces).isEmpty {
            let now = sched.rate(at: Date())
            let text = sched.isTimetable
                ? L("设置里的时间表：现在 ", "Settings timetable: now ") + e.limitText(now)
                : L("设置里的上限：", "Settings limit: ") + e.limitText(now)
            add(text, symbol: "calendar", enabled: openSettings != nil) { [openSettings] in openSettings?() }
        }
        m.addItem(.separator())
        header(L("暂停队列", "Pause the queue"))
        add(L("暂停 1 小时", "Pause for 1 hour"), symbol: "pause.circle") {
            e.pauseAll(until: Date().addingTimeInterval(3600))
        }
        let night = QueueEngine.nextOccurrence(hour: 23, minute: 0)
        let tomorrow = !Calendar.current.isDateInToday(night)
        add(tomorrow ? L("暂停到明天 23:00", "Pause until 23:00 tomorrow") : L("暂停到 23:00", "Pause until 23:00"), symbol: "moon") { e.pauseAll(until: night) }
        if e.globalPaused {
            let t = e.pausedUntil.map { L("（到 ", " (until ") + Format.clock($0) + L(" 自动继续）", ")") } ?? ""
            add(L("现在继续", "Resume now") + t, symbol: "play.fill") { e.resumeAll() }
        }
        if openSettings != nil {
            m.addItem(.separator())
            add(L("限速时间表…", "Speed schedule…"), symbol: "gearshape") { [openSettings] in openSettings?() }
        }
    }

    /// Short title for the header control: "Speed: Full", "Speed: 20.0 MB/s", "Paused until 23:00".
    static func title(_ e: QueueEngine) -> String {
        if e.globalPaused, let u = e.pausedUntil { return L("暂停到 ", "Paused until ") + Format.clock(u) }
        guard let b = e.effectiveLimitBytes else { return L("速度：全速", "Speed: Full") }
        return L("速度：", "Speed: ") + Format.speed(b)
    }
}

/// NSMenu that owns its delegate (NSMenu.delegate is weak).
final class OwningMenu: NSMenu {
    var controller: AnyObject?
}

/// Compact "Speed: Full ▾" control for the Transfers header. Opens the speed menu below itself.
@MainActor
final class SpeedLimitControl: NSView {
    private let engine: QueueEngine
    private let button: CFButton
    private var sub: AnyCancellable?
    private var lastTitle = ""
    var openSettings: (() -> Void)?

    init(engine: QueueEngine) {
        self.engine = engine
        button = CFButton(SpeedLimitMenu.title(engine) + " ▾", style: .secondary, symbol: "speedometer")
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: leadingAnchor),
            button.trailingAnchor.constraint(equalTo: trailingAnchor),
            button.topAnchor.constraint(equalTo: topAnchor),
            button.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        button.toolTip = L("限制上传/下载速度，或把队列暂停一段时间", "Limit upload/download speed, or pause the queue for a while")
        button.onAction { [weak self] in
            guard let self else { return }
            let m = SpeedLimitMenu.makeMenu(engine: self.engine, openSettings: self.openSettings)
            m.popUp(positioning: nil, at: NSPoint(x: 0, y: self.button.bounds.height + 4), in: self.button)
        }
        sub = engine.uiChange.sink { [weak self] in self?.update() }
        update()
    }
    required init?(coder: NSCoder) { fatalError() }

    func update() {
        let t = SpeedLimitMenu.title(engine) + " ▾"
        guard t != lastTitle else { return }
        lastTitle = t
        button.setTitle(t)
        let limited = engine.effectiveLimitBytes != nil || (engine.globalPaused && engine.pausedUntil != nil)
        button.setSymbol(engine.globalPaused && engine.pausedUntil != nil ? "moon.fill" : "speedometer")
        button.contentTintColor = limited ? .systemOrange : nil
    }
}

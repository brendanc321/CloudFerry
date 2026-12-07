import AppKit

/// Language picker used everywhere a language can be chosen (Settings, onboarding): "Follow Mac (…)" first, then
/// every installed language by its own name. Picking one relocalizes the whole app at once (cfLanguageChanged).
@MainActor
final class LanguagePopUp: NSPopUpButton {
    init(controlSize size: NSControl.ControlSize = .regular, fontSize: CGFloat? = nil) {
        super.init(frame: .zero, pullsDown: false)
        controlSize = size
        font = .systemFont(ofSize: fontSize ?? NSFont.systemFontSize(for: size))
        let menu = NSMenu()
        let follow = NSMenuItem(title: L("跟随系统", "Follow Mac") + " (" + Loc.systemLanguage.nativeName + ")", action: nil, keyEquivalent: "")
        menu.addItem(follow)
        menu.addItem(.separator())
        var langs = Language.available
        if !langs.contains(Loc.current) { langs.append(Loc.current) }
        for lang in Language.allCases where langs.contains(lang) {
            let it = NSMenuItem(title: lang.nativeName, action: nil, keyEquivalent: "")
            it.representedObject = lang.rawValue
            menu.addItem(it)
        }
        self.menu = menu
        let i = indexOfItem(withRepresentedObject: Loc.current.rawValue)
        // "Follow Mac" only when that's what was chosen; otherwise the language in use (English until one is picked)
        if Loc.followsSystem && !Loc.overridden { selectItem(at: 0) } else if i >= 0 { selectItem(at: i) }
        setContentHuggingPriority(.required, for: .horizontal)
        toolTip = L("界面语言", "Interface language") + (Loc.current == .en ? "" : " · Language")
        setAccessibilityLabel(L("界面语言", "Interface language"))
        onAction { [weak self] in
            guard let self, let item = self.selectedItem else { return }
            if let code = item.representedObject as? String, let lang = Language(rawValue: code) {
                Loc.set(lang)
            } else {
                Loc.followSystem()
            }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// Settings page detail level. Simple: the choices most people need; Geek: every rclone tuning option too.
/// Saved in Prefs `cf.settingsMode`. The first time it's needed, an install whose transfer settings differ from
/// its preset (someone tuned them) starts in Geek so nothing they rely on disappears; everyone else starts in Simple.
/// Hidden settings keep working either way.
enum SettingsMode: String {
    case simple, geek
    static let key = "cf.settingsMode"

    static func stored() -> SettingsMode? { Prefs.string(forKey: key).flatMap(SettingsMode.init(rawValue:)) }

    @MainActor static func current(for engine: QueueEngine) -> SettingsMode {
        // Snapshots: CLOUDFERRY_SETTINGS_MODE=simple|geek (test data directory only)
        if isTestDataDir, let m = ProcessInfo.processInfo.environment["CLOUDFERRY_SETTINGS_MODE"].flatMap(SettingsMode.init(rawValue:)) {
            return stored() ?? m
        }
        if let s = stored() { return s }
        let m = defaultMode(settings: engine.settings, presetID: engine.selectedPresetID)
        Prefs.set(m.rawValue, forKey: key)
        return m
    }
    static func set(_ m: SettingsMode) { Prefs.set(m.rawValue, forKey: key) }

    static func defaultMode(settings: TransferSettings, presetID: String) -> SettingsMode {
        guard let p = Preset.all.first(where: { $0.id == presetID }) else { return .geek }
        return p.settings == settings ? .simple : .geek
    }
}

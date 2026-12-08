import AppKit
import DiskArbitration
import ServiceManagement

// Move to Applications: when Gigaferry is opened straight from its disk image (/Volumes/…) or from
// a translocated (quarantined, read-only) location, offer once per version to copy itself into
// /Applications, put an older copy there in the Trash first, relaunch from the new place and,
// if wanted, eject the disk image. Nothing happens without the user's click, and test runs
// (GIGAFERRY_DATA_DIR) skip it entirely. The path decision and the file swap are pure / injectable
// functions (self-tested on fake bundles); the real move is only ever run by the user.
//
// Upgrade flow: the user clicks Download in the update panel, opens the new DMG and double-clicks
// Gigaferry while the old copy is still running. The single-instance lock would make the new copy
// quit at once, so main.swift lets a strictly newer copy start far enough to ask "quit the old one
// and continue?" (Takeover below). The old copy gets a normal quit request, so it still asks first
// if a transfer is running. Only then does the move offer appear.
//
// Rename (1.7): the app used to be called CloudFerry. The bundle identifier (com.cloudferry.app) and the
// UserDefaults domain stayed the same, and a Mac that already has the old data folder keeps using it, so
// settings, queue and history carry over; the bundle / executable name changed. A CloudFerry.app with our bundle identifier is therefore an older
// copy of this app: the move replaces it (Trash) together with any older Gigaferry.app, the takeover also
// recognises a running CloudFerry, and a copy already in Applications (dragged in by hand) offers once to
// put a leftover CloudFerry.app in the Trash and points Launch at Login at itself.

enum AppMover {
    /// Bundle names this app had before (same bundle identifier). Never trashed unless the identifier matches.
    static let legacyBundleNames = ["CloudFerry.app"]

    /// An older copy under a previous bundle name (see `legacyBundleNames`).
    struct LegacyCopy: Equatable { let path: String; let version: String? }

    enum Location: Equatable {
        case applications                 // /Applications or ~/Applications
        case mountedVolume(String)        // running from /Volumes/<name>/…
        case translocated                 // Gatekeeper App Translocation (random read-only path)
        case elsewhere                    // a normal folder (dev build, Desktop…)
    }

    /// What a mounted volume is, as far as DiskArbitration can tell.
    enum VolumeKind: Equatable {
        case diskImage                    // a mounted .dmg: offer the move and the eject
        case other                        // a physical / known non-image device (SSD, card, locked SD…): leave alone
        case unknown                      // no answer (e.g. a network share): offer the move, never the eject
    }

    struct Plan: Equatable {
        let source: String               // bundle we are running from
        let destination: String          // where the copy goes
        let replacesExisting: Bool       // an older Gigaferry there goes to the Trash once the new copy is in place
        let existingVersion: String?
        let volumeToEject: String?       // the mounted disk image, offered for ejecting afterwards
        let originalToTrash: String?     // translocated download left behind (e.g. in ~/Downloads)
        let reason: Location
        var legacyCopies: [LegacyCopy] = []   // CloudFerry.app (old name) in an Applications folder: Trash after the install
    }

    enum Decision: Equatable {
        case stay(String)
        case offer(Plan)
    }

    struct Existing: Equatable { let bundleID: String?; let version: String? }

    static func classify(bundlePath: String, home: String) -> Location {
        let p = (bundlePath as NSString).standardizingPath
        if p.contains("/AppTranslocation/") { return .translocated }
        for dir in ["/Applications/", home + "/Applications/"] where p.hasPrefix(dir) { return .applications }
        if p.hasPrefix("/Volumes/") {
            let comps = p.split(separator: "/", omittingEmptySubsequences: true)   // ["Volumes", name, …]
            if comps.count >= 3 { return .mountedVolume("/Volumes/" + comps[1]) }
        }
        return .elsewhere
    }

    /// True only for a copy of this very app: an .app bundle with the same file name and bundle identifier.
    /// Anything we might put in the Trash must pass this check.
    static func isOwnCopy(_ path: String, name: String, bundleID: String, existing: (String) -> Existing?) -> Bool {
        let p = (path as NSString).standardizingPath
        guard p.hasSuffix(".app"), (p as NSString).lastPathComponent == name else { return false }
        return existing(p)?.bundleID == bundleID
    }

    /// True when the bundle at `path` carries one of this app's previous names (CloudFerry.app).
    static func hasLegacyName(_ path: String) -> Bool {
        legacyBundleNames.contains(((path as NSString).standardizingPath as NSString).lastPathComponent)
    }

    /// Copies of this app under a previous name in /Applications and ~/Applications: same bundle identifier,
    /// never the bundle that is running. Includes newer ones; callers decide what to do with those.
    static func legacyCopies(bundlePath: String, home: String, bundleID: String, existing: (String) -> Existing?) -> [LegacyCopy] {
        let me = (bundlePath as NSString).standardizingPath
        var out: [LegacyCopy] = []
        for dir in ["/Applications", home + "/Applications"] {
            for name in legacyBundleNames {
                let p = ((dir as NSString).appendingPathComponent(name) as NSString).standardizingPath
                guard p != me, !out.contains(where: { $0.path == p }), let ex = existing(p), ex.bundleID == bundleID else { continue }
                out.append(LegacyCopy(path: p, version: ex.version))
            }
        }
        return out
    }

    private static func isNewer(_ v: String?, than current: String) -> Bool {
        guard let v else { return false }        // unknown version of our own app: treated as older
        return SemVer.compare(v, current) == .orderedDescending
    }

    /// Pure: old-name copies to offer for the Trash when this copy already runs from an Applications folder
    /// (installed by dragging it in by hand). Newer ones are never offered.
    static func legacyCleanup(bundlePath: String, home: String, bundleID: String, currentVersion: String,
                              isTestDataDir: Bool, existing: (String) -> Existing?) -> [LegacyCopy] {
        guard !isTestDataDir, classify(bundlePath: bundlePath, home: home) == .applications,
              !hasLegacyName(bundlePath) else { return [] }
        return legacyCopies(bundlePath: bundlePath, home: home, bundleID: bundleID, existing: existing)
            .filter { !isNewer($0.version, than: currentVersion) }
    }

    /// Moves old-name copies to the Trash, re-checking each right before it goes: still this app (same bundle
    /// identifier) and not newer than `version`. Returns where each one went (only the ones that were moved).
    nonisolated static func trashLegacy(_ copies: [URL], keeping keep: URL? = nil, bundleID: String, version: String,
                                        ops: FileOps) -> [URL] {
        var out: [URL] = []
        for old in copies {
            if let keep, old.standardizedFileURL.path == keep.standardizedFileURL.path { continue }
            guard hasLegacyName(old.path), let ex = existingApp(at: old.path), ex.bundleID == bundleID,
                  !isNewer(ex.version, than: version) else { continue }
            if let to = try? ops.trash(old) { out.append(to ?? old) }
        }
        return out
    }

    /// Pure decision. Every outside fact comes in as a parameter so it can be tested without touching disks.
    static func decide(bundlePath: String, originalPath: String?, home: String, bundleID: String, currentVersion: String,
                       isTestDataDir: Bool, alreadyOffered: Bool, systemApplicationsWritable: Bool,
                       existing: (String) -> Existing?, volumeKind: (String) -> VolumeKind) -> Decision {
        if isTestDataDir { return .stay("test data directory") }
        if alreadyOffered { return .stay("already offered for this version") }
        let name = (bundlePath as NSString).lastPathComponent
        guard name.hasSuffix(".app") else { return .stay("not running from an app bundle") }

        let location = classify(bundlePath: bundlePath, home: home)
        var eject: String?
        var leftover: String?
        switch location {
        case .applications: return .stay("already in Applications")
        case .elsewhere: return .stay("running from a regular folder")
        case .mountedVolume(let vol):
            // An app on an external drive the user chose on purpose is left alone; disk images get the offer
            // (with the eject), volumes DiskArbitration can't identify get the offer without the eject.
            switch volumeKind(vol) {
            case .diskImage: eject = vol
            case .unknown: eject = nil
            case .other: return .stay("on an external volume that is not a disk image")
            }
        case .translocated:
            if let orig = originalPath.map({ ($0 as NSString).standardizingPath }) {
                switch classify(bundlePath: orig, home: home) {
                case .applications: return .stay("translocated copy of an app already in Applications")
                case .mountedVolume(let vol): eject = volumeKind(vol) == .diskImage ? vol : nil
                case .elsewhere:
                    // The download left behind is only trashed when it really is this app.
                    if isOwnCopy(orig, name: name, bundleID: bundleID, existing: existing) { leftover = orig }
                case .translocated: break
                }
            }
        }

        let dir = systemApplicationsWritable ? "/Applications" : home + "/Applications"
        let dest = dir + "/" + name
        var replaces = false
        var existingVersion: String?
        if let ex = existing(dest) {
            guard ex.bundleID == bundleID else { return .stay("a different app is already at \(dest)") }
            existingVersion = ex.version
            if let v = ex.version, let c = SemVer.compare(v, currentVersion), c != .orderedAscending {
                return .stay("Applications already has \(v)")   // same or newer: never downgrade
            }
            replaces = true
        }
        // The same app under its old name (CloudFerry.app) goes to the Trash too, so only one copy is left.
        var legacy: [LegacyCopy] = []
        for c in legacyCopies(bundlePath: bundlePath, home: home, bundleID: bundleID, existing: existing)
        where c.path != (dest as NSString).standardizingPath {
            if isNewer(c.version, than: currentVersion) { return .stay("\(c.path) is newer (\(c.version ?? "?"))") }
            legacy.append(c)
        }
        return .offer(Plan(source: (bundlePath as NSString).standardizingPath, destination: dest, replacesExisting: replaces,
                           existingVersion: existingVersion, volumeToEject: eject, originalToTrash: leftover, reason: location,
                           legacyCopies: legacy))
    }

    // MARK: Live facts (read-only)

    private static let offeredKey = "cf.mover.offeredVersion"
    /// Set just before relaunching when Launch at Login was on: the new copy re-registers its login item.
    private static let reregisterKey = "cf.mover.reregisterLogin"

    /// Where a translocated app really lives (Security.framework SPI, looked up at run time; nil if unavailable).
    static func originalPath(ofTranslocated url: URL) -> String? {
        guard url.path.contains("/AppTranslocation/"),
              let h = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW),
              let sym = dlsym(h, "SecTranslocateCreateOriginalPathForURL") else { return nil }
        typealias Fn = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
        let fn = unsafeBitCast(sym, to: Fn.self)
        guard let u = fn(url as CFURL, nil)?.takeRetainedValue() else { return nil }
        return (u as URL).path
    }

    /// Classifies a mounted volume with DiskArbitration. A disk image reports the device model "Disk Image"
    /// over the "Virtual Interface" protocol; anything else that DiskArbitration knows is a real device
    /// (including read-only ones such as a locked SD card) and is never offered for ejecting.
    static func volumeKind(of volume: String) -> VolumeKind {
        let url = URL(fileURLWithPath: volume, isDirectory: true)
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
              let desc = DADiskCopyDescription(disk) as? [String: Any] else { return .unknown }
        let model = (desc[kDADiskDescriptionDeviceModelKey as String] as? String)?.trimmingCharacters(in: .whitespaces)
        let proto = (desc[kDADiskDescriptionDeviceProtocolKey as String] as? String)?.trimmingCharacters(in: .whitespaces)
        return model == "Disk Image" && proto == "Virtual Interface" ? .diskImage : .other
    }

    /// Bundle ID and version of the app at `path`, read straight from its Info.plist
    /// (`Bundle(path:)` caches per path, which would hide a copy replaced while we run).
    static func existingApp(at path: String) -> Existing? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let info = NSDictionary(contentsOfFile: (path as NSString).appendingPathComponent("Contents/Info.plist"))
        return Existing(bundleID: info?["CFBundleIdentifier"] as? String, version: info?["CFBundleShortVersionString"] as? String)
    }

    private static var bundleID: String { Bundle.main.bundleIdentifier ?? "com.cloudferry.app" }

    @MainActor private static func liveDecision(ignoringOffered: Bool) -> Decision {
        let url = Bundle.main.bundleURL
        return decide(
            bundlePath: url.path, originalPath: originalPath(ofTranslocated: url), home: NSHomeDirectory(),
            bundleID: bundleID, currentVersion: AppInfo.version,
            isTestDataDir: isTestDataDir, alreadyOffered: !ignoringOffered && Prefs.string(forKey: offeredKey) == AppInfo.version,
            systemApplicationsWritable: FileManager.default.isWritableFile(atPath: "/Applications"),
            existing: existingApp(at:), volumeKind: volumeKind(of:))
    }

    /// For the app menu: show "Move to Applications…" while running from a disk image / translocated copy.
    @MainActor static var canOfferMove: Bool {
        if case .offer = liveDecision(ignoringOffered: true) { return true }
        return false
    }

    // MARK: Launch-time offer

    /// Called shortly after launch (and from the app menu with `force`). Does nothing in test runs, when already
    /// in Applications, or after one offer per version unless forced (menu item, or right after a takeover).
    @MainActor static func offerIfNeeded(over window: NSWindow?, force: Bool = false) {
        guard !isTestDataDir else { return }
        guard case .offer(let plan) = liveDecision(ignoringOffered: force || tookOver) else { return }
        tookOver = false
        Prefs.set(AppInfo.version, forKey: offeredKey)
        let (alert, ejectBox) = makeAlert(plan)
        let handle: (NSApplication.ModalResponse) -> Void = { resp in
            guard resp == .alertFirstButtonReturn else { return }
            perform(plan, eject: ejectBox?.state == .on, over: window)
        }
        if let window, window.isVisible { alert.beginSheetModal(for: window, completionHandler: handle) }
        else { handle(alert.runModal()) }
    }

    @MainActor static func makeAlert(_ plan: Plan) -> (NSAlert, NSButton?) {
        let a = NSAlert()
        a.messageText = L("要移到「应用程序」文件夹吗？", "Move Gigaferry to your Applications folder?")
        var info: String
        if case .translocated = plan.reason {
            info = L("macOS 正在从一个临时的只读位置运行它，所以「开机自动启动」等功能可能不生效。移到「应用程序」就好了。",
                     "macOS is running it from a temporary read-only location, so things like Launch at Login may not stick. Moving it to Applications fixes that.")
        } else {
            info = L("它现在是直接从磁盘映像里打开的。移到「应用程序」后就可以推出磁盘映像，「开机自动启动」也能稳定生效。",
                     "It's running straight from the disk image. Once it's in Applications you can eject the disk image, and Launch at Login works reliably.")
        }
        if plan.replacesExisting {
            if let v = plan.existingVersion {
                info += "\n\n" + L("装好新版本后，「应用程序」里的旧版本（\(v)）会移到废纸篓，需要时可以放回。",
                                    "The older copy in Applications (\(v)) goes to the Trash after the new one is in place, so you can still put it back.")
            } else {
                info += "\n\n" + L("装好新版本后，「应用程序」里的旧版本会移到废纸篓，需要时可以放回。",
                                    "The older copy in Applications goes to the Trash after the new one is in place, so you can still put it back.")
            }
        }
        if let old = plan.legacyCopies.first {
            // The old name is shown on purpose: the user knows the app in Applications as CloudFerry.
            if let v = old.version {
                info += "\n\n" + L("CloudFerry 现在改名叫 Gigaferry。装好后，「应用程序」里的旧版 CloudFerry（\(v)）会移到废纸篓；队列、历史记录、设置和网盘连接都会保留。",
                                    "CloudFerry is now called Gigaferry. Once it's installed, the old CloudFerry app in Applications (\(v)) goes to the Trash; your queue, history, settings and Google Drive connection carry over.")
            } else {
                info += "\n\n" + L("CloudFerry 现在改名叫 Gigaferry。装好后，「应用程序」里的旧版 CloudFerry 会移到废纸篓；队列、历史记录、设置和网盘连接都会保留。",
                                    "CloudFerry is now called Gigaferry. Once it's installed, the old CloudFerry app in Applications goes to the Trash; your queue, history, settings and Google Drive connection carry over.")
            }
        }
        if let leftover = plan.originalToTrash {
            let folder = ((leftover as NSString).deletingLastPathComponent as NSString).lastPathComponent
            info += "\n\n" + L("原来那份（在「\(folder)」里）会移到废纸篓。", "The original copy in “\(folder)” will be moved to the Trash.")
        }
        if !plan.destination.hasPrefix("/Applications/") {
            info += "\n\n" + L("你没有写入 /Applications 的权限，所以会放到你自己的「应用程序」文件夹（~/Applications）。",
                               "You can't write to /Applications, so it will go to your own Applications folder (~/Applications).")
        }
        a.informativeText = info
        a.addButton(withTitle: L("移到「应用程序」", "Move to Applications"))
        a.addButton(withTitle: L("暂不", "Not Now")).keyEquivalent = "\u{1b}"
        var box: NSButton?
        if let vol = plan.volumeToEject {
            let name = (vol as NSString).lastPathComponent
            let b = NSButton(checkboxWithTitle: L("完成后推出磁盘映像「\(name)」", "Eject the “\(name)” disk image afterwards"), target: nil, action: nil)
            b.state = .on
            b.sizeToFit()
            a.accessoryView = b
            box = b
        }
        return (a, box)
    }

    // MARK: The file swap (pure apart from the injected file operations; self-tested on fake bundles)

    /// File operations used by `install`, injectable so the self-test can fail them on purpose
    /// and use a fake Trash.
    struct FileOps: Sendable {
        var copy: @Sendable (URL, URL) throws -> Void
        var trash: @Sendable (URL) throws -> URL?           // returns where the item went
        var move: @Sendable (URL, URL) throws -> Void
        var remove: @Sendable (URL) -> Void

        static let live = FileOps(
            copy: { try FileManager.default.copyItem(at: $0, to: $1) },
            trash: { url in
                var out: NSURL?
                try FileManager.default.trashItem(at: url, resultingItemURL: &out)
                let moved = out as URL?
                if let m = moved, m.pathExtension == "app" { unregisterFromLaunchServices(m) }
                return moved
            },
            move: { try FileManager.default.moveItem(at: $0, to: $1) },
            remove: { try? FileManager.default.removeItem(at: $0) })
    }

    /// A copy in the Trash stays registered with Launch Services, so Finder would keep offering it (Open With,
    /// right-click → Services under its old name). Unregister it and refresh the Services menu.
    static func unregisterFromLaunchServices(_ app: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")
        p.arguments = ["-u", app.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return }
        p.waitUntilExit()
        DispatchQueue.main.async { NSUpdateDynamicServices() }
    }

    enum InstallError: Error, Equatable {
        case copyFailed(String)                         // nothing in Applications was touched
        case destinationChanged(String)                 // Applications changed since the offer; nothing touched
        case replaceFailed(String, oldCopyInTrash: Bool)

        var message: String {
            switch self {
            case .copyFailed(let why):
                return L("复制没有完成（\(why)）。「应用程序」里的内容没有改动。", "The copy didn't complete (\(why)). Nothing in Applications was changed.")
            case .destinationChanged(let what):
                return L("「应用程序」里的 Gigaferry 刚刚变了（\(what)），为了安全没有替换它。",
                         "The Gigaferry in Applications changed in the meantime (\(what)), so it was left as it is.")
            case .replaceFailed(let why, let inTrash):
                return inTrash
                    ? L("新版本没能放进「应用程序」（\(why)）。旧版本在废纸篓里：打开废纸篓，右键选「放回原处」即可恢复。",
                        "The new version couldn't be put in Applications (\(why)). The old version is in the Trash: open the Trash and choose Put Back to restore it.")
                    : L("新版本没能放进「应用程序」（\(why)）。旧版本仍在原处，没有改动。",
                        "The new version couldn't be put in Applications (\(why)). The old version is still in place.")
            }
        }
    }

    /// Copies `source` into a hidden temporary sibling of `dest` first. Only once a complete copy exists is the
    /// destination checked again (still this app, still older) and moved to the Trash, and the copy moved into
    /// place. On any failure the temporary copy is removed; if the final move fails after the old copy went to
    /// the Trash, the old copy is moved back. Returns where the old copy went (nil when there was none).
    /// `legacy`: copies under the app's old name (CloudFerry.app) that go to the Trash once the new copy is in place.
    nonisolated static func install(source: URL, dest: URL, bundleID: String, version: String, ops: FileOps,
                                    legacy: [URL] = [],
                                    tempName: String = ".Gigaferry-\(UUID().uuidString).app") -> Result<URL?, InstallError> {
        let fm = FileManager.default
        let dir = dest.deletingLastPathComponent()
        do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        catch { return .failure(.copyFailed(error.localizedDescription)) }

        let tmp = dir.appendingPathComponent(tempName)
        do { try ops.copy(source, tmp) } catch {
            ops.remove(tmp)
            return .failure(.copyFailed(error.localizedDescription))
        }
        guard let copied = existingApp(at: tmp.path), copied.bundleID == bundleID, copied.version == version else {
            ops.remove(tmp)
            return .failure(.copyFailed(L("复制出来的 App 不完整", "the copied app is incomplete")))
        }

        var trashed: URL?
        if (try? fm.attributesOfItem(atPath: dest.path)) != nil {    // also catches a (broken) symlink
            guard let ex = existingApp(at: dest.path), ex.bundleID == bundleID else {
                ops.remove(tmp)
                return .failure(.destinationChanged(L("那里现在是别的 App", "something else is there now")))
            }
            if let v = ex.version, let c = SemVer.compare(v, version), c != .orderedAscending {
                ops.remove(tmp)
                return .failure(.destinationChanged(L("那里已经是 \(v)", "it is \(v) now")))
            }
            do { trashed = try ops.trash(dest) } catch {
                ops.remove(tmp)
                return .failure(.replaceFailed(error.localizedDescription, oldCopyInTrash: false))
            }
        }
        do { try ops.move(tmp, dest) } catch {
            var restored = trashed == nil
            if let t = trashed, (try? ops.move(t, dest)) != nil { restored = true }
            ops.remove(tmp)
            return .failure(.replaceFailed(error.localizedDescription, oldCopyInTrash: !restored))
        }
        // Only now that the new copy is in place: the old-name copies (a failure here leaves them where they are).
        _ = trashLegacy(legacy, keeping: dest, bundleID: bundleID, version: version, ops: ops)
        return .success(trashed)
    }

    // MARK: The move (only ever runs after the user clicks "Move to Applications")

    @MainActor static func perform(_ plan: Plan, eject: Bool, over window: NSWindow?) {
        let dest = URL(fileURLWithPath: plan.destination)
        // A copy that is running from the destination (or an old-name copy that is about to be trashed)
        // can't be replaced underneath itself.
        let running = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != getpid() && !$0.isTerminated }
            .compactMap { $0.bundleURL?.standardizedFileURL.path })
        if running.contains(dest.standardizedFileURL.path) {
            fail(L("「应用程序」里的 Gigaferry 正在运行。请先退出它，再从磁盘映像打开这个新版本。",
                   "The Gigaferry in Applications is running. Quit it first, then open this version from the disk image again."))
            return
        }
        if plan.legacyCopies.contains(where: { running.contains(URL(fileURLWithPath: $0.path).standardizedFileURL.path) }) {
            fail(L("「应用程序」里的 CloudFerry 正在运行。请先退出它，再从磁盘映像打开这个新版本。",
                   "The CloudFerry in Applications is running. Quit it first, then open this version from the disk image again."))
            return
        }
        let loginWasOn = SMAppService.mainApp.status == .enabled
        let progress = MoveProgressWindow()
        progress.present(over: window)
        let source = URL(fileURLWithPath: plan.source), id = bundleID, version = AppInfo.version
        let legacy = plan.legacyCopies.map { URL(fileURLWithPath: $0.path) }
        // The ~80 MB copy runs off the main thread.
        Task.detached(priority: .userInitiated) {
            let result = install(source: source, dest: dest, bundleID: id, version: version, ops: .live, legacy: legacy)
            await MainActor.run {
                progress.dismiss()
                switch result {
                case .failure(let e):
                    fail(e.message)
                case .success:
                    stripQuarantine(dest)   // the user already approved this build when opening it
                    // The translocated download: re-checked now, right before it goes to the Trash.
                    if let leftover = plan.originalToTrash,
                       isOwnCopy(leftover, name: dest.lastPathComponent, bundleID: id, existing: existingApp(at:)) {
                        _ = try? FileOps.live.trash(URL(fileURLWithPath: leftover))
                    }
                    if loginWasOn { Prefs.set(dest.standardizedFileURL.path, forKey: reregisterKey) }
                    relaunch(dest: dest.path, eject: eject ? plan.volumeToEject : nil)
                }
            }
        }
    }

    /// In the freshly moved copy: if Launch at Login was on before the move, point the login item at this copy.
    @MainActor static func finishMoveIfNeeded(engine: QueueEngine) {
        guard !isTestDataDir, let moved = Prefs.string(forKey: reregisterKey) else { return }
        guard moved == Bundle.main.bundleURL.standardizedFileURL.path else { return }
        Prefs.removeObject(forKey: reregisterKey)
        Prefs.set(moved, forKey: loginPathKey)   // migrateFromOldNameIfNeeded: already pointed here
        try? SMAppService.mainApp.unregister()
        do {
            try SMAppService.mainApp.register()
            engine.addLog(.info, L("已把开机自动启动指向「应用程序」里的 Gigaferry", "Launch at Login now opens the Gigaferry in Applications"))
        } catch {
            engine.addLog(.warn, L("开机自动启动需要在设置里重新打开：", "Turn Launch at Login on again in Settings: ") + error.localizedDescription)
        }
    }

    // MARK: Rename clean-up (CloudFerry → Gigaferry) for a copy already in Applications

    private static let legacyOfferedKey = "cf.mover.legacyOfferedVersion"
    /// The bundle path Launch at Login was last pointed at by `migrateFromOldNameIfNeeded`.
    private static let loginPathKey = "cf.mover.loginItemPath"

    /// Shortly after launch, only when this copy runs from an Applications folder (e.g. dragged in from the DMG
    /// by hand) and never in test runs:
    /// - Launch at Login: if it is on, re-register it once per bundle path, so it opens this copy and not the
    ///   old CloudFerry.app (same bundle identifier, so the setting itself carries over).
    /// - A leftover CloudFerry.app (same bundle identifier, not newer, not running) is offered for the Trash,
    ///   once per version. Nothing is moved without the user's click.
    @MainActor static func migrateFromOldNameIfNeeded(engine: QueueEngine, over window: NSWindow?) {
        guard !isTestDataDir else { return }
        let me = Bundle.main.bundleURL.standardizedFileURL.path
        guard classify(bundlePath: me, home: NSHomeDirectory()) == .applications else { return }
        if Prefs.string(forKey: loginPathKey) != me {
            Prefs.set(me, forKey: loginPathKey)
            if SMAppService.mainApp.status == .enabled {
                try? SMAppService.mainApp.unregister()
                if (try? SMAppService.mainApp.register()) != nil {
                    engine.addLog(.info, L("已把开机自动启动指向「应用程序」里的 Gigaferry", "Launch at Login now opens the Gigaferry in Applications"))
                } else {
                    engine.addLog(.warn, L("开机自动启动需要在设置里重新打开：", "Turn Launch at Login on again in Settings: ") + "SMAppService")
                }
            }
        }
        guard Prefs.string(forKey: legacyOfferedKey) != AppInfo.version else { return }
        var copies = legacyCleanup(bundlePath: me, home: NSHomeDirectory(), bundleID: bundleID, currentVersion: AppInfo.version,
                                   isTestDataDir: isTestDataDir, existing: existingApp(at:))
        // An old copy that is running right now is left alone (asked again at the next launch).
        let running = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != getpid() && !$0.isTerminated }
            .compactMap { $0.bundleURL?.standardizedFileURL.path })
        copies.removeAll { running.contains($0.path) }
        guard !copies.isEmpty else { return }
        Prefs.set(AppInfo.version, forKey: legacyOfferedKey)
        let alert = makeLegacyAlert(copies)
        let id = bundleID, version = AppInfo.version
        let handle: (NSApplication.ModalResponse) -> Void = { resp in
            guard resp == .alertFirstButtonReturn else { return }
            let moved = trashLegacy(copies.map { URL(fileURLWithPath: $0.path) }, keeping: Bundle.main.bundleURL,
                                    bundleID: id, version: version, ops: .live)
            if !moved.isEmpty {
                engine.addLog(.info, L("旧版 CloudFerry 已移到废纸篓", "The old CloudFerry app was moved to the Trash"))
            }
        }
        // As a sheet: if the first-run language page / tour is showing, AppKit queues it behind that sheet
        if let window, window.isVisible { alert.beginSheetModal(for: window, completionHandler: handle) }
        else { handle(alert.runModal()) }
    }

    @MainActor static func makeLegacyAlert(_ copies: [LegacyCopy]) -> NSAlert {
        let a = NSAlert()
        a.messageText = L("CloudFerry 现在叫 Gigaferry", "CloudFerry is now Gigaferry")
        if let v = copies.first?.version {
            a.informativeText = L("「应用程序」里还有旧版 CloudFerry（\(v)）。Gigaferry 就是同一个 App 换了名字：队列、历史记录、设置和网盘连接都已经在这里了。要把旧版移到废纸篓吗？需要时可以从废纸篓放回。",
                                  "The old CloudFerry app (\(v)) is still in Applications. Gigaferry is the same app with a new name — your queue, history, settings and Google Drive connection are already here. Move the old app to the Trash? You can put it back from the Trash if needed.")
        } else {
            a.informativeText = L("「应用程序」里还有旧版 CloudFerry。Gigaferry 就是同一个 App 换了名字：队列、历史记录、设置和网盘连接都已经在这里了。要把旧版移到废纸篓吗？需要时可以从废纸篓放回。",
                                  "The old CloudFerry app is still in Applications. Gigaferry is the same app with a new name — your queue, history, settings and Google Drive connection are already here. Move the old app to the Trash? You can put it back from the Trash if needed.")
        }
        a.addButton(withTitle: L("移到废纸篓", "Move to Trash"))
        a.addButton(withTitle: L("保留", "Keep")).keyEquivalent = "\u{1b}"
        return a
    }

    @MainActor private static func fail(_ message: String) {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = L("没能移到「应用程序」", "Couldn't move Gigaferry to Applications")
        a.informativeText = message + "\n\n" + L("你也可以在访达里把 Gigaferry 拖进「应用程序」文件夹。", "You can also drag Gigaferry into the Applications folder in Finder.")
        a.runModal()
    }

    private static func stripQuarantine(_ app: URL) {
        let attr = "com.apple.quarantine"
        var items = [app]
        if let e = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil) {
            for case let u as URL in e { items.append(u) }
        }
        for u in items { _ = u.withUnsafeFileSystemRepresentation { p in p.map { removexattr($0, attr, XATTR_NOFOLLOW) } } }
    }

    /// Arguments for the helper that waits for this process to exit, opens the new copy, then (optionally)
    /// ejects the disk image. Paths are passed as positional parameters, never spliced into the script.
    static func relaunchArguments(pid: Int32, dest: String, eject: String?) -> [String] {
        let script = """
        i=0; while /bin/kill -0 "$1" 2>/dev/null && [ $i -lt 300 ]; do /bin/sleep 0.2; i=$((i+1)); done
        /usr/bin/open "$2"
        if [ -n "$3" ]; then /bin/sleep 1; /usr/bin/hdiutil detach "$3" -quiet || true; fi
        """
        return ["-c", script, "Gigaferry-relaunch", String(pid), dest, eject ?? ""]
    }

    @MainActor private static func relaunch(dest: String, eject: String?) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = relaunchArguments(pid: getpid(), dest: dest, eject: eject)
        do { try p.run() } catch { NSWorkspace.shared.open(URL(fileURLWithPath: dest)); return }
        NSApp.terminate(nil)
        // Still here: quitting was cancelled (e.g. a transfer is running). Stop the helper we just started;
        // the new copy is already in Applications and will be used next time.
        if p.isRunning { p.terminate() }
    }

    // MARK: - Takeover: a newer copy opened while an older one is running

    struct RunningCopy: Equatable {
        let pid: pid_t; let version: String; let path: String
        /// Still running under the old name (CloudFerry.app): the prompts name it that way.
        var hasOldName: Bool { AppMover.hasLegacyName(path) }
    }

    /// Set by main.swift when the single-instance lock is held by an older copy; resolved at launch.
    nonisolated(unsafe) static var pendingTakeover: RunningCopy?
    /// A takeover just happened: show the move offer even if it was declined for this version before.
    nonisolated(unsafe) static var tookOver = false

    /// Pure: offer to take over only when this copy is strictly newer than the running one (an upgrade), or
    /// the same version still running under the app's old name (CloudFerry.app → Gigaferry.app); never in test
    /// runs and never when it is the very same bundle opened twice.
    static func shouldTakeOver(myVersion: String, myPath: String, otherVersion: String?, otherPath: String?,
                               isTestDataDir: Bool) -> Bool {
        guard !isTestDataDir, let ov = otherVersion else { return false }
        if let op = otherPath, (op as NSString).standardizingPath == (myPath as NSString).standardizingPath { return false }
        if SemVer.isNewer(myVersion, than: ov) { return true }
        if let op = otherPath, hasLegacyName(op), !hasLegacyName(myPath), SemVer.compare(myVersion, ov) == .orderedSame { return true }
        return false
    }

    /// main.swift: the running copy, when this copy should offer to replace it (nil = just step aside).
    static func olderRunningCopy() -> RunningCopy? {
        guard !isTestDataDir else { return nil }   // test runs never look at, let alone quit, a real copy
        let me = ProcessInfo.processInfo.processIdentifier
        guard let other = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .first(where: { $0.processIdentifier != me && !$0.isTerminated }),
              let otherURL = other.bundleURL else { return nil }
        let otherVersion = existingApp(at: otherURL.path)?.version
        guard shouldTakeOver(myVersion: AppInfo.version, myPath: Bundle.main.bundlePath, otherVersion: otherVersion,
                             otherPath: otherURL.path, isTestDataDir: isTestDataDir), let otherVersion else { return nil }
        return RunningCopy(pid: other.processIdentifier, version: otherVersion, path: otherURL.path)
    }

    @MainActor static func makeTakeoverAlert(mine: String, other: String, otherHasOldName: Bool = false) -> NSAlert {
        let a = NSAlert()
        a.messageText = otherHasOldName
            ? L("CloudFerry \(other) 还在运行", "CloudFerry \(other) is still running")     // the old name, as the user knows it
            : L("Gigaferry \(other) 还在运行", "Gigaferry \(other) is still running")
        a.informativeText = L("要退出 \(other)，改用新版本 \(mine) 吗？如果它正在传输，会先问你是否退出；已传完的文件不受影响，下次打开会接着传。",
                              "Quit \(other) and continue with \(mine)? If a transfer is running, it will ask you first. Finished files are kept and the queue picks up where it left off.")
        a.addButton(withTitle: L("退出 \(other) 并继续", "Quit \(other) and Continue"))
        a.addButton(withTitle: L("取消", "Cancel")).keyEquivalent = "\u{1b}"
        return a
    }

    /// AppDelegate, first thing at launch. Returns true when this copy now holds the single-instance lock
    /// and may start; false = the user kept the old copy (or it didn't quit): step aside.
    @MainActor static func resolveTakeover() -> Bool {
        guard let other = pendingTakeover else { return true }
        pendingTakeover = nil
        NSApp.activate(ignoringOtherApps: true)
        guard makeTakeoverAlert(mine: AppInfo.version, other: other.version, otherHasOldName: other.hasOldName).runModal() == .alertFirstButtonReturn else { return false }
        if let app = NSRunningApplication(processIdentifier: other.pid), !app.isTerminated {
            app.activate()            // bring it forward so its "a transfer is running" question (if any) is seen
            _ = app.terminate()       // a normal quit request: never forced
        }
        let waiter = LockWaitWindow(otherVersion: other.version, otherHasOldName: other.hasOldName)
        let ok = waiter.run(timeout: 120, acquire: SingleInstance.acquire)
        if ok { tookOver = true }
        return ok
    }
}

// MARK: - Small windows

/// Shown while waiting for the old copy to quit. Polls `acquire` in a modal session; Cancel gives up.
@MainActor
final class LockWaitWindow: NSObject {
    let panel: NSPanel
    private var timer: Timer?

    init(otherVersion: String, otherHasOldName: Bool = false) {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 120), styleMask: [.titled, .fullSizeContentView],
                        backing: .buffered, defer: false)
        panel.title = "Gigaferry"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        super.init()
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let title = makeLabel(otherHasOldName
                              ? L("正在等待 CloudFerry \(otherVersion) 退出…", "Waiting for CloudFerry \(otherVersion) to quit…")
                              : L("正在等待 Gigaferry \(otherVersion) 退出…", "Waiting for Gigaferry \(otherVersion) to quit…"), size: 13, weight: .semibold)
        let note = captionLabel(L("如果它问你是否中断传输，请在它的窗口里回答。", "If it asks about a running transfer, answer it there."), maxWidth: 330)
        let cancel = CFButton(L("取消", "Cancel"), style: .secondary) { NSApp.stopModal(withCode: .cancel) }
        cancel.keyEquivalent = "\u{1b}"
        let text = vstack([title, note], spacing: 4)
        let row = hstack([spinner, text], spacing: 12, alignment: .top)
        let col = vstack([row, hstack([flexibleSpacer(), cancel])], spacing: 14)
        col.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        root.addSubview(col)
        NSLayoutConstraint.activate([
            col.topAnchor.constraint(equalTo: root.topAnchor, constant: 22),
            col.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            col.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            col.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
            root.widthAnchor.constraint(equalToConstant: 420),
        ])
        for v in col.arrangedSubviews { v.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true }
        panel.contentView = root
        root.layoutSubtreeIfNeeded()
        panel.setContentSize(NSSize(width: 420, height: ceil(root.fittingSize.height)))
    }

    /// Runs until `acquire` succeeds (true), the user cancels or the timeout passes (false).
    func run(timeout: TimeInterval, acquire: @escaping () -> Bool) -> Bool {
        if acquire() { return true }
        let deadline = Date().addingTimeInterval(timeout)
        let t = Timer(timeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated {
                if acquire() { NSApp.stopModal(withCode: .OK) }
                else if Date() >= deadline { NSApp.stopModal(withCode: .abort) }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        panel.center()
        panel.orderFrontRegardless()   // not key: the old copy may need the user's answer first
        let result = NSApp.runModal(for: panel)
        t.invalidate()
        timer = nil
        panel.orderOut(nil)
        return result == .OK
    }
}

/// A small sheet (or window) while the app is copied into Applications.
@MainActor
final class MoveProgressWindow {
    private let panel: NSPanel
    private weak var parent: NSWindow?

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 90), styleMask: [.titled, .fullSizeContentView],
                        backing: .buffered, defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        let bar = NSProgressIndicator()
        bar.style = .bar
        bar.isIndeterminate = true
        bar.controlSize = .small
        bar.startAnimation(nil)
        let title = makeLabel(L("正在把 Gigaferry 移到「应用程序」…", "Moving Gigaferry to Applications…"), size: 13, weight: .semibold)
        let col = vstack([title, bar], spacing: 12)
        col.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        root.addSubview(col)
        NSLayoutConstraint.activate([
            col.topAnchor.constraint(equalTo: root.topAnchor, constant: 22),
            col.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            col.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
            col.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -22),
            root.widthAnchor.constraint(equalToConstant: 360),
            bar.widthAnchor.constraint(equalTo: col.widthAnchor),
        ])
        panel.contentView = root
        root.layoutSubtreeIfNeeded()
        panel.setContentSize(NSSize(width: 360, height: ceil(root.fittingSize.height)))
    }

    func present(over window: NSWindow?) {
        if let window, window.isVisible, window.attachedSheet == nil { parent = window; window.beginSheet(panel) }
        else { panel.center(); panel.makeKeyAndOrderFront(nil) }
    }

    func dismiss() {
        if let parent { parent.endSheet(panel) } else { panel.orderOut(nil) }
    }

    var window: NSWindow { panel }
}

// MARK: - Self-test

@MainActor
enum AppMoverSelfTest {
    /// GIGAFERRY_SELFTEST_MOVER=1 → MOVER_OK / MOVER_FAIL. Path decisions, the takeover rule, the lock wait
    /// and the file swap on fake bundles inside the test data directory (with a fake Trash). Nothing real is
    /// moved and no real disk is inspected. GIGAFERRY_SELFTEST_MOVER_VOLUME=/Volumes/CFTEST_… additionally
    /// checks the disk-image detector on a test image the caller created.
    static func run(engine: QueueEngine) {
        Task { @MainActor in
            var fails: [String] = []
            func check(_ ok: Bool, _ what: String) { if !ok { fails.append(what); FileHandle.standardError.write(Data("MOVER_CHECK_FAIL \(what)\n".utf8)) } }
            decisions(check)
            takeover(check)
            await lockWait(check)
            let swaps = installs(check)

            var extra = " installs=\(swaps)"
            if let vol = ProcessInfo.processInfo.environment["GIGAFERRY_SELFTEST_MOVER_VOLUME"] {
                // Only ever a CFTEST_ image the test created and attached.
                check((vol as NSString).lastPathComponent.hasPrefix("CFTEST_"), "volume must be a CFTEST_ test image")
                if (vol as NSString).lastPathComponent.hasPrefix("CFTEST_") {
                    let kind = AppMover.volumeKind(of: vol)
                    check(kind == .diskImage, "disk image detected at \(vol) (got \(kind))")
                    let d = AppMover.decide(bundlePath: vol + "/Gigaferry.app", originalPath: nil, home: "/Users/tester", bundleID: "com.cloudferry.app",
                                            currentVersion: "1.4.0", isTestDataDir: false, alreadyOffered: false, systemApplicationsWritable: true,
                                            existing: { _ in nil }, volumeKind: AppMover.volumeKind(of:))
                    if case .offer(let p) = d { check(p.volumeToEject == vol, "live disk image → offer with eject") } else { check(false, "live disk image → offer") }
                    extra += " diskImage=\(kind == .diskImage)"
                }
            }
            // The live launch hooks must be inert in test runs.
            check(isTestDataDir, "self-test runs with GIGAFERRY_DATA_DIR")
            check(AppMover.olderRunningCopy() == nil, "takeover never looks at real copies in test runs")
            FileHandle.standardError.write(Data((fails.isEmpty ? "MOVER_OK\(extra)\n" : "MOVER_FAIL \(fails.count) failures\n").utf8))
            engine.shutdown()
            exit(fails.isEmpty ? 0 : 1)
        }
    }

    private static func decisions(_ check: (Bool, String) -> Void) {
        typealias Existing = AppMover.Existing
        let home = "/Users/tester"
        let id = "com.cloudferry.app"
        /// `existing` answers for any path except old-name bundles (CloudFerry.app), which only `legacy` answers for.
        func lookup(_ p: String, original: String?, originalBundle: Existing?, existing: Existing?, legacy: [String: Existing]) -> Existing? {
            if p == original.map({ ($0 as NSString).standardizingPath }) { return originalBundle }
            if let l = legacy[p] { return l }
            return AppMover.hasLegacyName(p) ? nil : existing
        }
        func decide(_ path: String, original: String? = nil, offered: Bool = false, test: Bool = false, writable: Bool = true,
                    existing: Existing? = nil, originalBundle: Existing? = Existing(bundleID: "com.cloudferry.app", version: "1.4.0"),
                    legacy: [String: Existing] = [:], kind: AppMover.VolumeKind = .diskImage) -> AppMover.Decision {
            AppMover.decide(bundlePath: path, originalPath: original, home: home, bundleID: id, currentVersion: "1.4.0",
                            isTestDataDir: test, alreadyOffered: offered, systemApplicationsWritable: writable,
                            existing: { p in lookup(p, original: original, originalBundle: originalBundle, existing: existing, legacy: legacy) },
                            volumeKind: { _ in kind })
        }
        func plan(_ d: AppMover.Decision) -> AppMover.Plan? { if case .offer(let p) = d { return p } else { return nil } }
        func stays(_ d: AppMover.Decision) -> Bool { plan(d) == nil }

        // Classification
        check(AppMover.classify(bundlePath: "/Applications/Gigaferry.app", home: home) == .applications, "classify /Applications")
        check(AppMover.classify(bundlePath: "\(home)/Applications/Gigaferry.app", home: home) == .applications, "classify ~/Applications")
        check(AppMover.classify(bundlePath: "/ApplicationsOld/Gigaferry.app", home: home) == .elsewhere, "prefix must be a folder")
        check(AppMover.classify(bundlePath: "/Volumes/Gigaferry 1.4.0/Gigaferry.app", home: home) == .mountedVolume("/Volumes/Gigaferry 1.4.0"), "classify DMG")
        check(AppMover.classify(bundlePath: "/Volumes/Gigaferry.app", home: home) == .elsewhere, "bare /Volumes entry")
        check(AppMover.classify(bundlePath: "/private/var/folders/x/T/AppTranslocation/ABC/d/Gigaferry.app", home: home) == .translocated, "classify translocated")
        check(AppMover.classify(bundlePath: "/Applications/../Volumes/X/Gigaferry.app", home: home) == .mountedVolume("/Volumes/X"), "path standardised")

        // Decisions
        check(stays(decide("/Volumes/Gigaferry/Gigaferry.app", test: true)), "test data dir never offers")
        check(stays(decide("/Volumes/Gigaferry/Gigaferry.app", offered: true)), "offered once per version")
        check(stays(decide("/Applications/Gigaferry.app")), "already in /Applications")
        check(stays(decide("\(home)/Applications/Gigaferry.app")), "already in ~/Applications")
        check(stays(decide("\(home)/Downloads/Gigaferry.app")), "regular folder (not translocated) stays")
        check(stays(decide("/tmp/build/Gigaferry")), "bare binary stays")
        check(stays(decide("/Volumes/T7 Shield/Apps/Gigaferry.app", kind: .other)), "external SSD / locked card (not a disk image) stays")
        let share = plan(decide("/Volumes/Share/Gigaferry.app", kind: .unknown))
        check(share != nil && share?.volumeToEject == nil, "unidentified volume: move offered, never ejected")

        let fresh = plan(decide("/Volumes/Gigaferry 1.4.0/Gigaferry.app"))
        check(fresh == AppMover.Plan(source: "/Volumes/Gigaferry 1.4.0/Gigaferry.app", destination: "/Applications/Gigaferry.app",
                                     replacesExisting: false, existingVersion: nil, volumeToEject: "/Volumes/Gigaferry 1.4.0",
                                     originalToTrash: nil, reason: .mountedVolume("/Volumes/Gigaferry 1.4.0")), "DMG → /Applications, eject offered")
        let upgrade = plan(decide("/Volumes/Gigaferry/Gigaferry.app", existing: Existing(bundleID: id, version: "1.3.2")))
        check(upgrade?.replacesExisting == true && upgrade?.existingVersion == "1.3.2", "older copy goes to the Trash first")
        check(plan(decide("/Volumes/Gigaferry/Gigaferry.app", existing: Existing(bundleID: id, version: nil)))?.replacesExisting == true, "unknown version of our app is replaced")
        check(stays(decide("/Volumes/Gigaferry/Gigaferry.app", existing: Existing(bundleID: id, version: "1.4.0"))), "same version stays")
        check(stays(decide("/Volumes/Gigaferry/Gigaferry.app", existing: Existing(bundleID: id, version: "1.5"))), "never downgrades")
        check(stays(decide("/Volumes/Gigaferry/Gigaferry.app", existing: Existing(bundleID: "com.other.app", version: "0.1"))), "never trashes a different app")
        check(stays(decide("/Volumes/Gigaferry/Gigaferry.app", existing: Existing(bundleID: nil, version: nil))), "never trashes an unreadable bundle")
        check(plan(decide("/Volumes/Gigaferry/Gigaferry.app", writable: false))?.destination == "\(home)/Applications/Gigaferry.app", "falls back to ~/Applications")

        let tl = "/private/var/folders/x/T/AppTranslocation/ABC/d/Gigaferry.app"
        let dl = plan(decide(tl, original: "\(home)/Downloads/Gigaferry.app"))
        check(dl?.originalToTrash == "\(home)/Downloads/Gigaferry.app" && dl?.volumeToEject == nil && dl?.reason == .translocated, "translocated download is moved")
        check(plan(decide(tl, original: "\(home)/Downloads/Gigaferry.app", originalBundle: Existing(bundleID: "com.other.app", version: "1")))?.originalToTrash == nil,
              "original with another bundle ID is never trashed")
        check(plan(decide(tl, original: "\(home)/Downloads/Gigaferry.app", originalBundle: nil))?.originalToTrash == nil, "missing original is never trashed")
        check(plan(decide(tl, original: "\(home)/Downloads"))?.originalToTrash == nil, "a folder is never trashed")
        check(plan(decide(tl, original: "\(home)/Downloads/Other.app"))?.originalToTrash == nil, "a differently named bundle is never trashed")
        let tdmg = plan(decide(tl, original: "/Volumes/Gigaferry 1.4.0/Gigaferry.app"))
        check(tdmg?.volumeToEject == "/Volumes/Gigaferry 1.4.0" && tdmg?.originalToTrash == nil, "translocated DMG copy: eject, nothing trashed")
        check(plan(decide(tl, original: "/Volumes/T7/Gigaferry.app", kind: .other))?.volumeToEject == nil, "translocated from SSD: no eject")
        check(plan(decide(tl, original: "/Volumes/T7/Gigaferry.app", kind: .unknown))?.volumeToEject == nil, "translocated from unknown volume: no eject")
        check(plan(decide(tl, original: "/Volumes/T7/Gigaferry.app", kind: .other))?.originalToTrash == nil, "never trashes from a volume")
        check(plan(decide(tl))?.originalToTrash == nil, "unknown original: copy only")
        check(stays(decide(tl, original: "/Applications/Gigaferry.app")), "translocated /Applications copy stays")

        // Rename: CloudFerry.app (old name, same bundle id) in an Applications folder is replaced too
        typealias Legacy = AppMover.LegacyCopy
        let oldSys = "/Applications/CloudFerry.app", oldHome = "\(home)/Applications/CloudFerry.app"
        let dmg = "/Volumes/Gigaferry 1.4.0/Gigaferry.app"
        let ren = plan(decide(dmg, legacy: [oldSys: Existing(bundleID: id, version: "1.3.2")]))
        check(ren?.destination == "/Applications/Gigaferry.app" && ren?.replacesExisting == false
              && ren?.legacyCopies == [Legacy(path: oldSys, version: "1.3.2")], "old-name copy in /Applications goes to the Trash")
        check(plan(decide(dmg, legacy: [oldSys: Existing(bundleID: id, version: "1.3.2"), oldHome: Existing(bundleID: id, version: "1.2")]))?.legacyCopies
              == [Legacy(path: oldSys, version: "1.3.2"), Legacy(path: oldHome, version: "1.2")], "old-name copies in both Applications folders")
        let both = plan(decide(dmg, existing: Existing(bundleID: id, version: "1.3.9"), legacy: [oldSys: Existing(bundleID: id, version: "1.3.2")]))
        check(both?.replacesExisting == true && both?.legacyCopies.count == 1, "older Gigaferry and old-name copy both replaced")
        check(plan(decide(dmg, legacy: [oldSys: Existing(bundleID: "com.other.app", version: "1.0")]))?.legacyCopies == [], "old name, other bundle id: never touched")
        check(plan(decide(dmg, legacy: [oldSys: Existing(bundleID: nil, version: nil)]))?.legacyCopies == [], "old name, unreadable bundle: never touched")
        check(stays(decide(dmg, legacy: [oldSys: Existing(bundleID: id, version: "1.5")])), "newer old-name copy: never downgrades")
        check(plan(decide(dmg, legacy: [oldSys: Existing(bundleID: id, version: "1.4.0")]))?.legacyCopies.count == 1, "same version under the old name is replaced")
        check(plan(decide(dmg, legacy: [oldSys: Existing(bundleID: id, version: nil)]))?.legacyCopies.count == 1, "old-name copy of unknown version is replaced")
        let selfOld = plan(decide("/Volumes/X/CloudFerry.app", legacy: [oldSys: Existing(bundleID: id, version: "1.3.2")]))
        check(selfOld?.destination == oldSys && selfOld?.replacesExisting == true && selfOld?.legacyCopies == [], "an old-name build replaces its own name once")
        check(plan(decide(dmg, writable: false, legacy: [oldSys: Existing(bundleID: id, version: "1.3.2")]))?.legacyCopies.count == 1, "~/Applications install still lists /Applications old copy")

        // Rename clean-up for a copy already in Applications (dragged in by hand)
        func cleanup(_ path: String, _ legacy: [String: Existing], test: Bool = false) -> [Legacy] {
            AppMover.legacyCleanup(bundlePath: path, home: home, bundleID: id, currentVersion: "1.4.0", isTestDataDir: test,
                                   existing: { p in lookup(p, original: nil, originalBundle: nil, existing: nil, legacy: legacy) })
        }
        let old132 = [oldSys: Existing(bundleID: id, version: "1.3.2")]
        check(cleanup("/Applications/Gigaferry.app", old132) == [Legacy(path: oldSys, version: "1.3.2")], "in /Applications: offers the old copy")
        check(cleanup("\(home)/Applications/Gigaferry.app", old132).count == 1, "in ~/Applications: offers /Applications old copy")
        check(cleanup("/Applications/Gigaferry.app", old132, test: true).isEmpty, "test runs never offer")
        check(cleanup("/Volumes/Gigaferry/Gigaferry.app", old132).isEmpty, "not from a disk image (the move handles it)")
        check(cleanup("\(home)/Downloads/Gigaferry.app", old132).isEmpty, "not from a regular folder")
        check(cleanup("/Applications/Gigaferry.app", [oldSys: Existing(bundleID: id, version: "1.9")]).isEmpty, "newer old copy never offered")
        check(cleanup("/Applications/Gigaferry.app", [oldSys: Existing(bundleID: "com.other.app", version: "1")]).isEmpty, "other app never offered")
        check(cleanup(oldSys, old132).isEmpty, "an old-name copy never offers itself")
        check(AppMover.hasLegacyName("/Applications/./CloudFerry.app") && !AppMover.hasLegacyName("/Applications/Gigaferry.app"), "old name detected")

        // Helper script arguments: paths are positional parameters, never spliced into the script.
        let args = AppMover.relaunchArguments(pid: 42, dest: "/Applications/Cloud\"Ferry; rm -rf ~.app", eject: nil)
        check(args.count == 6 && args[0] == "-c" && !args[1].contains("Ferry") && args[3] == "42" && args[5] == "", "relaunch args")
    }

    private static func takeover(_ check: (Bool, String) -> Void) {
        func t(_ mine: String, _ other: String?, samePath: Bool = false, test: Bool = false) -> Bool {
            AppMover.shouldTakeOver(myVersion: mine, myPath: "/Volumes/Gigaferry/Gigaferry.app", otherVersion: other,
                                    otherPath: samePath ? "/Volumes/Gigaferry/./Gigaferry.app" : "/Applications/Gigaferry.app", isTestDataDir: test)
        }
        check(t("1.4.0", "1.3.2"), "newer copy offers to take over")
        check(!t("1.3.2", "1.3.2"), "same version just wakes the running copy")
        check(!t("1.3.1", "1.3.2"), "older copy never takes over")
        check(!t("1.4.0", nil), "unknown running version: no takeover")
        check(!t("1.4.0", "garbage"), "unreadable running version: no takeover")
        check(!t("1.4.0", "1.3.2", samePath: true), "same bundle opened twice: no takeover")
        check(!t("1.4.0", "1.3.2", test: true), "test runs never take over")
        check(t("1.4.0", "1.4.0-beta.2"), "release over its beta")
        // Rename: a running CloudFerry.app (same bundle id) is recognised; same version under the old name is taken over
        func o(_ mine: String, _ other: String, minePath: String = "/Volumes/Gigaferry/Gigaferry.app") -> Bool {
            AppMover.shouldTakeOver(myVersion: mine, myPath: minePath, otherVersion: other, otherPath: "/Applications/CloudFerry.app", isTestDataDir: false)
        }
        check(o("1.4.0", "1.3.2"), "newer copy takes over a running CloudFerry")
        check(o("1.4.0", "1.4.0"), "same version still named CloudFerry: taken over")
        check(!o("1.4.0", "1.5.0"), "newer CloudFerry: never")
        check(!o("1.4.0", "1.4.0", minePath: "/Volumes/X/CloudFerry.app"), "old name over old name, same version: no")
        check(!AppMover.shouldTakeOver(myVersion: "1.4.0", myPath: "/Volumes/Gigaferry/Gigaferry.app", otherVersion: "1.4.0",
                                       otherPath: "/Applications/CloudFerry.app", isTestDataDir: true), "test runs never take over CloudFerry")
        check(AppMover.RunningCopy(pid: 1, version: "1.3.2", path: "/Applications/CloudFerry.app").hasOldName
              && !AppMover.RunningCopy(pid: 1, version: "1.3.2", path: "/Applications/Gigaferry.app").hasOldName, "running copy name")
    }

    /// The modal wait used after asking the old copy to quit, against a lock this test holds on a separate
    /// descriptor (released after a moment, as the old copy's exit would), plus the timeout path.
    private static func lockWait(_ check: (Bool, String) -> Void) async {
        let path = AppPaths.supportDir.appendingPathComponent("takeover-test.lock").path
        let holder = open(path, O_CREAT | O_RDWR, 0o600)
        guard holder >= 0, flock(holder, LOCK_EX | LOCK_NB) == 0 else { check(false, "test lock could not be taken"); return }
        var waiterFD: Int32 = -1
        let acquire: () -> Bool = {
            let f = open(path, O_CREAT | O_RDWR, 0o600)
            guard f >= 0 else { return false }
            if flock(f, LOCK_EX | LOCK_NB) != 0 { close(f); return false }
            waiterFD = f
            return true
        }
        check(!acquire(), "lock is held before the old copy quits")
        // "The old copy quit" after a moment. A run-loop timer, like the real wait: main-queue blocks don't run
        // inside a modal session started from a main-queue job (this test runs in one).
        let release = Timer(timeInterval: 0.8, repeats: false) { _ in close(holder) }
        RunLoop.main.add(release, forMode: .common)
        let start = Date()
        let ok = LockWaitWindow(otherVersion: "1.3.2").run(timeout: 10, acquire: acquire)
        let waited = Date().timeIntervalSince(start)
        check(ok && waited >= 0.7 && waited < 5, "lock acquired once released (ok=\(ok) after \(String(format: "%.2f", waited))s)")
        // Timeout: nothing releases the lock → gives up.
        let blocker = open(path, O_CREAT | O_RDWR, 0o600)
        if waiterFD >= 0 { close(waiterFD); waiterFD = -1 }
        _ = flock(blocker, LOCK_EX | LOCK_NB)
        let t0 = Date()
        let gaveUp = !LockWaitWindow(otherVersion: "1.3.2").run(timeout: 0.6, acquire: acquire)
        check(gaveUp && Date().timeIntervalSince(t0) < 3, "wait times out when the old copy never quits")
        close(blocker)
        if waiterFD >= 0 { close(waiterFD) }
        try? FileManager.default.removeItem(atPath: path)
    }

    /// The file swap on fake bundles under the test data directory; the "Trash" is a folder there too.
    private static func installs(_ check: (Bool, String) -> Void) -> Int {
        let fm = FileManager.default
        let base = AppPaths.supportDir.appendingPathComponent("mover-test", isDirectory: true)
        guard base.path.contains("/.test/") || base.path.hasPrefix(NSTemporaryDirectory()) || base.path.hasPrefix("/private/tmp/") else {
            check(false, "fake bundles must live in a test directory (\(base.path))"); return 0
        }
        try? fm.removeItem(at: base)
        let apps = base.appendingPathComponent("Applications"), trash = base.appendingPathComponent("Trash"), dmg = base.appendingPathComponent("Volume")
        for d in [apps, trash, dmg] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
        let id = "com.cloudferry.app"
        func makeApp(_ url: URL, id: String = "com.cloudferry.app", version: String) {
            try? fm.removeItem(at: url)
            let contents = url.appendingPathComponent("Contents")
            try? fm.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
            (["CFBundleIdentifier": id, "CFBundleShortVersionString": version] as NSDictionary)
                .write(to: contents.appendingPathComponent("Info.plist"), atomically: true)
            let exe = url.deletingPathExtension().lastPathComponent      // Gigaferry, or CloudFerry for an old-name copy
            try? Data(repeating: 7, count: 4096).write(to: contents.appendingPathComponent("MacOS/\(exe)"))
        }
        let source = dmg.appendingPathComponent("Gigaferry.app"), dest = apps.appendingPathComponent("Gigaferry.app")
        makeApp(source, version: "1.4.0")
        final class Counter: @unchecked Sendable { var n = 0 }
        let trashed0 = Counter()
        let fakeTrash: @Sendable (URL) throws -> URL? = { url in
            let to = trash.appendingPathComponent("\(url.lastPathComponent)-\(UUID().uuidString.prefix(6))")
            try FileManager.default.moveItem(at: url, to: to)
            return to
        }
        var ops = AppMover.FileOps.live
        ops.trash = { u in trashed0.n += 1; return try fakeTrash(u) }
        func version(_ u: URL) -> String? { AppMover.existingApp(at: u.path)?.version }
        func leftovers() -> [String] { ((try? fm.contentsOfDirectory(atPath: apps.path)) ?? []).filter { $0.hasPrefix(".Gigaferry-") } }
        struct Boom: Error {}
        var runs = 0

        // 1) Nothing there yet
        try? fm.removeItem(at: dest)
        var r = AppMover.install(source: source, dest: dest, bundleID: id, version: "1.4.0", ops: ops); runs += 1
        check((try? r.get()) == .some(nil) && version(dest) == "1.4.0" && leftovers().isEmpty, "fresh install")

        // 2) Older copy is replaced; it goes to the (fake) Trash, the source stays
        makeApp(dest, version: "1.3.2"); trashed0.n = 0
        r = AppMover.install(source: source, dest: dest, bundleID: id, version: "1.4.0", ops: ops); runs += 1
        let trashed = (try? r.get()) ?? nil
        check(version(dest) == "1.4.0" && trashed.flatMap(version) == "1.3.2" && trashed0.n == 1 && leftovers().isEmpty && version(source) == "1.4.0",
              "older copy replaced, old one in Trash")

        // 3) Copy fails half-way: Applications untouched, partial copy removed
        makeApp(dest, version: "1.3.2"); trashed0.n = 0
        var failing = ops
        failing.copy = { from, to in
            try FileManager.default.createDirectory(at: to.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            try Data(count: 10).write(to: to.appendingPathComponent("Contents/MacOS/Gigaferry"))
            throw Boom()
        }
        r = AppMover.install(source: source, dest: dest, bundleID: id, version: "1.4.0", ops: failing); runs += 1
        if case .failure(.copyFailed) = r {} else { check(false, "copy failure reported") }
        check(version(dest) == "1.3.2" && trashed0.n == 0 && leftovers().isEmpty, "failed copy leaves Applications untouched")

        // 4) Copy "succeeds" but is incomplete (no Info.plist): untouched
        var hollow = ops
        hollow.copy = { _, to in try FileManager.default.createDirectory(at: to.appendingPathComponent("Contents"), withIntermediateDirectories: true) }
        r = AppMover.install(source: source, dest: dest, bundleID: id, version: "1.4.0", ops: hollow); runs += 1
        if case .failure(.copyFailed) = r {} else { check(false, "incomplete copy reported") }
        check(version(dest) == "1.3.2" && trashed0.n == 0 && leftovers().isEmpty, "incomplete copy leaves Applications untouched")

        // 5) A newer copy / another app appeared at the destination since the offer: untouched
        makeApp(dest, version: "1.5.0")
        r = AppMover.install(source: source, dest: dest, bundleID: id, version: "1.4.0", ops: ops); runs += 1
        if case .failure(.destinationChanged) = r {} else { check(false, "newer destination reported") }
        check(version(dest) == "1.5.0" && trashed0.n == 0 && leftovers().isEmpty, "never replaces a newer copy")
        makeApp(dest, id: "com.other.app", version: "0.1")
        r = AppMover.install(source: source, dest: dest, bundleID: id, version: "1.4.0", ops: ops); runs += 1
        if case .failure(.destinationChanged) = r {} else { check(false, "foreign destination reported") }
        check(AppMover.existingApp(at: dest.path)?.bundleID == "com.other.app" && trashed0.n == 0, "never replaces another app")

        // 6) Final move fails: the old copy is put back from the Trash
        makeApp(dest, version: "1.3.2"); trashed0.n = 0
        var stuck = ops
        stuck.move = { from, to in
            if from.lastPathComponent.hasPrefix(".Gigaferry-") { throw Boom() }
            try FileManager.default.moveItem(at: from, to: to)
        }
        r = AppMover.install(source: source, dest: dest, bundleID: id, version: "1.4.0", ops: stuck); runs += 1
        if case .failure(.replaceFailed(_, let inTrash)) = r { check(!inTrash, "old copy restored → not reported as in Trash") }
        else { check(false, "final move failure reported") }
        check(version(dest) == "1.3.2" && leftovers().isEmpty, "old copy restored after a failed final move")

        // 7) Final move and the restore both fail: reported as "in the Trash"
        makeApp(dest, version: "1.3.2")
        var broken = ops
        broken.move = { _, _ in throw Boom() }
        r = AppMover.install(source: source, dest: dest, bundleID: id, version: "1.4.0", ops: broken); runs += 1
        if case .failure(.replaceFailed(_, let inTrash)) = r { check(inTrash, "old copy left in Trash is reported") }
        else { check(false, "double failure reported") }
        check(leftovers().isEmpty, "temporary copy removed after a double failure")
        check(!AppMover.InstallError.replaceFailed("x", oldCopyInTrash: true).message.isEmpty, "error message")

        // 8) Rename: the old CloudFerry.app (same bundle id) in the same Applications folder is replaced by
        //    Gigaferry.app and goes to the (fake) Trash; only one copy is left.
        let old = apps.appendingPathComponent("CloudFerry.app")
        func visible() -> [String] { ((try? fm.contentsOfDirectory(atPath: apps.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted() }
        func inTrash(_ prefix: String) -> [URL] {
            ((try? fm.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil)) ?? []).filter { $0.lastPathComponent.hasPrefix(prefix) }
        }
        for u in (try? fm.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil)) ?? [] { try? fm.removeItem(at: u) }
        try? fm.removeItem(at: dest)
        makeApp(old, version: "1.3.2"); trashed0.n = 0
        r = AppMover.install(source: source, dest: dest, bundleID: id, version: "1.4.0", ops: ops, legacy: [old]); runs += 1
        check((try? r.get()) == .some(nil) && version(dest) == "1.4.0" && !fm.fileExists(atPath: old.path)
              && visible() == ["Gigaferry.app"] && trashed0.n == 1 && inTrash("CloudFerry.app").compactMap(version) == ["1.3.2"]
              && leftovers().isEmpty && version(source) == "1.4.0", "CloudFerry.app replaced by Gigaferry.app, old one in Trash")

        // 8b) Older Gigaferry.app and the old CloudFerry.app at once: both go, one copy left
        makeApp(dest, version: "1.3.9"); makeApp(old, version: "1.3.2"); trashed0.n = 0
        r = AppMover.install(source: source, dest: dest, bundleID: id, version: "1.4.0", ops: ops, legacy: [old]); runs += 1
        check(version(dest) == "1.4.0" && visible() == ["Gigaferry.app"] && trashed0.n == 2, "older Gigaferry and CloudFerry both replaced")

        // 8c) An old-name bundle of another app, or a newer one, is never trashed
        makeApp(old, id: "com.other.app", version: "0.1"); trashed0.n = 0
        r = AppMover.install(source: source, dest: dest, bundleID: id, version: "1.4.0", ops: ops, legacy: [old]); runs += 1
        if case .failure(.destinationChanged) = r {} else { check(false, "same-version destination reported") }
        check(AppMover.trashLegacy([old], bundleID: id, version: "1.4.0", ops: ops).isEmpty && fm.fileExists(atPath: old.path) && trashed0.n == 0,
              "old name, other bundle id: never trashed")
        makeApp(old, version: "1.5.0")
        check(AppMover.trashLegacy([old], bundleID: id, version: "1.4.0", ops: ops).isEmpty && version(old) == "1.5.0", "newer old-name copy: never trashed")
        let other = apps.appendingPathComponent("Other.app")
        makeApp(other, version: "1.0")
        check(AppMover.trashLegacy([other], bundleID: id, version: "1.4.0", ops: ops).isEmpty && fm.fileExists(atPath: other.path),
              "only old-name bundles are ever trashed by the rename clean-up")
        check(AppMover.trashLegacy([dest], keeping: dest, bundleID: id, version: "1.4.0", ops: ops).isEmpty && version(dest) == "1.4.0", "never trashes the kept copy")

        // 8d) The copy fails: the old CloudFerry.app stays where it is
        try? fm.removeItem(at: dest); try? fm.removeItem(at: other); makeApp(old, version: "1.3.2"); trashed0.n = 0
        r = AppMover.install(source: source, dest: dest, bundleID: id, version: "1.4.0", ops: failing, legacy: [old]); runs += 1
        check(version(old) == "1.3.2" && !fm.fileExists(atPath: dest.path) && trashed0.n == 0 && leftovers().isEmpty, "failed copy leaves CloudFerry.app untouched")

        // 8e) Clean-up of a copy dragged into Applications by hand (the trash step behind the launch offer)
        makeApp(dest, version: "1.4.0"); trashed0.n = 0
        let gone = AppMover.trashLegacy([old], keeping: dest, bundleID: id, version: "1.4.0", ops: ops)
        check(gone.count == 1 && visible() == ["Gigaferry.app"] && trashed0.n == 1, "clean-up trashes the leftover CloudFerry.app")

        try? fm.removeItem(at: base)
        return runs
    }

    /// GIGAFERRY_SNAPSHOT_MOVER=1: renders the move prompt, the takeover prompt, the wait window and the
    /// progress window (sample data, nothing is moved or quit).
    static func snapshot(to dir: String) async {
        let plan = AppMover.Plan(source: "/Volumes/Gigaferry 1.4.0/Gigaferry.app", destination: "/Applications/Gigaferry.app",
                                 replacesExisting: true, existingVersion: "1.3.2", volumeToEject: "/Volumes/Gigaferry 1.4.0",
                                 originalToTrash: nil, reason: .mountedVolume("/Volumes/Gigaferry 1.4.0"))
        let suffix = "\(AppTheme.current.rawValue)-\(Loc.current.rawValue).png"
        let move = AppMover.makeAlert(plan).0
        move.layout()
        await capture(move.window, "mover-" + suffix, to: dir)
        // The rename upgrade: CloudFerry.app in Applications, Gigaferry opened from its disk image
        let renamed = AppMover.Plan(source: "/Volumes/Gigaferry 1.6.0/Gigaferry.app", destination: "/Applications/Gigaferry.app",
                                    replacesExisting: false, existingVersion: nil, volumeToEject: "/Volumes/Gigaferry 1.6.0",
                                    originalToTrash: nil, reason: .mountedVolume("/Volumes/Gigaferry 1.6.0"),
                                    legacyCopies: [AppMover.LegacyCopy(path: "/Applications/CloudFerry.app", version: "1.5.1")])
        let moveRenamed = AppMover.makeAlert(renamed).0
        moveRenamed.layout()
        await capture(moveRenamed.window, "mover-rename-" + suffix, to: dir)
        let cleanup = AppMover.makeLegacyAlert([AppMover.LegacyCopy(path: "/Applications/CloudFerry.app", version: "1.5.1")])
        cleanup.layout()
        await capture(cleanup.window, "rename-cleanup-" + suffix, to: dir)
        let take = AppMover.makeTakeoverAlert(mine: "1.4.0", other: "1.3.2")
        take.layout()
        await capture(take.window, "takeover-" + suffix, to: dir)
        let takeOld = AppMover.makeTakeoverAlert(mine: "1.6.0", other: "1.5.1", otherHasOldName: true)
        takeOld.layout()
        await capture(takeOld.window, "takeover-oldname-" + suffix, to: dir)
        await capture(LockWaitWindow(otherVersion: "1.3.2").panel, "takeover-wait-" + suffix, to: dir)
        await capture(LockWaitWindow(otherVersion: "1.5.1", otherHasOldName: true).panel, "takeover-wait-oldname-" + suffix, to: dir)
        await capture(MoveProgressWindow().window, "mover-progress-" + suffix, to: dir)
    }

    private static func capture(_ w: NSWindow, _ name: String, to dir: String) async {
        w.center()
        w.orderFrontRegardless()
        try? await Task.sleep(nanoseconds: 900_000_000)
        var img = captureOwnWindow(w).map { NSBitmapImageRep(cgImage: $0) }
        if img == nil, let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds),
           let out = v.bitmapImageRepForCachingDisplay(in: v.bounds), let ctx = NSGraphicsContext(bitmapImageRep: out) {
            // Alert windows can't be captured from the window server; draw the content offscreen on the window colour.
            v.cacheDisplay(in: v.bounds, to: rep)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            v.effectiveAppearance.performAsCurrentDrawingAppearance {
                NSColor.windowBackgroundColor.setFill()
                NSRect(origin: .zero, size: v.bounds.size).fill()
            }
            rep.draw(in: NSRect(origin: .zero, size: v.bounds.size), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
            img = out
        }
        if let img {
            try? img.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name)"))
            FileHandle.standardError.write(Data("MOVER_SNAPSHOT \(name) \(img.pixelsWide)x\(img.pixelsHigh)\n".utf8))
        }
        w.orderOut(nil)
    }
}

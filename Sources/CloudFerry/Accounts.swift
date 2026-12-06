import AppKit

// Several Google accounts + Shared drives:
//   · RemoteSpec: "gdrive,team_drive=0AAA" ↔ base remote + Shared drive ID. Everything account-level (750 GB/day cap,
//     account email, nickname, key, quota) uses the base remote; everything location-level (listing, uploads) the spec.
//   · DriveQuery: Drive API URLs (files.list inside a Shared drive, drives.list) — pure, covered by the self-test
//   · AccountSidebar: the Browse sidebar's per-account sections — pure, covered by the self-test
//   · AccountStore: Shared-drive cache (memory + Prefs "cf.sharedDrives") and nicknames (Prefs "cf.remoteNicknames")
//   · QueueEngine helpers: displayName(forRemote:), locationName(spec:), cloudLocations(), refreshSharedDrives(…)
//   · fillLocationPopup(): destination pop-ups listing every account's My Drive and Shared drives
//   · AccountsSelfTest: CLOUDFERRY_SELFTEST_ACCOUNTS=1 → ACCOUNTS_OK / ACCOUNTS_FAIL (no network)

struct SharedDrive: Codable, Equatable, Hashable {
    let id: String
    let name: String
}

// MARK: - Specs

enum RemoteSpec {
    /// "gdrive,team_drive=0AAA" → "gdrive". rclone remote names can't contain commas, so the first comma ends the name.
    static func base(_ spec: String) -> String { String(spec.split(separator: ",", maxSplits: 1).first ?? Substring(spec)) }

    /// A connection parameter of a spec ("gdrive,team_drive=0AAA" + "team_drive" → "0AAA")
    static func param(_ key: String, in spec: String) -> String? {
        for part in spec.split(separator: ",").dropFirst() {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.count == 2, String(kv[0]) == key { return String(kv[1]) }
        }
        return nil
    }

    /// The Shared drive ID of a spec, nil for My Drive / other clouds
    static func teamDrive(_ spec: String) -> String? { param("team_drive", in: spec).flatMap { $0.isEmpty ? nil : $0 } }

    static func sharedDrive(remote: String, id: String) -> String { "\(base(remote)),team_drive=\(id)" }

    /// The spec part of a cloud fs ("gdrive,team_drive=X:Backups" → "gdrive,team_drive=X"); nil for local paths
    static func of(fs: String) -> String? {
        guard !fs.hasPrefix("/"), let c = fs.firstIndex(of: ":") else { return nil }
        let s = String(fs[..<c])
        return s.isEmpty ? nil : s
    }
}

// MARK: - Drive API URLs (pure)

enum DriveQuery {
    static let filesURL = "https://www.googleapis.com/drive/v3/files"
    static let drivesURL = "https://www.googleapis.com/drive/v3/drives"

    static func enc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? s
    }

    /// Children of a folder (not in the trash)
    static func childrenQuery(_ folderID: String) -> String { "'\(folderID)' in parents and trashed = false" }

    /// files.list. `driveID`: listing inside a Shared drive (corpora=drive&driveId=…); every call supports all drives.
    static func filesList(q: String, fields: String, driveID: String?, pageToken: String?, pageSize: Int = 1000) -> String {
        var parts = ["pageSize=\(pageSize)", "supportsAllDrives=true", "includeItemsFromAllDrives=true"]
        if let d = driveID, !d.isEmpty { parts += ["corpora=drive", "driveId=" + enc(d)] }
        parts.append("q=" + enc(q))
        parts.append("fields=" + enc(fields))
        if let t = pageToken, !t.isEmpty { parts.append("pageToken=" + enc(t)) }
        return filesURL + "?" + parts.joined(separator: "&")
    }

    /// drives.list: the Shared drives this account is a member of (paginated)
    static func drivesList(pageToken: String?) -> String {
        var s = drivesURL + "?pageSize=100&fields=" + enc("nextPageToken,drives(id,name)")
        if let t = pageToken, !t.isEmpty { s += "&pageToken=" + enc(t) }
        return s
    }

    static func parseDrives(_ data: Data) -> (drives: [SharedDrive], next: String?)? {
        guard let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let list = ((j["drives"] as? [[String: Any]]) ?? []).compactMap { d -> SharedDrive? in
            guard let id = d["id"] as? String, !id.isEmpty else { return nil }
            return SharedDrive(id: id, name: (d["name"] as? String) ?? id)
        }
        return (list, j["nextPageToken"] as? String)
    }
}

// MARK: - Browse sidebar model (pure)

enum AccountSidebar {
    struct Row: Equatable {
        enum Kind: String { case myDrive, sharedDrive, sharedWithMe, cloud, addAccount }
        let kind: Kind
        let remote: String
        let driveID: String?
        let title: String

        var root: BrowseRoot? {
            switch kind {
            case .myDrive, .cloud: return BrowseRoot(kind: .remote, remote: remote, title: title)
            case .sharedDrive: return BrowseRoot(kind: .sharedDrive, remote: remote, driveID: driveID, title: title)
            case .sharedWithMe: return BrowseRoot(kind: .sharedWithMe, remote: remote, title: title)
            case .addAccount: return nil
            }
        }
        var symbol: String? {
            switch kind {
            case .myDrive, .cloud: return nil   // BrowseRoot's own symbol
            case .sharedDrive: return "person.3"
            case .sharedWithMe: return "person.2"
            case .addAccount: return "plus.circle"
            }
        }
    }
    struct Section: Equatable {
        /// The account's remote for Google sections; nil for "Other clouds" and the add-account row
        let remote: String?
        /// Header text: the account's display name, "Other clouds", or "" (no header)
        let title: String
        /// Tooltip under the header: account email · connection name
        let tip: String?
        let rows: [Row]
        var isAccount: Bool { remote != nil }
    }

    /// Nickname, else the signed-in Google account's email, else the rclone remote name
    static func displayName(remote: String, email: String?, nickname: String?) -> String {
        if let n = nickname?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty { return n }
        if let e = email?.trimmingCharacters(in: .whitespacesAndNewlines), !e.isEmpty { return e }
        return remote
    }

    /// Google accounts first (in remote order), each: My Drive, its Shared drives (A→Z), Shared with me.
    /// Then non-Google remotes under "Other clouds", then the "Add Google account" row.
    static func build(remotes: [Remote], isGoogle: (Remote) -> Bool, emails: [String: String], nicknames: [String: String],
                      sharedDrives: [String: [SharedDrive]]) -> [Section] {
        var out: [Section] = []
        for r in remotes where isGoogle(r) {
            var rows = [Row(kind: .myDrive, remote: r.name, driveID: nil, title: L("我的云端硬盘", "My Drive"))]
            let drives = (sharedDrives[r.name] ?? []).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            rows += drives.map { Row(kind: .sharedDrive, remote: r.name, driveID: $0.id, title: $0.name) }
            rows.append(Row(kind: .sharedWithMe, remote: r.name, driveID: nil, title: L("与我共享", "Shared with me")))
            let email = emails[r.name]
            let title = displayName(remote: r.name, email: email, nickname: nicknames[r.name])
            var tip: [String] = []
            if let e = email, e != title { tip.append(e) }
            tip.append(L("连接：", "Connection: ") + r.name)
            out.append(Section(remote: r.name, title: title, tip: tip.joined(separator: "\n"), rows: rows))
        }
        let others = remotes.filter { !isGoogle($0) }
        if !others.isEmpty {
            out.append(Section(remote: nil, title: L("其他网盘", "Other clouds"), tip: nil,
                               rows: others.map { Row(kind: .cloud, remote: $0.name, driveID: nil, title: $0.name) }))
        }
        let hasGoogle = remotes.contains(where: isGoogle)
        out.append(Section(remote: nil, title: "", tip: nil,
                           rows: [Row(kind: .addAccount, remote: "", driveID: nil,
                                      title: hasGoogle ? L("添加 Google 账号…", "Add Google account…") : L("连接 Google Drive…", "Connect Google Drive…"))]))
        return out
    }
}

// MARK: - Store (Shared drives + nicknames)

@MainActor
final class AccountStore {
    static let shared = AccountStore()
    static let drivesKey = "cf.sharedDrives"
    static let nicknamesKey = "cf.remoteNicknames"
    /// Refresh each account's Shared drives at most this often (on demand = always)
    static let refreshInterval: TimeInterval = 300

    private(set) var sharedDrives: [String: [SharedDrive]] = [:]
    private var fetchedAt: [String: Date] = [:]
    private var inflight: Set<String> = []
    private(set) var lastError: [String: String] = [:]

    /// Test-only: CLOUDFERRY_FAKE_SHARED_DRIVES="fakedrive:Company Projects=0AAA,Archive=0BBB;other:…" (test data dirs only).
    /// Those remotes also count as Google accounts so the grouped sidebar can be rendered without a real account.
    static let fake: [String: [SharedDrive]] = {
        guard isTestDataDir, let s = ProcessInfo.processInfo.environment["CLOUDFERRY_FAKE_SHARED_DRIVES"] else { return [:] }
        return parseFake(s)
    }()

    static func parseFake(_ s: String) -> [String: [SharedDrive]] {
        var out: [String: [SharedDrive]] = [:]
        for entry in s.split(separator: ";") {
            guard let c = entry.firstIndex(of: ":") else { continue }
            let remote = entry[..<c].trimmingCharacters(in: .whitespaces)
            guard !remote.isEmpty else { continue }
            out[remote] = entry[entry.index(after: c)...].split(separator: ",").compactMap { pair in
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard kv.count == 2 else { return nil }
                let name = kv[0].trimmingCharacters(in: .whitespaces), id = kv[1].trimmingCharacters(in: .whitespaces)
                return name.isEmpty || id.isEmpty ? nil : SharedDrive(id: id, name: name)
            }
        }
        return out
    }

    init() { reload() }

    /// (Re)reads the cache from Prefs (also used by the self-test to check persistence)
    func reload() {
        if let d = Prefs.data(forKey: Self.drivesKey), let v = try? JSONDecoder().decode([String: [SharedDrive]].self, from: d) {
            sharedDrives = v
        } else {
            sharedDrives = [:]
        }
        for (k, v) in Self.fake { sharedDrives[k] = v }
    }

    func drives(for remote: String) -> [SharedDrive] { sharedDrives[RemoteSpec.base(remote)] ?? [] }

    func setDrives(_ list: [SharedDrive], for remote: String) {
        sharedDrives[remote] = list
        persist()
    }

    func forget(_ remote: String) {
        sharedDrives[remote] = nil
        fetchedAt[remote] = nil
        lastError[remote] = nil
        persist()
        setNickname(nil, for: remote)
    }

    private func persist() {
        let real = sharedDrives.filter { Self.fake[$0.key] == nil }
        Prefs.set(try? JSONEncoder().encode(real), forKey: Self.drivesKey)
    }

    func shouldRefresh(_ remote: String, force: Bool, now: Date = Date()) -> Bool {
        if inflight.contains(remote) || Self.fake[remote] != nil { return false }
        if force { return true }
        guard let t = fetchedAt[remote] else { return true }
        return now.timeIntervalSince(t) >= Self.refreshInterval
    }
    func begin(_ remote: String) { inflight.insert(remote); fetchedAt[remote] = Date() }
    func end(_ remote: String, error: String?) { inflight.remove(remote); lastError[remote] = error }
    func isRefreshing(_ remote: String) -> Bool { inflight.contains(remote) }

    // Nicknames
    var nicknames: [String: String] { (Prefs.dictionary(forKey: Self.nicknamesKey) as? [String: String]) ?? [:] }
    func setNickname(_ name: String?, for remote: String) {
        var d = nicknames
        let t = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if t.isEmpty { d[remote] = nil } else { d[remote] = String(t.prefix(60)) }
        if d == nicknames { return }
        Prefs.set(d, forKey: Self.nicknamesKey)
    }
}

/// One place a backup can go: an account's My Drive (spec = remote) or one of its Shared drives
struct CloudLocation: Equatable {
    let spec: String
    let title: String
    let isSharedDrive: Bool
}

// MARK: - Engine helpers

extension QueueEngine {
    /// Google Drive accounts (in test data dirs also the remotes named in CLOUDFERRY_FAKE_SHARED_DRIVES)
    func isGoogleAccount(_ r: Remote) -> Bool { r.isDrive || AccountStore.fake[r.name] != nil }
    var googleAccounts: [Remote] { remotes.filter { isGoogleAccount($0) } }

    var remoteNicknames: [String: String] { AccountStore.shared.nicknames }
    func nickname(forRemote spec: String) -> String? { AccountStore.shared.nicknames[RemoteSpec.base(spec)] }
    func setNickname(_ name: String?, forRemote spec: String) {
        AccountStore.shared.setNickname(name, for: RemoteSpec.base(spec))
        objectWillChange.send()
    }

    /// What the app calls an account / cloud: nickname, else the Google account's email, else the remote name
    func displayName(forRemote spec: String) -> String {
        let b = RemoteSpec.base(spec)
        return AccountSidebar.displayName(remote: b, email: accountEmail(for: b), nickname: nickname(forRemote: b))
    }

    func sharedDrives(for remote: String) -> [SharedDrive] { AccountStore.shared.drives(for: remote) }
    var allSharedDrives: [String: [SharedDrive]] { AccountStore.shared.sharedDrives }
    func sharedDriveName(remote: String, id: String) -> String? { sharedDrives(for: remote).first { $0.id == id }?.name }

    /// Friendly name of a location spec: "Company Projects · work@company.com", "you@gmail.com", "b2"…
    func locationName(spec: String) -> String {
        let b = RemoteSpec.base(spec)
        let account = displayName(forRemote: b)
        if let id = RemoteSpec.teamDrive(spec) {
            return (sharedDriveName(remote: b, id: id) ?? L("共享云端硬盘", "Shared drive")) + " · " + account
        }
        if RemoteSpec.param("shared_with_me", in: spec) == "true" { return L("与我共享", "Shared with me") + " · " + account }
        return account
    }

    /// The label stored with a job: "gdrive: path" as before; locations with parameters get their friendly name
    func destLabel(spec: String, path: String) -> String {
        spec.contains(",") ? "\(locationName(spec: spec)): \(path)" : "\(spec): \(path)"
    }

    /// Every place a backup can go, for destination pop-ups: each cloud, and under each Google account its Shared drives
    func cloudLocations() -> [CloudLocation] {
        var out: [CloudLocation] = []
        for r in remotes {
            guard isGoogleAccount(r) else { out.append(CloudLocation(spec: r.name, title: "\(r.name) · \(r.typeLabel)", isSharedDrive: false)); continue }
            let account = displayName(forRemote: r.name)
            out.append(CloudLocation(spec: r.name, title: account + " · " + L("我的云端硬盘", "My Drive"), isSharedDrive: false))
            for d in sharedDrives(for: r.name).sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
                out.append(CloudLocation(spec: RemoteSpec.sharedDrive(remote: r.name, id: d.id), title: account + " · " + d.name, isSharedDrive: true))
            }
        }
        return out
    }

    /// Changes whenever something the account sidebar / pickers show changes
    var accountsSignature: String {
        let g = googleAccounts.map(\.name)
        return g.map { n in
            n + "=" + (accountEmails[n] ?? "") + "/" + (remoteNicknames[n] ?? "") + "/"
                + sharedDrives(for: n).map { $0.id + ":" + $0.name }.joined(separator: ",")
        }.joined(separator: ";")
    }

    /// Reads this account's Shared drives from Google (drives.list, paginated) into the cache.
    /// Throttled to once per 5 minutes unless `force`. Never runs in test runs (no Google calls there).
    @discardableResult
    func refreshSharedDrives(remote name: String, force: Bool = false) async -> Bool {
        let base = RemoteSpec.base(name)
        let store = AccountStore.shared
        guard remote(named: base)?.isDrive == true, !isTestDataDir, store.shouldRefresh(base, force: force) else { return false }
        store.begin(base)
        var all: [SharedDrive] = []
        var token: String? = nil
        var failure: String? = nil
        for _ in 0..<20 {
            guard let (code, data) = await driveRequest(remote: base, "GET", DriveQuery.drivesList(pageToken: token)) else {
                failure = L("网络请求失败", "Request failed"); break
            }
            guard code == 200, let page = DriveQuery.parseDrives(data) else {
                failure = "HTTP \(code)"; break
            }
            all += page.drives
            token = page.next
            if token == nil { break }
        }
        store.end(base, error: failure)
        if let failure {
            addLog(.warn, L("读取共享云端硬盘失败（", "Couldn't read Shared drives (") + base + "): " + failure)
            return false
        }
        if all != store.drives(for: base) {
            store.setDrives(all, for: base)
            objectWillChange.send()
            addLog(.info, L("「\(base)」有 \(all.count) 个共享云端硬盘", "“\(base)” has \(all.count) Shared drive(s)"))
        }
        return true
    }

    /// Refresh every Google account's Shared drives (each at most every 5 minutes unless forced)
    func refreshAllSharedDrives(force: Bool = false) {
        for r in remotes where r.isDrive && AccountStore.shared.shouldRefresh(r.name, force: force) {
            Task { await self.refreshSharedDrives(remote: r.name, force: force) }
        }
    }

    /// A remote was removed: drop its nickname and cached Shared drives
    func forgetAccountExtras(_ name: String) {
        AccountStore.shared.forget(RemoteSpec.base(name))
        objectWillChange.send()
    }

    /// Google remotes that use the user's own key (offered as "Use the same Google key" when adding an account)
    var ownKeyDriveRemotes: [Remote] { remotes.filter { $0.isDrive && $0.usesOwnClient } }

    /// Sign in a new account with the same own Google key as `source`. The ID / secret are read from rclone's config
    /// inside the app and handed straight to rclone; they are never logged or shown.
    func connectWithSameKey(as source: String, name: String, owner: AnyObject? = nil, completion: @escaping (Bool) -> Void) {
        Task { @MainActor in
            guard let client, let cfg = try? await client.call("config/get", ["name": RemoteSpec.base(source)]),
                  (cfg["type"] as? String) == "drive" else {
                self.lastConnectFailure = L("找不到网盘「\(source)」。", "Couldn't find “\(source)”.")
                completion(false); return
            }
            let id = ((cfg["client_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let secret = ((cfg["client_secret"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else {
                self.lastConnectFailure = L("「\(source)」没有用自己的通道。", "“\(source)” doesn't use its own key.")
                completion(false); return
            }
            self.connectDrive(name: name, clientID: id, clientSecret: secret, useOwnClientID: true, owner: owner, completion: completion)
        }
    }

    /// Another remote signed in to the same Google account (adding "another" account that turned out to be the same one)
    func duplicateAccount(of name: String) -> String? {
        guard let e = accountEmails[name]?.lowercased(), !e.isEmpty else { return nil }
        return googleAccounts.first { $0.name != name && accountEmails[$0.name]?.lowercased() == e }?.name
    }
}

// MARK: - Drags between accounts / drives (pure, covered by the self-test)

enum CrossDrop {
    /// Dragging from `from` to `to` changes Google account, or goes between My Drive and a Shared drive (or two Shared
    /// drives). rclone can't move those server-side: every byte goes through this Mac, so Browse asks first.
    static func crosses(from: String, to: String) -> Bool {
        RemoteSpec.base(from) != RemoteSpec.base(to) || RemoteSpec.teamDrive(from) != RemoteSpec.teamDrive(to)
    }

    struct CopyJob: Equatable {
        let sourceFs: String
        let destFs: String
        let destPath: String
        let label: String
        let isSingleFile: Bool
    }

    /// Queue entries that copy dragged items into `toSpec:toDir`. A file lands in toDir; a folder becomes toDir/<name>.
    static func copyJobs(_ items: [DragItem], toSpec: String, toDir: String) -> [CopyJob] {
        let dir = toDir.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return items.map { it in
            let dst = it.isDir ? (dir.isEmpty ? it.name : dir + "/" + it.name) : dir
            return CopyJob(sourceFs: "\(it.spec):\(it.path)", destFs: "\(toSpec):\(dst)", destPath: dst,
                           label: it.name, isSingleFile: !it.isDir)
        }
    }

    /// Total of the sizes we know; `complete` is false when a file or folder's size isn't known
    static func totalSize(_ items: [DragItem], folderBytes: (DragItem) -> Int64?) -> (bytes: Int64, complete: Bool) {
        var total: Int64 = 0, complete = true
        for it in items {
            let b = it.isDir ? folderBytes(it) : (it.size >= 0 ? it.size : nil)
            if let b, b >= 0 { total += b } else { complete = false }
        }
        return (total, complete)
    }
}

// MARK: - Destination pop-ups

/// Fills a pop-up with every cloud location (Shared drives indented under their account). Items carry the spec as
/// representedObject; `noneTitle` adds a first item with no spec. Selects `selected` (falls back to its account).
@MainActor
func fillLocationPopup(_ p: NSPopUpButton, engine: QueueEngine, selected: String?, noneTitle: String? = nil) {
    p.removeAllItems()
    guard let menu = p.menu else { return }
    if let n = noneTitle { menu.addItem(NSMenuItem(title: n, action: nil, keyEquivalent: "")) }
    for loc in engine.cloudLocations() {
        // addItem(withTitle:) would drop items whose titles repeat; the menu keeps them
        let it = NSMenuItem(title: loc.title, action: nil, keyEquivalent: "")
        it.representedObject = loc.spec
        it.indentationLevel = loc.isSharedDrive ? 1 : 0
        it.toolTip = loc.spec
        menu.addItem(it)
    }
    // A Shared drive we haven't listed yet (cache still empty): keep it selectable instead of silently showing My Drive
    if let s = selected, s.contains(","), engine.remote(named: s) != nil,
       !p.itemArray.contains(where: { ($0.representedObject as? String) == s }) {
        let it = NSMenuItem(title: engine.locationName(spec: s), action: nil, keyEquivalent: "")
        it.representedObject = s
        it.indentationLevel = 1
        menu.addItem(it)
    }
    let specs = p.itemArray.map { $0.representedObject as? String }
    if let s = selected, let i = specs.firstIndex(of: s) ?? specs.firstIndex(of: RemoteSpec.base(s)) {
        p.selectItem(at: i)
    } else if p.numberOfItems > 0 {
        p.selectItem(at: 0)
    }
}

extension NSPopUpButton {
    /// The location spec of the selected item (see fillLocationPopup)
    var selectedSpec: String? { selectedItem?.representedObject as? String }
}

// MARK: - Browse sidebar: an account's header

/// "person icon  Display name ……… ⋯": right-click or ⋯ opens the account menu
final class AccountHeaderView: NSView {
    var onMenu: (() -> NSMenu?)?
    private let more = CFButton("", style: .icon, symbol: "ellipsis")

    init(title: String, tip: String?) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let icon = NSImageView(image: NSImage(systemSymbolName: "person.crop.circle", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        icon.contentTintColor = .tertiaryLabelColor
        let label = makeLabel(title, size: 11.5, weight: .semibold, color: .secondaryLabelColor)
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        more.toolTip = L("账号选项", "Account options")
        more.onAction { [weak self] in
            guard let self, let m = self.onMenu?() else { return }
            m.popUp(positioning: nil, at: NSPoint(x: 0, y: self.more.bounds.height + 2), in: self.more)
        }
        let h = hstack([icon, label, flexibleSpacer(), more], spacing: 6)
        h.translatesAutoresizingMaskIntoConstraints = false
        addSubview(h)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 34),
            h.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            h.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            h.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            icon.widthAnchor.constraint(equalToConstant: 14),
        ])
        toolTip = tip.map { title + "\n" + $0 } ?? title
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func menu(for event: NSEvent) -> NSMenu? { onMenu?() }
}

// MARK: - Rename an account

@MainActor
func promptAccountNickname(engine: QueueEngine, remote: String, window: NSWindow?) {
    let a = NSAlert()
    a.messageText = L("给这个账号起个名字", "Name this account")
    let email = engine.accountEmail(for: remote)
    a.informativeText = L("只在 CloudFerry 里显示（比如「个人」「公司」），不会改动 Google 账号或网盘。留空 = 显示账号邮箱。",
                          "Only shown inside CloudFerry (for example “Personal” or “Company”); nothing changes in Google. Leave empty to show the account's email.")
        + "\n\n" + (email.map { $0 + " · " } ?? "") + L("连接：", "Connection: ") + remote
    let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    tf.stringValue = engine.nickname(forRemote: remote) ?? ""
    tf.placeholderString = email ?? remote
    a.accessoryView = tf
    a.addButton(withTitle: L("保存", "Save"))
    a.addButton(withTitle: L("取消", "Cancel"))
    a.window.initialFirstResponder = tf
    let apply: (NSApplication.ModalResponse) -> Void = { r in
        guard r == .alertFirstButtonReturn else { return }
        engine.setNickname(tf.stringValue, forRemote: remote)
    }
    if let window { a.beginSheetModal(for: window) { r in MainActor.assumeIsolated { apply(r) } } } else { apply(a.runModal()) }
}

// MARK: - Self-test (CLOUDFERRY_SELFTEST_ACCOUNTS=1, test data dir + temporary RCLONE_CONFIG; no network)

@MainActor
enum AccountsSelfTest {
    static func run(engine: QueueEngine) {
        Task { @MainActor in await body(engine) }
    }

    private static func body(_ engine: QueueEngine) async {
        do {
            var fails: [String] = []
            var log: [String] = []
            func check(_ ok: Bool, _ what: String) { if !ok { fails.append(what) } }
            func finish() -> Never {
                let ok = fails.isEmpty
                FileHandle.standardError.write(Data(((ok ? "ACCOUNTS_OK " : "ACCOUNTS_FAIL ") + log.joined(separator: " ")
                    + (ok ? "" : " failures=[" + fails.joined(separator: "; ") + "]") + "\n").utf8))
                engine.shutdown()
                exit(ok ? 0 : 1)
            }
            let env = ProcessInfo.processInfo.environment
            guard isTestDataDir, let cfg = env["RCLONE_CONFIG"], !cfg.hasPrefix(NSHomeDirectory() + "/.config") else {
                fails.append("unsafe environment: needs CLOUDFERRY_DATA_DIR and a temporary RCLONE_CONFIG"); finish()
            }
            for _ in 0..<300 where !(engine.ready && engine.remote(named: "fakedrive") != nil) {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard engine.ready, engine.remote(named: "fakedrive")?.type == "alias" else { fails.append("engine not ready / no fakedrive alias"); finish() }

            // 1) BrowseRoot: Shared drive spec, Codable round trip, prefs saved by older versions
            let sd = BrowseRoot(kind: .sharedDrive, remote: "gdrive", driveID: "0AAA", title: "Company Projects")
            check(sd.spec == "gdrive,team_drive=0AAA", "sharedDrive spec = \(sd.spec)")
            check(BrowseRoot(kind: .remote, remote: "gdrive", title: "My Drive").spec == "gdrive", "remote spec")
            check(BrowseRoot(kind: .sharedWithMe, remote: "gdrive", title: "x").spec == "gdrive,shared_with_me=true", "sharedWithMe spec")
            let rt = (try? JSONEncoder().encode([sd])).flatMap { try? JSONDecoder().decode([BrowseRoot].self, from: $0) }
            check(rt == [sd], "sharedDrive Codable round trip")
            let old = #"[{"kind":"link","remote":"gdrive","folderID":"1AbCdEfGhIjKlMnOp","title":"Shoot"},{"kind":"remote","remote":"gdrive","title":"My Drive"}]"#
            let decoded = try? JSONDecoder().decode([BrowseRoot].self, from: Data(old.utf8))
            check(decoded?.count == 2 && decoded?[0].kind == .link && decoded?[0].folderID == "1AbCdEfGhIjKlMnOp" && decoded?[0].driveID == nil
                  && decoded?[1].spec == "gdrive", "old prefs decode")
            log.append("roots=ok")

            // 2) Specs: base remote, Shared drive ID, fs parsing; engine lookups use the base remote
            check(RemoteSpec.base("gdrive,team_drive=0AAA") == "gdrive" && RemoteSpec.base("gdrive") == "gdrive", "RemoteSpec.base")
            check(RemoteSpec.teamDrive("gdrive,team_drive=0AAA") == "0AAA" && RemoteSpec.teamDrive("gdrive") == nil
                  && RemoteSpec.teamDrive("gdrive,shared_with_me=true") == nil, "RemoteSpec.teamDrive")
            check(RemoteSpec.of(fs: "gdrive,team_drive=0AAA:Backups/A001") == "gdrive,team_drive=0AAA" && RemoteSpec.of(fs: "/Volumes/A") == nil, "RemoteSpec.of")
            check(engine.remoteName(of: "gdrive,team_drive=0AAA:Backups") == "gdrive", "remoteName(of:) strips team_drive")
            check(FolderSizeStore.baseRemote("gdrive,team_drive=0AAA") == "gdrive", "FolderSizeStore.baseRemote")
            check(engine.remote(named: "fakedrive,team_drive=0AAA")?.name == "fakedrive", "remote(named:) with a spec")
            check(engine.remote(named: "fakedrive") != nil && engine.remote(named: "nope,team_drive=0AAA") == nil, "remote(named:) plain / unknown")
            log.append("specs=ok")

            // 3) Drive API query building
            let inDrive = DriveQuery.filesList(q: DriveQuery.childrenQuery("0AAA"), fields: "files(id)", driveID: "0AAA", pageToken: "tok 1")
            for part in ["corpora=drive", "driveId=0AAA", "supportsAllDrives=true", "includeItemsFromAllDrives=true", "pageToken=tok%201",
                         "q=%270AAA%27%20in%20parents%20and%20trashed%20%3D%20false"] {
                check(inDrive.contains(part), "files.list in a Shared drive has \(part)")
            }
            let myDrive = DriveQuery.filesList(q: "x", fields: "files(id)", driveID: nil, pageToken: nil)
            check(!myDrive.contains("corpora=") && !myDrive.contains("driveId=") && myDrive.contains("supportsAllDrives=true")
                  && !myDrive.contains("pageToken"), "files.list in My Drive: no corpora / driveId")
            check(DriveQuery.drivesList(pageToken: nil).hasPrefix("https://www.googleapis.com/drive/v3/drives?pageSize=100&fields="), "drives.list URL")
            let page = DriveQuery.parseDrives(Data(#"{"nextPageToken":"n2","drives":[{"id":"0AAA","name":"Company Projects"},{"id":"0BBB","name":"Archive"},{"name":"no id"}]}"#.utf8))
            check(page?.drives == [SharedDrive(id: "0AAA", name: "Company Projects"), SharedDrive(id: "0BBB", name: "Archive")] && page?.next == "n2", "drives.list parse")
            log.append("query=ok")

            // 4) Sidebar sections: order, labels, nickname > email > remote name
            let rs = [Remote(name: "b2", type: "b2"), Remote(name: "gdrive", type: "drive"), Remote(name: "gdrive2", type: "drive"), Remote(name: "nas", type: "sftp")]
            let secs = AccountSidebar.build(remotes: rs, isGoogle: { $0.isDrive },
                                            emails: ["gdrive": "me@gmail.com", "gdrive2": "me@company.com"],
                                            nicknames: ["gdrive2": "Company", "gdrive": "  "],
                                            sharedDrives: ["gdrive2": [SharedDrive(id: "0Z", name: "Zeta"), SharedDrive(id: "0A", name: "archive")]])
            let shape = secs.map { s in (s.isAccount ? "A:" : "S:") + s.title + "[" + s.rows.map { $0.kind.rawValue + "=" + $0.title }.joined(separator: ",") + "]" }
            let my = L("我的云端硬盘", "My Drive"), swm = L("与我共享", "Shared with me")
            let want = ["A:me@gmail.com[myDrive=\(my),sharedWithMe=\(swm)]",
                        "A:Company[myDrive=\(my),sharedDrive=archive,sharedDrive=Zeta,sharedWithMe=\(swm)]",
                        "S:" + L("其他网盘", "Other clouds") + "[cloud=b2,cloud=nas]",
                        "S:[addAccount=" + L("添加 Google 账号…", "Add Google account…") + "]"]
            check(shape == want, "sidebar sections \(shape)")
            check(secs[1].rows[1].root?.spec == "gdrive2,team_drive=0A" && secs[1].rows[0].root?.spec == "gdrive2"
                  && secs[1].rows[3].root?.spec == "gdrive2,shared_with_me=true" && secs[3].rows[0].root == nil, "sidebar row roots")
            check(secs[1].tip?.contains("me@company.com") == true && secs[1].tip?.contains("gdrive2") == true, "account header tooltip")
            let none = AccountSidebar.build(remotes: [Remote(name: "b2", type: "b2")], isGoogle: { $0.isDrive }, emails: [:], nicknames: [:], sharedDrives: [:])
            check(none.count == 2 && none[1].rows[0].title == L("连接 Google Drive…", "Connect Google Drive…"), "no Google account: connect row")
            check(AccountSidebar.displayName(remote: "gdrive", email: nil, nickname: nil) == "gdrive"
                  && AccountSidebar.displayName(remote: "gdrive", email: "a@b.com", nickname: "") == "a@b.com"
                  && AccountSidebar.displayName(remote: "gdrive", email: "a@b.com", nickname: "Work") == "Work", "displayName fallback")
            log.append("sidebar=ok")

            // 5) Fake Shared drives (test injection) + engine locations / labels
            check(AccountStore.parseFake("fakedrive:Company Projects=0AAA,Archive=0BBB;x: Y = 1 ;bad")
                  == ["fakedrive": [SharedDrive(id: "0AAA", name: "Company Projects"), SharedDrive(id: "0BBB", name: "Archive")],
                      "x": [SharedDrive(id: "1", name: "Y")]], "parseFake")
            let injected = AccountStore.fake["fakedrive"] != nil
            if injected {
                let locs = engine.cloudLocations()
                check(locs.contains { $0.spec == "fakedrive,team_drive=0AAA" && $0.isSharedDrive && $0.title.hasSuffix("Company Projects") },
                      "cloudLocations lists the Shared drive: \(locs.map(\.spec))")
                check(engine.locationName(spec: "fakedrive,team_drive=0AAA").hasPrefix("Company Projects · "), "locationName")
                check(engine.destLabel(spec: "fakedrive,team_drive=0AAA", path: "Backups").hasPrefix("Company Projects · ")
                      && engine.destLabel(spec: "fakedrive", path: "Backups") == "fakedrive: Backups", "destLabel")
                log.append("locations=\(locs.count)")
            }

            // 6) 750 GB/day accounting: an upload into a Shared drive counts toward its account (the base remote)
            let savedUsage = engine.capUsage, savedDest = engine.defaultDestRemote
            engine.capUsage = [:]
            var j = TransferJob(sourceFs: "/tmp/x", sourceLabel: "x", destFs: "fakedrive,team_drive=0AAA:Backups", destLabel: "x",
                                direction: .upload, presetName: "t", settings: engine.settings)
            check(engine.capWriteRemote(j) == "fakedrive", "capWriteRemote = base remote")
            engine.addCapUsage(remote: engine.capWriteRemote(j) ?? "?", bytes: 5_000_000_000)
            check(engine.capUsed24h("fakedrive") == 5_000_000_000 && engine.capUsage["fakedrive,team_drive=0AAA"] == nil, "cap counted per account")
            j.direction = .download
            check(engine.capWriteRemote(j) == nil, "downloads don't count")
            engine.defaultDestRemote = "fakedrive,team_drive=0AAA"
            check(engine.primaryCapRemote == "fakedrive", "primaryCapRemote = base of a Shared drive default (\(engine.primaryCapRemote ?? "-"))")
            await engine.refreshRemotes()
            check(engine.defaultDestRemote == "fakedrive,team_drive=0AAA", "refreshRemotes keeps a Shared drive destination")
            engine.capUsage = savedUsage
            engine.defaultDestRemote = savedDest
            log.append("cap=ok")

            // 7) Nicknames persist (test Prefs suite only) and drive the display name
            let before = engine.displayName(forRemote: "fakedrive")
            engine.setNickname("  Studio  ", forRemote: "fakedrive,team_drive=0AAA")
            check((Prefs.dictionary(forKey: AccountStore.nicknamesKey) as? [String: String])?["fakedrive"] == "Studio", "nickname saved under base remote")
            check(engine.displayName(forRemote: "fakedrive") == "Studio", "displayName uses nickname")
            AccountStore.shared.reload()
            check(engine.nickname(forRemote: "fakedrive") == "Studio", "nickname survives reload")
            engine.setNickname("", forRemote: "fakedrive")
            check(engine.nickname(forRemote: "fakedrive") == nil && engine.displayName(forRemote: "fakedrive") == before, "empty nickname clears")
            // Shared-drive cache persistence (a made-up remote; nothing real)
            AccountStore.shared.setDrives([SharedDrive(id: "0CCC", name: "Cached")], for: "cachetest")
            AccountStore.shared.reload()
            check(AccountStore.shared.drives(for: "cachetest,team_drive=0CCC") == [SharedDrive(id: "0CCC", name: "Cached")], "Shared drives cache persists")
            AccountStore.shared.forget("cachetest")
            check(AccountStore.shared.drives(for: "cachetest").isEmpty, "forget clears the cache")
            check(AccountStore.shared.shouldRefresh("gdriveX", force: false), "never-fetched account refreshes")
            if injected { check(!AccountStore.shared.shouldRefresh("fakedrive", force: true), "injected Shared drives are never fetched") }
            check(await engine.refreshSharedDrives(remote: "fakedrive", force: true) == false, "no Drive API calls for non-Google / test remotes")
            log.append("nicknames=ok")

            // 8) Transfers into a Shared drive keep the Drive tuning (chunk size, stop at the daily limit) and the card
            //    safety folder. A made-up "drive" remote is added in memory only: nothing calls rclone or Google with it.
            let savedRemotes = engine.remotes
            engine.remotes.append(Remote(name: "cfdrvtest", type: "drive"))
            var ts = engine.settings
            ts.stopOnUploadLimit = true
            let inShared = engine.fsWithBackendParams("cfdrvtest,team_drive=0AAA:x/y", settings: ts)
            check(inShared.hasPrefix("cfdrvtest,team_drive=0AAA,chunk_size=") && inShared.contains("stop_on_upload_limit=true")
                  && inShared.contains("upload_cutoff=") && inShared.hasSuffix(":x/y"), "Shared drive fs gets backend params: \(inShared)")
            let inMy = engine.fsWithBackendParams("cfdrvtest:x", settings: ts)
            check(inMy.hasPrefix("cfdrvtest,chunk_size=") && inMy.contains("stop_on_upload_limit=true") && inMy.hasSuffix(":x"), "My Drive fs: \(inMy)")
            check(engine.fsWithBackendParams("fakedrive:x", settings: ts) == "fakedrive:x"
                  && engine.fsWithBackendParams("/tmp/x", settings: ts) == "/tmp/x", "non-Drive / local fs unchanged")
            var card = TransferJob(sourceFs: "/tmp/card", sourceLabel: "A001", destFs: "cfdrvtest,team_drive=0AAA:Shoot/Day 1",
                                   destLabel: "x", direction: .upload, presetName: "t", settings: ts)
            card.cardFolder = "Day 1"
            let bd = engine.backupDir(for: card) ?? ""
            check(bd.hasPrefix("cfdrvtest,team_drive=0AAA,chunk_size=") && bd.contains(":" + QueueEngine.replacedFolder + "/")
                  && bd.hasSuffix("/Shoot/Day 1"), "card backup into a Shared drive keeps a safety folder in that drive: \(bd)")
            card.destFs = "cfdrvtest:Shoot"
            check(engine.backupDir(for: card)?.hasPrefix("cfdrvtest,chunk_size=") == true, "card backup into My Drive: safety folder")
            card.destFs = "cfdrvtest,shared_with_me=true:Shoot"
            check(engine.backupDir(for: card) == nil, "no safety folder in Shared with me")
            engine.remotes = savedRemotes
            log.append("tuning=ok")

            // 9) Drags between accounts / drives: which ones ask first, and the copy jobs they queue
            check(CrossDrop.crosses(from: "gdrive", to: "gdrive2") && CrossDrop.crosses(from: "gdrive", to: "gdrive,team_drive=0AAA")
                  && CrossDrop.crosses(from: "gdrive,team_drive=0AAA", to: "gdrive,team_drive=0BBB")
                  && CrossDrop.crosses(from: "gdrive2,team_drive=0AAA", to: "gdrive,team_drive=0AAA"), "crossing drags")
            check(!CrossDrop.crosses(from: "gdrive", to: "gdrive") && !CrossDrop.crosses(from: "gdrive", to: "gdrive,shared_with_me=true")
                  && !CrossDrop.crosses(from: "gdrive,root_folder_id=1x", to: "gdrive")
                  && !CrossDrop.crosses(from: "gdrive,team_drive=0AAA", to: "gdrive,team_drive=0AAA"), "same-drive drags still move")
            let dragged = [DragItem(spec: "gdrive", path: "Clips/A.mov", name: "A.mov", isDir: false, size: 2_000),
                           DragItem(spec: "gdrive", path: "Shoot", name: "Shoot", isDir: true, size: -1)]
            let cj = CrossDrop.copyJobs(dragged, toSpec: "gdrive2,team_drive=0AAA", toDir: "Projects/")
            check(cj == [CrossDrop.CopyJob(sourceFs: "gdrive:Clips/A.mov", destFs: "gdrive2,team_drive=0AAA:Projects", destPath: "Projects",
                                           label: "A.mov", isSingleFile: true),
                         CrossDrop.CopyJob(sourceFs: "gdrive:Shoot", destFs: "gdrive2,team_drive=0AAA:Projects/Shoot", destPath: "Projects/Shoot",
                                           label: "Shoot", isSingleFile: false)], "copy jobs \(cj)")
            check(CrossDrop.copyJobs([dragged[1]], toSpec: "gdrive2", toDir: "").first?.destFs == "gdrive2:Shoot", "copy a folder to the top")
            let sz1 = CrossDrop.totalSize(dragged) { _ in 5_000 }, sz2 = CrossDrop.totalSize(dragged) { _ in nil }
            check(sz1.bytes == 7_000 && sz1.complete && sz2.bytes == 2_000 && !sz2.complete, "drag size total")
            log.append("crossdrop=ok")
            finish()
        }
    }
}

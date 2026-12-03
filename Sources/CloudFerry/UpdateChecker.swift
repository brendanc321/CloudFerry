import AppKit

// Check for Updates: asks GitHub for the latest published release and, when it is newer than this
// build, shows a small panel with the release notes and a button that opens the release page.
// Nothing is ever downloaded or installed. The only network request is one anonymous GET to
// UpdateFeed.latestAPI (no cookies, no identifiers, User-Agent "CloudFerry/<version>").
// CLOUDFERRY_UPDATE_FEED=<file URL or absolute path> replaces that request with a local JSON file
// (tests, demos); remote override URLs are ignored on purpose.

// MARK: - Semantic versions

enum SemVer {
    struct Parsed: Equatable {
        let core: [Int]      // major.minor.patch[.build], padded to at least three parts
        let pre: [String]    // pre-release identifiers ("beta", "2"); empty for a release
    }

    /// Accepts "1.4", "v1.4.0", "1.4.0-beta.2", "1.4.0+build.7" (build metadata is ignored).
    static func parse(_ raw: String) -> Parsed? {
        var s = Substring(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        if s.first == "v" || s.first == "V" { s = s.dropFirst() }
        if let plus = s.firstIndex(of: "+") { s = s[..<plus] }
        var pre: [String] = []
        if let dash = s.firstIndex(of: "-") {
            pre = s[s.index(after: dash)...].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard !pre.isEmpty, !pre.contains(where: { $0.isEmpty }) else { return nil }
            s = s[..<dash]
        }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var core: [Int] = []
        for p in parts {
            guard let n = numeric(p) else { return nil }
            core.append(n)
        }
        while core.count < 3 { core.append(0) }
        return Parsed(core: core, pre: pre)
    }

    /// Semantic-version precedence; nil when either side is not a version.
    static func compare(_ a: String, _ b: String) -> ComparisonResult? {
        guard let x = parse(a), let y = parse(b) else { return nil }
        for i in 0..<max(x.core.count, y.core.count) {
            let l = i < x.core.count ? x.core[i] : 0, r = i < y.core.count ? y.core[i] : 0
            if l != r { return l < r ? .orderedAscending : .orderedDescending }
        }
        // A pre-release sorts before the release it leads up to.
        switch (x.pre.isEmpty, y.pre.isEmpty) {
        case (true, true): return .orderedSame
        case (true, false): return .orderedDescending
        case (false, true): return .orderedAscending
        case (false, false): break
        }
        for (l, r) in zip(x.pre, y.pre) where l != r {
            switch (numeric(Substring(l)), numeric(Substring(r))) {
            case let (li?, ri?): return li < ri ? .orderedAscending : .orderedDescending
            case (.some, nil): return .orderedAscending      // numeric identifiers sort before alphanumeric ones
            case (nil, .some): return .orderedDescending
            case (nil, nil): return l < r ? .orderedAscending : .orderedDescending
            }
        }
        if x.pre.count == y.pre.count { return .orderedSame }
        return x.pre.count < y.pre.count ? .orderedAscending : .orderedDescending
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        compare(candidate, current) == .orderedDescending
    }

    private static func numeric(_ s: Substring) -> Int? {
        guard !s.isEmpty, s.count <= 9, s.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(s)
    }
}

// MARK: - Release notes: Markdown → readable text

enum ReleaseNotes {
    enum Block: Equatable {
        case heading(String)
        case bullet(String, level: Int)
        case numbered(String, number: String, level: Int)
        case quote(String)
        case code(String)
        case text(String)
        case blank
    }

    static func plainText(fromMarkdown md: String) -> String {
        blocks(fromMarkdown: md).map { b -> String in
            switch b {
            case .heading(let t), .text(let t), .code(let t): return t
            case .bullet(let t, let level): return String(repeating: "    ", count: level) + "• " + t
            case .numbered(let t, let n, let level): return String(repeating: "    ", count: level) + n + ". " + t
            case .quote(let t): return "  " + t
            case .blank: return ""
            }
        }.joined(separator: "\n")
    }

    static func blocks(fromMarkdown md: String) -> [Block] {
        var text = String(md.prefix(20_000))
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        text = re(text, #"(?m)^[ \t]*<!--[\s\S]*?-->[ \t]*(\n|$)"#, "")   // whole-line comments vanish with their line
        text = re(text, #"<!--[\s\S]*?-->"#, "")
        var out: [Block] = []
        var fence: String?
        for raw in text.components(separatedBy: "\n") {
            let line = raw.replacingOccurrences(of: "\t", with: "    ")
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let f = fence {
                if trimmed.hasPrefix(f) { fence = nil } else { out.append(.code(line)) }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { fence = String(trimmed.prefix(3)); continue }
            if trimmed.isEmpty { out.append(.blank); continue }
            // Setext heading underline ("Title\n-----") turns the line above into a heading.
            if matches(trimmed, #"^(=+|-{2,})$"#), case .text(let t)? = out.last { out[out.count - 1] = .heading(t); continue }
            if matches(trimmed, #"^([-*_])(\s*\1){2,}$"#) || matches(trimmed, #"^=+$"#) { out.append(.blank); continue }
            if matches(trimmed, #"^\[[^\]]+\]:\s*\S+"#) { continue }                                    // link reference definitions
            if matches(trimmed, #"^\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)*\|?$"#) { continue }           // table separator row
            if trimmed.hasPrefix("|"), trimmed.count > 1 {
                let cells = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "|"))
                    .components(separatedBy: "|").map { inline($0.trimmingCharacters(in: .whitespaces)) }.filter { !$0.isEmpty }
                out.append(.text(cells.joined(separator: "  ·  ")))
                continue
            }
            if let h = capture(trimmed, #"^#{1,6}\s+(.*?)\s*#*$"#) { out.append(.heading(inline(h))); continue }
            if trimmed.hasPrefix(">") {
                out.append(.quote(inline(re(trimmed, #"^(>\s?)+"#, "")))); continue
            }
            let indent = line.prefix(while: { $0 == " " }).count
            let level = min(3, indent / 2)
            if let b = capture(line, #"^\s*[-*+]\s+(?:\[[ xX]\]\s+)?(.*)$"#) { out.append(.bullet(inline(b), level: level)); continue }
            if let n = capture(line, #"^\s*(\d{1,4})[.)]\s+"#), let body = capture(line, #"^\s*\d{1,4}[.)]\s+(.*)$"#) {
                out.append(.numbered(inline(body), number: n, level: level)); continue
            }
            out.append(.text(inline(trimmed)))
        }
        // Collapse runs of blank lines and trim them at both ends.
        var tidy: [Block] = []
        for b in out where !(b == .blank && (tidy.isEmpty || tidy.last == .blank)) { tidy.append(b) }
        while tidy.last == .blank { tidy.removeLast() }
        return tidy
    }

    /// Inline Markdown (links, images, emphasis, code, HTML) → plain text.
    static func inline(_ s: String) -> String {
        // Protect escaped markers so emphasis rules don't eat them.
        var t = s.replacingOccurrences(of: "\\*", with: "\u{E001}").replacingOccurrences(of: "\\_", with: "\u{E002}")
            .replacingOccurrences(of: "\\`", with: "\u{E003}")
        t = re(t, #"!\[([^\]]*)\]\([^)]*\)"#, "$1")
        t = re(t, #"\[([^\]]+)\]\([^)]*\)"#, "$1")
        t = re(t, #"\[([^\]]+)\]\[[^\]]*\]"#, "$1")
        t = re(t, #"<(https?://[^>\s]+)>"#, "$1")
        t = re(t, #"(?i)<br\s*/?>"#, " ")
        t = re(t, #"</?[A-Za-z][A-Za-z0-9-]*(\s[^<>]*)?/?>"#, "")
        t = re(t, #"`([^`]+)`"#, "$1")
        t = re(t, #"(\*\*|__)(?=\S)(.+?)(?<=\S)\1"#, "$2")
        t = re(t, #"~~(?=\S)(.+?)(?<=\S)~~"#, "$1")
        t = re(t, #"(?<![\w*])\*(?=\S)([^*\n]+?)(?<=\S)\*(?![\w*])"#, "$1")
        t = re(t, #"(?<![\w_])_(?=\S)([^_\n]+?)(?<=\S)_(?![\w_])"#, "$1")
        t = re(t, #"\\([\\{}\[\]()#+\-.!|>~<])"#, "$1")
        for (e, c) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
            t = t.replacingOccurrences(of: e, with: c)
        }
        return t.replacingOccurrences(of: "\u{E001}", with: "*").replacingOccurrences(of: "\u{E002}", with: "_")
            .replacingOccurrences(of: "\u{E003}", with: "`").trimmingCharacters(in: .whitespaces)
    }

    /// Styled rendering for the update panel: bold headings, teal bullets with hanging indents.
    @MainActor static func attributed(fromMarkdown md: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let body = NSFont.systemFont(ofSize: 12.5)
        func para(head: CGFloat = 0, first: CGFloat = 0, before: CGFloat = 0) -> NSMutableParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.lineSpacing = 2; p.paragraphSpacing = 3; p.paragraphSpacingBefore = before
            p.headIndent = head; p.firstLineHeadIndent = first
            if head > first { p.tabStops = [NSTextTab(textAlignment: .left, location: head)] }
            return p
        }
        func add(_ s: String, _ attrs: [NSAttributedString.Key: Any]) { out.append(NSAttributedString(string: s, attributes: attrs)) }
        let blocks = blocks(fromMarkdown: md)
        for (i, b) in blocks.enumerated() {
            let nl = i == blocks.count - 1 ? "" : "\n"
            switch b {
            case .heading(let t):
                add(t + nl, [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor,
                             .paragraphStyle: para(before: i == 0 ? 0 : 6)])
            case .bullet(let t, let level), .numbered(let t, _, let level):
                let indent = CGFloat(level) * 16
                let marker: String
                if case .numbered(_, let n, _) = b { marker = n + "." } else { marker = "•" }
                let p = para(head: indent + (marker == "•" ? 14 : 20), first: indent)
                add(marker + "\t", [.font: body, .foregroundColor: marker == "•" ? Theme.accent : NSColor.secondaryLabelColor, .paragraphStyle: p])
                add(t + nl, [.font: body, .foregroundColor: NSColor.labelColor, .paragraphStyle: p])
            case .quote(let t):
                add(t + nl, [.font: body, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: para(head: 12, first: 12)])
            case .code(let t):
                add(t + nl, [.font: Theme.mono(11.5), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: para()])
            case .text(let t):
                add(t + nl, [.font: body, .foregroundColor: NSColor.labelColor, .paragraphStyle: para()])
            case .blank:
                add(nl, [.font: NSFont.systemFont(ofSize: 5), .paragraphStyle: para()])
            }
        }
        return out
    }

    private static func re(_ s: String, _ pattern: String, _ template: String) -> String {
        s.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
    }
    private static func matches(_ s: String, _ pattern: String) -> Bool {
        s.range(of: pattern, options: .regularExpression) != nil
    }
    /// First capture group of `pattern` in `s`.
    private static func capture(_ s: String, _ pattern: String) -> String? {
        guard let rx = try? NSRegularExpression(pattern: pattern),
              let m = rx.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }
}

// MARK: - Release feed

struct ReleaseInfo: Equatable, Sendable {
    let tag: String
    let title: String
    let notes: String          // raw Markdown body
    let pageURL: URL           // always an https://github.com page
    let published: Date?
    let prerelease: Bool
    /// Display version without the leading "v".
    var version: String { (tag.first == "v" || tag.first == "V") ? String(tag.dropFirst()) : tag }
}

enum UpdateError: Error, Equatable, Sendable {
    case offline, rateLimited, noReleases, server(Int), unreadable, network(String)

    var message: String {
        switch self {
        case .offline: return L("连不上 GitHub。请检查网络后再试。", "Can't reach GitHub. Check your internet connection and try again.")
        case .rateLimited: return L("GitHub 暂时限制了查询次数，请过一会儿再试。", "GitHub is rate-limiting requests right now. Try again in a little while.")
        case .noReleases: return L("GitHub 上还没有发布任何版本。", "No releases have been published on GitHub yet.")
        case .server(let code): return L("GitHub 返回了错误（HTTP \(code)），请稍后再试。", "GitHub returned an error (HTTP \(code)). Try again later.")
        case .unreadable: return L("无法读取 GitHub 返回的版本信息。", "GitHub's release information couldn't be read.")
        case .network(let s): return L("检查失败：", "The check failed: ") + s
        }
    }
}

enum UpdateFeed {
    static let latestAPI = URL(string: "https://api.github.com/repos/brendanc321/CloudFerry/releases/latest")!
    static let releasesPage = URL(string: "https://github.com/brendanc321/CloudFerry/releases")!

    /// CLOUDFERRY_UPDATE_FEED: a local JSON file to read instead of GitHub (file URL or absolute path).
    static var feedOverride: URL? {
        guard let s = ProcessInfo.processInfo.environment["CLOUDFERRY_UPDATE_FEED"], !s.isEmpty else { return nil }
        if s.hasPrefix("/") { return URL(fileURLWithPath: s) }
        if let u = URL(string: s), u.isFileURL { return u }
        return nil
    }

    /// Parses GitHub's "latest release" JSON. Drafts and unversioned tags are rejected.
    static func parse(_ data: Data) -> ReleaseInfo? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tag = (obj["tag_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              SemVer.parse(tag) != nil, obj["draft"] as? Bool != true else { return nil }
        let page = (obj["html_url"] as? String).flatMap(URL.init(string:)).flatMap(githubPage) ?? releasesPage
        var published: Date?
        if let s = obj["published_at"] as? String { published = ISO8601DateFormatter().date(from: s) }
        let name = (obj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ReleaseInfo(tag: tag, title: name.isEmpty ? tag : name, notes: obj["body"] as? String ?? "",
                           pageURL: page, published: published, prerelease: obj["prerelease"] as? Bool ?? false)
    }

    /// Only GitHub pages over https are ever opened from the feed.
    static func githubPage(_ u: URL) -> URL? {
        u.scheme?.lowercased() == "https" && u.host?.lowercased() == "github.com" ? u : nil
    }

    static func isUpdate(_ r: ReleaseInfo, over current: String) -> Bool {
        !r.prerelease && SemVer.isNewer(r.tag, than: current)
    }

    static func fetchLatest() async -> Result<ReleaseInfo, UpdateError> {
        if let file = feedOverride {
            guard let data = try? Data(contentsOf: file) else { return .failure(.unreadable) }
            return parse(data).map { .success($0) } ?? .failure(.unreadable)
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: latestAPI)
        req.httpShouldHandleCookies = false
        req.setValue("CloudFerry/\(AppInfo.version)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        req.setValue("en", forHTTPHeaderField: "Accept-Language")   // don't send the user's language list
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            switch code {
            case 200: return parse(data).map { .success($0) } ?? .failure(.unreadable)
            case 404: return .failure(.noReleases)
            case 403, 429: return .failure(.rateLimited)
            default: return .failure(.server(code))
            }
        } catch let e as URLError {
            switch e.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost,
                 .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed:
                return .failure(.offline)
            default: return .failure(.network(e.localizedDescription))
            }
        } catch {
            return .failure(.network(error.localizedDescription))
        }
    }
}

// MARK: - Checker

enum UpdateState {
    case checking
    case available(ReleaseInfo, current: String)
    case upToDate(current: String)
    case failed(UpdateError)
}

@MainActor
final class UpdateChecker {
    static let shared = UpdateChecker()

    private static let weeklyKey = "cf.update.weekly"
    private static let lastCheckKey = "cf.update.lastCheck"
    private static let skippedKey = "cf.update.skippedVersion"
    nonisolated static let weekly: TimeInterval = 7 * 24 * 3600

    /// "Check automatically once a week" (default off).
    static var automaticChecks: Bool {
        get { Prefs.bool(forKey: weeklyKey) }
        set { Prefs.set(newValue, forKey: weeklyKey) }
    }
    /// Last successful check (manual or automatic).
    static var lastCheck: Date? {
        get { let t = Prefs.double(forKey: lastCheckKey); return t > 0 ? Date(timeIntervalSince1970: t) : nil }
        set { Prefs.set(newValue?.timeIntervalSince1970 ?? 0, forKey: lastCheckKey) }
    }

    /// "Skip This Version": automatic checks stay quiet about this release (a manual check still shows it).
    static var skippedVersion: String? {
        get { Prefs.string(forKey: skippedKey) }
        set { Prefs.set(newValue, forKey: skippedKey) }
    }

    /// Pure: should an automatic (silent) check bring up the panel for this release?
    nonisolated static func shouldAnnounce(_ r: ReleaseInfo, current: String, skipped: String?) -> Bool {
        guard UpdateFeed.isUpdate(r, over: current) else { return false }
        if let skipped, SemVer.compare(skipped, r.tag) == .orderedSame { return false }
        return true
    }

    nonisolated static func isDue(lastCheck: Date?, now: Date, interval: TimeInterval = weekly) -> Bool {
        guard let last = lastCheck else { return true }
        if last > now.addingTimeInterval(3600) { return true }   // clock moved backwards: don't go silent for weeks
        return now.timeIntervalSince(last) >= interval
    }

    private var manual: Task<Void, Never>?
    private var silentRunning = false
    private(set) var panel: UpdatePanelController?

    /// "Check for Updates…": always shows the panel (checking → result).
    func checkNow() {
        show(.checking)
        manual?.cancel()
        manual = Task { [weak self] in
            let result = await UpdateFeed.fetchLatest()
            guard !Task.isCancelled, let self else { return }
            self.manual = nil
            self.handle(result, silent: false)
        }
    }

    private var autoTimer: Timer?
    private var wakeObserver: NSObjectProtocol?

    /// At launch: check now if due, then keep looking while the app stays open (it usually does: menu bar,
    /// Launch at Login, overnight transfers) — once a day and after the Mac wakes. Each look only goes to
    /// the network when the user opted in and a week has passed since the last successful check.
    func startAutomaticChecks() {
        scheduleLaunchCheck()
        guard autoTimer == nil else { return }
        let t = Timer(timeInterval: 24 * 3600, repeats: true) { _ in
            MainActor.assumeIsolated { UpdateChecker.shared.scheduleLaunchCheck(after: 0) }
        }
        t.tolerance = 3600
        RunLoop.main.add(t, forMode: .common)
        autoTimer = t
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            // Give the network a moment to come back after waking.
            MainActor.assumeIsolated { UpdateChecker.shared.scheduleLaunchCheck(after: 60) }
        }
    }

    private var scheduled = false

    /// If the user opted in and a week has passed, check quietly after `delay`; the panel only appears
    /// when a newer (not skipped) version exists. Test runs (CLOUDFERRY_DATA_DIR) only ever read a local feed.
    func scheduleLaunchCheck(after delay: TimeInterval = 8) {
        guard !scheduled, Self.wantsAutomaticCheck(now: Date()) else { return }
        scheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self else { return }
            self.scheduled = false
            // Re-check: the user may have turned it off, or another check ran meanwhile.
            if Self.wantsAutomaticCheck(now: Date()) { await self.silentCheck() }
        }
    }

    private static func wantsAutomaticCheck(now: Date) -> Bool {
        guard automaticChecks, isDue(lastCheck: lastCheck, now: now) else { return false }
        return !(isTestDataDir && UpdateFeed.feedOverride == nil)
    }

    /// Returns true when the panel was shown.
    @discardableResult
    func silentCheck() async -> Bool {
        guard manual == nil, !silentRunning else { return false }
        silentRunning = true
        defer { silentRunning = false }
        return handle(await UpdateFeed.fetchLatest(), silent: true)
    }

    @discardableResult
    private func handle(_ result: Result<ReleaseInfo, UpdateError>, silent: Bool) -> Bool {
        let current = AppInfo.version
        switch result {
        case .success(let r):
            Self.lastCheck = Date()
            if silent {
                guard Self.shouldAnnounce(r, current: current, skipped: Self.skippedVersion) else { return false }
                show(.available(r, current: current), activate: false)
                return true
            }
            show(UpdateFeed.isUpdate(r, over: current) ? .available(r, current: current) : .upToDate(current: current))
        case .failure(let e):
            if !silent { show(.failed(e)) }
        }
        return false
    }

    func show(_ state: UpdateState, activate: Bool = true) {
        let p = panel ?? UpdatePanelController()
        panel = p
        p.onClose = { [weak self] in
            self?.manual?.cancel(); self?.manual = nil
            self?.panel = nil
        }
        p.onRetry = { [weak self] in self?.checkNow() }
        p.render(state)
        p.present(activate: activate)
    }
}

// MARK: - Panel

@MainActor
final class UpdatePanelController: NSWindowController, NSWindowDelegate {
    static let width: CGFloat = 500
    var onClose: (() -> Void)?
    var onRetry: (() -> Void)?
    private let column = NSStackView()
    private(set) var stateName = ""

    init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 160),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = L("软件更新", "Software Update")
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.isMovableByWindowBackground = true
        w.animationBehavior = .alertPanel
        super.init(window: w)
        w.delegate = self

        let root = NSView()
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 14
        column.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            column.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            column.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            column.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            root.widthAnchor.constraint(equalToConstant: Self.width),
        ])
        w.contentView = root
    }
    required init?(coder: NSCoder) { fatalError() }

    func present(activate: Bool = true) {
        guard let w = window else { return }
        if !w.isVisible { w.center() }
        if activate {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            w.orderFront(nil)   // background check: don't pull focus away from another app
        }
    }

    func windowWillClose(_ notification: Notification) { onClose?() }

    func render(_ state: UpdateState) {
        column.arrangedSubviews.forEach { $0.removeFromSuperview() }
        switch state {
        case .checking:
            stateName = "checking"
            fullWidth(header(title: L("正在检查更新…", "Checking for updates…"),
                                             subtitle: L("正在向 GitHub 查询最新发布的版本。", "Asking GitHub for the latest release."), badge: nil))
            let bar = NSProgressIndicator()
            bar.style = .bar
            bar.isIndeterminate = true
            bar.controlSize = .small
            bar.startAnimation(nil)
            fullWidth(bar)
            let cancel = CFButton(L("取消", "Cancel"), style: .secondary) { [weak self] in self?.close() }
            cancel.keyEquivalent = "\u{1b}"
            fullWidth(hstack([flexibleSpacer(), cancel]))

        case .upToDate(let current):
            stateName = "uptodate"
            fullWidth(header(title: L("已是最新版本", "You're up to date"),
                                             subtitle: L("CloudFerry \(current) 就是目前最新的版本。", "CloudFerry \(current) is the latest version."),
                                             badge: ("checkmark.seal.fill", Theme.accent)))
            let ok = CFButton(L("好", "OK"), style: .primary) { [weak self] in self?.close() }
            ok.keyEquivalent = "\r"
            fullWidth(hstack([autoCheckBox(), flexibleSpacer(), ok]))

        case .failed(let e):
            stateName = "failed"
            fullWidth(header(title: L("无法检查更新", "Couldn't check for updates"), subtitle: e.message,
                                             badge: ("exclamationmark.triangle.fill", .systemOrange)))
            let page = CFButton(L("打开发布页", "Open Releases Page"), style: .plain, symbol: "arrow.up.right") {
                NSWorkspace.shared.open(UpdateFeed.releasesPage)
            }
            let close = CFButton(L("关闭", "Close"), style: .secondary) { [weak self] in self?.close() }
            close.keyEquivalent = "\u{1b}"
            let retry = CFButton(L("重试", "Try Again"), style: .primary) { [weak self] in self?.onRetry?() }
            retry.keyEquivalent = "\r"
            fullWidth(hstack([page, flexibleSpacer(), close, retry]))

        case .available(let r, let current):
            stateName = "available"
            var sub = L("你现在用的是 \(current)。", "You have \(current).")
            if let d = r.published {
                let f = DateFormatter(); f.locale = Loc.appleLocale; f.dateStyle = .medium; f.timeStyle = .none
                sub += L("发布于 \(f.string(from: d))。", " Released \(f.string(from: d)).")
            }
            fullWidth(header(title: L("CloudFerry \(r.version) 已发布", "CloudFerry \(r.version) is available"),
                                             subtitle: sub, badge: ("arrow.down.circle.fill", Theme.accent),
                                             versions: (current, r.version)))
            let notesTitle = makeLabel(L("更新内容", "What's new"), size: 12, weight: .semibold, color: .secondaryLabelColor)
            column.addArrangedSubview(notesTitle)
            column.setCustomSpacing(6, after: notesTitle)
            fullWidth(notesBox(r.notes))
            let note = captionLabel(L("「下载」会在浏览器里打开 GitHub 上的发布页面；CloudFerry 不会自己下载或安装任何东西。",
                                      "Download opens the release page on GitHub in your browser. CloudFerry never downloads or installs anything by itself."),
                                    maxWidth: nil)
            fullWidth(note)
            let later = CFButton(L("以后再说", "Later"), style: .secondary) { [weak self] in self?.close() }
            later.keyEquivalent = "\u{1b}"
            let download = CFButton(L("下载", "Download"), style: .primary, symbol: "arrow.up.right") { [weak self] in
                NSWorkspace.shared.open(r.pageURL)
                self?.close()
            }
            download.keyEquivalent = "\r"
            let skip = CFButton(L("跳过这个版本", "Skip This Version"), style: .plain) { [weak self] in
                UpdateChecker.skippedVersion = r.tag
                self?.close()
            }
            skip.toolTip = L("自动检查时不再提醒 \(r.version)；手动「检查更新」仍会显示。",
                             "Automatic checks won't mention \(r.version) again; Check for Updates… still shows it.")
            column.setCustomSpacing(12, after: note)
            let auto = hstack([autoCheckBox(), flexibleSpacer()])
            fullWidth(auto)
            column.setCustomSpacing(18, after: auto)
            fullWidth(hstack([skip, flexibleSpacer(), later, download]))
        }
        resizeToFit()
    }

    // MARK: Building blocks

    private func fullWidth(_ v: NSView) {
        column.addArrangedSubview(v)
        v.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
    }

    private func header(title: String, subtitle: String, badge: (String, NSColor)?, versions: (String, String)? = nil) -> NSView {
        let icon = NSImageView(image: NSApp.applicationIconImage ?? makeLogoImage(size: 128))
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        let iconBox = NSView()
        iconBox.translatesAutoresizingMaskIntoConstraints = false
        iconBox.addSubview(icon)
        NSLayoutConstraint.activate([
            iconBox.widthAnchor.constraint(equalToConstant: 60), iconBox.heightAnchor.constraint(equalToConstant: 60),
            icon.topAnchor.constraint(equalTo: iconBox.topAnchor), icon.leadingAnchor.constraint(equalTo: iconBox.leadingAnchor),
            icon.widthAnchor.constraint(equalToConstant: 56), icon.heightAnchor.constraint(equalToConstant: 56),
        ])
        if let badge, let img = NSImage(systemSymbolName: badge.0, accessibilityDescription: nil) {
            let b = NSImageView(image: img)
            b.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 17, weight: .bold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.white, badge.1]))
            b.translatesAutoresizingMaskIntoConstraints = false
            iconBox.addSubview(b)
            NSLayoutConstraint.activate([
                b.trailingAnchor.constraint(equalTo: iconBox.trailingAnchor), b.bottomAnchor.constraint(equalTo: iconBox.bottomAnchor),
            ])
        }
        let t = makeLabel(title, size: 16, weight: .bold)
        let s = makeLabel(subtitle, size: 12.5, color: .secondaryLabelColor, multiline: true)
        var rows: [NSView] = [t, s]
        if let versions {
            rows.append(Pill("\(versions.0)  →  \(versions.1)", tint: Theme.accent, symbol: "arrow.up.circle"))
        }
        let text = vstack(rows, spacing: 5)
        text.setCustomSpacing(8, after: s)
        let h = hstack([iconBox, text], spacing: 16, alignment: .top)
        s.preferredMaxLayoutWidth = Self.width - 48 - 76
        return h
    }

    private func autoCheckBox() -> NSButton {
        let b = NSButton(checkboxWithTitle: L("每周自动检查一次", "Check automatically once a week"), target: self, action: #selector(toggleAuto(_:)))
        b.state = UpdateChecker.automaticChecks ? .on : .off
        b.font = .systemFont(ofSize: 12)
        b.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        return b
    }
    @objc private func toggleAuto(_ sender: NSButton) { UpdateChecker.automaticChecks = sender.state == .on }

    private func notesBox(_ markdown: String) -> NSView {
        let box = ThemedBox()
        // A recessed well with the app's cut corners. (The panel sits on the plain window colour, where the white
        // light-mode card colour would vanish, and cut corners drop the hairline.)
        box.fillColor = NSColor(name: nil) { ap in
            ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.05) : NSColor(white: 0, alpha: 0.045)
        }
        box.boxRadius = Theme.Radius.small
        box.chamfer = 9
        box.translatesAutoresizingMaskIntoConstraints = false

        let text = ReleaseNotes.attributed(fromMarkdown: markdown)
        let shown = text.length > 0 ? text : NSAttributedString(string: L("这个版本没有写更新说明。", "No release notes for this version."), attributes: [
            .font: NSFont.systemFont(ofSize: 12.5), .foregroundColor: NSColor.secondaryLabelColor])
        // Box spans the column (width - 48); text sits 14pt in from each side.
        let textWidth = Self.width - 48 - 28
        let measured = ceil(shown.boundingRect(with: NSSize(width: textWidth - 4, height: .greatestFiniteMagnitude),
                                               options: [.usesLineFragmentOrigin, .usesFontLeading]).height) + 22
        let height = min(240, max(44, measured))

        let tv = NSTextView(usingTextLayoutManager: false)
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 0, height: 10)
        tv.textContainer?.lineFragmentPadding = 0
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textStorage?.setAttributedString(shown)
        tv.linkTextAttributes = [.foregroundColor: Theme.accent]

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = measured > 240
        scroll.autohidesScrollers = true
        scroll.documentView = tv
        box.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: box.topAnchor, constant: 1),
            scroll.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -1),
            scroll.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
            scroll.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -14),
            box.heightAnchor.constraint(equalToConstant: height),
        ])
        tv.frame = NSRect(x: 0, y: 0, width: textWidth, height: height)
        return box
    }

    /// Fit the window to its content, keeping the top edge where it is.
    private func resizeToFit() {
        guard let w = window, let root = w.contentView else { return }
        root.layoutSubtreeIfNeeded()
        let size = NSSize(width: Self.width, height: ceil(root.fittingSize.height))
        var frame = w.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin = NSPoint(x: w.frame.minX, y: w.frame.maxY - frame.height)
        let animate = w.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        w.setFrame(frame, display: true, animate: animate)
        if w.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { fadeIn(column) }
    }
}

// MARK: - Self-test & snapshots

@MainActor
enum UpdateSelfTest {
    /// CLOUDFERRY_SELFTEST_UPDATE=1 → prints UPDATE_OK / UPDATE_FAIL and exits.
    /// With CLOUDFERRY_UPDATE_FEED set it also runs the real fetch + silent-check path against that file;
    /// CLOUDFERRY_SELFTEST_UPDATE_EXPECT=newer|current|error says what the feed should produce.
    /// CLOUDFERRY_SELFTEST_UPDATE_LIVE=1 (no feed) makes one real request to GitHub to validate parsing.
    static func run(engine: QueueEngine) {
        var fails: [String] = []
        func check(_ ok: Bool, _ what: String) { if !ok { fails.append(what); FileHandle.standardError.write(Data("UPDATE_CHECK_FAIL \(what)\n".utf8)) } }

        // Version precedence
        let ordered = ["0.9", "1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta", "1.0.0-beta.2", "1.0.0-beta.11",
                       "1.0.0-rc.1", "1.0.0", "1.0.1", "1.3.1", "v1.3.2", "1.4", "1.4.1", "1.10.0", "2.0.0"]
        for i in 0..<ordered.count {
            for j in 0..<ordered.count {
                let want: ComparisonResult = i < j ? .orderedAscending : (i > j ? .orderedDescending : .orderedSame)
                check(SemVer.compare(ordered[i], ordered[j]) == want, "compare \(ordered[i]) vs \(ordered[j])")
            }
        }
        check(SemVer.compare("1.4", "1.4.0") == .orderedSame, "1.4 == 1.4.0")
        check(SemVer.compare("V1.3.2", "1.3.2+build.9") == .orderedSame, "prefix/build metadata ignored")
        check(SemVer.compare(" v1.3.2\n", "1.3.2") == .orderedSame, "whitespace trimmed")
        check(SemVer.isNewer("v1.3.10", than: "1.3.9"), "numeric not lexical")
        check(!SemVer.isNewer("v1.3.2", than: "1.3.2"), "same version is not newer")
        check(!SemVer.isNewer("1.4.0-beta.1", than: "1.4.0"), "pre-release older than release")
        for bad in ["", "v", "latest", "1..2", "1.2.x", "1.2.3.4.5", "1.2.3-", "1.2.3-a..b", "-1.2", "１.２"] {
            check(SemVer.parse(bad) == nil, "rejects '\(bad)'")
            check(SemVer.compare(bad, "1.0") == nil, "compare nil for '\(bad)'")
        }

        // Markdown → text
        let md = """
        ## What's new
        <!-- hidden -->
        - **Faster** uploads with [rclone](https://rclone.org) `v1.74`
        * Fixed _italic_ and ~~old~~ bits; keep snake_case_name and 2*3*4
          - Nested item
        1. First step
        > Quoted note
        | Col A | Col B |
        |-------|:-----:|
        | 1 | 2 |
        ```
        shasum -a 256 CloudFerry.dmg
        ```
        ![shot](https://x/y.png) Escaped \\*star\\* &amp; <b>bold</b><br>end
        Title
        ---


        **Full Changelog**: https://github.com/brendanc321/CloudFerry/compare/v1.3.1...v1.3.2
        """
        let plain = ReleaseNotes.plainText(fromMarkdown: md)
        let wantLines = [
            "What's new", "• Faster uploads with rclone v1.74", "• Fixed italic and old bits; keep snake_case_name and 2*3*4",
            "    • Nested item", "1. First step", "  Quoted note", "Col A  ·  Col B", "1  ·  2",
            "shasum -a 256 CloudFerry.dmg", "shot Escaped *star* & bold end", "Title", "",
            "Full Changelog: https://github.com/brendanc321/CloudFerry/compare/v1.3.1...v1.3.2",
        ]
        let got = plain.components(separatedBy: "\n")
        check(got == wantLines, "markdown plain text:\n\(plain)")
        check(ReleaseNotes.blocks(fromMarkdown: "\n\n# A\n\n\n\nB\n\n").count == 3, "blank runs collapsed and trimmed")
        check(ReleaseNotes.plainText(fromMarkdown: "").isEmpty, "empty notes")
        check(ReleaseNotes.attributed(fromMarkdown: md).string.contains("Faster uploads"), "attributed rendering")

        // Weekly schedule
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        check(UpdateChecker.isDue(lastCheck: nil, now: now), "never checked → due")
        check(!UpdateChecker.isDue(lastCheck: now.addingTimeInterval(-6 * 86400), now: now), "6 days → not due")
        check(UpdateChecker.isDue(lastCheck: now.addingTimeInterval(-7 * 86400), now: now), "7 days → due")
        check(UpdateChecker.isDue(lastCheck: now.addingTimeInterval(30 * 86400), now: now), "clock went backwards → due")
        check(!UpdateChecker.isDue(lastCheck: now.addingTimeInterval(60), now: now), "tiny clock skew → not due")

        // Feed JSON
        func json(_ o: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: o)) ?? Data() }
        let good = UpdateFeed.parse(json(["tag_name": "v1.4.0", "name": "CloudFerry 1.4.0", "body": "- a", "draft": false, "prerelease": false,
                                          "html_url": "https://github.com/brendanc321/CloudFerry/releases/tag/v1.4.0",
                                          "published_at": "2026-12-01T10:00:00Z"]))
        check(good?.version == "1.4.0" && good?.title == "CloudFerry 1.4.0" && good?.published != nil, "parse good release")
        check(good?.pageURL.absoluteString == "https://github.com/brendanc321/CloudFerry/releases/tag/v1.4.0", "keeps github page")
        check(good.map { UpdateFeed.isUpdate($0, over: "1.3.2") } == true, "1.4.0 is an update over 1.3.2")
        check(good.map { UpdateFeed.isUpdate($0, over: "1.4.0") } == false, "1.4.0 is not an update over itself")
        let evil = UpdateFeed.parse(json(["tag_name": "1.5", "html_url": "https://evil.example/x"]))
        check(evil?.pageURL == UpdateFeed.releasesPage, "non-GitHub page falls back to the releases page")
        check(UpdateFeed.parse(json(["tag_name": "1.5", "html_url": "http://github.com/x"]))?.pageURL == UpdateFeed.releasesPage, "http rejected")
        check(UpdateFeed.parse(json(["tag_name": "v9.0", "draft": true])) == nil, "drafts rejected")
        let pre = UpdateFeed.parse(json(["tag_name": "v9.0.0-beta.1", "prerelease": true]))
        check(pre != nil && !UpdateFeed.isUpdate(pre!, over: "1.3.2"), "pre-releases never offered")
        check(UpdateFeed.parse(json(["tag_name": "nightly"])) == nil, "unversioned tag rejected")
        check(UpdateFeed.parse(Data("<html>".utf8)) == nil, "garbage rejected")
        // Automatic checks: only newer, non-skipped releases are announced
        if let good {
            check(UpdateChecker.shouldAnnounce(good, current: "1.3.2", skipped: nil), "announce newer")
            check(!UpdateChecker.shouldAnnounce(good, current: "1.3.2", skipped: "v1.4.0"), "skipped version stays quiet")
            check(!UpdateChecker.shouldAnnounce(good, current: "1.3.2", skipped: "1.4"), "skipped matches by version, not spelling")
            check(UpdateChecker.shouldAnnounce(good, current: "1.3.2", skipped: "1.3.9"), "an older skip doesn't hide a newer release")
            check(!UpdateChecker.shouldAnnounce(good, current: "1.4.0", skipped: nil), "current version not announced")
        }
        check(UpdateFeed.latestAPI.absoluteString == "https://api.github.com/repos/brendanc321/CloudFerry/releases/latest", "endpoint")

        Task { @MainActor in
            var extra = ""
            if UpdateFeed.feedOverride != nil {
                let expect = ProcessInfo.processInfo.environment["CLOUDFERRY_SELFTEST_UPDATE_EXPECT"] ?? "newer"
                let r = await UpdateFeed.fetchLatest()
                switch (r, expect) {
                case (.success(let info), "newer"): check(UpdateFeed.isUpdate(info, over: AppInfo.version), "feed should be newer")
                case (.success(let info), "current"): check(!UpdateFeed.isUpdate(info, over: AppInfo.version), "feed should not be newer")
                case (.failure, "error"): break
                default: check(false, "feed result \(r) vs expect \(expect)")
                }
                // Silent launch path: shows the panel only for a newer version, and records the check time.
                UpdateChecker.lastCheck = nil
                let shown = await UpdateChecker.shared.silentCheck()
                check(shown == (expect == "newer"), "silent check shown=\(shown) expect=\(expect)")
                check(shown == (UpdateChecker.shared.panel?.window?.isVisible == true), "panel visibility matches")
                if expect != "error" { check(UpdateChecker.lastCheck != nil, "last check recorded") }
                else { check(UpdateChecker.lastCheck == nil, "failed check not recorded") }
                if case .success(let info) = r { extra = " feed=\(info.tag) shown=\(shown)" }
                if expect == "newer", case .success(let info) = r {
                    // "Skip This Version": the next automatic check stays quiet; a manual check still offers it.
                    UpdateChecker.shared.panel?.close()
                    UpdateChecker.skippedVersion = info.tag
                    UpdateChecker.lastCheck = nil
                    let again = await UpdateChecker.shared.silentCheck()
                    check(!again && UpdateChecker.shared.panel == nil, "skipped version not announced by the silent check")
                    UpdateChecker.skippedVersion = nil
                    extra += " skipQuiet=\(!again)"
                }
            } else if ProcessInfo.processInfo.environment["CLOUDFERRY_SELFTEST_UPDATE_LIVE"] != nil {
                switch await UpdateFeed.fetchLatest() {
                case .success(let info):
                    let notes = ReleaseNotes.plainText(fromMarkdown: info.notes)
                    extra = " live=\(info.tag) published=\(info.published.map { "\($0)" } ?? "nil") page=\(info.pageURL.absoluteString) notesChars=\(notes.count)"
                    FileHandle.standardError.write(Data("UPDATE_LIVE_NOTES_BEGIN\n\(notes)\nUPDATE_LIVE_NOTES_END\n".utf8))
                case .failure(let e): check(false, "live fetch failed: \(e)")
                }
            }
            let line = fails.isEmpty ? "UPDATE_OK version=\(AppInfo.version)\(extra)\n" : "UPDATE_FAIL \(fails.count) failures\n"
            FileHandle.standardError.write(Data(line.utf8))
            engine.shutdown()
            exit(fails.isEmpty ? 0 : 1)
        }
    }

    /// CLOUDFERRY_SNAPSHOT_UPDATE=1: captures the panel in each state as update-<state>-<theme>-<lang>.png.
    static func snapshots(to dir: String) async {
        let sample = ReleaseInfo(
            tag: "v1.4.0", title: "CloudFerry 1.4.0",
            notes: """
            ## Highlights
            - **Move to Applications**: when you open CloudFerry from the disk image, it offers to install itself.
            - **Check for Updates…** in the app menu and ⌘K — never downloads anything on its own.
            - Cleaner window chrome: a floating sidebar with the window buttons inside it.

            ## Fixes
            1. The sidebar no longer slides under the window buttons when collapsed.
            2. Minimum window size is exactly 960 × 640 again.

            **Full Changelog**: https://github.com/brendanc321/CloudFerry/compare/v1.3.2...v1.4.0
            """,
            pageURL: URL(string: "https://github.com/brendanc321/CloudFerry/releases/tag/v1.4.0")!,
            published: ISO8601DateFormatter().date(from: "2026-12-01T10:00:00Z"), prerelease: false)
        let p = UpdatePanelController()
        let states: [UpdateState] = [.available(sample, current: AppInfo.version), .upToDate(current: AppInfo.version),
                                     .failed(.offline), .checking]
        for s in states {
            p.render(s)
            p.window?.center()
            p.window?.orderFrontRegardless()
            try? await Task.sleep(nanoseconds: 900_000_000)
            if let w = p.window, let img = captureOwnWindow(w) {
                let name = "update-\(p.stateName)-\(AppTheme.current.rawValue)-\(Loc.current.rawValue).png"
                try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name)"))
                FileHandle.standardError.write(Data("UPDATE_SNAPSHOT \(name) \(img.width)x\(img.height)\n".utf8))
            }
        }
        p.onClose = nil
        p.close()
    }
}

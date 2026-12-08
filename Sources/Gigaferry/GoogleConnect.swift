import AppKit

// Google connection helpers shared by onboarding, the own-key wizard, Remotes, Settings, Help and the queue:
//   · one dateless sentence about rclone's shared key (SharedKeyCopy)
//   · Google Cloud console deep links (GoogleConsole)
//   · diagnoseGoogleError(): raw rclone / Google error text → plain-language title, fix and fix button
//   · reauthorize(remote:) that keeps an own-key remote on its own key
//   · the signed-in account's email (Drive about?fields=user, user's own token, shipped app only)
//   · "Copy diagnostics" (redacted, nothing is sent anywhere)
//   · DownloadsWatcher: picks up a freshly downloaded client_secret_….json while the wizard is open

// MARK: - Copy

enum SharedKeyCopy {
    /// The one sentence used everywhere we explain rclone's shared key. No dates: Google can change it any time.
    static var note: String {
        L("rclone 公用通道被很多软件同时使用，所以会被 Google 限速，也随时可能被停用。",
          "rclone's shared key is used by many apps at once, so Google throttles it — and could switch it off at any time.")
    }
    static var pill: String { L("rclone 公用通道", "rclone shared key") }
    static var ownPill: String { L("你自己的通道", "Your own key") }
}

enum HelpLinks {
    /// The public GitHub repository ("owner/name"). Everything GitHub-related (issues, guide, update check,
    /// release page) is built from this one value. GitHub redirects the repository's earlier URLs here.
    static let repo = "brendanc321/Gigaferry"
    static let repoPage = "https://github.com/" + repo
    /// The website (still at its first GitHub Pages address until it gets its own domain): change it here only
    /// (home page, privacy policy and the authorized domain shown in the Google setup guide all follow).
    static let website = "https://brendanc321.github.io/cloudferry-site/"

    static let issues = URL(string: repoPage + "/issues/new?template=bug_report.yml")!
    /// Draft lives in docs-drafts/setup-google.md; the integrator publishes it at this path in the public repo.
    static let googleSetupGuide = URL(string: repoPage + "/blob/main/docs/setup-google.md")!
    static let homePage = website
    static let privacyPage = website + "privacy.html"
    static let authorizedDomain = URL(string: website)?.host ?? "brendanc321.github.io"
    static let privacySettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!
}

// MARK: - Google Cloud console deep links

enum GoogleConsole {
    enum Page { case enableAPI, authOverview, createClient, clients, audience, dataAccess }

    /// The project id from the last imported client_secret JSON (so every link opens the right project).
    static var projectID: String? {
        get { Prefs.string(forKey: "cf.googleProjectID").flatMap { $0.isEmpty ? nil : $0 } }
        set { Prefs.set(newValue, forKey: "cf.googleProjectID") }
    }

    static func url(_ page: Page, project: String? = GoogleConsole.projectID) -> URL {
        let base: String
        switch page {
        case .enableAPI: base = "https://console.cloud.google.com/flows/enableapi?apiid=drive.googleapis.com"
        case .authOverview: base = "https://console.cloud.google.com/auth/overview"
        case .createClient: base = "https://console.cloud.google.com/auth/clients/create"
        case .clients: base = "https://console.cloud.google.com/auth/clients"
        case .audience: base = "https://console.cloud.google.com/auth/audience"
        case .dataAccess: base = "https://console.cloud.google.com/auth/scopes"
        }
        guard let p = project, !p.isEmpty,
              let enc = p.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_"))) else {
            return URL(string: base)!
        }
        return URL(string: base + (base.contains("?") ? "&" : "?") + "project=" + enc)!
    }
}

// MARK: - Diagnosis

/// A Google / rclone error explained in plain words, with one fix.
struct GoogleDiagnosis: Equatable {
    enum Code: String, CaseIterable {
        case accessBlocked, invalidClient, deletedClient, unauthorizedClient, redirectMismatch, orgInternal, adminPolicy,
             apiDisabled, insufficientScope, invalidGrant, unverified, rateLimit, dailyLimit, storageFull,
             portInUse, notPermitted, network, timeout
    }
    enum Fix: Equatable {
        case openURL(URL)       // open a Google / system page
        case signInAgain        // re-run sign-in for the same remote (keeps its key)
        case ownKeyWizard       // open "use your own Google key"
        case retry              // just try again
        case privacySettings    // macOS Privacy & Security → Files and Folders
        case none
    }
    let code: Code
    /// Short headline ("Google Drive API is turned off")
    let title: String
    /// One or two sentences: what it means and what to do
    let detail: String
    let fix: Fix
    let fixTitle: String?
    /// The words people actually see in the browser / log (shown in Help and used as search terms)
    let errorText: String

    /// Problems that mean "this remote can't be used until you sign in / fix the key" (not retryable)
    var isAuth: Bool {
        switch code {
        case .accessBlocked, .invalidClient, .deletedClient, .unauthorizedClient, .redirectMismatch, .orgInternal,
             .adminPolicy, .apiDisabled, .insufficientScope, .invalidGrant: return true
        default: return false
        }
    }

    /// Title + detail as one block (for alerts and job errors)
    var message: String { title + "\n" + detail }
}

extension QueueEngine {
    /// Maps raw rclone / Google error text to a plain-language diagnosis. nil = nothing we recognise.
    /// `ownKey`: true / false when we know which key the remote uses (tailors the advice), nil = unknown.
    nonisolated static func diagnoseGoogleError(_ raw: String, ownKey: Bool? = nil) -> GoogleDiagnosis? {
        let s = raw.lowercased()
        func has(_ needles: String...) -> Bool { needles.contains { s.contains($0) } }
        let code: GoogleDiagnosis.Code
        if has("address already in use") { code = .portInUse }
        else if has("redirect_uri_mismatch") { code = .redirectMismatch }
        else if has("org_internal") { code = .orgInternal }
        else if has("admin_policy_enforced", "this app is blocked") { code = .adminPolicy }
        else if has("deleted_client") { code = .deletedClient }
        else if has("invalid_client", "oauth client was not found") { code = .invalidClient }
        else if has("unauthorized_client") { code = .unauthorizedClient }
        else if has("accessnotconfigured", "has not been used in project", "service_disabled") { code = .apiDisabled }
        else if has("insufficientpermissions", "insufficient permission", "access_token_scope_insufficient",
                    "insufficient authentication scopes") { code = .insufficientScope }
        else if has("access_denied", "access blocked", "has not completed the google verification process") { code = .accessBlocked }
        else if has("invalid_grant", "token has been expired or revoked", "token expired", "couldn't fetch token") { code = .invalidGrant }
        else if has("storagequotaexceeded", "storage quota") { code = .storageFull }
        else if raw.contains("User rate limit exceeded.") || has("dailylimitexceeded", "upload limit") { code = .dailyLimit }
        else if has("ratelimitexceeded", "rate limit exceeded") { code = .rateLimit }
        else if has("operation not permitted") { code = .notPermitted }
        else if has("no such host", "network is unreachable", "i/o timeout", "tls handshake timeout") { code = .network }
        else { return nil }
        return make(code, raw: raw, ownKey: ownKey)
    }

    /// Builds the localized explanation for a code. `raw` is only used to pull the exact enable-API link Google sends.
    nonisolated static func make(_ code: GoogleDiagnosis.Code, raw: String = "", ownKey: Bool? = nil) -> GoogleDiagnosis {
        func d(_ title: String, _ detail: String, _ fix: GoogleDiagnosis.Fix, _ fixTitle: String?, _ text: String) -> GoogleDiagnosis {
            GoogleDiagnosis(code: code, title: title, detail: detail, fix: fix, fixTitle: fixTitle, errorText: text)
        }
        switch code {
        case .accessBlocked:
            if ownKey == false {
                return d(L("Google 拒绝了授权", "Google didn't grant access"),
                         L("在 Google 页面上点了「取消」时会这样。再试一次，最后点「继续」。",
                           "This happens when Cancel is clicked on Google's page. Try again and click Continue at the end."),
                         .retry, L("再试一次", "Try again"), "Error 403: access_denied")
            }
            return d(L("“Access blocked”：你的通道还在「测试」状态", "“Access blocked”: your key is still in Testing"),
                     L("Google 只让测试用户登录还没发布的应用。在「目标对象 Audience」页点「发布应用 Publish app」→「确认」，再登录一次。如果你只是点了「取消」，直接再试一次即可。",
                       "Google only lets test users sign in to an unpublished app. On the Audience page click Publish app → Confirm, then sign in again. If you simply clicked Cancel, just try again."),
                     .openURL(GoogleConsole.url(.audience)), L("打开 Audience 页", "Open the Audience page"),
                     "Access blocked: … has not completed the Google verification process (Error 403: access_denied)")
        case .invalidClient:
            if ownKey == false {
                return d(L("rclone 公用通道不能用了", "rclone's shared key isn't accepted"),
                         L("Google 不再接受 rclone 的公用通道。换成你自己的通道（约 5 分钟）就能继续。",
                           "Google no longer accepts rclone's shared key. Switch to your own key (about 5 minutes) to continue."),
                         .ownKeyWizard, L("用我自己的通道…", "Use my own key…"), "Error 401: invalid_client")
            }
            return d(L("Google 还不认识这个通道（invalid_client）", "Google doesn't recognise this key yet (invalid_client)"),
                     L("刚创建的通道要几分钟才生效：等大约 5 分钟再试。一直这样的话，多半是 ID 或密钥抄错了，请重新导入下载的 JSON。",
                       "A brand-new key takes a few minutes to activate: wait about 5 minutes and try again. If it keeps happening, the ID or secret is wrong — import the downloaded JSON again."),
                     .ownKeyWizard, L("打开通道设置", "Open key setup"), "Error 401: invalid_client")
        case .deletedClient:
            return d(L("这个 Google 通道已被删除", "This Google key was deleted"),
                     ownKey == false
                        ? L("rclone 的公用通道已被 Google 停用。换成你自己的通道（约 5 分钟）就能继续，文件和文件夹都不变。",
                            "Google switched off rclone's shared key. Switch to your own key (about 5 minutes); your files and folders stay as they are.")
                        : L("在 Google Cloud 里新建一个「桌面应用」通道，再导入它的 JSON。",
                            "Create a new “Desktop app” key in Google Cloud and import its JSON."),
                     .ownKeyWizard, L("用我自己的通道…", "Use my own key…"), "Error 401: deleted_client")
        case .unauthorizedClient:
            return d(L("保存的登录属于另一个通道", "The saved sign-in belongs to another key"),
                     L("重新登录一次就好，网盘里的文件不受影响。", "Sign in again; nothing in your Drive changes."),
                     .signInAgain, L("重新登录", "Sign in again"), "unauthorized_client")
        case .redirectMismatch:
            return d(L("通道类型不对：这是「网页应用」", "Wrong key type: this is a “Web application”"),
                     L("Gigaferry 需要「桌面应用 Desktop app」类型的通道。新建一个桌面应用通道，再导入它的 JSON。",
                       "Gigaferry needs a “Desktop app” key. Create a Desktop app key and import its JSON."),
                     .openURL(GoogleConsole.url(.createClient)), L("新建桌面应用通道", "Create a Desktop app key"),
                     "Error 400: redirect_uri_mismatch")
        case .orgInternal:
            return d(L("这个通道只允许某个组织内部的账号（org_internal）", "This key only allows accounts in one organisation (org_internal)"),
                     L("通道的「目标对象」设成了「内部 Internal」。改成「外部 External」，或者用那个 Google Workspace 里的账号登录。",
                       "The key's Audience is set to Internal. Change it to External, or sign in with an account from that Google Workspace."),
                     .openURL(GoogleConsole.url(.audience)), L("打开 Audience 页", "Open the Audience page"), "Error 403: org_internal")
        case .adminPolicy:
            return d(L("管理员不允许这个应用", "Your admin blocks this app"),
                     L("公司或学校的 Google Workspace 管理员只允许批准过的应用。请管理员放行，或者换个人 Google 账号。",
                       "Your company or school Google Workspace only allows approved apps. Ask the admin to allow it, or use a personal Google account."),
                     .signInAgain, L("换个账号登录", "Use another account"),
                     "Error 400: admin_policy_enforced · This app is blocked")
        case .apiDisabled:
            var url = GoogleConsole.url(.enableAPI)
            if let re = try? NSRegularExpression(pattern: "https://console\\.(?:developers|cloud)\\.google\\.com/apis/api/drive\\.googleapis\\.com/overview\\?project=[A-Za-z0-9_-]+"),
               let m = re.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)), let r = Range(m.range, in: raw),
               let u = URL(string: String(raw[r])) { url = u }
            return d(L("Google Drive API 没有开启", "The Google Drive API is turned off"),
                     L("你的通道所在的项目还没启用 Drive API。点下面打开，点「启用 Enable」，等一分钟再测试。",
                       "The Drive API isn't enabled in your key's project. Open it, click Enable, wait a minute, then test again."),
                     .openURL(url), L("开启 Drive API", "Turn on the Drive API"),
                     "Google Drive API has not been used in project … before or it is disabled (accessNotConfigured)")
        case .insufficientScope:
            return d(L("没勾选 Google Drive 权限", "The Google Drive box wasn't ticked"),
                     L("Google 没给 Gigaferry 访问文件的权限。重新登录，在授权页勾选「查看、修改、创建和删除您的所有 Google 云端硬盘文件」。",
                       "Google didn't give Gigaferry access to your files. Sign in again and tick “See, edit, create and delete all of your Google Drive files”."),
                     .signInAgain, L("重新登录", "Sign in again"), "Insufficient Permission · insufficient authentication scopes")
        case .invalidGrant:
            return d(L("Google 登录已过期", "Your Google sign-in expired"),
                     ownKey == true
                        ? L("登录过期或被撤销了。重新登录即可。如果每 7 天就过期一次，说明通道还在「测试」状态：去 Audience 页点「发布应用」。",
                            "The sign-in expired or was revoked. Sign in again. If it expires every 7 days, your key is still in Testing — click Publish app on the Audience page.")
                        : L("登录过期或被撤销了（比如改了 Google 密码）。重新登录即可，网盘里的文件不受影响。",
                            "The sign-in expired or was revoked (for example after a Google password change). Sign in again; nothing in your Drive changes."),
                     .signInAgain, L("重新登录", "Sign in again"), "invalid_grant: Token has been expired or revoked")
        case .unverified:
            return d(L("“Google 尚未验证此应用”", "“Google hasn't verified this app”"),
                     L("用自己的通道时这是正常的。点「高级」→「转至 Gigaferry（不安全）」，勾选 Google 云端硬盘权限，再点「继续」。",
                       "Expected with your own key. Click Advanced → Go to Gigaferry (unsafe), tick the Google Drive box, then click Continue."),
                     .none, nil, "Google hasn't verified this app")
        case .rateLimit:
            return d(L("Google 在限速", "Google is throttling requests"),
                     ownKey == false
                        ? L("Gigaferry 会自动重试。", "Gigaferry retries by itself. ") + SharedKeyCopy.note
                        : L("这是临时的，Gigaferry 会自动重试，不用管。", "It's temporary — Gigaferry retries by itself."),
                     ownKey == false ? .ownKeyWizard : .none, ownKey == false ? L("用我自己的通道…", "Use my own key…") : nil,
                     "Error 403: Rate Limit Exceeded")
        case .dailyLimit:
            return d(L("已达 Google 每日上传上限", "Google's daily upload limit reached"),
                     L("每个账号每天大约能上传 750 GB。Gigaferry 会暂停，第二天自动续传。",
                       "Each account can upload about 750 GB a day. Gigaferry pauses and continues the next day by itself."),
                     .none, nil, "User rate limit exceeded · upload limit")
        case .storageFull:
            return d(L("Google Drive 空间满了", "Your Google Drive is full"),
                     L("清理一些空间（记得清空回收站）或升级存储，再点「重试」。", "Free up space (empty the trash too) or upgrade your storage, then click Retry."),
                     .openURL(URL(string: "https://one.google.com/storage")!), L("管理存储空间", "Manage storage"), "storageQuotaExceeded")
        case .portInUse:
            return d(L("另一个登录还开着（端口 53682 被占用）", "Another sign-in is still open (port 53682 is busy)"),
                     L("Gigaferry 会自动关掉自己遗留的登录进程。如果还不行，关掉别的程序里没完成的 rclone 登录（比如终端），再试一次。",
                       "Gigaferry stops its own leftover sign-ins automatically. If it still fails, close any other unfinished rclone sign-in (for example in Terminal) and try again."),
                     .retry, L("再试一次", "Try again"), "listen tcp 127.0.0.1:53682: bind: address already in use")
        case .notPermitted:
            return d(L("macOS 不让 Gigaferry 读取这张卡或文件夹", "macOS blocked Gigaferry from reading this card or folder"),
                     L("打开「系统设置 → 隐私与安全性 → 文件和文件夹」，允许 Gigaferry 访问「可移除的宗卷」。Gigaferry 只读取，不会改动卡里的东西。",
                       "Open System Settings → Privacy & Security → Files and Folders and allow Gigaferry to access Removable Volumes. Gigaferry only reads; it never changes anything on the card."),
                     .privacySettings, L("打开隐私设置", "Open Privacy settings"), "operation not permitted")
        case .network:
            return d(L("连不上 Google", "Can't reach Google"),
                     L("检查网络、VPN 或防火墙，然后再试一次。", "Check your internet connection, VPN or firewall, then try again."),
                     .retry, L("再试一次", "Try again"), "dial tcp: lookup www.googleapis.com: no such host · i/o timeout")
        case .timeout:
            return d(L("登录超时了", "Sign-in timed out"),
                     L("10 分钟内没有完成登录，Gigaferry 已停止等待。准备好了再试一次。",
                       "Sign-in didn't finish within 10 minutes, so Gigaferry stopped waiting. Try again when you're ready."),
                     .retry, L("再试一次", "Try again"), "Sign-in timed out")
        }
    }

    /// A connection name rclone accepts (letters, numbers, space, - _ . ; not starting with space, - or .),
    /// trimmed; nil when invalid or when it collides with the temporary sign-in suffix.
    nonisolated static func validRemoteName(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 64, t.range(of: "^[A-Za-z0-9_][A-Za-z0-9_. -]*$", options: .regularExpression) != nil,
              !t.hasSuffix(pendingSuffix) else { return nil }
        return t
    }

    /// Troubleshooting rows for Help, in the order people meet them.
    nonisolated static var troubleshootingCodes: [GoogleDiagnosis.Code] {
        [.invalidClient, .accessBlocked, .redirectMismatch, .orgInternal, .adminPolicy, .unverified, .insufficientScope,
         .apiDisabled, .invalidGrant, .rateLimit, .dailyLimit, .portInUse, .notPermitted]
    }
}

// MARK: - Reauthorize, test again, account email

extension QueueEngine {
    /// Sign in again for an existing Google remote, staying on the key it already uses:
    /// own key → same client_id / secret (read locally from rclone's config) through temp → swap → test;
    /// shared key → shared key. Never silently moves an own-key remote to the shared key.
    func reauthorize(remote name: String, owner: AnyObject? = nil, completion: @escaping (Bool) -> Void) {
        Task { @MainActor in
            guard let client, let cfg = try? await client.call("config/get", ["name": name]),
                  (cfg["type"] as? String) == "drive" else {
                self.lastConnectFailure = L("找不到网盘「\(name)」。", "Couldn't find “\(name)”.")
                completion(false); return
            }
            let id = ((cfg["client_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let secret = ((cfg["client_secret"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            self.connectDrive(name: name, clientID: id, clientSecret: secret, useOwnClientID: !id.isEmpty, owner: owner, completion: completion)
        }
    }

    /// "Test again" after a sign-in whose test failed (e.g. Drive API off, Drive box unticked)
    func retestConnection(remote name: String) async -> (ok: Bool, message: String, diagnosis: GoogleDiagnosis?) {
        let own = remote(named: name)?.usesOwnClient
        let (ok, msg): (Bool, String)
        if let v = connectVerifyOverride { (ok, msg) = await v(name) } else { (ok, msg) = await testRemote(name) }
        if ok {
            lastConnectUnverifiedRemote = nil
            lastConnectDetail = msg
            defaultDestRemote = name
            authProblem = nil
            scheduleSave()
            addLog(.success, L("已连接网盘：", "Connected: ") + name)
            return (true, msg, nil)
        }
        return (false, msg, Self.diagnoseGoogleError(msg, ownKey: own))
    }

    /// The Google account behind a Drive remote (cached; refreshed from Drive about?fields=user).
    func accountEmail(for remote: String) -> String? {
        let b = RemoteSpec.base(remote)   // a Shared drive spec belongs to its account
        guard let r = self.remote(named: b), isGoogleAccount(r) else { return nil }
        return accountEmails[b]
    }

    /// Looks up the signed-in account with the remote's own token. Never runs in test runs (no Google calls):
    /// there GIGAFERRY_FAKE_ACCOUNT_EMAIL stands in for snapshots.
    @discardableResult
    func fetchAccountEmail(remote name: String) async -> String? {
        guard let r = remote(named: name), isGoogleAccount(r) else { return nil }
        if isTestDataDir {
            // "someone@example.com" for every account, or per remote: "fakedrive=a@example.com,fakework=b@example.com"
            guard let raw = ProcessInfo.processInfo.environment["GIGAFERRY_FAKE_ACCOUNT_EMAIL"], !raw.isEmpty else { return nil }
            var fake: String? = raw
            if raw.contains("=") {
                fake = raw.split(separator: ",").compactMap { p -> String? in
                    let kv = p.split(separator: "=", maxSplits: 1)
                    return kv.count == 2 && String(kv[0]) == name ? String(kv[1]) : nil
                }.first
            }
            guard let fake, !fake.isEmpty else { return nil }
            setAccountEmail(fake, for: name)
            return fake
        }
        guard r.isDrive else { return nil }
        guard let (code, data) = await driveRequest(remote: name, "GET", "https://www.googleapis.com/drive/v3/about?fields=user(emailAddress,displayName)"),
              code == 200, let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let user = j["user"] as? [String: Any], let email = user["emailAddress"] as? String, !email.isEmpty else { return nil }
        setAccountEmail(email, for: name)
        return email
    }

    private func setAccountEmail(_ email: String, for name: String) {
        guard accountEmails[name] != email else { return }
        accountEmails[name] = email
        Prefs.set(accountEmails, forKey: "cf.accountEmails")
    }

    /// Drops the cached account for a remote (removed, or signed in again — possibly as someone else)
    func forgetAccountEmail(_ name: String) {
        accountLookupsDone.remove(name)
        guard accountEmails[name] != nil else { return }
        accountEmails[name] = nil
        Prefs.set(accountEmails, forKey: "cf.accountEmails")
    }

    /// Refresh emails for Drive remotes we haven't looked up this session (Remotes page, after connecting).
    func refreshAccountEmails(force: Bool = false) {
        for r in remotes where isGoogleAccount(r) && (force || !accountLookupsDone.contains(r.name)) {
            accountLookupsDone.insert(r.name)
            Task { await self.fetchAccountEmail(remote: r.name) }
        }
    }
}

// MARK: - Diagnostics ("Copy diagnostics": nothing is sent anywhere)

extension QueueEngine {
    /// Redacts tokens, secrets, client IDs, sign-in codes, emails, the home folder path and the Mac's user name.
    nonisolated static func redactForDiagnostics(_ text: String, home: String = NSHomeDirectory(),
                                                 userNames: [String] = [NSUserName(), NSFullUserName()]) -> String {
        var s = text
        let rules: [(String, String)] = [
            ("\"(access_token|refresh_token|client_secret|token|id_token)\"\\s*:\\s*\"[^\"]*\"", "\"$1\":\"<redacted>\""),
            ("ya29\\.[A-Za-z0-9._\\-]+", "<token>"),
            ("1//[A-Za-z0-9._\\-]{10,}", "<token>"),
            ("GOCSPX-[A-Za-z0-9_\\-]+", "<secret>"),
            ("(?i)\\bBearer\\s+[A-Za-z0-9._\\-]+", "Bearer <token>"),
            ("[0-9]{6,}-[a-z0-9]{8,}\\.apps\\.googleusercontent\\.com", "<client-id>.apps.googleusercontent.com"),
            ("(?i)\\b(client_secret|token|password|pass)=([^&\\s\"']+)", "$1=<redacted>"),
            ("([?&])(code|state)=([^&\\s\"']+)", "$1$2=<redacted>"),
            ("--rc-pass\\s+\\S+", "--rc-pass <redacted>"),
            ("[A-Za-z0-9._%+\\-]+@[A-Za-z0-9.\\-]+\\.[A-Za-z]{2,}", "<email>"),
        ]
        for (p, t) in rules {
            guard let re = try? NSRegularExpression(pattern: p) else { continue }
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: t)
        }
        if !home.isEmpty, home != "/" { s = s.replacingOccurrences(of: home, with: "~") }
        // The user name elsewhere (volume paths, log lines). Very short names would match ordinary words, so ≥ 3 letters.
        for name in Set(userNames.map { $0.trimmingCharacters(in: .whitespaces) }) where name.count >= 3 {
            let pattern = "(?i)(?<![A-Za-z0-9])" + NSRegularExpression.escapedPattern(for: name) + "(?![A-Za-z0-9])"
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "<user>")
        }
        return s
    }

    /// Last `n` lines of events.log (reads only the tail of the file)
    nonisolated static func tailOfEventsLog(lines n: Int = 100, url: URL = AppPaths.eventsLog) -> [String] {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        let chunk: UInt64 = min(size, 256 * 1024)
        try? fh.seek(toOffset: size - chunk)
        let data = (try? fh.readToEnd()) ?? Data()
        let text = String(decoding: data, as: UTF8.self)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        if chunk < size, !lines.isEmpty { lines.removeFirst() }   // first line may be cut in half
        return Array(lines.suffix(n))
    }

    /// Plain-text report for bug reports: versions, remotes as type + key kind, queue summary, last 100 events.
    func diagnosticsReport() -> String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let bundled = rclonePath.map { $0.hasPrefix(Bundle.main.bundlePath) } ?? false
        var out: [String] = []
        out.append("Gigaferry \(AppInfo.version)")
        out.append("rclone \(rcloneVersion.isEmpty ? "?" : rcloneVersion)" + (rclonePath == nil ? " (not found)" : bundled ? " (bundled)" : " (system)"))
        out.append("macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) (\(arch))")
        out.append("Language: \(Loc.current.rawValue) · Theme: \(AppTheme.current.rawValue)")
        out.append("Engine: \(ready ? "ready" : "not ready")" + (lastError.map { " · last error: \($0)" } ?? ""))
        if let a = authProblem { out.append("Auth problem: \(a)") }
        out.append("")
        out.append("Remotes (\(remotes.count)):")
        if remotes.isEmpty { out.append("  (none)") }
        for (i, r) in remotes.enumerated() {
            var line = "  remote\(i + 1): \(r.type)"
            if r.isDrive { line += r.usesOwnClient ? " · own key" : " · shared key" }
            if r.name == defaultDestRemote.map(RemoteSpec.base) {
                line += " · default destination" + (defaultDestRemote.flatMap(RemoteSpec.teamDrive) != nil ? " (Shared drive)" : "")
            }
            out.append(line)
        }
        out.append("")
        var counts: [String: Int] = [:]
        for j in jobs { counts[j.status.rawValue, default: 0] += 1 }
        out.append("Queue: " + (counts.isEmpty ? "empty" : counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")))
        out.append("History entries: \(history.count)")
        out.append("")
        out.append("Last 100 events.log lines:")
        out.append(contentsOf: Self.tailOfEventsLog(lines: 100))
        // Remote names can be personal ("alex-work"): show them only as remote1, remote2… in the whole report.
        var text = out.joined(separator: "\n")
        for (i, r) in remotes.enumerated().sorted(by: { $0.element.name.count > $1.element.name.count }) where r.name.count >= 2 {
            text = text.replacingOccurrences(of: r.name + ":", with: "remote\(i + 1):")
            if r.name.count >= 4, let re = try? NSRegularExpression(pattern: "\\b" + NSRegularExpression.escapedPattern(for: r.name) + "\\b") {
                text = re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "remote\(i + 1)")
            }
        }
        return Self.redactForDiagnostics(text)
    }
}

// MARK: - Watching Downloads for client_secret_….json

/// Read-only: lists one folder and reports client_secret*.json files created after `since`.
final class DownloadsWatcher {
    let directory: URL
    let since: Date
    private var seen: Set<String> = []
    /// false after a poll could not list the folder (macOS privacy: Downloads access denied)
    private(set) var canRead = true

    init(directory: URL, since: Date = Date()) { self.directory = directory; self.since = since }

    /// Folder to watch: GIGAFERRY_DOWNLOADS_DIR (tests), otherwise ~/Downloads — but never the real one in test runs.
    static var defaultDirectory: URL? {
        if let o = ProcessInfo.processInfo.environment["GIGAFERRY_DOWNLOADS_DIR"], !o.isEmpty {
            return URL(fileURLWithPath: o, isDirectory: true)
        }
        if isTestDataDir { return nil }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    }

    static func looksLikeClientSecretFile(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.hasPrefix("client_secret") && n.hasSuffix(".json")
    }

    /// New matching files since the last poll, oldest first
    func poll() -> [URL] {
        let keys: [URLResourceKey] = [.creationDateKey, .contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys,
                                                                        options: [.skipsHiddenFiles]) else { canRead = false; return [] }
        canRead = true
        var found: [(URL, Date)] = []
        for u in items where Self.looksLikeClientSecretFile(u.lastPathComponent) && !seen.contains(u.path) {
            guard let rv = try? u.resourceValues(forKeys: Set(keys)), rv.isRegularFile == true,
                  let size = rv.fileSize, size > 0, size < 64_000 else { continue }
            let t = max(rv.creationDate ?? .distantPast, rv.contentModificationDate ?? .distantPast)
            guard t >= since.addingTimeInterval(-1) else { continue }
            seen.insert(u.path)
            found.append((u, t))
        }
        return found.sorted { $0.1 < $1.1 }.map { $0.0 }
    }
}

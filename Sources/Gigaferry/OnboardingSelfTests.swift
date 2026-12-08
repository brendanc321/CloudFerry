import AppKit

// Self-tests and snapshots for onboarding / Google connection. Nothing here talks to Google:
//   GIGAFERRY_SELFTEST_DIAGNOSE=1   error → diagnosis mapping, redaction, language default, JSON / URL parsing → DIAGNOSE_OK
//   GIGAFERRY_SELFTEST_REAUTH=1     sign-in flows with a fake rclone against a temporary RCLONE_CONFIG       → REAUTH_OK
//   GIGAFERRY_SELFTEST_DOWNLOADS=1  Downloads watcher on GIGAFERRY_DOWNLOADS_DIR (a temp folder)             → DOWNLOADS_OK
//   GIGAFERRY_SNAPSHOT_ONBOARDING=1 renders onboarding / wizard / reauthorize / add-cloud sheets to PNG

private final class FlagBox { var ok = true; var message = "fake ok" }

extension QueueEngine {
    func runOnboardingSelfTests(env: [String: String], err: (String) -> Void) async {
        if env["GIGAFERRY_SELFTEST_DIAGNOSE"] != nil { runDiagnoseSelfTest(err: err) }
        if env["GIGAFERRY_SELFTEST_REAUTH"] != nil {
            if let cfg = env["RCLONE_CONFIG"], cfg == configPath, !cfg.hasPrefix(NSHomeDirectory() + "/.config") {
                await runReauthSelfTest(err: err)
            } else {
                err("REAUTH_FAIL needs a temporary RCLONE_CONFIG\n")
            }
        }
        if env["GIGAFERRY_SELFTEST_DOWNLOADS"] != nil {
            if let d = env["GIGAFERRY_DOWNLOADS_DIR"], !d.isEmpty, !d.hasPrefix(NSHomeDirectory() + "/Downloads") {
                await runDownloadsSelfTest(dir: URL(fileURLWithPath: d, isDirectory: true), err: err)
            } else {
                err("DOWNLOADS_FAIL needs GIGAFERRY_DOWNLOADS_DIR pointing at a temporary folder\n")
            }
        }
    }

    // MARK: DIAGNOSE

    private func runDiagnoseSelfTest(err: (String) -> Void) {
        var fails: [String] = []
        func check(_ ok: Bool, _ what: String) { if !ok { fails.append(what) } }

        let samples: [(String, GoogleDiagnosis.Code)] = [
            ("Error 401: invalid_client The OAuth client was not found.", .invalidClient),
            ("Access blocked: Gigaferry has not completed the Google verification process. Error 403: access_denied", .accessBlocked),
            ("Error 400: redirect_uri_mismatch", .redirectMismatch),
            ("Error 403: org_internal", .orgInternal),
            ("Error 400: admin_policy_enforced", .adminPolicy),
            ("Error 401: deleted_client", .deletedClient),
            ("oauth2: \"unauthorized_client\"", .unauthorizedClient),
            ("googleapi: Error 403: Google Drive API has not been used in project 123456 before or it is disabled. Enable it by visiting https://console.developers.google.com/apis/api/drive.googleapis.com/overview?project=123456 then retry., accessNotConfigured", .apiDisabled),
            ("googleapi: Error 403: Request had insufficient authentication scopes., insufficientPermissions", .insufficientScope),
            ("couldn't fetch token: invalid_grant: maybe token expired? - try refreshing with \"rclone config reconnect gdrive:\"", .invalidGrant),
            ("googleapi: Error 403: User rate limit exceeded., userRateLimitExceeded", .dailyLimit),
            ("googleapi: Error 403: Rate Limit Exceeded, rateLimitExceeded", .rateLimit),
            ("googleapi: Error 403: The user's Drive storage quota has been exceeded., storageQuotaExceeded", .storageFull),
            ("Error: listen tcp 127.0.0.1:53682: bind: address already in use", .portInUse),
            ("open /Volumes/X/DCIM: operation not permitted", .notPermitted),
            ("dial tcp: lookup www.googleapis.com: no such host", .network),
        ]
        for (raw, want) in samples {
            let got = Self.diagnoseGoogleError(raw)?.code
            check(got == want, "map \(want.rawValue) got \(got?.rawValue ?? "nil")")
        }
        check(Self.diagnoseGoogleError("everything is fine") == nil, "unknown text should not match")
        if let d = Self.diagnoseGoogleError(samples[7].0), case .openURL(let u) = d.fix {
            check(u.absoluteString.contains("project=123456"), "apiDisabled uses Google's own link")
        } else { fails.append("apiDisabled fix") }
        check(Self.diagnoseGoogleError(samples[0].0)?.isAuth == true, "invalid_client is auth")
        check(Self.diagnoseGoogleError(samples[11].0)?.isAuth == false, "rate limit is not auth")
        check(Self.make(.rateLimit, ownKey: false).fix == .ownKeyWizard, "shared key rate limit suggests own key")
        for c in GoogleDiagnosis.Code.allCases {
            let d = Self.make(c, ownKey: true)
            check(!d.title.isEmpty && !d.detail.isEmpty && !d.errorText.isEmpty, "texts for \(c.rawValue)")
            check(!(d.title + d.detail).contains("2026"), "dateless \(c.rawValue)")
        }
        check(!SharedKeyCopy.note.contains("2026"), "shared key note is dateless")

        // Redaction
        let home = NSHomeDirectory()
        let secretText = """
        token = {"access_token":"ya29.AbCdEf123","refresh_token":"1//0gSecretRefreshTok","expiry":"x"}
        client_id=123456789012-abcdefghijk.apps.googleusercontent.com client_secret=GOCSPX-TopSecretValue1
        go to http://127.0.0.1:53682/auth?state=AbCdEf123456 then code=4/0Abc
        rclone rcd --rc-user gigaferry --rc-pass hunter2pass
        Authorization: Bearer ya29.another
        signed in as someone.person@example.com at \(home)/Library/Application Support/Gigaferry
        googleapi: Error 403: Rate Limit Exceeded
        """
        let red = Self.redactForDiagnostics(secretText + "\nvolume /Volumes/alexk_card · Alex Kim's Mac · alexkim2 · user al ok", home: home,
                                            userNames: ["alexk", "Alex Kim", "al"])
        for leak in ["ya29.", "1//0gSecret", "GOCSPX-", "AbCdEf123456", "hunter2pass", "someone.person", "abcdefghijk.apps", home + "/",
                     "alexk_", "Alex Kim"] {
            check(!red.contains(leak), "redaction leaked \(leak.prefix(8))")
        }
        check(red.contains("alexkim2"), "user name only replaced as a whole word")
        check(red.contains("user al ok"), "2-letter names are not redacted")
        check(red.contains("~/Library/Application Support/Gigaferry"), "home path → ~")
        check(red.contains("Error 403: Rate Limit Exceeded"), "ordinary error text kept")
        let report = diagnosticsReport()
        check(report.contains("Gigaferry") && report.contains("macOS"), "diagnostics header")
        check(!report.contains(home + "/") && !report.contains("@example.com"), "diagnostics redacted")

        // Language default follows the Mac
        check(Loc.preferred(from: ["zh-Hans-CN", "en-CA"]) == .zh, "zh-Hans → zh")
        check(Loc.preferred(from: ["zh-Hant-HK"]) == .zhHant, "zh-Hant → zhHant")
        check(Loc.preferred(from: ["en-CA", "zh-Hans"]) == .en, "en first → en")
        check(Loc.preferred(from: []) == .en, "empty → en")

        // client_secret JSON
        let desktop = #"{"installed":{"client_id":"123456789012-abcdefghijklmnop.apps.googleusercontent.com","project_id":"cf-test-123","client_secret":"GOCSPX-fakefakefakefake","redirect_uris":["http://localhost"]}}"#
        if case .success(let c) = GoogleClientCredentials.parse(jsonData: Data(desktop.utf8)) {
            check(c.projectID == "cf-test-123" && c.clientSecret == "GOCSPX-fakefakefakefake", "desktop JSON fields")
        } else { fails.append("desktop JSON") }
        let web = #"{"web":{"client_id":"123456789012-abcdefghijklmnop.apps.googleusercontent.com","client_secret":"GOCSPX-x"}}"#
        if case .failure(.webClient) = GoogleClientCredentials.parse(jsonData: Data(web.utf8)) {} else { fails.append("web JSON → webClient") }
        check(DownloadsWatcher.looksLikeClientSecretFile("client_secret_1234-abc.apps.googleusercontent.com.json"), "client_secret file name")
        check(!DownloadsWatcher.looksLikeClientSecretFile("notes.json"), "other JSON ignored")

        // Console deep links
        check(GoogleConsole.url(.enableAPI, project: "p-1").absoluteString
              == "https://console.cloud.google.com/flows/enableapi?apiid=drive.googleapis.com&project=p-1", "enableapi link")
        check(GoogleConsole.url(.audience, project: "p-1").absoluteString == "https://console.cloud.google.com/auth/audience?project=p-1", "audience link")
        check(GoogleConsole.url(.createClient, project: nil).absoluteString == "https://console.cloud.google.com/auth/clients/create", "no project")

        // Auth URL from rclone's output
        let out = "2026/12/03 NOTICE: Make sure your Redirect URL is set to \"http://127.0.0.1:53682/\" in your custom config.\n2026/12/03 NOTICE: Please go to the following link: http://127.0.0.1:53682/auth?state=Q1w2E3r4T5y6\n"
        check(Self.parseAuthURL(out)?.absoluteString == "http://127.0.0.1:53682/auth?state=Q1w2E3r4T5y6", "auth URL parse")
        check(Self.parseAuthURL("NOTICE: Make sure your Redirect URL is set to \"http://127.0.0.1:53682/\"") == nil, "redirect notice is not the link")

        // Orphans: only ours (ppid 1, our --config, sign-in or our engine)
        let cfg = "/tmp/cf-test/rclone.conf"
        check(RcloneDaemon.isOurOrphan(command: "/x/rclone config create gdrive__cfnew drive scope=drive --config \(cfg)", ppid: 1, configPath: cfg), "orphan sign-in")
        check(!RcloneDaemon.isOurOrphan(command: "/x/rclone config create gdrive drive scope=drive --config \(cfg)", ppid: 4242, configPath: cfg), "live parent kept")
        check(!RcloneDaemon.isOurOrphan(command: "/x/rclone config create gdrive drive --config /other/rclone.conf", ppid: 1, configPath: cfg), "other config kept")
        check(!RcloneDaemon.isOurOrphan(command: "/x/rclone mount gdrive: /mnt --config \(cfg)", ppid: 1, configPath: cfg), "unrelated rclone kept")
        check(RcloneDaemon.isOurOrphan(command: "/x/rclone rcd --rc-addr 127.0.0.1:5 --rc-user gigaferry --config \(cfg)", ppid: 1, configPath: cfg), "orphan engine")
        check(RcloneDaemon.isOurOrphan(command: "/x/rclone rcd --rc-addr 127.0.0.1:5 --rc-user cloudferry --config \(cfg)", ppid: 1, configPath: cfg), "orphan engine from before the rename")

        // Add-a-cloud default names, name rules, Terminal quoting
        check(AddRemoteVC.uniqueDriveName(existing: []) == "gdrive", "first name")
        check(AddRemoteVC.uniqueDriveName(existing: ["gdrive", "gdrive2"]) == "gdrive3", "next free name")
        check(Self.validRemoteName("  Work Drive_2 ") == "Work Drive_2", "valid name trimmed")
        for bad in ["", "a:b", "-x", ".x", "x/y", "gdrive" + Self.pendingSuffix] { check(Self.validRemoteName(bad) == nil, "invalid name \(bad)") }
        check(AddRemoteVC.shellQuote("/Users/o'neil/rclone.conf") == "'/Users/o'\\''neil/rclone.conf'", "shell quote")

        // "Google shows an error page?" lists errors with a fix; the shared key's invalid_client leads to your own key
        for own in [true, false] {
            let codes = SignInStatusView.browserErrorCodes(ownKey: own)
            check(codes.first == .invalidClient && codes.allSatisfy { Self.make($0, ownKey: own).fixTitle != nil }, "browser errors (own=\(own))")
        }
        check(Self.make(.invalidClient, ownKey: false).fix == .ownKeyWizard, "shared invalid_client → own key")

        err((fails.isEmpty ? "DIAGNOSE_OK" : "DIAGNOSE_FAIL") + " cases=\(samples.count)" + (fails.isEmpty ? "" : " failed=" + fails.joined(separator: "; ")) + "\n")
    }

    // MARK: REAUTH (fake rclone, temporary config, no network)

    private func runReauthSelfTest(err: (String) -> Void) async {
        guard let client, let realRclone = rclonePath, let cfg = configPath else { err("REAUTH_FAIL no engine\n"); return }
        let fm = FileManager.default
        let dir = AppPaths.supportDir.appendingPathComponent("onboard-selftest", isDirectory: true)
        try? fm.removeItem(at: dir)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        func tok(_ s: String) -> String { "{\"access_token\":\"\(s)\",\"token_type\":\"Bearer\",\"refresh_token\":\"\(s)R\",\"expiry\":\"2030-01-01T00:00:00Z\"}" }
        func write(_ name: String, _ text: String) { try? text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        let ownID = "123456789-selftest.apps.googleusercontent.com", ownSecret = "GOCSPX-selftest-secret"

        // The fake: records its arguments, prints rclone's sign-in link, then behaves per mode.txt.
        // ok: lets the real rclone write the remote with a fake token (no OAuth, no network).
        let script = dir.appendingPathComponent("fake-rclone.sh")
        let q = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        write("fake-rclone.sh", """
        #!/bin/sh
        d=\(q(dir.path))
        printf '%s\\n' "$*" >> "$d/args.txt"
        echo "NOTICE: Make sure your Redirect URL is set to \\"http://127.0.0.1:53682/\\" in your custom config."
        echo "NOTICE: Please go to the following link: http://127.0.0.1:53682/auth?state=selftestSTATE123"
        echo "NOTICE: Log in and authorize rclone for access"
        mode=$(cat "$d/mode.txt")
        if [ "$mode" = "port" ] && [ ! -f "$d/port-once" ]; then
          touch "$d/port-once"
          echo "Error: listen tcp 127.0.0.1:53682: bind: address already in use"; exit 1
        fi
        case "$mode" in
          ok|port) exec \(q(realRclone)) "$@" "token=$(cat "$d/token.txt")" config_refresh_token=false --non-interactive ;;
          hang) exec /bin/sleep 120 ;;
          deny) echo "Error: failed to get token: oauth2: \\"access_denied\\" \\"Access blocked: Gigaferry has not completed the Google verification process\\""; exit 1 ;;
        esac
        exit 1
        """)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        func mode(_ m: String, token: String = "") { write("mode.txt", m); write("token.txt", token); try? fm.removeItem(at: dir.appendingPathComponent("args.txt")) }
        func lastArgs() -> String { (try? String(contentsOf: dir.appendingPathComponent("args.txt"), encoding: .utf8)) ?? "" }
        func get(_ name: String) async -> [String: Any] { (try? await client.call("config/get", ["name": name])) ?? [:] }
        func connect(_ name: String, own: Bool, allowShared: Bool = false) async -> Bool {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                var resumed = false
                connectDrive(name: name, clientID: own ? ownID : "", clientSecret: own ? ownSecret : "", useOwnClientID: own,
                             allowSharedKey: allowShared) { ok in if !resumed { resumed = true; c.resume(returning: ok) } }
            }
        }
        func reauth(_ name: String) async -> Bool {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in reauthorize(remote: name) { c.resume(returning: $0) } }
        }

        let verify = FlagBox()
        connectRcloneOverride = script.path
        connectVerifyOverride = { _ in (verify.ok, verify.message) }
        var fails: [String] = []
        func check(_ ok: Bool, _ what: String) { if !ok { fails.append(what) } }

        // Existing remotes: one on its own key, one on the shared key
        runRcloneConfig(["config", "create", "own1", "drive", "scope=drive", "client_id=\(ownID)", "client_secret=\(ownSecret)",
                         "token=\(tok("OLD"))", "config_refresh_token=false", "--non-interactive"])
        runRcloneConfig(["config", "create", "shared1", "drive", "scope=drive", "token=\(tok("OLD"))", "config_refresh_token=false", "--non-interactive"])
        await refreshRemotes()

        // 1) Re-authorize an own-key remote → same client_id / secret, new token, temp removed
        mode("ok", token: tok("NEW1"))
        let r1 = await reauth("own1")
        let a1 = lastArgs()
        let own1 = await get("own1")
        check(r1, "own reauth ok")
        check(a1.contains("client_id=\(ownID)") && a1.contains("own1\(Self.pendingSuffix)") && a1.contains("--config \(cfg)"), "own reauth args")
        check((own1["token"] as? String) == tok("NEW1") && (own1["client_id"] as? String) == ownID && (own1["client_secret"] as? String) == ownSecret, "own key kept")
        let temp1 = await get("own1" + Self.pendingSuffix)
        check(temp1["type"] == nil, "temp removed")
        check(remote(named: "own1")?.usesOwnClient == true, "own badge")

        // 2) Re-authorize a shared-key remote → stays shared
        mode("ok", token: tok("NEW2"))
        let r2 = await reauth("shared1")
        let sh = await get("shared1")
        check(r2 && !lastArgs().contains("client_id=") && (sh["token"] as? String) == tok("NEW2") && ((sh["client_id"] as? String) ?? "").isEmpty, "shared stays shared")

        // 3) Own key → shared key is refused unless the user chose it explicitly
        let r3 = await connect("own1", own: false)
        let own1After = await get("own1")
        check(!r3 && (lastConnectFailure ?? "").contains("own1") && (own1After["client_id"] as? String) == ownID, "own→shared refused")

        // 4) Sign-in failure is diagnosed from rclone's output; nothing is left behind
        mode("deny")
        let r4 = await connect("denied1", own: true)
        check(!r4 && lastConnectDiagnosis?.code == .accessBlocked && remote(named: "denied1") == nil, "deny → accessBlocked")

        // 5) New remote signs in but fails its test → false, kept, diagnosis; "Test again" succeeds once fixed
        mode("ok", token: tok("NEW5"))
        verify.ok = false
        verify.message = "googleapi: Error 403: Google Drive API has not been used in project 987 before or it is disabled. Enable it by visiting https://console.developers.google.com/apis/api/drive.googleapis.com/overview?project=987 then retry., accessNotConfigured"
        let r5 = await connect("new1", own: true)
        check(!r5 && remote(named: "new1") != nil && lastConnectUnverifiedRemote == "new1" && lastConnectDiagnosis?.code == .apiDisabled, "unverified kept + diagnosed")
        verify.ok = true; verify.message = "fake ok"
        let rt = await retestConnection(remote: "new1")
        check(rt.ok && lastConnectUnverifiedRemote == nil && defaultDestRemote == "new1", "test again")

        // 6) Port 53682 busy → leftover sign-ins stopped and one retry succeeds
        mode("port", token: tok("NEW6"))
        try? fm.removeItem(at: dir.appendingPathComponent("port-once"))
        let r6 = await connect("port1", own: false)
        check(r6 && remote(named: "port1") != nil, "port busy retry")

        // 7) Cancel: the link is published, then Cancel kills the waiting process
        mode("hang")
        var cancelOK: Bool? = nil
        connectDrive(name: "cancel1", clientID: "", clientSecret: "", useOwnClientID: false) { cancelOK = $0 }
        for _ in 0..<50 where connectAuthURL == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        let url = connectAuthURL?.absoluteString
        let started = connectStartedAt != nil
        let pid = connectProcess?.processIdentifier ?? 0
        cancelConnect()
        for _ in 0..<60 where cancelOK == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        check(url == "http://127.0.0.1:53682/auth?state=selftestSTATE123" && started, "auth URL published")
        check(cancelOK == false && pid > 0 && kill(pid, 0) != 0 && !connecting && connectAuthURL == nil && connectStartedAt == nil
              && remote(named: "cancel1") == nil, "cancel kills sign-in")

        // 8) Timeout: an abandoned sign-in stops by itself
        connectTimeout = 2
        mode("hang")
        var timeoutOK: Bool? = nil
        connectDrive(name: "timeout1", clientID: "", clientSecret: "", useOwnClientID: false) { timeoutOK = $0 }
        let tpid = connectProcess?.processIdentifier ?? 0
        for _ in 0..<100 where timeoutOK == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        connectTimeout = 600
        check(timeoutOK == false && lastConnectDiagnosis?.code == .timeout && tpid > 0 && kill(tpid, 0) != 0, "timeout")

        // 9) Orphaned sign-ins: only ones using OUR config are stopped
        write("orphan.sh", "trap 'exit 0' TERM\nwhile :; do sleep 1; done\n")
        let orphan = dir.appendingPathComponent("orphan.sh").path
        let otherCfg = dir.appendingPathComponent("other-rclone.conf").path
        let spawn = Process()
        spawn.executableURL = URL(fileURLWithPath: "/bin/sh")
        spawn.arguments = ["-c", "/bin/sh \(q(orphan)) config create o1 drive scope=drive --config \(q(cfg)) >/dev/null 2>&1 & echo $!; "
                           + "/bin/sh \(q(orphan)) config create o2 drive scope=drive --config \(q(otherCfg)) >/dev/null 2>&1 & echo $!"]
        let pipe = Pipe(); spawn.standardOutput = pipe
        try? spawn.run(); spawn.waitUntilExit()
        let pids = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
        try? await Task.sleep(nanoseconds: 700_000_000)
        if pids.count == 2 {
            let n = RcloneDaemon.killOrphans(configPath: cfg)
            for _ in 0..<30 where kill(pids[0], 0) == 0 { try? await Task.sleep(nanoseconds: 100_000_000) }
            let oursGone = kill(pids[0], 0) != 0
            let otherAlive = kill(pids[1], 0) == 0
            for p in pids where kill(p, 0) == 0 { kill(p, SIGTERM) }   // both were started by this test
            check(n == 1 && oursGone && otherAlive, "orphans: killed=\(n) oursGone=\(oursGone) otherAlive=\(otherAlive)")
        } else {
            fails.append("orphan spawn")
        }

        // 10) Only one sign-in at a time: a second caller is refused right away (completion runs, the running
        //     sign-in's state is untouched) and the second caller's Cancel can't stop the first one's sign-in.
        mode("hang")
        let ownerA = FlagBox(), ownerB = FlagBox()
        var firstOK: Bool? = nil
        connectDrive(name: "busy1", clientID: "", clientSecret: "", useOwnClientID: false, owner: ownerA) { firstOK = $0 }
        for _ in 0..<50 where connectAuthURL == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        let busyPid = connectProcess?.processIdentifier ?? 0
        var secondOK: Bool? = nil
        var secondMsg = ""
        connectDrive(name: "busy2", clientID: "", clientSecret: "", useOwnClientID: false, owner: ownerB) { ok in
            secondOK = ok; secondMsg = self.lastConnectFailure ?? ""
        }
        check(secondOK == false && (secondMsg.contains("Another") || secondMsg.contains("另一个")), "second sign-in refused at once")
        check(lastConnectFailure == nil && connecting && connectAuthURL != nil, "running sign-in untouched by the refusal")
        cancelConnect(owner: ownerB)
        try? await Task.sleep(nanoseconds: 300_000_000)
        check(busyPid > 0 && kill(busyPid, 0) == 0 && connecting && isWaitingForBrowser(owner: ownerA) && !isWaitingForBrowser(owner: ownerB),
              "other sheet's Cancel ignored")
        // "Google shows an error page?" → the owner stops waiting with that diagnosis
        cancelConnect(owner: ownerA, diagnosis: Self.make(.invalidClient, ownKey: false))
        for _ in 0..<60 where firstOK == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        check(firstOK == false && kill(busyPid, 0) != 0 && lastConnectDiagnosis?.code == .invalidClient
              && lastConnectDiagnosis?.fix == .ownKeyWizard && remote(named: "busy1") == nil, "browser error picked → diagnosed")

        // 11) Onboarding: an own-key remote, the user picks Quick start (shared key) → fails → Try again stays on the shared key
        mode("deny")
        let onb = OnboardingVC(engine: self, remote: "own1", start: .choose)
        _ = onb.view
        check(onb.debugUsesOwnKey, "own-key remote: Choose defaults to signing in again with the own key")
        onb.debugSelectOwnKey(false)
        onb.debugContinueFromChoose()
        for _ in 0..<60 where onb.debugFailure == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        let firstArgs = lastArgs()
        try? fm.removeItem(at: dir.appendingPathComponent("args.txt"))
        onb.debugRetrySignIn()
        for _ in 0..<60 where onb.debugFailure == nil || connecting { try? await Task.sleep(nanoseconds: 100_000_000) }
        let retryArgs = lastArgs()
        let ownAfterRetry = await get("own1")
        check(firstArgs.contains("own1\(Self.pendingSuffix)") && !firstArgs.contains("client_id="), "quick start on own-key remote uses shared key")
        check(retryArgs.contains("own1\(Self.pendingSuffix)") && !retryArgs.contains("client_id="), "retry repeats the shared-key choice")
        check((ownAfterRetry["client_id"] as? String) == ownID, "failed attempts leave the own key in place")
        onb.viewWillDisappear()

        // 12) Removing a connection forgets its cached Google account
        accountEmails["port1"] = "someone@example.com"
        deleteRemote("port1")
        check(accountEmails["port1"] == nil && accountEmail(for: "port1") == nil, "email forgotten on remove")

        // Clean up
        connectRcloneOverride = nil
        connectVerifyOverride = nil
        for n in ["own1", "shared1", "new1", "port1", "cancel1", "timeout1", "denied1", "busy1", "busy2"] { runRcloneConfig(["config", "delete", n]) }
        await refreshRemotes()
        try? fm.removeItem(at: dir)
        err((fails.isEmpty ? "REAUTH_OK" : "REAUTH_FAIL") + " checks=22" + (fails.isEmpty ? "" : " failed=" + fails.joined(separator: "; ")) + "\n")
    }

    // MARK: DOWNLOADS (temporary folder only)

    private func runDownloadsSelfTest(dir: URL, err: (String) -> Void) async {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var fails: [String] = []
        func check(_ ok: Bool, _ what: String) { if !ok { fails.append(what) } }
        func json(_ id: String, _ project: String) -> Data {
            Data(#"{"installed":{"client_id":"\#(id)","project_id":"\#(project)","client_secret":"GOCSPX-selftest-fake-secret","redirect_uris":["http://localhost"]}}"#.utf8)
        }
        // An old download must be ignored
        let old = dir.appendingPathComponent("client_secret_old.apps.googleusercontent.com.json")
        fm.createFile(atPath: old.path, contents: json("111111111111-oldoldoldoldold.apps.googleusercontent.com", "old-project"))
        let hourAgo = Date().addingTimeInterval(-3600)
        try? fm.setAttributes([.creationDate: hourAgo, .modificationDate: hourAgo], ofItemAtPath: old.path)
        fm.createFile(atPath: dir.appendingPathComponent("notes.json").path, contents: Data("{}".utf8))

        let w = DownloadsWatcher(directory: dir, since: Date())
        check(w.poll().isEmpty, "old file ignored")
        let new1 = dir.appendingPathComponent("client_secret_222222222222-newnewnewnew.apps.googleusercontent.com.json")
        fm.createFile(atPath: new1.path, contents: json("222222222222-newnewnewnewnew.apps.googleusercontent.com", "cf-selftest-one"))
        let found = w.poll()
        check(found.map(\.lastPathComponent) == [new1.lastPathComponent], "new file found (\(found.count))")
        check(w.poll().isEmpty, "reported once")

        // The wizard imports what appears while it's open
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        let vc = ClientSetupVC(engine: self)
        _ = vc.view
        check(vc.isWatchingDownloads, "wizard watches the test folder")
        let new2 = dir.appendingPathComponent("client_secret_333333333333-wizwizwizwiz.apps.googleusercontent.com.json")
        fm.createFile(atPath: new2.path, contents: json("333333333333-wizwizwizwizwiz.apps.googleusercontent.com", "cf-selftest-two"))
        vc.pollDownloads()
        let f = vc.debugFields
        check(f.id == "333333333333-wizwizwizwizwiz.apps.googleusercontent.com" && f.secret == "GOCSPX-selftest-fake-secret", "wizard imported newest file")
        check(GoogleConsole.projectID == "cf-selftest-two", "project id remembered")
        // A Web application client is explained, not imported
        let webURL = dir.appendingPathComponent("client_secret_web.json")
        try? Data(#"{"web":{"client_id":"444444444444-webwebwebweb.apps.googleusercontent.com","client_secret":"GOCSPX-w"}}"#.utf8).write(to: webURL)
        vc.importFiles([webURL])
        check((vc.debugFields.note ?? "").contains("redirect_uri_mismatch"), "web client explained")
        // Watching stops when the sheet closes and starts again when it shows (the whole time it's open)
        vc.viewWillDisappear()
        check(!vc.isWatchingDownloads, "stops when closed")
        vc.viewDidAppear()
        check(vc.isWatchingDownloads, "watches while open")
        vc.viewWillDisappear()
        // macOS privacy denied (simulated with an unreadable folder): reported, not silently "watching"
        let locked = dir.appendingPathComponent("locked", isDirectory: true)
        try? fm.createDirectory(at: locked, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        let lw = DownloadsWatcher(directory: locked, since: Date())
        _ = lw.poll()
        check(!lw.canRead, "unreadable folder reported")
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        _ = lw.poll()
        check(lw.canRead, "readable again")
        try? fm.removeItem(at: locked)
        for u in [old, new1, new2, webURL, dir.appendingPathComponent("notes.json")] { try? fm.removeItem(at: u) }
        err((fails.isEmpty ? "DOWNLOADS_OK" : "DOWNLOADS_FAIL") + " checks=11" + (fails.isEmpty ? "" : " failed=" + fails.joined(separator: "; ")) + "\n")
    }
}

// MARK: - Snapshots (GIGAFERRY_SNAPSHOT_ONBOARDING; theme / language from GIGAFERRY_THEME / GIGAFERRY_LANG)

@MainActor
private func renderSnapshot(_ v: NSView, to url: URL) {
    v.layoutSubtreeIfNeeded()
    guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds),
          let out = v.bitmapImageRepForCachingDisplay(in: v.bounds),
          let ctx = NSGraphicsContext(bitmapImageRep: out) else { return }
    v.cacheDisplay(in: v.bounds, to: rep)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    v.effectiveAppearance.performAsCurrentDrawingAppearance {
        NSColor.windowBackgroundColor.setFill()
        NSRect(origin: .zero, size: v.bounds.size).fill()
    }
    rep.draw(in: NSRect(origin: .zero, size: v.bounds.size), from: .zero, operation: .sourceOver,
             fraction: 1, respectFlipped: true, hints: nil)
    NSGraphicsContext.restoreGraphicsState()
    try? out.representation(using: .png, properties: [:])?.write(to: url)
}

@MainActor
func snapshotOnboardingFlows(engine: QueueEngine, dir: String) async {
    let tag = "\(Loc.current.rawValue)-\(AppTheme.current.rawValue)"
    let fakeEmail = ProcessInfo.processInfo.environment["GIGAFERRY_FAKE_ACCOUNT_EMAIL"] ?? "you@example.com"
    for r in engine.remotes where r.isDrive { engine.accountEmails[r.name] = fakeEmail }
    func firstScroll(_ v: NSView) -> NSScrollView? {
        if let s = v as? NSScrollView, s.documentView != nil { return s }
        for sub in v.subviews { if let s = firstScroll(sub) { return s } }
        return nil
    }
    func shoot(_ vc: NSViewController, _ name: String, size: NSSize, scrollToBottom: Bool = false, setup: (() -> Void)? = nil) async {
        let w = NSWindow(contentViewController: vc)
        w.appearance = NSApp.appearance
        w.setContentSize(size)
        setup?()
        if scrollToBottom, let sc = firstScroll(vc.view), let doc = sc.documentView {
            vc.view.layoutSubtreeIfNeeded()
            let y = doc.isFlipped ? max(0, doc.bounds.height - sc.contentView.bounds.height) : 0
            sc.contentView.scroll(to: NSPoint(x: 0, y: y)); sc.reflectScrolledClipView(sc.contentView)
        }
        try? await Task.sleep(nanoseconds: 350_000_000)
        if let v = w.contentView { renderSnapshot(v, to: URL(fileURLWithPath: "\(dir)/\(name)-\(tag).png")) }
        w.close()
    }
    let remote = engine.remotes.first(where: { $0.isDrive })?.name ?? "gdrive"
    let onboardSize = NSSize(width: 680, height: 620)
    let steps: [(OnboardingVC.Step, String)] = [(.welcome, "onb1-welcome"), (.choose, "onb2-choose"), (.signIn, "onb3-signin"),
                                                (.connected, "onb4-connected"), (.folder, "onb5-folder"), (.ready, "onb6-ready")]
    for (s, n) in steps {
        let vc = OnboardingVC(engine: engine, remote: remote)
        await shoot(vc, n, size: onboardSize) { vc.debugShow(s) }
    }
    do {
        let vc = OnboardingVC(engine: engine, remote: "gdrive2", urls: [URL(fileURLWithPath: "/tmp/EOS_DIGITAL"), URL(fileURLWithPath: "/tmp/A002")])
        await shoot(vc, "onb1b-welcome-pending", size: onboardSize) { vc.debugShow(.welcome) }
    }
    do {
        let vc = OnboardingVC(engine: engine, remote: "gdrive2")
        await shoot(vc, "onb2b-choose-new-advanced", size: onboardSize) { vc.debugShow(.choose); vc.debugSelectOwnKey(true); vc.debugSetAdvanced(true) }
    }
    do {
        let vc = OnboardingVC(engine: engine, remote: remote)
        await shoot(vc, "onb3b-signin-failed", size: onboardSize) { vc.debugShow(.signIn, failure: QueueEngine.make(.accessBlocked, ownKey: false)) }
    }
    do {
        let vc = OnboardingVC(engine: engine, remote: remote)
        await shoot(vc, "onb3c-signin-unverified", size: onboardSize) { vc.debugShow(.signIn, failure: QueueEngine.make(.apiDisabled, ownKey: true), unverified: true) }
    }
    do {
        let vc = OnboardingVC(engine: engine, remote: remote)
        await shoot(vc, "onb3e-signin-stuck-bottom", size: onboardSize, scrollToBottom: true) { vc.debugShow(.signIn) }
    }
    do {
        let vc = OnboardingVC(engine: engine, remote: remote)
        await shoot(vc, "onb3d-signin-canceled", size: onboardSize) { vc.debugShowCanceled() }
    }
    do {
        let vc = ClientSetupVC(engine: engine, preselect: remote)
        await shoot(vc, "wiz1-checklist", size: NSSize(width: 720, height: 1100)) { vc.debugShow(errorsOpen: false) }
    }
    do {
        let vc = ClientSetupVC(engine: engine, preselect: remote)
        await shoot(vc, "wiz1c-downloads-denied", size: NSSize(width: 720, height: 1100)) { vc.debugShowDownloadsDenied() }
    }
    do {
        let vc = ClientSetupVC(engine: engine, preselect: remote)
        await shoot(vc, "wiz1b-checklist-bottom", size: NSSize(width: 720, height: 1100), scrollToBottom: true) { vc.debugShow(errorsOpen: false) }
    }
    do {
        let vc = ClientSetupVC(engine: engine, preselect: remote)
        await shoot(vc, "wiz2-errors-running", size: NSSize(width: 720, height: 1500), scrollToBottom: true) { vc.debugShow(errorsOpen: true, running: true) }
    }
    do {
        let vc = ClientSetupVC(engine: engine, preselect: remote)
        await shoot(vc, "wiz3-failed", size: NSSize(width: 720, height: 1000), scrollToBottom: true) { vc.debugShow(errorsOpen: false, failure: QueueEngine.make(.invalidClient, ownKey: true)) }
    }
    let ownRemote = engine.remotes.first(where: { $0.isDrive && $0.usesOwnClient })?.name ?? remote
    do {
        let vc = ReauthorizeVC(engine: engine, remote: remote)
        await shoot(vc, "re1-shared", size: NSSize(width: 600, height: 540))
    }
    do {
        let vc = ReauthorizeVC(engine: engine, remote: ownRemote)
        await shoot(vc, "re2-own-running", size: NSSize(width: 600, height: 540)) { vc.debugShowRunning() }
    }
    do {
        let vc = ReauthorizeVC(engine: engine, remote: ownRemote)
        await shoot(vc, "re3-own-failed", size: NSSize(width: 600, height: 540)) { vc.debugShowResult(ok: false, diagnosis: QueueEngine.make(.invalidGrant, ownKey: true)) }
    }
    do {
        let vc = AddRemoteVC(engine: engine)
        await shoot(vc, "add1-cloud", size: NSSize(width: 600, height: 500))
    }
    do {
        let vc = AddRemoteVC(engine: engine)
        await shoot(vc, "add2-cloud-bad-name", size: NSSize(width: 600, height: 500)) { vc.debugSubmitName("my:drive") }
    }
    // Another Google account (shown when one is already connected): choose (same key / quick / own) and Connected
    if engine.remotes.contains(where: { $0.isDrive }) {
        let next = AddRemoteVC.uniqueDriveName(existing: engine.remotes.map(\.name))
        do {
            let vc = OnboardingVC(engine: engine, remote: next, start: .choose)
            await shoot(vc, "acct1-add-choose", size: onboardSize) { vc.debugShow(.choose) }
        }
        do {
            let vc = OnboardingVC(engine: engine, remote: next, start: .choose)
            await shoot(vc, "acct2-add-choose-bottom", size: onboardSize, scrollToBottom: true) { vc.debugShow(.choose) }
        }
        do {
            let vc = OnboardingVC(engine: engine, remote: next, start: .choose)
            await shoot(vc, "acct3-add-connected", size: onboardSize) { vc.debugShow(.connected) }
        }
    }
}

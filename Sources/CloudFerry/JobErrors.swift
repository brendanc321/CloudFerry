import Foundation

// MARK: - Plain-language error classes (v1.4)
//
// Every failure is sorted into a class with a headline, a one-line explanation and one fix action, so a
// non-developer never has to read raw rclone output. The raw text stays on the job (`error`) behind a
// "Details" disclosure and "Copy details".

/// Result of the latest `rclone check` on a task. Unknown values (from a newer build) decode as `.error`.
enum VerifyState: String, Codable {
    case passed      // every file matched
    case failed      // differences / missing files found
    case needsCard   // the card isn't mounted, so the check couldn't run (waits for the card; never a mismatch)
    case error       // the check couldn't run (network, cloud unreachable…)
    case canceled    // the user canceled the check

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = VerifyState(rawValue: raw) ?? .error
    }
}

/// Plain-language class of a task's last error. Unknown values decode as `.other`.
enum JobErrorKind: String, Codable {
    case permission      // macOS blocked access to the card / folder
    case cardRead        // input/output errors reading the card: failing card or reader
    case offline         // no internet: waits for the connection, then resumes by itself
    case driveSetup      // Drive API turned off / missing Drive scope on the user's own client
    case sharedReadOnly  // destination is a shared folder the user can only view
    case destMissing     // destination folder was deleted / moved in the cloud
    case storageFull     // cloud (or destination disk) is full
    case auth            // token expired / client retired
    case dailyCap        // Google's ~750 GB/day upload cap
    case sourceMissing   // source folder/file gone (card unplugged, cloud folder deleted…)
    case nameClash       // --immutable refused to replace a different same-named cloud file (card ingest): retrying can't help
    case other           // anything else (retried automatically)

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = JobErrorKind(rawValue: raw) ?? .other
    }
}

/// The one fix button shown next to a problem.
enum JobFixAction {
    case openPrivacySettings, retry, fixConnection, changeDestination, openDriveTrash, resumeQueue, retryFailedFiles
}

/// What the job row shows for a problem: headline, one-line explanation, colour and one action.
struct JobProblemInfo {
    let headline: String
    let detail: String
    let severe: Bool              // red (needs the user) vs amber (will sort itself out / informational)
    let action: JobFixAction?
    let actionTitle: String
}

extension QueueEngine {
    /// Classify an rclone error message. Pure, so the self-test can check it directly.
    nonisolated static func classifyJobError(_ e: String, direction: TransferDirection, destIsLocal: Bool,
                                             networkUp: Bool, sourceIsLocal: Bool = true) -> JobErrorKind {
        let s = e.lowercased()
        func has(_ list: [String]) -> Bool { list.contains { s.contains($0) } }
        // --immutable refused to replace a different same-named file in the cloud (another card's clip): fail once
        if s.contains("immutable file modified") { return .nameClash }
        if has(["storagequotaexceeded", "storage quota", "quota has been exceeded", "no space left on device"])
            || (s.contains("space") && s.contains("full")) { return .storageFull }
        // Daily upload cap: rclone with --drive-stop-on-upload-limit says "User rate limit exceeded." (capital U, period);
        // also this task's --max-transfer. A plain "Rate Limit Exceeded" is only throttling and must NOT stop for 24 h.
        if e.contains("User rate limit exceeded.") || has(["max transfer limit reached", "upload limit", "dailylimitexceeded"])
            || (s.contains("quotaexceeded") && !s.contains("ratelimit")) { return .dailyCap }
        // Network first: an offline token refresh fails with "couldn't fetch token … no such host", which is not an auth problem.
        let netPatterns = ["no such host", "network is unreachable", "network is down", "internet connection appears to be offline",
                           "no route to host", "can't assign requested address", "dial tcp", "i/o timeout", "tls handshake timeout"]
        if has(netPatterns) { return networkUp ? .other : .offline }
        // Problems with the card / folder on this Mac don't depend on the network: a card read error during a Wi-Fi drop
        // must still say "Do NOT format", and a blocked card must still offer the Privacy settings.
        if has(["input/output error"]) { return .cardRead }
        if has(["operation not permitted", "permission denied"]) { return .permission }
        if has(["no such file or directory", "device not configured"]) { return .sourceMissing }
        // Anything else that involves the cloud while the Mac is offline: wait for the connection
        if !networkUp && !(sourceIsLocal && destIsLocal) { return .offline }
        if has(["accessnotconfigured", "has not been used in project", "api has not been used", "it is disabled",
                "insufficient authentication scopes", "access_token_scope_insufficient", "insufficientpermissions"]) { return .driveSetup }
        if has(["invalid_grant", "invalid_client", "unauthorized_client", "deleted_client", "couldn't fetch token",
                "token expired", "access_denied", "couldn't find root directory id"]) { return .auth }
        // Anything else the onboarding diagnosis knows as a sign-in / key problem (deleted client, org policy, …)
        if let d = QueueEngine.diagnoseGoogleError(e), d.isAuth {
            return d.code == .apiDisabled || d.code == .insufficientScope ? .driveSetup : .auth
        }
        if has(["insufficientfilepermissions", "does not have sufficient permissions", "teamdrivemembershiprequired",
                "cannotaddparent", "the user does not have write access"]) { return .sharedReadOnly }
        if has(["error 404", "file not found:", "notfound"]) {
            return direction == .download ? .sourceMissing : .destMissing
        }
        if has(["directory not found", "object not found", "is a file not a directory"]) { return .sourceMissing }
        return .other
    }
}

extension TransferJob {
    /// A card / SSD job (bound to a volume), as opposed to a folder on the Mac or a cloud path.
    var isCardJob: Bool { sourceIsLocal && (volumeUUID != nil || volumeName != nil) }

    /// The latest check that reached a verdict passed, and no newer check is waiting for the card.
    /// A check that couldn't run (`.error`) or was canceled leaves the previous verdict standing.
    /// Records from before v1.4 have no `verifyState`: their note says how the last check went ("✓ …" / "✗ …").
    var latestCheckPassed: Bool {
        guard verified else { return false }
        switch verifyState {
        case nil: return verifyNote.map { $0.hasPrefix("✓") } ?? true
        case .passed?, .error?, .canceled?: return true
        case .failed?, .needsCard?: return false
        }
    }

    /// v1.3.2 and older never cleared `verified` when a later check failed, so a record can say verified=true with a
    /// "✗ …" note. Make the failure explicit (verified=false, state .failed) when such a record is loaded.
    /// Returns true when the record was changed.
    @discardableResult
    mutating func migrateLegacyVerify() -> Bool {
        guard verifyState == nil, let note = verifyNote, note.hasPrefix("✗") else { return false }
        verified = false
        verifyState = .failed
        // Only v1.3 notes get here, and v1.3 wrote them in Chinese or English only
        if verifyMode == nil { verifyMode = (note.contains("full hash") || note.contains("完整哈希")) ? "full" : "quick" }
        return true
    }

    /// The whole card was backed up (not a hand-picked selection of files, a single file or a sub-folder).
    var coversWholeCard: Bool {
        // wholeCard == false: the import sheet's "Choose…" (a partial card) — never whole, whatever the file list says
        guard isCardJob, includeFiles == nil, isSingleFile != true, wholeCard != false else { return false }
        // The user's own exclude rules leave files on the card that were never uploaded (system junk is fine to lose)
        guard settings.customExcludes.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return false }
        return QueueEngine.cardRelPath(of: self).isEmpty
    }

    /// Only a whole-card upload whose latest check passed may say "safe to format".
    var safeToFormat: Bool {
        direction == .upload && status == .completed && latestCheckPassed && coversWholeCard && errorKind != .cardRead
    }

    /// "‘Untitled’ (64 GB)" style description of the card this job belongs to.
    var cardDescription: String {
        let name = volumeName ?? sourceLabel
        var s = L("「\(name)」", "‘\(name)’")
        if let t = volumeTotal, t > 0 { let cap = Self.cardCapacityText(t); s += L("（\(cap)）", " (\(cap))") }
        return s
    }

    /// Capacity as printed on the card: decimal units, snapped to the marketed size (a 64 GB card reports about
    /// 63.9 GB → "64 GB", not "59.6 GB"; a 500 GB SSD reports 500.1 GB → "500 GB").
    static func cardCapacityText(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1e9
        let marketed: [Double] = [1, 2, 4, 8, 16, 32, 64, 120, 128, 240, 250, 256, 480, 500, 512, 960, 1000, 2000, 4000, 8000, 16000]
        // Within 1% of a marketed size (either side) wins; otherwise round up to the next size within 10% below it.
        let near = marketed.first(where: { abs(gb - $0) <= $0 * 0.01 })
        if let m = near ?? marketed.first(where: { gb <= $0 && gb >= $0 * 0.9 }) {
            if m < 1000 { return "\(Int(m)) GB" }
            let tb = m / 1000
            return tb == tb.rounded() ? "\(Int(tb)) TB" : String(format: "%.1f TB", tb)
        }
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: bytes)
    }

    /// Plain-language problem for the row (nil when there's nothing to explain).
    var problemInfo: JobProblemInfo? {
        let kind = errorKind ?? .other
        switch status {
        case .failed:
            if let names = failedFiles, !names.isEmpty, kind == .other || kind == .cardRead {
                let shown = names.prefix(2).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
                let more = names.count > 2 ? "…" : ""
                if kind == .cardRead {
                    return JobProblemInfo(headline: L("\(names.count) 个文件读不出来：", "\(names.count) file(s) couldn't be read: ") + shown + more,
                                          detail: L("先不要格式化这张卡。换个读卡器或接口后，只重试这些文件。",
                                                    "Do NOT format this card. Try another reader or port, then retry just these files."),
                                          severe: true, action: .retryFailedFiles, actionTitle: L("只重试这些", "Retry these"))
                }
                return JobProblemInfo(headline: L("\(names.count) 个文件没传成功：", "\(names.count) file(s) failed: ") + shown + more,
                                      detail: L("其余文件都已传好。可以只重试这几个。", "Everything else made it. You can retry just these."),
                                      severe: true, action: .retryFailedFiles, actionTitle: L("只重试这些", "Retry these"))
            }
            return Self.info(for: kind, job: self)
        case .waitingRetry where kind == .offline:
            return Self.info(for: .offline, job: self)
        case .queued where kind == .storageFull:
            return Self.info(for: .storageFull, job: self)
        default:
            return nil
        }
    }

    static func info(for kind: JobErrorKind, job: TransferJob) -> JobProblemInfo {
        switch kind {
        case .permission:
            return JobProblemInfo(headline: L("macOS 阻止了读取", "macOS blocked access to ") + (job.isCardJob ? L("这张卡", "this card") : L("这个文件夹", "this folder")),
                                  detail: L("到「系统设置 → 隐私与安全性 → 文件与文件夹」里允许 CloudFerry 访问「可移除的宗卷」，然后点「重试」。",
                                            "Allow CloudFerry under System Settings → Privacy & Security → Files & Folders (Removable Volumes), then click Retry."),
                                  severe: true, action: .openPrivacySettings, actionTitle: L("打开隐私设置", "Open Privacy Settings"))
        case .cardRead:
            return JobProblemInfo(headline: L("储存卡读取出错", "The card couldn't be read"),
                                  detail: L("先不要格式化这张卡。读取出错多半是卡或读卡器有问题，换个读卡器或接口后再重试。",
                                            "Do NOT format this card. Read errors usually mean a failing card or reader — try another reader or port, then retry."),
                                  severe: true, action: .retry, actionTitle: L("重试", "Retry"))
        case .offline:
            return JobProblemInfo(headline: L("等待网络恢复", "Waiting for internet"),
                                  detail: L("网络恢复后会自动继续，已传完的文件不会重传。", "Resumes by itself when the connection is back. Finished files won't be re-sent."),
                                  severe: false, action: .retry, actionTitle: L("立即重试", "Retry now"))
        case .driveSetup:
            let s = (job.error ?? "").lowercased()
            let apiOff = s.contains("accessnotconfigured") || s.contains("has not been used") || s.contains("it is disabled")
            return JobProblemInfo(headline: L("这个网盘连接还没设置好", "Google Drive isn't set up for this connection"),
                                  detail: apiOff
                                    ? L("你自己的 Google 通道没有打开 Google Drive API。在 Google Cloud 里打开它（约 1 分钟生效），或者重新连接。",
                                        "The Google Drive API is turned off for your own Google client. Turn it on in Google Cloud (takes about a minute), or reconnect.")
                                    : L("授权时没有勾选 Google Drive 权限。重新连接，并在授权页勾上 Google Drive。",
                                        "CloudFerry wasn't given access to Drive. Reconnect and tick the Google Drive box on the consent screen."),
                                  severe: true, action: .fixConnection, actionTitle: L("修复连接", "Fix connection"))
        case .sharedReadOnly:
            return JobProblemInfo(headline: L("这个共享文件夹你只能查看，不能往里加文件", "You can view this shared folder, but not add to it"),
                                  detail: L("请文件夹主人给你「编辑者」权限，或者换一个目的地。", "Ask the owner for Editor access, or choose another destination."),
                                  severe: true, action: .changeDestination, actionTitle: L("换个目的地…", "Change destination…"))
        case .destMissing:
            return JobProblemInfo(headline: L("目的地文件夹已经不存在", "The destination folder no longer exists"),
                                  detail: L("它可能在网盘里被删除或移走了。换一个目的地再传。", "It may have been deleted or moved in the cloud. Choose another destination."),
                                  severe: true, action: .changeDestination, actionTitle: L("换个目的地…", "Change destination…"))
        case .storageFull:
            if job.destIsLocal {
                return JobProblemInfo(headline: L("目标磁盘空间不足", "Not enough space on the destination disk"),
                                      detail: L("腾出一些空间后点「重试」，已传完的文件不会重传。", "Free up some space, then click Retry. Finished files won't be re-sent."),
                                      severe: true, action: .retry, actionTitle: L("重试", "Retry"))
            }
            return JobProblemInfo(headline: L("网盘空间已满，队列已暂停", "Google Drive is full — queue paused"),
                                  detail: L("腾出空间后（清空网盘回收站常常就够了），在上方横幅点「继续」。", "Free up space (emptying Drive's Trash often does it), then click Resume in the banner above."),
                                  severe: true, action: .openDriveTrash, actionTitle: L("打开网盘回收站", "Open Drive Trash"))
        case .auth:
            let d = QueueEngine.diagnoseGoogleError(job.error ?? "")
            return JobProblemInfo(headline: d?.title ?? L("网盘授权失效", "Cloud sign-in expired"),
                                  detail: d?.detail ?? L("令牌过期，或 rclone 公用通道被 Google 停用。重新连接后点「重试」。",
                                            "The sign-in token expired, or rclone's shared client was retired. Reconnect, then click Retry."),
                                  severe: true, action: .fixConnection, actionTitle: L("修复连接", "Fix connection"))
        case .dailyCap:
            return JobProblemInfo(headline: L("已达 Google 每日上传上限", "Hit Google's daily upload limit"),
                                  detail: L("约 24 小时后自动续传。", "Resumes automatically in about 24 hours."),
                                  severe: false, action: nil, actionTitle: "")
        case .sourceMissing:
            return JobProblemInfo(headline: L("找不到来源", "Source not found"),
                                  detail: job.sourceIsLocal
                                    ? L("硬盘或文件夹可能已拔出、改名或移走。接回后点「重试」。", "The drive or folder may have been unplugged, renamed or moved. Reconnect it, then click Retry.")
                                    : L("网盘里的文件夹或文件可能已被删除或移走。", "The cloud folder or file may have been deleted or moved."),
                                  severe: true, action: .retry, actionTitle: L("重试", "Retry"))
        case .nameClash:
            return JobProblemInfo(headline: L("网盘里已经有同名但内容不同的文件", "A different file with the same name is already in the cloud"),
                                  detail: L("多半来自另一张卡。开着「不替换网盘里已有的文件」时不会覆盖它。可以在「备份储存卡」窗口里把这张卡放进单独的机位文件夹（如 Card 2），或关掉这个设置：旧文件会先挪到「\(QueueEngine.replacedFolder)」，不会丢。",
                                            "Probably from another card. “Never replace cloud files” is on, so it wasn't overwritten. Back this card up to its own camera folder (e.g. Card 2) in the card sheet, or turn that setting off: the old file is then moved to “\(QueueEngine.replacedFolder)”, never lost."),
                                  severe: true, action: .changeDestination, actionTitle: L("换个目的地…", "Change destination…"))
        case .other:
            let n = job.failedFiles?.count ?? 0
            return JobProblemInfo(headline: L("传输失败", "Transfer failed"),
                                  detail: n > 0 ? L("\(n) 个文件出错，详情见下方。", "\(n) file(s) had errors — see details.")
                                                : L("自动重试也没成功。可以再试一次，详情见下方。", "Automatic retries didn't help. Try again, or see the details."),
                                  severe: true, action: .retry, actionTitle: L("重试", "Retry"))
        }
    }
}

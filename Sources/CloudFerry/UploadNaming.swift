import Foundation

// Settings → "Where uploads go & naming": where dropped files land in the cloud, and what happens when a different
// file with the same name is already there. Camera cards have their own folder template (Card backups) and always
// keep a replaced file in the safety folder.

/// Drops into a folder the person picked: Browse drop / Upload here, New Transfer
enum ChosenFolderLayout: String, CaseIterable {
    case direct      // Finals/clip.mp4
    case daily       // Finals/2026.12.06/clip.mp4
}

/// Quick backups into the default backup folder: Transfers page, Dock icon, Finder's Services menu
enum QuickBackupLayout: String, CaseIterable {
    case direct      // Backup/clip.mp4
    case daily       // Backup/2026.12.06/clip.mp4
    case driveDate   // from an external drive: Backup/SSD_2026.12.06/[the drive's folders/]clip.mp4; from this Mac: Backup/clip.mp4
}

/// A different file with the same name is already in the cloud folder. Identical files are skipped in every mode.
enum ConflictMode: String, CaseIterable {
    case moveAside   // the old one goes to _CloudFerry-replaced/<time>/<path>/ (rclone --backup-dir)
    case renameOld   // the old one stays next to the new one: "clip (old 2026-12-06 1430).mp4" (--suffix --suffix-keep-extension)
    case overwrite   // replaced (rclone's default)
    case skip        // not uploaded; the cloud copy stays (--ignore-existing)
}

@MainActor
enum UploadNaming {
    static var chosenLayout: ChosenFolderLayout {
        get { Prefs.string(forKey: "cf.upload.chosenLayout").flatMap(ChosenFolderLayout.init(rawValue:)) ?? .direct }
        set { Prefs.set(newValue.rawValue, forKey: "cf.upload.chosenLayout"); changed() }
    }
    /// Up to 1.6.0 this was one switch, "Files from other external drives go into DriveName_date folders"
    /// (cf.datedCardFolders, on by default): off means straight into the backup folder.
    static var quickLayout: QuickBackupLayout {
        get {
            if let v = Prefs.string(forKey: "cf.upload.quickLayout").flatMap(QuickBackupLayout.init(rawValue:)) { return v }
            return (Prefs.object(forKey: "cf.datedCardFolders") as? Bool) == false ? .direct : .driveDate
        }
        set { Prefs.set(newValue.rawValue, forKey: "cf.upload.quickLayout"); changed() }
    }
    /// DriveName_date only: keep the folders the item sits in on the drive
    static var keepDrivePath: Bool {
        get { (Prefs.object(forKey: "cf.upload.keepDrivePath") as? Bool) ?? true }
        set { Prefs.set(newValue, forKey: "cf.upload.keepDrivePath"); changed() }
    }
    static var conflict: ConflictMode {
        get { Prefs.string(forKey: "cf.upload.conflict").flatMap(ConflictMode.init(rawValue:)) ?? .moveAside }
        set { Prefs.set(newValue.rawValue, forKey: "cf.upload.conflict"); changed() }
    }
    private static func changed() { NotificationCenter.default.post(name: .cfNamingChanged, object: nil) }

    /// Date folders are written like the card folders (Card backups → Date format)
    static func dateFolder(_ d: Date = Date()) -> String { IngestPrefs.dateStyle.string(d) }

    /// Added to a replaced file kept next to the new one: "clip (old 2026-12-06 1430).mp4"
    static func oldSuffix(_ d: Date = Date()) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HHmm"; f.locale = Locale(identifier: "en_US_POSIX")
        return " (old \(f.string(from: d)))"
    }
}

extension QueueEngine {
    /// What happens to a different same-named file in the cloud for this task (nil: not an upload into the cloud).
    /// Card backups always keep the old file in the safety folder, so nothing from a card is ever lost.
    func conflictMode(for job: TransferJob) -> ConflictMode? {
        guard job.direction == .upload, !job.destIsLocal else { return nil }
        return job.cardFolder != nil || job.wholeCard != nil ? .moveAside : UploadNaming.conflict
    }

    /// rclone options for the task's same-name rule. Geek switches in the preset (--immutable, --ignore-existing)
    /// are already in `config` and still apply on top.
    func applyConflictRule(_ config: inout [String: Any], for job: TransferJob, now: Date = Date()) {
        switch conflictMode(for: job) {
        case .moveAside?:
            if let bd = backupDir(for: job) { config["BackupDir"] = bd }   // none in Shared with me / opened links: replaced
        case .renameOld?:
            config["Suffix"] = UploadNaming.oldSuffix(now)
            config["SuffixKeepExtension"] = true
        case .skip?:
            config["IgnoreExisting"] = true
        case .overwrite?, nil:
            break
        }
    }
}

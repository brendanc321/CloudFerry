import Foundation

// MARK: - Bandwidth limit (v1.4)
//
// rclone reads --bwlimit / --tpslimit once, when the process starts; a per-job `_config` BwLimit sent with
// sync/copy is ignored (measured: a local copy at BwLimit=1M ran unthrottled). So:
//   • the speed limit is applied to the running engine with `core/bwlimit` (live, global),
//   • the Settings timetable ("08:00,20M 23:00,off") is evaluated here in Swift, because core/bwlimit takes one rate,
//   • the quick "Speed" menu (Full / 50 / 20 / 5 MB/s) caps it further, and "Pause 1 h / until 23:00" pauses the queue,
//   • --tpslimit / --tpslimit-burst go on the rcd command line (they apply when CloudFerry starts; the default 10/20
//     isn't passed, see daemonExtraArgs).

/// A parsed rclone bandwidth value: a single rate ("20M", "off", "10M:2M") or a timetable.
struct BandwidthSchedule: Equatable {
    struct Slot: Equatable {
        let minuteOfWeek: Int   // 0 = Monday 00:00
        let rate: String
    }
    let slots: [Slot]           // empty = a single rate
    let single: String

    /// nil = not valid. "" = no limit.
    static func parse(_ text: String) -> BandwidthSchedule? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return BandwidthSchedule(slots: [], single: "off") }
        let parts = t.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        if parts.count == 1, !parts[0].contains(",") {
            return isValidRate(parts[0]) ? BandwidthSchedule(slots: [], single: parts[0]) : nil
        }
        var slots: [Slot] = []
        for p in parts {
            let kv = p.split(separator: ",", maxSplits: 1).map(String.init)
            guard kv.count == 2, isValidRate(kv[1]) else { return nil }
            var when = kv[0]
            var days: [Int] = Array(0..<7)
            if let dash = when.firstIndex(of: "-") {
                let day = String(when[..<dash]).lowercased()
                guard let d = dayIndex(day) else { return nil }
                days = [d]
                when = String(when[when.index(after: dash)...])
            }
            let hm = when.split(separator: ":").map(String.init)
            guard hm.count == 2, let h = Int(hm[0]), let m = Int(hm[1]), (0...23).contains(h), (0...59).contains(m) else { return nil }
            for d in days { slots.append(Slot(minuteOfWeek: d * 1440 + h * 60 + m, rate: kv[1])) }
        }
        guard !slots.isEmpty else { return nil }
        return BandwidthSchedule(slots: slots.sorted { $0.minuteOfWeek < $1.minuteOfWeek }, single: "")
    }

    private static func dayIndex(_ s: String) -> Int? {
        ["mon", "tue", "wed", "thu", "fri", "sat", "sun"].firstIndex { s.hasPrefix($0) }
    }

    /// "20M", "512k", "1.5G", "off", "10M:2M" (upload:download). Default unit is KiB, like rclone.
    static func isValidRate(_ r: String) -> Bool {
        let halves = r.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard (1...2).contains(halves.count) else { return false }
        return halves.allSatisfy { $0.lowercased() == "off" || bytesPerSecond($0) != nil }
    }

    /// Bytes per second of one rate ("off" → nil). Uses rclone's binary multipliers (M = MiB).
    static func bytesPerSecond(_ r: String) -> Double? {
        var s = r.trimmingCharacters(in: .whitespaces)
        if s.lowercased() == "off" || s.isEmpty { return nil }
        if s.lowercased().hasSuffix("i") { s.removeLast() }
        var mult: Double = 1024
        if let last = s.last, last.isLetter {
            switch last.uppercased() {
            case "B": mult = 1
            case "K": mult = 1024
            case "M": mult = 1024 * 1024
            case "G": mult = 1024 * 1024 * 1024
            case "T": mult = 1024 * 1024 * 1024 * 1024
            case "P": mult = 1024 * 1024 * 1024 * 1024 * 1024
            default: return nil
            }
            s.removeLast()
        }
        guard let v = Double(s), v >= 0 else { return nil }
        return v * mult
    }

    /// Rate in force at a moment (rclone semantics: the last entry before now; before the first one, the last of the week/day).
    func rate(at date: Date, calendar: Calendar = .current) -> String {
        guard !slots.isEmpty else { return single }
        let c = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        let day = ((c.weekday ?? 2) + 5) % 7          // Calendar: 1 = Sunday → 6; 2 = Monday → 0
        let now = day * 1440 + (c.hour ?? 0) * 60 + (c.minute ?? 0)
        return (slots.last { $0.minuteOfWeek <= now } ?? slots.last!).rate
    }

    var isTimetable: Bool { !slots.isEmpty }
}

extension QueueEngine {

    /// Options in the Speed menu, in decimal MB/s (the unit the app shows speeds in).
    nonisolated static let speedMenuLimits: [Double] = [50, 20, 5]

    /// The rate rclone should use right now ("off" = no limit): Settings timetable, capped by the Speed menu.
    func effectiveBandwidth(at date: Date = Date()) -> String {
        if runtime.speedTestRunning { return "off" }       // measure the real line speed
        let scheduled = BandwidthSchedule.parse(settings.bwLimit)?.rate(at: date) ?? "off"
        guard let mb = speedLimitMBps, mb > 0 else { return scheduled }
        let menuBytes = mb * 1_000_000
        if let up = BandwidthSchedule.bytesPerSecond(String(scheduled.split(separator: ":").first ?? "off")), up <= menuBytes {
            return scheduled
        }
        return "\(Int(menuBytes / 1024))K"
    }

    /// Current limit in bytes/s (upload side), nil = unlimited.
    var effectiveLimitBytes: Double? {
        BandwidthSchedule.bytesPerSecond(String(effectiveBandwidth().split(separator: ":").first ?? "off"))
    }

    /// Push the current limit to the engine when it changed (called every tick and right after a change).
    func applyBandwidthIfNeeded(force: Bool = false) {
        guard let client else { return }
        let rate = effectiveBandwidth()
        guard force || rate != runtime.lastAppliedRate else { return }
        if let t = runtime.bandwidthRetryAt, Date() < t, !force { return }
        runtime.lastAppliedRate = rate
        Task { [weak self] in
            do {
                _ = try await client.call("core/bwlimit", ["rate": rate])
                self?.runtime.bandwidthRetryAt = nil
                if rate == "off" { self?.addLog(.info, L("速度不限", "Speed: no limit")) }
                else { self?.addLog(.info, L("速度上限：", "Speed limit: ") + (self?.limitText(rate) ?? rate)) }
            } catch {
                // Try again in a minute (engine restarting, etc.)
                self?.runtime.lastAppliedRate = nil
                self?.runtime.bandwidthRetryAt = Date().addingTimeInterval(60)
            }
        }
    }

    /// "20.0 MB/s" for a rate string; "Full speed" for off.
    func limitText(_ rate: String) -> String {
        guard let b = BandwidthSchedule.bytesPerSecond(String(rate.split(separator: ":").first ?? "off")) else { return L("全速", "Full speed") }
        return Format.speed(b)
    }

    /// Chip text where speeds are shown ("Limited to 20.0 MB/s"), nil when unlimited.
    var speedLimitChipText: String? {
        guard let b = effectiveLimitBytes else { return nil }
        return L("限速 ", "Limited to ") + Format.speed(b)
    }

    /// Quick limit from the Speed menu (nil = full speed / follow the Settings timetable).
    func setSpeedLimit(_ mbps: Double?) {
        speedLimitMBps = mbps
        applyBandwidthIfNeeded(force: true)
        scheduleSave()
    }

    /// Pause the whole queue until a moment ("Pause for 1 hour", "Pause until 23:00"); resumes by itself.
    func pauseAll(until date: Date) {
        pauseAll()
        pausedUntil = date
        addLog(.info, L("队列暂停到 ", "Queue paused until ") + Format.clock(date))
        scheduleSave()
    }

    /// Next occurrence of hh:mm (today if still ahead, else tomorrow).
    nonisolated static func nextOccurrence(hour: Int, minute: Int, after now: Date = Date(), calendar: Calendar = .current) -> Date {
        var c = calendar.dateComponents([.year, .month, .day], from: now)
        c.hour = hour; c.minute = minute; c.second = 0
        let today = calendar.date(from: c) ?? now
        return today > now ? today : (calendar.date(byAdding: .day, value: 1, to: today) ?? today)
    }

    /// rcd start-up flags that rclone only reads once (TPS limit for API calls).
    /// The shipped default (10 requests/s, burst 20) is what rclone's Drive backend already does on its own
    /// (pacer_min_sleep 100 ms per connection), so it isn't passed: a global --tpslimit 10 would additionally make
    /// Browse listings, checks and a running backup share one budget with a smaller burst — a behaviour change for
    /// every existing user that hasn't been measured against real Drive. Any other value is passed (next engine start).
    func daemonExtraArgs() -> [String] {
        let tps = settings.tpsLimit
        var a: [String] = []
        if tps > 0, !(tps == 10 && settings.tpsLimitBurst == 20) {
            a += ["--tpslimit", tps == tps.rounded() ? String(Int(tps)) : String(tps)]
            a += ["--tpslimit-burst", "\(max(settings.tpsLimitBurst, 1))"]
        }
        return a
    }
}

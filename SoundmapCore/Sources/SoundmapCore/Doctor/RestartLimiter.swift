import Foundation

/// Fix round 24 Dec (A3): how often the Mac's sound service may be restarted through Soundmap's helper.
///
/// On 23 Dec an app-side loop asked for a restart every 10 minutes, 14 times, and each restart made the Mac's sound
/// worse. The limit therefore lives in the ROOT HELPER, where no bug in the app can get round it: at least 10 minutes
/// between restarts and at most 3 in any 24 hours. The helper keeps the times in a file only root can write.
public struct RestartLimiter: Codable, Equatable, Sendable {
    public static let minGap: TimeInterval = 10 * 60
    public static let maxPerDay = 3
    public static let day: TimeInterval = 24 * 60 * 60

    /// When the sound service was restarted (newest last; older than a day is dropped).
    public private(set) var restarts: [Date] = []

    public init(restarts: [Date] = []) { self.restarts = restarts.sorted() }

    public enum Verdict: Equatable, Sendable {
        case allowed
        /// `tooSoon`: less than 10 minutes since the last one; otherwise 3 in the last 24 hours
        case refused(until: Date, tooSoon: Bool)
    }

    /// Restarts that still count at `now`. A time in the future (the clock was set back) counts as "just now".
    private func counted(_ now: Date) -> [Date] {
        restarts.map { min($0, now) }.filter { now.timeIntervalSince($0) < Self.day }
    }

    public func verdict(now: Date) -> Verdict {
        let c = counted(now)
        var until: Date?
        var tooSoon = false
        if let last = c.last, now.timeIntervalSince(last) < Self.minGap {
            until = last.addingTimeInterval(Self.minGap); tooSoon = true
        }
        if c.count >= Self.maxPerDay {
            // free again when the oldest of the last three is a day old
            let free = c[c.count - Self.maxPerDay].addingTimeInterval(Self.day)
            if until == nil || free > until! { until = free; tooSoon = false }
        }
        guard let until else { return .allowed }
        return .refused(until: until, tooSoon: tooSoon)
    }

    /// A restart happened at `now`.
    public mutating func record(now: Date) {
        restarts = counted(now) + [now]
    }

    /// Plain words for a refusal ("… You can restart it again at 14:32.").
    public static func reason(until: Date, tooSoon: Bool, now: Date, calendar: Calendar = .current) -> String {
        let f = DateFormatter()
        f.calendar = calendar; f.timeZone = calendar.timeZone
        f.dateFormat = "HH:mm"
        var when = f.string(from: until)
        if !calendar.isDate(until, inSameDayAs: now) { when += " tomorrow" }
        if tooSoon {
            let mins = Int((now.timeIntervalSince(until.addingTimeInterval(-minGap)) / 60).rounded(.down))
            let ago = mins < 1 ? "less than a minute ago" : mins == 1 ? "a minute ago" : "\(mins) minutes ago"
            return "The sound service was restarted \(ago). Soundmap waits 10 minutes between restarts; it is free again at \(when)."
        }
        return "The sound service has been restarted 3 times in the last 24 hours, the most Soundmap allows. It is free again at \(when)."
    }

    /// Fix round 3 (B6): the helper's refusal ends with a 24-hour time ("… free again at 14:32." / "… at 09:26
    /// tomorrow."), written by a process that runs as root and does not know how this person's Mac shows times.
    /// The app puts the same moment in the person's own format.
    public static func inPersonTime(_ reason: String, until: Date?, now: Date) -> String {
        guard let until, let r = reason.range(of: #" at \d{2}:\d{2}( tomorrow)?\.$"#, options: .regularExpression) else { return reason }
        return reason.replacingCharacters(in: r, with: " at \(PlainTime.until(until, now: now)).")
    }

    // MARK: the helper's file

    public static func load(from url: URL) -> RestartLimiter {
        guard let d = try? Data(contentsOf: url), let l = try? JSONDecoder().decode(RestartLimiter.self, from: d) else { return RestartLimiter() }
        return RestartLimiter(restarts: l.restarts)
    }

    /// Writes the file so that only its owner can change it. Run as root (the helper), the folder and the file are
    /// made root's own even if someone else made the folder first. Returns false if it could not.
    public func save(to url: URL) -> Bool {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            let d = try JSONEncoder().encode(self)
            try d.write(to: url, options: .atomic)
            var attrs: [FileAttributeKey: Any] = [.posixPermissions: 0o644]
            if getuid() == 0 {
                attrs[.ownerAccountID] = 0; attrs[.groupOwnerAccountID] = 0
                try fm.setAttributes([.posixPermissions: 0o755, .ownerAccountID: 0, .groupOwnerAccountID: 0], ofItemAtPath: dir.path)
            }
            try fm.setAttributes(attrs, ofItemAtPath: url.path)
            return true
        } catch { return false }
    }
}

/// What the app knows about the limit (asked from the helper; shown next to the Repair button).
public struct RepairAllowance: Equatable, Sendable {
    public var allowed: Bool
    /// when a restart is allowed again (nil = now)
    public var until: Date?
    public var reason: String
    public init(allowed: Bool = true, until: Date? = nil, reason: String = "") { self.allowed = allowed; self.until = until; self.reason = reason }
    public init(_ v: RestartLimiter.Verdict, now: Date) {
        switch v {
        case .allowed: self.init()
        case .refused(let until, let tooSoon): self.init(allowed: false, until: until, reason: RestartLimiter.reason(until: until, tooSoon: tooSoon, now: now))
        }
    }
}

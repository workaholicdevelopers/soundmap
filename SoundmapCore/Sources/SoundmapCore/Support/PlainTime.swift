import Foundation

/// Fix round 3 (25 Dec), B6: times on Soundmap's screens are written the way the person's Mac is set, 24-hour
/// ("14:32") or with am/pm ("2:32 PM"). (Sound Doctor showed "FOUND 05:41" for a quarter to six in the evening: a
/// 12-hour time without am/pm.)
public enum PlainTime {
    /// nil = the Mac's own setting. Tests and screenshots set a fixed one.
    public static var locale: Locale?
    /// nil = the Mac's own time zone.
    public static var timeZone: TimeZone?

    private static func formatter(_ template: String) -> DateFormatter {
        let f = DateFormatter()
        let l = locale ?? Locale.autoupdatingCurrent
        f.locale = l
        if let tz = timeZone { f.timeZone = tz }
        // "j" = the hour the way this Mac shows it (12- or 24-hour, System Settings › General › Date & Time)
        f.setLocalizedDateFormatFromTemplate(template)
        return f
    }

    private static func tidy(_ s: String) -> String {
        // macOS puts a narrow no-break space before AM/PM; a plain space reads the same and survives every font
        s.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    private static var calendar: Calendar {
        var c = Calendar.current
        if let tz = timeZone { c.timeZone = tz }
        return c
    }

    /// "14:32" or "2:32 PM".
    public static func clock(_ d: Date) -> String { tidy(formatter("jmm").string(from: d)) }

    /// A time today is just the time; another day carries its date: "24 Dec, 19:28" / "Dec 24, 7:28 PM".
    public static func stamp(_ d: Date, now: Date = Date()) -> String {
        calendar.isDate(d, inSameDayAs: now) ? clock(d) : dated(d)
    }

    /// Always with its date: "24 Dec, 19:28" / "Dec 24, 7:28 PM".
    /// (The day and the time are joined here, so every macOS version writes the same thing between them.)
    public static func dated(_ d: Date) -> String { tidy(formatter("d MMM").string(from: d)) + ", " + clock(d) }

    /// For "until …": "14:32", "14:32 tomorrow", or the date when it is further away.
    public static func until(_ d: Date, now: Date = Date()) -> String {
        let cal = calendar
        if cal.isDate(d, inSameDayAs: now) { return clock(d) }
        if let t = cal.date(byAdding: .day, value: 1, to: now), cal.isDate(d, inSameDayAs: t) { return clock(d) + " tomorrow" }
        return dated(d)
    }
}

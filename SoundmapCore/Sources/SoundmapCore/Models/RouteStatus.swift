import Foundation

/// Fix round 3 (25 Dec), B6 / E3: what Soundmap is doing with one app's sound, as the screens show it.
///
/// The engine sets a route aside when the app gives it more trouble than its allowance covers (an app that starts
/// many short helper programs, a route that cannot be built): the taps come off, the app plays by itself, and
/// Soundmap leaves it alone until `until`. The controller keeps the status per app in `routeStatus`; the panel row,
/// Sound Doctor and History all use `line(app:now:)`, so the words are the same everywhere.
public enum RouteStatus: Equatable, Sendable {
    case normal
    /// `reason`: one or two plain sentences about why, WITHOUT the last full stop; the line goes on with
    /// ", so it is leaving <app> alone until <time>." Use `SetAsideReason` for the usual ones.
    case setAside(until: Date, reason: String)

    /// Set aside and not over yet.
    public func isSetAside(now: Date = Date()) -> Bool {
        if case .setAside(let until, _) = self { return until > now }
        return false
    }

    public var until: Date? {
        if case .setAside(let until, _) = self { return until }
        return nil
    }

    /// "Terminal starts many short helper programs. Soundmap cannot hold its sound steadily, so it is leaving
    /// Terminal alone until 14:32." nil when the app is not set aside (any more).
    public func line(app: String, now: Date = Date()) -> String? {
        guard case .setAside(let until, let reason) = self, until > now else { return nil }
        var r = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        while r.hasSuffix(".") { r.removeLast() }
        return "\(r), so it is leaving \(app) alone until \(PlainTime.until(until, now: now))."
    }

    /// What the person hears meanwhile (said once, under the line).
    public static func meanwhile(app: String) -> String {
        "\(app) plays by itself until then, at its own volume and on the Mac's own output."
    }

    /// The short form for a narrow place ("left alone until 14:32").
    public func short(now: Date = Date()) -> String? {
        guard case .setAside(let until, _) = self, until > now else { return nil }
        return "left alone until \(PlainTime.until(until, now: now))"
    }
}

/// The usual reasons, in plain words (each ends without a full stop: see `RouteStatus.setAside`).
public enum SetAsideReason {
    /// an app whose helper programs come and go faster than a tap can follow (the Terminal of 23 Dec)
    public static func manyHelpers(_ app: String) -> String {
        "\(app) starts many short helper programs. Soundmap cannot hold its sound steadily"
    }
    /// a route that could not be built after several tries
    public static func cannotTakeOver(_ app: String) -> String {
        "Soundmap could not take over \(app)'s sound after several tries"
    }
    /// a route that had to be set up again and again
    public static func keepsBreaking(_ app: String) -> String {
        "\(app)'s sound had to be set up again and again"
    }
}

/// One app that is set aside right now, with its name (for Sound Doctor's cards and for tests).
public struct SetAsideApp: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var status: RouteStatus
    public init(id: String, name: String, status: RouteStatus) { self.id = id; self.name = name; self.status = status }
}

public extension SoundmapController {
    /// The apps Soundmap is leaving alone right now, by name.
    func setAsideApps(now: Date = Date()) -> [SetAsideApp] {
        routeStatus.filter { $0.value.isSetAside(now: now) }
            .map { SetAsideApp(id: $0.key, name: appName($0.key), status: $0.value) }
            .sorted { $0.name < $1.name }
    }

    /// The line for an app that is set aside (panel row, Sound Doctor, History): the same words everywhere.
    func setAsideLine(_ bundleID: String, now: Date = Date()) -> String? {
        routeStatus[bundleID]?.line(app: appName(bundleID), now: now)
    }
}

import Foundation

/// Repairs that replaced an app's route (fix round 3): each one is counted exactly once, so Sound Doctor's
/// "lost its sound N times in the last hour" sees every real loss.
///
/// A repair is confirmed when the *new* route has sound. The watchdog used to keep that claim on per-route
/// counters, and a new route's fresh counters looked like a new event and wiped it (3 real losses showed as
/// "twice"). Here the claim belongs to the app, and a repair that is never heard back (the app stopped, the new
/// route failed) is still counted after `confirmWithin`.
public struct RepairLedger {
    public static let confirmWithin: TimeInterval = 8
    struct Pending { var problem: String; var since: Date; var built = false }
    private(set) var pending: [String: Pending] = [:]

    public init() {}

    /// A repair starts. If an earlier one for the same app is still open, that one is counted now (returned).
    public mutating func begin(_ b: String, problem: String, at: Date) -> RouteEvent? {
        let earlier = pending[b].map { RouteEvent(bundleID: b, problem: $0.problem, fixed: true, date: at) }
        pending[b] = Pending(problem: problem, since: at)
        return earlier
    }

    /// The app has a new route (built after `begin`).
    public mutating func routeBuilt(_ b: String) { pending[b]?.built = true }

    /// The app's current route reports sound that arrived after it was built: the repair is confirmed.
    public mutating func observe(_ b: String, freshSound: Bool, at: Date) -> RouteEvent? {
        guard let p = pending[b], p.built, freshSound else { return nil }
        pending[b] = nil
        return RouteEvent(bundleID: b, problem: p.problem, fixed: true, date: at)
    }

    /// Repairs not heard back within `confirmWithin`, or whose app has no route any more: counted anyway.
    public mutating func expire(now: Date, live: Set<String>) -> [RouteEvent] {
        var out: [RouteEvent] = []
        for (b, p) in pending where now.timeIntervalSince(p.since) >= Self.confirmWithin || !live.contains(b) {
            out.append(RouteEvent(bundleID: b, problem: p.problem, fixed: true, date: now))
            pending[b] = nil
        }
        return out.sorted { $0.bundleID < $1.bundleID }
    }

    public var openCount: Int { pending.count }
}

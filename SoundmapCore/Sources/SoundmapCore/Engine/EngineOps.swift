import Foundation

/// Fix round 24 Dec (C6): every structural thing the engine asks of the Mac's sound service is counted here.
///
/// On 23 Dec one route was rebuilt (new tap + new aggregate) several times a second for hours, and the sound service
/// crashed inside that churn. The engine no longer rebuilds for process churn at all; this budget is the safety net
/// under everything else. Two rolling windows (part 2 of the round):
///  - short: more than `limit` (90) operations in `window` (60 s) -> calm for `calmFor` (60 s);
///  - long: more than `longLimit` (600) in `longWindow` (60 min) -> calm for `longCalmFor` (10 min). Measured in the
///    VM: every tap made and destroyed leaves 4 mach ports in the sound service for good; a Mac that sits just under
///    the short limit for hours must not be able to pile those up. The long window counts the operations that make
///    or destroy something (taps, aggregates, retaps). Process lists sent to an existing tap (`descriptionSet`) are
///    NOT counted in it: they leave no ports (measured: 79 of them in 10 minutes, ports flat), and an app whose
///    helper processes come and go all day sends about 12 a minute (measured: 123 in 10 minutes), which alone would
///    reach 600 in 49 minutes and stop the engine from following that app's processes for 10 minutes at a time.
/// While calm the engine starts nothing on its own (no wakes, rebuilds, retries or new routes). Teardown for apps that
/// quit and changes the person makes by hand still go through, and a route that would be silent is let go.
/// (The short limit was 30 in part 1: an ordinary unplug with three apps, or ten wakes, reached it.)
public struct EngineOps: Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case tapCreate, tapDestroy, aggregateCreate, aggregateDestroy, retap, descriptionSet
    }

    public static let limit = 90
    public static let window: TimeInterval = 60
    public static let calmFor: TimeInterval = 60
    public static let longLimit = 600
    public static let longWindow: TimeInterval = 3600
    public static let longCalmFor: TimeInterval = 600
    /// One History line about a short calm at most this often (every long calm gets its own).
    public static let noticeEvery: TimeInterval = 3600

    /// What one counted operation did to the engine.
    public enum Tipped: Equatable, Sendable { case nothing, calm, longCalm }

    /// Totals since the engine started, per kind.
    public private(set) var totals: [Kind: Int] = [:]
    /// Times of the operations inside the long window (oldest first), with whether each counts in the long window
    /// (everything but a process list sent in place); the short window is the tail of all of them.
    private var recent: [(at: Date, long: Bool, who: String?)] = []
    private var longCount = 0
    public private(set) var calmUntil: Date?
    public private(set) var longCalmUntil: Date?
    /// How often calm was entered (short and long).
    public private(set) var calmCount = 0
    public private(set) var longCalmCount = 0
    private var lastNotice: Date?

    public init() {}

    /// Counts one operation and says whether this one tipped the engine into a calm it was not in before.
    /// `who`: the app the operation belongs to (round 3: an app that is set aside frees its share, see `forgive`).
    @discardableResult
    public mutating func note(_ kind: Kind, for who: String? = nil, at now: Date = Date()) -> Tipped {
        totals[kind, default: 0] += 1
        trim(now)
        let long = kind != .descriptionSet
        recent.append((now, long, who))
        if long { longCount += 1 }
        var tipped = Tipped.nothing
        if longCount > Self.longLimit, !isLongCalm(now) {
            longCalmUntil = now.addingTimeInterval(Self.longCalmFor)
            longCalmCount += 1
            tipped = .longCalm
        }
        if short(now) > Self.limit {
            let was = isCalm(now)
            // while the count stays over the limit, calm is extended from the latest operation
            calmUntil = now.addingTimeInterval(Self.calmFor)
            if !was { calmCount += 1; if tipped == .nothing { tipped = .calm } }
        }
        return tipped
    }

    /// Counted in the totals only (the teardown of an app that is being set aside).
    public mutating func noteTotalOnly(_ kind: Kind) { totals[kind, default: 0] += 1 }

    /// Round 3 (I2): an app that was set aside frees its share of both windows: what it cost is taken out of the
    /// counts, and a calm that only its operations were holding up ends. Totals keep everything.
    public mutating func forgive(_ who: String, at now: Date = Date()) {
        trim(now)
        guard recent.contains(where: { $0.who == who }) else { return }
        recent.removeAll { $0.who == who }
        longCount = recent.reduce(0) { $0 + ($1.long ? 1 : 0) }
        if short(now) <= Self.limit / 2, let c = calmUntil, c > now { calmUntil = now }
        if longCount <= Self.longLimit / 2, let c = longCalmUntil, c > now { longCalmUntil = now }
    }

    /// Round 3: a clock that was set back (the person changed the date, a time correction) must not stretch a
    /// calm: the calm ends when its own length has passed on either side of the jump.
    public mutating func clockMovedBack(to now: Date) {
        if let c = calmUntil, c.timeIntervalSince(now) > Self.calmFor { calmUntil = now.addingTimeInterval(Self.calmFor) }
        if let c = longCalmUntil, c.timeIntervalSince(now) > Self.longCalmFor { longCalmUntil = now.addingTimeInterval(Self.longCalmFor) }
        recent.removeAll { $0.at > now }
        longCount = recent.reduce(0) { $0 + ($1.long ? 1 : 0) }
    }

    public func isLongCalm(_ now: Date = Date()) -> Bool { longCalmUntil.map { now < $0 } ?? false }
    /// Holding still, for either reason.
    public func isCalm(_ now: Date = Date()) -> Bool { (calmUntil.map { now < $0 } ?? false) || isLongCalm(now) }

    /// Operations in the short window ending at `now`.
    public mutating func inWindow(_ now: Date = Date()) -> Int { trim(now); return short(now) }
    /// Operations that count in the long window (see above) in the 60 minutes ending at `now`.
    public mutating func inLongWindow(_ now: Date = Date()) -> Int { trim(now); return longCount }

    /// True when a History line about a short calm may be written now (at most once an hour); remembers that it was.
    public mutating func takeNotice(_ now: Date = Date()) -> Bool {
        if let l = lastNotice, now.timeIntervalSince(l) < Self.noticeEvery { return false }
        lastNotice = now
        return true
    }

    private func short(_ now: Date) -> Int {
        let cut = now.addingTimeInterval(-Self.window)
        var n = 0
        for e in recent.reversed() { if e.at > cut { n += 1 } else { break } }
        return n
    }

    private mutating func trim(_ now: Date) {
        let cut = now.addingTimeInterval(-Self.longWindow)
        let i = recent.firstIndex(where: { $0.at > cut }) ?? recent.count
        guard i > 0 else { return }
        for e in recent[..<i] where e.long { longCount -= 1 }
        recent.removeFirst(i)
    }

    public func total(_ k: Kind) -> Int { totals[k] ?? 0 }

    /// "tapCreate=3 tapDestroy=1 … window=4 hour=4 calm=no"
    public func line(now: Date = Date()) -> String {
        var copy = self
        let n = copy.inWindow(now), h = copy.inLongWindow(now)
        let parts = Kind.allCases.map { "\($0.rawValue)=\(total($0))" }
        return parts.joined(separator: " ") + " window=\(n) hour=\(h) calm=\(isLongCalm(now) ? "long" : isCalm(now) ? "yes" : "no") calmCount=\(calmCount) longCalmCount=\(longCalmCount)"
    }
}

/// What the engine's counters look like from outside (tests, the test CLI).
public struct EngineCounters: Equatable, Sendable {
    public var tapCreate = 0, tapDestroy = 0, aggregateCreate = 0, aggregateDestroy = 0, retap = 0, descriptionSet = 0
    public var inWindow = 0
    /// operations in the last 60 minutes
    public var inHour = 0
    public var calm = false
    public var longCalm = false
    public var calmCount = 0
    public var longCalmCount = 0
    /// routes let go because their sound kept cutting out (back after 30 s)
    public var letGo = 0
    /// round 3: how often an app was set aside, how many are set aside right now, wishes made by hand that wait
    public var setAside = 0
    public var asideNow = 0
    public var byHandWaiting = 0
    /// taps / routes waiting to be destroyed (their replacement has not run for 0.5 s yet)
    public var waitingToGo = 0
    public init() {}
    init(_ ops: EngineOps, waiting: Int, now: Date = Date()) {
        var o = ops
        tapCreate = o.total(.tapCreate); tapDestroy = o.total(.tapDestroy)
        aggregateCreate = o.total(.aggregateCreate); aggregateDestroy = o.total(.aggregateDestroy)
        retap = o.total(.retap); descriptionSet = o.total(.descriptionSet)
        inWindow = o.inWindow(now); calm = o.isCalm(now); calmCount = o.calmCount; waitingToGo = waiting
        inHour = o.inLongWindow(now); longCalm = o.isLongCalm(now); longCalmCount = o.longCalmCount
    }
    public var dictionary: [String: Any] {
        ["tapCreate": tapCreate, "tapDestroy": tapDestroy, "aggregateCreate": aggregateCreate, "aggregateDestroy": aggregateDestroy,
         "retap": retap, "descriptionSet": descriptionSet, "inWindow": inWindow, "calm": calm, "calmCount": calmCount, "waitingToGo": waitingToGo,
         "inHour": inHour, "longCalm": longCalm, "longCalmCount": longCalmCount, "letGo": letGo,
         "setAside": setAside, "asideNow": asideNow, "byHandWaiting": byHandWaiting]
    }
}

/// Fix round 24 Dec (C5): how long to wait before try number `n` (from 0) of a route that could not be built.
public enum RetryBackoff {
    public static let steps: [TimeInterval] = [0.25, 0.5, 1, 2, 5, 10]
    public static let then: TimeInterval = 30
    public static func delay(afterFailures n: Int) -> TimeInterval { n <= 0 ? steps[0] : (n - 1 < steps.count ? steps[n - 1] : then) }
}

/// Fix round 24 Dec (C1): when a route's process list may be sent to its tap(s) again.
///
/// A process that already plays goes in on the next tick. Other new processes are gathered and sent at most once a
/// second; while processes keep coming the gap doubles (1, 2, 4, 8 s) so a storm of short-lived helpers costs a
/// handful of updates a minute. Processes that only left are taken out lazily: with the next addition, or after 10 s.
public struct ProcessListPacer: Sendable {
    public static let gatherGap: TimeInterval = 1
    public static let maxGap: TimeInterval = 8
    /// (round 3b, E11: a minute, was 10 s)
    public static let removalGap: TimeInterval = 60
    /// round 3b (E11): a process that does not play goes in at most once per 15 s (it is handed to the pacer only
    /// when it has been there for 10 s: see `TapEngine.tapPlan`)
    public static let agedGap: TimeInterval = 15
    /// playing processes may jump the queue this often within `urgentWindow`; after that they wait with the others
    public static let urgentLimit = 2
    public static let urgentWindow: TimeInterval = 10

    private var lastSet = Date.distantPast
    private var gap = ProcessListPacer.gatherGap
    private var urgent: [Date] = []
    /// since when processes have only been leaving (nil: nothing to take out, or something to put in)
    private var removalSince: Date?
    public init() {}

    public enum Decision: Equatable, Sendable { case wait, send }

    /// `added`: wanted processes the tap does not have; `addedPlaying`: one of them plays now; `removed`: processes the
    /// tap has that are no longer wanted.
    public mutating func decide(added: Bool, addedPlaying: Bool, removed: Bool, now: Date) -> Decision {
        guard added || removed else { removalSince = nil; return .wait }
        let since = now.timeIntervalSince(lastSet)
        if added { removalSince = nil } else if removalSince == nil { removalSince = now }
        if added && addedPlaying {
            urgent.removeAll { now.timeIntervalSince($0) >= Self.urgentWindow }
            if urgent.count < Self.urgentLimit { return .send }
        }
        if added { return since >= (addedPlaying ? gap : max(gap, Self.agedGap)) ? .send : .wait }
        // only left: ten seconds after it was noticed, and never more often than every ten seconds
        return since >= Self.removalGap && now.timeIntervalSince(removalSince ?? now) >= Self.removalGap ? .send : .wait
    }

    /// Is a tap that has `have` behind the wanted list `want`, and may the list be sent now? `urgent`: a process that
    /// is not in the tap yet already plays.
    public mutating func due(want: [UInt32], have: [UInt32], playing: [UInt32], now: Date) -> (due: Bool, urgent: Bool) {
        let w = Set(want), h = Set(have)
        guard w != h else { return (false, false) }
        let added = w.subtracting(h)
        let urgent = !added.isDisjoint(with: playing)
        let d = decide(added: !added.isEmpty, addedPlaying: urgent, removed: !h.subtracting(w).isEmpty, now: now)
        return (d == .send, urgent)
    }

    /// The list was sent (`urgent`: because a playing process had to go in at once).
    public mutating func sent(urgent wasUrgent: Bool, now: Date) {
        let since = now.timeIntervalSince(lastSet)
        if wasUrgent { urgent.append(now) }
        // processes keep coming: wait longer before the next gathered update; a quiet half minute starts again at 1 s
        if since < 2 * gap { gap = min(Self.maxGap, gap * 2) } else if since >= 30 { gap = Self.gatherGap }
        lastSet = now
        removalSince = nil
    }

    public var currentGap: TimeInterval { gap }
}

/// Fix round 24 Dec, part 2 (1c): the pace of the watchdog's wakes on ONE route.
///
/// On a Mac that is too busy the watchdog used to wake a deaf tap about twice a second for as long as the trouble
/// lasted (that kept the gaps short), and each wake is three operations on the sound service: ten of them filled the
/// first budget. Now, within one run of wakes, the gap before the next wake grows: 0.6, 1.2, 2.5, 5 s (a sixth would
/// wait 10 s). The run is over once the route has carried sound for 5 s without a break (or nothing has needed a wake
/// for 30 s: an app that is merely quiet gets its sparse wakes minutes apart, and those never add up to a run).
/// When a wake is wanted again after the 5th of a run, that route is let go instead: the app plays on the Mac's own
/// output and is routed again 30 s later with one build. Silence is not the price of the back-off.
/// Dropout re-arms count as wakes here (and stay at most one a second), but a route is never let go for dropouts:
/// its sound is there (a dropout is only seen when the sound has come back).
public struct WakePacer: Sendable {
    public static let gaps: [TimeInterval] = [0.6, 1.2, 2.5, 5, 10]
    public static let maxWakes = 5
    /// after the last wake of a run the route gets this long to show that it holds
    public static let lastWakeGets: TimeInterval = 1
    public static let soundResets: TimeInterval = 5
    public static let quietResets: TimeInterval = 30
    public static let letGoFor: TimeInterval = 30

    public private(set) var wakes = 0
    private var last = Date.distantPast
    /// when this run of wakes began
    public private(set) var began = Date.distantPast
    public init() {}

    public enum Verdict: Equatable, Sendable { case wake, wait, letGo }

    /// A wake is wanted now: may it be made? `quietCounts` false (re-arms after a dropout): only sound that held for
    /// five seconds starts a new run, a quiet half minute does not. Sound with short gaps of its own (a metronome, a
    /// game's blips) looks like dropouts for ever; it gets one run of re-arms, not five every half minute.
    public mutating func ask(now: Date, quietCounts: Bool = true) -> Verdict {
        if quietCounts, wakes > 0, now.timeIntervalSince(last) >= Self.quietResets { wakes = 0 }
        if wakes == 0 { return .wake }
        let since = now.timeIntervalSince(last)
        if wakes >= Self.maxWakes { return since >= Self.lastWakeGets ? .letGo : .wait }
        return since >= Self.gaps[wakes - 1] ? .wake : .wait
    }
    /// The wake was made.
    public mutating func woke(now: Date) { if wakes == 0 { began = now }; wakes += 1; last = now }
    /// The route has carried sound for `soundResets` without a break: the next trouble starts a new run.
    public mutating func soundHeld() { wakes = 0 }
}

// MARK: - round 3 (25 Dec): trouble is charged to the route that causes it

/// Why Soundmap leaves an app alone for a while (I2).
public enum AsideReason: String, Sendable, Equatable {
    /// its helper programs come and go faster than a tap can follow
    case helpers
    /// its route needed mending again and again (wakes, rebuilds)
    case unsteady
    /// its route could not be built, six times in ten minutes
    case cannotBuild
}

/// One app that is set aside: no tap of ours on it, nothing built, sent or woken for it until `until`.
public struct SetAside: Equatable, Sendable {
    public var until: Date
    public var reason: AsideReason
    /// how often in a row (0 = the first time: 5 minutes; each further time doubles, 60 minutes at most)
    public var level: Int
    public init(until: Date, reason: AsideReason, level: Int) { self.until = until; self.reason = reason; self.level = level }
}

/// Each route's own allowance (I2). What is charged to it is what the route itself causes: wakes, mending by the
/// watchdog, being let go and built again, builds that fail, and how fast its list of processes changes. What a
/// device change, a change by hand or the app's start costs is not the route's doing and is counted only in the
/// engine's own windows.
///
/// The numbers (the plan's suggestions but for the list changes, see TESTS.md "Fix round 3"):
///  - 20 operations in a rolling minute, 60 in a rolling hour (a wake is 3, a rebuild 4);
///  - 20 changes of its process list in a rolling minute (a browser opening tabs is a few a minute; the Terminal of
///    23 Dec was 600 a minute);
///  - 6 builds that fail in 10 minutes.
public struct RouteBudget: Sendable {
    public static let opsPerMinute = 20
    public static let opsPerHour = 60
    /// (20, not the plan's suggested 30: under churn the controller looks at the processes once every 2 s, so 30 a
    /// minute is the most the engine can see; with 30 as the limit the Terminal of 23 Dec would sit exactly on it)
    public static let listChangesPerMinute = 20
    public static let failuresInTenMinutes = 6

    private var ops: [Date] = []
    private var lists: [Date] = []
    private var failures: [Date] = []
    public init() {}

    private static func drop(_ a: inout [Date], olderThan s: TimeInterval, _ now: Date) {
        let cut = now.addingTimeInterval(-s)
        if let i = a.firstIndex(where: { $0 > cut }) { if i > 0 { a.removeFirst(i) } } else { a.removeAll() }
        a.removeAll { $0 > now }   // (a clock that was set back)
    }
    private static func count(_ a: [Date], within s: TimeInterval, _ now: Date) -> Int {
        let cut = now.addingTimeInterval(-s)
        var n = 0
        for t in a.reversed() { if t > cut { n += 1 } else { break } }
        return n
    }

    /// One counted operation of the route's own making. true: over its allowance.
    public mutating func noteOp(at now: Date) -> Bool {
        Self.drop(&ops, olderThan: 3600, now)
        ops.append(now)
        return ops.count > Self.opsPerHour || Self.count(ops, within: 60, now) > Self.opsPerMinute
    }
    /// Its list of processes changed. true: faster than its allowance.
    public mutating func noteListChange(at now: Date) -> Bool {
        Self.drop(&lists, olderThan: 60, now)
        lists.append(now)
        return lists.count > Self.listChangesPerMinute
    }
    /// A build of it failed. true: the sixth time in ten minutes.
    public mutating func noteFailure(at now: Date) -> Bool {
        Self.drop(&failures, olderThan: 600, now)
        failures.append(now)
        return failures.count >= Self.failuresInTenMinutes
    }
    public mutating func listChangesInLastMinute(_ now: Date) -> Int { Self.drop(&lists, olderThan: 60, now); return lists.count }
    public mutating func opsInLastMinute(_ now: Date) -> Int { Self.drop(&ops, olderThan: 3600, now); return Self.count(ops, within: 60, now) }
    public mutating func opsInLastHour(_ now: Date) -> Int { Self.drop(&ops, olderThan: 3600, now); return ops.count }
    /// A fresh start after it was set aside (the hour's count stays: it decides how soon it is set aside again).
    public mutating func clearAfterAside() { failures.removeAll() }
}

/// How long an app is set aside: 5 minutes, then 10, 20, 40, 60 (the most); an hour without trouble starts again.
public enum AsideTimes {
    public static let minutes: [Double] = [5, 10, 20, 40, 60]
    public static let forget: TimeInterval = 3600
    public static func seconds(level: Int) -> TimeInterval { minutes[min(max(0, level), minutes.count - 1)] * 60 }
}

/// Changes by hand (the panel, the Studio, the iPhone remote, "Try again", a test hook) are served first, but they are
/// counted (I3): six route builds at once, then one every five seconds (six per rolling half minute); while the
/// engine is in its long calm, one every ten seconds. Whatever cannot be built yet waits; the latest wish per app wins.
public struct HandAllowance: Sendable {
    public static let burst = 6
    public static let refill: TimeInterval = 5
    public static let longCalmGap: TimeInterval = 10
    private var tokens = Double(burst)
    private var stamp: Date?
    private var last = Date.distantPast
    public init() {}

    private mutating func fill(_ now: Date) {
        if let s = stamp {
            let dt = now.timeIntervalSince(s)
            if dt > 0 { tokens = min(Double(Self.burst), tokens + dt / Self.refill) }
        }
        stamp = now
    }
    public mutating func mayBuild(now: Date, longCalm: Bool) -> Bool {
        fill(now)
        if last > now { last = now }   // (a clock that was set back)
        if longCalm, now.timeIntervalSince(last) < Self.longCalmGap { return false }
        return tokens >= 1
    }
    public mutating func built(now: Date) { fill(now); tokens = max(0, tokens - 1); last = now }
}

/// Routes are not all built in the same instant: at most four builds a second that nobody asked for by hand
/// (100 apps starting together were all built in one step).
public struct BuildPacer: Sendable {
    public static let perSecond = 4
    private var recent: [Date] = []
    public init() {}
    public mutating func mayBuild(now: Date) -> Bool {
        recent.removeAll { now.timeIntervalSince($0) >= 1 || $0 > now }
        return recent.count < Self.perSecond
    }
    public mutating func built(now: Date) { recent.append(now) }
}

/// E4 (b): how long a route that is silent with its output running waits before its tap is woken. First after 30 s;
/// every wake that did not bring sound back within a second doubles the wait (60 s, 2 min … 10 min at most); only a
/// wake that really brought sound back starts again at 30 s. An app that is merely quiet between its sounds costs
/// about six wakes an hour at the very most, and is never let go or set aside for it.
public struct QuietWakes: Sendable {
    public static let first: TimeInterval = 30
    public static let most: TimeInterval = 600
    public private(set) var wait: TimeInterval = first
    /// when the last wake of this kind was made
    public private(set) var last: Date?
    public init() {}
    /// A wake may be made when the silence has lasted `wait`, and `wait` has passed since the last one.
    public func due(silentFor: TimeInterval, now: Date) -> Bool {
        guard silentFor >= wait else { return false }
        if let l = last, now.timeIntervalSince(l) < wait, now >= l { return false }
        return true
    }
    public mutating func woke(now: Date) { last = now }
    /// The wake did not bring sound back within a second.
    public mutating func didNotHelp() { wait = min(Self.most, wait * 2) }
    /// The wake brought sound back: the tap had been deaf.
    public mutating func helped() { wait = Self.first }
}

import AudioToolbox
import CoreAudio
import Foundation

/// What the engine should do for one app.
public struct RoutePlan: Equatable, Sendable {
    public var bundleID: String
    public var processObjectIDs: [AudioObjectIDValue]
    /// Fix round 24 Dec: the processes of `processObjectIDs` that play right now (as the last look saw them). A new
    /// process that already plays is put into the tap at once; others are gathered (see `ProcessListPacer`).
    public var playingObjectIDs: [AudioObjectIDValue]
    /// Output device UIDs, first = clock/main device. Never empty.
    public var outputUIDs: [String]
    /// Effective gain: app volume × master × ducking × scene; 0 when muted.
    public var gain: Double
    public var eqGains: [Double]
    public var limiterCeiling: Double
    /// Per output device (same order as outputUIDs)
    public var outputs: [OutputSpec]

    public struct OutputSpec: Equatable, Sendable {
        public var gain: Double, balance: Double, delayMs: Double
        /// v2: stereo / binaural (Space on headphones) / wide (speakers) / surround 5.1
        public var mode: OutputMode
        public var loudness: Bool
        /// v2: device EQ gains (empty = flat)
        public var eqGains: [Double]
        public var wideAmount: Double
        public init(gain: Double = 1, balance: Double = 0, delayMs: Double = 0, mode: OutputMode = .stereo, loudness: Bool = false,
                    eqGains: [Double] = [], wideAmount: Double = 0.5) {
            self.gain = gain; self.balance = balance; self.delayMs = delayMs; self.mode = mode; self.loudness = loudness
            self.eqGains = eqGains; self.wideAmount = wideAmount
        }
    }

    /// v2: Soundmap Space for this route (present when an output is binaural or surround 5.1).
    public struct SpacePlan: Equatable, Sendable {
        /// 0 … 1: strength, 0 while A/B compares with plain stereo
        public var mix: Double
        public var width: Double
        public var layout: BedLayout
        public var room: RoomPreset
        public var earProfile: EarProfileMode
        public var headphoneTracking: Bool
        public init(mix: Double = 0.85, width: Double = 1, layout: BedLayout = .surround714, room: RoomPreset = .off,
                    earProfile: EarProfileMode = .auto, headphoneTracking: Bool = false) {
            self.mix = mix; self.width = width; self.layout = layout; self.room = room; self.earProfile = earProfile; self.headphoneTracking = headphoneTracking
        }
        var renderConfig: SpatialRenderConfig { SpatialRenderConfig(layout: layout, earProfile: earProfile, headphoneTracking: headphoneTracking) }
    }
    public var space: SpacePlan?

    public init(bundleID: String, processObjectIDs: [AudioObjectIDValue], outputUIDs: [String], gain: Double, eqGains: [Double] = [],
                limiterCeiling: Double = 0.98, outputs: [OutputSpec]? = nil, space: SpacePlan? = nil,
                playingObjectIDs: [AudioObjectIDValue] = []) {
        self.bundleID = bundleID; self.processObjectIDs = processObjectIDs; self.outputUIDs = outputUIDs; self.gain = gain
        self.eqGains = eqGains; self.limiterCeiling = limiterCeiling
        self.outputs = outputs ?? outputUIDs.map { _ in OutputSpec() }
        self.space = space
        self.playingObjectIDs = playingObjectIDs
    }

    /// Changes that need the tap/aggregate rebuilt: another output, nothing else. Fix round 24 Dec (C1): a changed set
    /// of processes is NOT one of them. On 23 Dec a route whose helper processes came and went several times a second
    /// was rebuilt each time, and the Mac's sound service crashed in that churn. The process list is now sent to the
    /// existing tap in place (`EngineRoute.sendProcessList`).
    func needsRebuild(from o: RoutePlan) -> Bool {
        outputUIDs != o.outputUIDs
    }

    /// The route would be built differently (C5: a retry back-off starts again when this changes).
    func buildsDifferently(from o: RoutePlan) -> Bool {
        outputUIDs != o.outputUIDs || Set(processObjectIDs) != Set(o.processObjectIDs)
    }

    /// Use one process-list snapshot for both checks. An idle parent may join the tap, but cannot
    /// stand in for the last playing child if that child has exited. An empty answer from HAL is
    /// inconclusive, as before. A repair of an existing route can predate the next playing snapshot.
    func tapObjects(stillIn live: Set<UInt32>) -> [UInt32] {
        guard !live.isEmpty else { return processObjectIDs }
        let there = processObjectIDs.filter(live.contains)
        guard playingObjectIDs.isEmpty || playingObjectIDs.contains(where: there.contains) else { return [] }
        return there
    }
}

public enum EngineState: Equatable, Sendable {
    case off, running, permissionMissing
}

/// The watchdog found a route that stopped giving sound (fixed = false), or a route it set up again that works (fixed = true).
public struct RouteEvent: Equatable, Sendable {
    public var bundleID: String
    /// Plain words: "its speaker went away", "went silent although it was still playing", …
    public var problem: String
    public var fixed: Bool
    public var date: Date
    /// Fixed within half a second (a tap woken after the Mac was briefly too busy): a blip, not a lost sound
    public var quick: Bool
    public init(bundleID: String, problem: String, fixed: Bool, date: Date = Date(), quick: Bool = false) {
        self.bundleID = bundleID; self.problem = problem; self.fixed = fixed; self.date = date; self.quick = quick
    }
}

/// Something the engine wants written down once (History).
public enum EngineNotice: Equatable, Sendable {
    /// The engine asked a lot of the sound service in a short time and now holds still for a while (C6).
    case calm(seconds: Int)
    /// The same over an hour (part 2, 1b): it holds still for longer.
    case longCalm(minutes: Int)
    /// One app's route was let go (the app plays on the Mac's own output for a while): its sound kept cutting out
    /// although it was woken again and again, or its speaker went away, while nothing may be rebuilt.
    case letGo(bundleID: String, speakerGone: Bool)
    /// Round 3 (I2): one app is set aside: no tap of ours on it until `until`. Sent again when the time is made longer.
    case setAside(bundleID: String, until: Date, reason: AsideReason)
    /// Its time is over and its trouble too: Soundmap carries the app again.
    case backFromAside(bundleID: String)
}

public extension AudioEngineProtocol {
    func devicesChanged() {}
    func serviceRestarted() { stopAll() }
    func setAsideApps() -> [String: SetAside] { [:] }
    func recordingOnlyApps() -> Set<String> { [] }
    func idleProcesses(_ byApp: [String: [UInt32]]) {}
}

public protocol AudioEngineProtocol: AnyObject {
    var state: EngineState { get }
    /// bundleID -> last error text (tap or aggregate could not be made)
    var errors: [String: String] { get }
    /// bundleID -> what is wrong with that app's route right now (the watchdog is rebuilding it)
    var problems: [String: String] { get }
    /// `byUser`: the person changed something by hand just now (an output picked, "Try again"): goes through even
    /// while the engine holds still (C6).
    func apply(_ plans: [RoutePlan], byUser: Bool)
    /// Peak levels since the last call (bundleID -> (L, R)), 0…1.
    func takeLevels() -> [String: (Float, Float)]
    /// 20 times a second (permission check, watchdog, retries). `EngineFront` calls it on the engine's own queue.
    func tick()
    func stopAll()
    /// Look at the permission again and set every route up again.
    func retry()
    var onStateChange: ((EngineState) -> Void)? { get set }
    var onRouteEvent: ((RouteEvent) -> Void)? { get set }
    var onNotice: ((EngineNotice) -> Void)? { get set }
    /// Fix round 24 Dec (E1): false while the Mac's sound service is not answering. The engine then asks nothing of it.
    var soundServiceOK: () -> Bool { get set }
    /// v2: listener head rotation (camera head tracking), degrees; applied to every Space route.
    func setHeadPose(yaw: Double, pitch: Double, roll: Double)
    /// v2: what the live Space routes report.
    func spatialInfo() -> SpatialInfo
    /// Fix round v2-1: PIDs with a Soundmap tap (for the guardian that cleans up after a crash).
    func tappedPIDs() -> [Int32]
    /// Fix round 24 Dec (C6): how much the engine has asked of the sound service.
    func counters() -> EngineCounters
    /// Part 2 (1d): the list of devices or the main output changed just now. Output changes that follow within a
    /// second are gathered into one build per app.
    func devicesChanged()
    /// Round 3 (E6): the Mac's sound service is a new process. Everything of ours died with it: forgotten without
    /// asking for its destruction (the old object numbers may now belong to someone else's device), and nothing is
    /// built until `apply` is called again.
    func serviceRestarted()
    /// Round 3 (E3): the apps that are set aside right now.
    func setAsideApps() -> [String: SetAside]
    /// Round 3b: apps whose output only "runs" because they record on a device that also plays (N1): the engine
    /// listens to them and does not route them. They are not "playing" for the panel either.
    func recordingOnlyApps() -> Set<String>
    /// Round 3c: the audio processes of the apps that are there but not playing right now (the controller hands
    /// them over with every look). Used only for routes that are being kept between two sounds.
    func idleProcesses(_ byApp: [String: [UInt32]])
    /// For tests in the VM: each live route and the counters.
    func debugDescription() -> String
}

public extension AudioEngineProtocol {
    func apply(_ plans: [RoutePlan]) { apply(plans, byUser: false) }
}

/// v2: live Soundmap Space state for the UI.
public struct SpatialInfo: Equatable, Sendable {
    /// routes rendering Space right now
    public var binauralRoutes: Int
    /// Apple's spatial mixer says it uses the listener's personalised ear profile (nil = no live renderer to ask)
    public var personalizedHRTF: Bool?
    public init(binauralRoutes: Int = 0, personalizedHRTF: Bool? = nil) { self.binauralRoutes = binauralRoutes; self.personalizedHRTF = personalizedHRTF }
}

/// One app's live route as the engine drives it. `AppRoute` is the real one (process tap + private aggregate);
/// unit tests put a scripted one in its place, so the engine's rules (no rebuild for process churn, late destroy,
/// back-off, the budget, the stall guard) are checked without touching any audio.
protocol EngineRoute: AnyObject {
    var plan: RoutePlan { get }
    var processor: RouteProcessor { get }
    var realOutputUIDs: [String] { get }
    var builtAt: Date { get }
    var overloads: Int { get }
    /// its IO proc exists (false once the output was released or the route destroyed)
    var hasIO: Bool { get }
    /// IO cycles run so far
    var ioCycles: Int { get }
    var unmuteOnDestroy: Bool { get set }
    var describe: String { get }
    func update(_ p: RoutePlan)
    func processesAlive() -> Bool
    func releaseOutput()
    func destroy()
    /// This (old) route stops writing and `new` starts. Nothing is destroyed here: the engine destroys this route once
    /// `new` has run for half a second (C4).
    func handOver(to new: EngineRoute)
    /// Puts a new muted tap into the aggregate. Returns what destroys the old tap(s) later (nil: no new tap was made).
    func retap() -> (() -> Void)?
    func wake()
    /// C1: is the tap's process list behind the plan, and may it be sent now?
    func processListDue(now: Date) -> (due: Bool, urgent: Bool)
    /// Sends the plan's process list to the existing tap(s). false: the sound service refused it.
    func sendProcessList(now: Date, urgent: Bool) -> Bool
    /// true: the route should be rebuilt on another source (the app moved to or from a multichannel device)
    func refreshSourceChannels() -> Bool
    func sourcePIDs() -> [Int32]
    func sourceSample() -> (allStopped: Bool, cpu: UInt64)
    func isSourceRunning() -> Bool
    func tapInfo() -> String
    func debugStopIO()
    /// Round 3 (E6): the sound service is a new process; this route's objects died with it. Forget their numbers
    /// without asking for anything to be destroyed.
    func forget()
    /// Round 3 (I1, found in the VM): true once after a look (`refreshSourceChannels`) saw the app playing through
    /// another device than the one this route's tap listens on.
    func takeSourceMoved() -> Bool
}
extension EngineRoute {
    func forget() {}
    func takeSourceMoved() -> Bool { false }
}

/// The shared listener for apps that only record (N1), as the engine drives it.
protocol EngineListener: AnyObject {
    func heard() -> [String]
    /// The same apps, other processes: in place (C2). false: refused.
    func setProcesses(_ apps: [String: [UInt32]]) -> Bool
    func destroy()
    func forget()
}
extension EngineListener {
    func forget() {}
}

/// Process-tap engine: one private tap + one private aggregate device + one IOProc per app.
///
/// Fix round 24 Dec (D1): every method runs on ONE queue that is never the main queue (`EngineFront` owns it and its
/// timer); nothing here is thread-safe on its own.
public final class TapEngine: AudioEngineProtocol {
    public private(set) var state: EngineState = .off { didSet { if state != oldValue { onStateChange?(state) } } }
    public private(set) var errors: [String: String] = [:]
    public private(set) var problems: [String: String] = [:]
    public var onStateChange: ((EngineState) -> Void)?
    public var onRouteEvent: ((RouteEvent) -> Void)?
    public var onNotice: ((EngineNotice) -> Void)?
    public var soundServiceOK: () -> Bool = { true }
    /// Asked every 2 s while the permission is missing or not known yet, every 30 s once it is there (each look is a
    /// call to the privacy service). Silence is never taken as a missing permission: paused apps are silent too.
    public var permission: () -> CapturePermission = CapturePermissionCheck.current
    static let permissionLookMissing: TimeInterval = 2
    static let permissionLookGranted: TimeInterval = 30
    private var nextPermissionLook = Date.distantPast
    private var lastPermission: CapturePermission?
    /// how often the privacy service was asked (tests)
    private(set) var permissionLooks = 0

    // what tests replace
    var makeRoute: (_ plan: RoutePlan, _ outputNow: Bool, _ note: @escaping (EngineOps.Kind) -> Void) throws -> EngineRoute = {
        try AppRoute(plan: $0, outputNow: $1, note: $2)
    }
    var makeListener: (_ apps: [(bundleID: String, objects: [UInt32])], _ note: @escaping (EngineOps.Kind) -> Void) throws -> EngineListener = {
        try ListenTap(apps: $0, note: $1)
    }
    var recordsOnly: ([UInt32]) -> Bool = ListenTap.recordsOnly
    var isDeviceAlive: (String) -> Bool = { CA.isAlive(uid: $0) }
    var clock: () -> Date = Date.init

    private var routes: [String: EngineRoute] = [:]
    /// Round 4: routes of apps that stopped playing (paused) but still run. Their IO and aggregate are gone, their
    /// muted tap stays, so when the app plays again it is not heard on its own output (at its own level) before
    /// its new route exists. Destroyed when the app's process goes away or Soundmap lets go of every app.
    private var parked: [String: EngineRoute] = [:]
    private var plans: [String: RoutePlan] = [:]
    /// Fix round v2-3 (N1): apps that only record are listened to (unmuted, no route) until they send sound
    private var listener: EngineListener?
    private var listening: [String: [UInt32]] = [:]
    private var listenerPacer = ProcessListPacer()
    /// apps that were listened to and sent sound: routed as usual from then on (while they stay wanted)
    private var heard: Set<String> = []
    private var suspended = false
    private var ticks = 0

    // MARK: fix round 24 Dec

    /// C6: everything asked of the sound service, and the calm that follows too much of it.
    private var ops = EngineOps()
    /// true while an app's taps are taken away because it is set aside: "destroyed once, not counted against others"
    private var uncounted = false
    private func count(_ k: EngineOps.Kind, who: String? = nil) {
        let now = clock()
        if uncounted { ops.noteTotalOnly(k); return }
        switch ops.note(k, for: who, at: now) {
        case .nothing: return
        case .calm:
            Log.error("engine: more than \(EngineOps.limit) changes to taps and devices in \(Int(EngineOps.window)) s; holding still for \(Int(EngineOps.calmFor)) s (\(ops.line(now: now)))")
            if ops.takeNotice(now) { onNotice?(.calm(seconds: Int(EngineOps.calmFor))) }
        case .longCalm:
            Log.error("engine: more than \(EngineOps.longLimit) changes to taps and devices in \(Int(EngineOps.longWindow / 60)) min; holding still for \(Int(EngineOps.longCalmFor / 60)) min (\(ops.line(now: now)))")
            onNotice?(.longCalm(minutes: Int(EngineOps.longCalmFor / 60)))
        }
    }
    private lazy var note: (EngineOps.Kind) -> Void = { [weak self] k in self?.count(k) }
    /// what an app's route counts with: every operation is booked to the app (see `EngineOps.forgive`)
    private func noteFor(_ b: String) -> (EngineOps.Kind) -> Void { { [weak self] k in self?.count(k, who: b) } }

    // MARK: round 3 (25 Dec): off means off (I4)

    /// E1: after `stopAll` (the engine switched off, quit, before a repair, the sound service restarted) NOTHING is
    /// built, by no tick, retry, listener look or device change, until `apply` is called again. (The tester: every
    /// route was built again 50-150 ms after `stopAll`, by the engine's own timer.)
    private(set) var halted = false

    // MARK: round 3: each route has its own allowance; over it, the app is set aside (I2)

    private var allowances: [String: RouteBudget] = [:]
    private var aside: [String: SetAside] = [:]
    /// how often in a row each app was set aside, and when its last time ended (an hour without trouble starts again)
    private var asideHistory: [String: (level: Int, ended: Date)] = [:]
    /// apps that went over their allowance in the middle of a step: set aside at the next safe point
    private var overAllowance: [String: AsideReason] = [:]
    /// each wanted app's process list as last seen (how fast it changes is part of its allowance)
    private(set) var setAsideCount = 0
    public func setAsideApps() -> [String: SetAside] { aside }
    public func recordingOnlyApps() -> Set<String> { Set(listening.keys).union(toListenTo) }

    /// Books `n` operations of the route's own making (a wake is 3, mending 4, being let go 2, a build after that 2).
    private func charge(_ b: String, _ n: Int, now: Date) {
        var a = allowances[b] ?? RouteBudget()
        var over = false
        for _ in 0..<n { if a.noteOp(at: now) { over = true } }
        allowances[b] = a
        if over, overAllowance[b] == nil { overAllowance[b] = .unsteady }
    }

    /// Sets one app aside: its taps and aggregate go (once, not counted against the others), the app plays on its
    /// own, and nothing is built, sent or woken for it until its time is over.
    private func setAside(_ b: String, _ reason: AsideReason, now: Date) {
        guard aside[b] == nil else { return }
        let level: Int
        if let h = asideHistory[b], now.timeIntervalSince(h.ended) < AsideTimes.forget { level = min(h.level + 1, AsideTimes.minutes.count - 1) } else { level = 0 }
        uncounted = true
        destroyDoomed(for: b)
        routes[b]?.destroy(); parked[b]?.destroy()
        uncounted = false
        routes[b] = nil; parked[b] = nil; problems[b] = nil; watch[b] = nil; errors[b] = nil
        retries[b] = nil; gonePlayers[b] = nil; heldUntil[b] = nil; handWishes.remove(b); notDelivering[b] = nil; lingering[b] = nil
        heard.remove(b)
        ops.forgive(b, at: now)
        let until = now.addingTimeInterval(AsideTimes.seconds(level: level))
        aside[b] = SetAside(until: until, reason: reason, level: level)
        asideHistory[b] = (level, until)
        setAsideCount += 1
        Log.error("route \(b): set aside for \(Int(AsideTimes.seconds(level: level) / 60)) min (\(reason.rawValue)); the app plays on its own, Soundmap leaves it alone")
        onNotice?(.setAside(bundleID: b, until: until, reason: reason))
    }

    /// Every second: apps over their allowance are set aside; apps whose time is over come back, unless their
    /// helper programs still come and go as fast as before (then the time is made longer and nothing is built).
    private func settleAside(now: Date) {
        if !overAllowance.isEmpty {
            let over = overAllowance; overAllowance = [:]
            for (b, why) in over.sorted(by: { $0.key < $1.key }) { setAside(b, why, now: now) }
        }
        for (b, a) in aside.sorted(by: { $0.key < $1.key }) {
            // (a clock that was set back must not stretch it)
            if a.until.timeIntervalSince(now) > AsideTimes.seconds(level: a.level) + 1 {
                aside[b]?.until = now.addingTimeInterval(AsideTimes.seconds(level: a.level)); continue
            }
            guard now >= a.until else { continue }
            var al = allowances[b] ?? RouteBudget()
            let stillChanging = al.listChangesInLastMinute(now) > RouteBudget.listChangesPerMinute
            allowances[b] = al
            if stillChanging, plans[b] != nil {
                let level = min(a.level + 1, AsideTimes.minutes.count - 1)
                let until = now.addingTimeInterval(AsideTimes.seconds(level: level))
                aside[b] = SetAside(until: until, reason: a.reason, level: level)
                asideHistory[b] = (level, until)
                Log.error("route \(b): still the same after its time; left alone for \(Int(AsideTimes.seconds(level: level) / 60)) min more")
                onNotice?(.setAside(bundleID: b, until: until, reason: a.reason))
            } else {
                aside[b] = nil
                al.clearAfterAside(); allowances[b] = al
                asideHistory[b] = (a.level, now)
                applyPending = true
                Log.error("route \(b): its time aside is over; carrying it again")
                onNotice?(.backFromAside(bundleID: b))
            }
        }
        for b in Array(asideHistory.keys) where aside[b] == nil && now.timeIntervalSince(asideHistory[b]!.ended) > AsideTimes.forget { asideHistory[b] = nil }
    }

    // MARK: round 3: no door round the limits (I3)

    /// E5: changes by hand have their own small allowance and are counted like everything else.
    private var hand = HandAllowance()
    /// apps with a wish made by hand that is not built yet (the latest plan per app is the wish)
    private var handWishes: Set<String> = []
    /// E3: builds nobody asked for by hand: four a second at most
    private var buildPacer = BuildPacer()
    // MARK: round 3b (E11): which processes a route's tap listens to
    //
    // "When in doubt, do nothing." An app's helper programs that come and go WITHOUT playing (a browser's, a
    // Terminal's, an editor's) are none of the tap's business: they cause no list update, count against nothing and
    // cost the sound service nothing. A process goes into a route's tap only when
    //   (a) it plays (its output runs): at once, on the next tick, as before; or
    //   (b) it has been there for `helperAge` (10 s) and still is: gathered, at most one update per route per 15 s.
    // Processes that left are taken out with an update that is sent anyway, or after a minute, all at once.
    // When a route is built its tap gets the processes of that moment, without those younger than 1 s that do not play.
    //
    // What counts against the route's allowance (20 a minute -> set aside, I2) is a process that PLAYS OUTSIDE the tap
    // while nothing inside the tap plays: then Soundmap is not holding the app's sound, it is running after it (the
    // Terminal of 23 Dec, whose every sound was a new process). An app whose own player sits in the tap and plays
    // is being held; whatever its helpers do does not count.
    /// since when each process of each app has been seen
    private var seenSince: [String: [UInt32: Date]] = [:]
    /// the processes the route's tap was last told to hold
    private var given: [String: Set<UInt32>] = [:]
    /// playing processes already counted against the allowance (each once)
    private var countedPlaying: [String: Set<UInt32>] = [:]
    static let helperAge: TimeInterval = 10
    static let helperAgeAtBuild: TimeInterval = 1

    private func noteProcesses(_ b: String, _ p: RoutePlan, at stamp: Date) {
        let objs = Set(p.processObjectIDs)
        var seen = (seenSince[b] ?? [:]).filter { objs.contains($0.key) && $0.value <= stamp }
        for o in objs where seen[o] == nil { seen[o] = stamp }
        seenSince[b] = seen
        let playing = Set(p.playingObjectIDs).intersection(objs)
        let inTap = (given[b] ?? []).intersection(objs)
        let outside = playing.subtracting(inTap)
        var counted = (countedPlaying[b] ?? []).intersection(objs)
        defer { countedPlaying[b] = counted }
        guard !outside.isEmpty, inTap.isDisjoint(with: playing), routes[b] != nil || parked[b] != nil || aside[b] != nil else { return }
        var a = allowances[b] ?? RouteBudget()
        for o in outside where counted.insert(o).inserted {
            if a.noteListChange(at: stamp), aside[b] == nil, overAllowance[b] == nil { overAllowance[b] = .helpers }
        }
        allowances[b] = a
    }

    // MARK: round 3c: a new process of an app whose route is being kept between two sounds
    //
    // Found in the mild form under E11 (a Terminal child that beeps every 20 s): a helper that goes into the tap
    // only once it plays can be heard for a quarter of a second first, when Soundmap's first look at it came before
    // its sound had started. So: a NEW process of an app that HAS a route and is NOT PLAYING at that moment goes
    // into the route's tap at once (the list in place, nothing rebuilt), at most once per 15 s per route. An app
    // that is playing is untouched (its helpers still cost nothing). It is an ordinary list update: the route's
    // pacer and the engine's budget count it like any other; nothing happens while the engine is off or holds
    // still, the sound service does not answer, or the app is set aside or parked (those have no running route).
    private var earlyAddAt: [String: Date] = [:]
    static let earlyAddGap: TimeInterval = 15
    private func mayAddEarly(_ b: String, now: Date) -> Bool {
        guard !halted, !suspended, aside[b] == nil, overAllowance[b] == nil, !ops.isCalm(now), soundServiceOK() else { return false }
        guard let last = earlyAddAt[b] else { return true }
        return now.timeIntervalSince(last) >= Self.earlyAddGap || now < last
    }

    /// The processes of apps that are not playing (from the controller, with every look): for a route that is kept
    /// after its app stopped playing, a process it does not know yet goes into its tap (see above).
    public func idleProcesses(_ byApp: [String: [UInt32]]) {
        guard !lingering.isEmpty else { return }
        let now = clock()
        for b in lingering.keys.sorted() {
            guard let r = routes[b], r.hasIO, let objs = byApp[b], !objs.isEmpty else { continue }
            let had = given[b] ?? Set(r.plan.processObjectIDs)
            guard objs.contains(where: { !had.contains($0) }), mayAddEarly(b, now: now) else { continue }
            earlyAddAt[b] = now
            given[b] = Set(objs)
            var p = r.plan
            p.processObjectIDs = objs; p.playingObjectIDs = []
            r.update(p)   // sent by `syncProcessLists`, at the route's pacer's pace
        }
    }

    /// The plan as the route gets it: the same, with only the processes its tap should hold.
    private func tapPlan(_ b: String, _ plan: RoutePlan, now: Date, building: Bool) -> RoutePlan {
        let playing = Set(plan.playingObjectIDs), seen = seenSince[b] ?? [:]
        let had = building ? [] : (given[b] ?? [])
        let age = building ? Self.helperAgeAtBuild : Self.helperAge
        var list = plan.processObjectIDs.filter { o in
            playing.contains(o) || had.contains(o) || (seen[o].map { now.timeIntervalSince($0) >= age } ?? false)
        }
        // round 3c: the app is not playing at this moment and has a route: a process that is new to the tap goes in
        if !building, playing.isEmpty, routes[b] != nil, list.count < plan.processObjectIDs.count, mayAddEarly(b, now: now) {
            earlyAddAt[b] = now
            list = plan.processObjectIDs
        }
        if list.isEmpty { list = plan.processObjectIDs }   // (never a tap without a process)
        given[b] = Set(list)
        var p = plan
        p.processObjectIDs = list
        return p
    }

    /// Once a second: a helper that has reached its 10 s is handed to its route (the pacer decides when it is sent).
    private func ageHelpers(now: Date) {
        for (b, r) in routes where lingering[b] == nil {
            guard let plan = plans[b], !plan.needsRebuild(from: r.plan) else { continue }
            let p = tapPlan(b, plan, now: now, building: false)
            if Set(p.processObjectIDs) != Set(r.plan.processObjectIDs) { r.update(p) }
        }
    }

    /// the apps that only record, as of the last look at them (listened to, or waiting for the listener)
    private var toListenTo: Set<String> = []
    /// the listener could not be made because a process had gone: not tried again before this
    private var listenerNotBefore = Date.distantPast
    /// apps whose plan names a speaker that is not there (nothing is built onto it; looked at again with the back-off)
    private var speakerMissing: Set<String> = []
    /// routes whose app has no audio process any more, and since when (kept for `lingerFor`, see `apply`)
    private var lingering: [String: Date] = [:]
    static let lingerFor: TimeInterval = 60
    private func dropLingering(now: Date) {
        for (b, since) in lingering where now.timeIntervalSince(since) >= Self.lingerFor || now < since {
            lingering[b] = nil
            guard plans[b] == nil, let r = routes[b] else { continue }
            let alive = r.processesAlive()
            guard fresh() else { lingering[b] = since; return }
            if alive {
                // the app is still there and has not played for a minute: its output goes, its muted tap stays
                r.releaseOutput(); parked[b]?.destroy(); parked[b] = r
                Log.info("route \(b) parked: the app has not played for \(Int(Self.lingerFor)) s; its muted tap stays")
            } else {
                r.destroy()
            }
            routes[b] = nil; problems[b] = nil; watch[b] = nil; notDelivering[b] = nil
        }
    }

    // MARK: round 3: never mute without delivering (I1)

    /// since when each app has a muting tap of ours and no running route (see `muteGuard`)
    private var notDelivering: [String: Date] = [:]
    private var cyclesSeen: [String: Int] = [:]
    static let muteWithoutRouteAtMost: TimeInterval = 1.0

    /// C4: old taps and routes whose replacement has not run for half a second yet. Destroyed late, never in the call
    /// that made the replacement (the sound service crashed on 23 Dec while one aggregate started and another went).
    private struct Doomed {
        let bundleID: String
        let destroy: () -> Void
        weak var successor: EngineRoute?
        var lastCycles: Int
        var ran: TimeInterval = 0
        var lastLook: Date
        var since: Date
    }
    private var doomed: [Doomed] = []
    static let destroyAfterRunning: TimeInterval = 0.5
    /// E6: an old route or tap whose replacement has not run after this long goes anyway
    static let destroyAtLatest: TimeInterval = 10
    static let doomedPerApp = 2

    private func destroyLater(_ b: String, successor: EngineRoute, _ destroy: @escaping () -> Void) {
        // E6: never more than two waiting per app: the oldest goes now
        while doomed.filter({ $0.bundleID == b }).count >= Self.doomedPerApp, let i = doomed.firstIndex(where: { $0.bundleID == b }) {
            let d = doomed.remove(at: i); d.destroy()
        }
        let now = clock()
        doomed.append(Doomed(bundleID: b, destroy: destroy, successor: successor, lastCycles: successor.ioCycles, lastLook: now, since: now))
    }

    /// Every tick: destroys what has waited long enough (its replacement ran 0.5 s, or is itself gone).
    private func reapDoomed(now: Date) {
        guard !doomed.isEmpty else { return }
        var keep: [Doomed] = []
        for var d in doomed {
            guard let s = d.successor, s.hasIO else { d.destroy(); continue }
            let c = s.ioCycles
            if c != d.lastCycles { d.ran += min(0.1, max(0, now.timeIntervalSince(d.lastLook))); d.lastCycles = c }
            d.lastLook = now
            if d.ran >= Self.destroyAfterRunning { d.destroy() }
            else if now.timeIntervalSince(d.since) >= Self.destroyAtLatest || now < d.since {
                // E6: its replacement has not run for ten seconds: it goes anyway, and the replacement counts as failed
                d.destroy()
                Log.error("route \(d.bundleID): the new route has not run for \(Int(Self.destroyAtLatest)) s; the old one is destroyed anyway")
                var a = allowances[d.bundleID] ?? RouteBudget()
                if a.noteFailure(at: now), overAllowance[d.bundleID] == nil { overAllowance[d.bundleID] = .cannotBuild }
                allowances[d.bundleID] = a
            } else { keep.append(d) }
        }
        doomed = keep
    }

    /// Everything waiting to be destroyed goes now (stopAll, quit, or one app's taps before a break-first rebuild).
    private func destroyDoomed(for bundleID: String? = nil) {
        let go = doomed.filter { bundleID == nil || $0.bundleID == bundleID }
        doomed.removeAll { bundleID == nil || $0.bundleID == bundleID }
        for d in go { d.destroy() }
    }

    /// C5: routes that could not be built: how often in a row, and when the next try is due.
    private var retries: [String: (failures: Int, next: Date)] = [:]
    /// A short sound ended before the tap could be made. The plan can still name that player
    /// for two seconds under churn. Wait for fresh playback, independently of real build failures.
    private var gonePlayers: [String: Set<UInt32>] = [:]
    /// how many tries each app has had (tests)
    private(set) var buildAttempts: [String: Int] = [:]

    /// E1: is what this step read from the sound service still to be trusted, and may it act on it?
    ///
    /// Found in the VM (the sound service frozen for 62 s): a question that was on its way when the service froze came
    /// back, a minute later, as "that device does not exist". The watchdog took it for "its speaker went away" and
    /// rebuilt the route at that very moment, into a service that had only just woken: the new tap never carried
    /// sound. So: once a step has waited on the sound service for longer than `staleAfter`, or the pulse says the
    /// service is not answering, nothing read in that step is used and nothing more is done in it.
    static let staleAfter: TimeInterval = 0.5
    static let slowBuild: TimeInterval = 2
    private func fresh() -> Bool {
        guard soundServiceOK() else { return false }
        return Date().timeIntervalSince(stepStartedWall) < Self.staleAfter
    }
    /// wall-clock start of the step (the engine's `clock` can be a test's; waiting on the service is real time)
    private var stepStartedWall = Date.distantPast
    private func beginStep() { stepStartedWall = Date() }
    /// how often a step was cut short because the service had made it wait (tests, debugDescription)
    private(set) var staleSteps = 0
    private func cutShort(_ what: String) {
        staleSteps += 1
        applyPending = true
        Log.error("engine: \(what) waited on the sound service; not using what it read, doing nothing more this step")
    }

    /// E1 / C6: an `apply` that arrived while nothing structural was allowed is done when it is again.
    private var applyPending = false
    private var wasStalled = false
    private var wasCalm = false

    public init() {}
    deinit { stopAll() }

    public func counters() -> EngineCounters {
        var c = EngineCounters(ops, waiting: doomed.count, now: clock())
        c.letGo = letGoCount
        c.setAside = setAsideCount
        c.asideNow = aside.count
        c.byHandWaiting = handWishes.filter { b in plans[b].map { needsBuild(b, $0) } ?? false }.count
        return c
    }

    // MARK: part 2: one build per output change (1d), and routes that are let go for a while (1c)

    /// 1d: the outputs each app is wanted on, and since when. A rebuild for another output (not one made by hand) waits
    /// until the wanted outputs have stayed the same for `gatherFor`. Measured in the VM: one unplug moved the default
    /// output twice within 70 ms (macOS's own choice, then Soundmap's backup speaker), and the app itself moved to the
    /// new output a moment later, so its tap had to follow: up to three rebuilds for one device change, 13 counted
    /// operations for one app. A route whose speaker went away still stops playing into nothing at once.
    /// Only changes that come with a change of the devices are gathered (within `deviceChangeLasts` of the last
    /// one): an app that follows its window to another screen, or a scene, moves at once as before.
    /// The device change is one event for every app: `gatherStamp` is the last time anything about it moved (a note
    /// from the controller, or a gathered app's wanted outputs changing from one set to another). An app that merely
    /// comes back into the plans later (VM: one of four afplay took 0.7 s longer to play again) does not move it, so it
    /// is not kept waiting for a gather that is long over.
    private var wantedOutputs: [String: (uids: [String], gathered: Bool)] = [:]
    private var devicesChangedAt = Date.distantPast
    private var gatherStamp = Date.distantPast
    static let gatherFor: TimeInterval = 0.5
    static let deviceChangeLasts: TimeInterval = 1.0
    public func devicesChanged() {
        let now = clock()
        devicesChangedAt = now
        gatherStamp = now
        // a speaker may be back: looked at again at once
        for b in speakerMissing { retries[b] = nil }
    }
    private func outputsSettled(_ b: String, _ now: Date) -> Bool {
        guard let g = wantedOutputs[b], g.gathered else { return true }
        return now.timeIntervalSince(gatherStamp) >= Self.gatherFor - 0.025
    }

    /// 1d: since when a route whose speaker went away has been waiting for a plan that names another one.
    private var speakerGoneAt: [String: Date] = [:]
    static let waitForPlan: TimeInterval = 2

    /// Part 2: is the Mac too busy right now? The engine's own clock says so: its 20 Hz tick came more than 40 ms
    /// late four times in the last two seconds (one tick in ten). A route that was let go is not built into that (VM:
    /// a route built while the machine starved was silent from its first moment, for ten seconds); the engine looks
    /// again every tick. (First tried with 70 ms and three ticks: in the starvation recipe most ticks are 10-120 ms
    /// late, and a burst that had begun 1.4 s before was not seen.)
    private var lastTick: Date?
    private var lateTicks: [Date] = []
    static let lateTick: TimeInterval = 0.09
    private func noteTick(_ now: Date) {
        if let l = lastTick, now.timeIntervalSince(l) > Self.lateTick, now.timeIntervalSince(l) < 5 { lateTicks.append(now) }
        lastTick = now
        if let f = lateTicks.first, now.timeIntervalSince(f) > 2 { lateTicks.removeAll { now.timeIntervalSince($0) > 2 } }
    }
    private var tooBusyNow: Bool { lateTicks.count >= 4 }
    /// at most this long after its 30 s, then it is built whatever the clock says
    static let busyWaitsAtMost: TimeInterval = 60

    /// 1c: apps whose route was let go, and when they may be routed again (one build).
    private var heldUntil: [String: Date] = [:]
    private(set) var letGoCount = 0

    /// Lets one route go: the app is un-muted and plays on the Mac's own output. `hold`: not routed again before then.
    /// `tell`: false for an app that may simply be quiet (it "plays" silence; whether its tap is deaf cannot be known):
    /// nothing is heard either way, so History says nothing.
    private func letGo(_ b: String, _ r: EngineRoute, why: String, speakerGone: Bool, hold: Date?, tell: Bool = true) {
        Log.error("route \(b): \(why); the app plays on its own for now")
        r.destroy()
        routes[b] = nil; problems[b] = nil; watch[b] = nil; notDelivering[b] = nil
        if let hold { heldUntil[b] = hold }
        letGoCount += 1
        applyPending = true
        // being let go and built again is the route's own cost (E3), unless its speaker simply went away
        if !speakerGone { charge(b, 4, now: clock()) }
        if tell { onNotice?(.letGo(bundleID: b, speakerGone: speakerGone)) }
    }

    public func apply(_ newPlans: [RoutePlan], byUser: Bool) { apply(newPlans, byUser: byUser, force: false) }

    /// What the person can have changed by hand in a plan: where it plays and how (not which processes it has).
    private static func sameWish(_ a: RoutePlan, _ b: RoutePlan) -> Bool {
        var x = a, y = b
        x.processObjectIDs = []; y.processObjectIDs = []; x.playingObjectIDs = []; y.playingObjectIDs = []
        return x == y
    }

    /// `force`: "Try again" by hand: every app is a wish made by hand (served through the by-hand allowance, E5).
    private func apply(_ newPlans: [RoutePlan], byUser: Bool, force: Bool) {
        let wanted = Dictionary(newPlans.map { ($0.bundleID, $0) }, uniquingKeysWith: { a, _ in a })
        let stamp = clock()
        halted = false   // E1: the controller asked: the engine is on again
        for (b, p) in wanted {
            let old = plans[b]
            // E5: a wish made by hand: this app's plan changed in a by-hand apply (or "Try again")
            // (an app that merely appears in a by-hand apply is not a wish: it is built like any app that starts)
            let wish = force || (byUser && (old.map { !Self.sameWish(p, $0) } ?? false))
            if let gone = gonePlayers[b], wish || p.playingObjectIDs.isEmpty || p.playingObjectIDs.contains(where: { !gone.contains($0) }) {
                gonePlayers[b] = nil
            }
            if wish {
                handWishes.insert(b)
                retries[b] = nil; heldUntil[b] = nil
                // E3: a change by hand to an app that is set aside tries once at once (its count of times stays)
                if let a = aside[b] {
                    aside[b] = nil; asideHistory[b] = (a.level, stamp)
                    Log.info("route \(b): changed by hand while set aside; trying once")
                    onNotice?(.backFromAside(bundleID: b))
                }
            } else if let old, p.needsRebuild(from: old) {
                // C5: another output starts the back-off again. (Round 3: a changed process list does NOT: the tester
                // counted 182 tries in 120 s for a failing build in an app whose helpers come and go.)
                retries[b] = nil
            }
            noteProcesses(b, p, at: stamp)
        }
        for b in Array(retries.keys) where wanted[b] == nil { retries[b] = nil }
        for b in Array(gonePlayers.keys) where wanted[b] == nil { gonePlayers[b] = nil }
        for b in speakerMissing where wanted[b] == nil { speakerMissing.remove(b); errors[b] = nil }
        for b in Array(seenSince.keys) where wanted[b] == nil { seenSince[b] = nil; countedPlaying[b] = nil; if routes[b] == nil { given[b] = nil } }
        for b in Array(handWishes) where wanted[b] == nil { handWishes.remove(b) }
        let deviceChange = stamp.timeIntervalSince(devicesChangedAt) < Self.deviceChangeLasts
        for (b, p) in wanted where wantedOutputs[b]?.uids != p.outputUIDs {
            // (a route whose speaker is gone has nowhere to play before the build anyway: gathered too)
            // (asked only when it decides something, and never of a sound service that is not answering)
            let gone = !byUser && !deviceChange && !suspended && soundServiceOK() && (routes[b].map { $0.realOutputUIDs.contains(where: { !isDeviceAlive($0) }) } ?? false)
            let gathered = !byUser && (deviceChange || gone)
            if gathered, wantedOutputs[b] != nil { gatherStamp = stamp }
            wantedOutputs[b] = (p.outputUIDs, gathered)
        }
        for b in Array(wantedOutputs.keys) where wanted[b] == nil { wantedOutputs[b] = nil; speakerGoneAt[b] = nil }
        for b in Array(heldUntil.keys) where wanted[b] == nil { heldUntil[b] = nil }
        plans = wanted
        if ticks == 0 && lastPermission == nil { lookAtPermission(now: clock()) }
        if suspended { return }
        // E1: the sound service is not answering. Levels, EQ and the like still follow (they live in our own IO
        // code); anything that would ask the service waits until it answers again.
        guard soundServiceOK() else {
            for (b, plan) in wanted { if let r = routes[b], !plan.needsRebuild(from: r.plan) { r.update(tapPlan(b, plan, now: stamp, building: false)) } }
            applyPending = true
            return
        }
        let now = clock()
        beginStep()
        settleAside(now: now)
        for b in Array(lingering.keys) where wanted[b] != nil { lingering[b] = nil }   // it is back: its route is still there
        // teardown always goes through, also while the engine holds still
        for (b, r) in routes where wanted[b] == nil && lingering[b] == nil {
            let alive = r.processesAlive()
            guard fresh() else { cutShort("letting go of \(b)"); return }
            // Round 3 (E7, the mild form, measured in the VM): an app that stopped playing a moment ago and is still
            // there (a Terminal whose child beeps every 20 s) keeps its WHOLE route for a minute. Parking it at once
            // cost a new tap and aggregate for every beep (30 in 10 minutes). An app that still plays while its plan
            // is gone (the person took it out of Soundmap's hands) is parked at once, as before.
            let playsOn = alive && r.isSourceRunning()
            guard fresh() else { cutShort("letting go of \(b)"); return }
            if alive, playsOn {
                r.releaseOutput(); parked[b]?.destroy(); parked[b] = r
                Log.info("route \(b) parked: the app stopped playing; its muted tap stays")
            } else if alive {
                lingering[b] = now
                Log.info("route \(b): the app stopped playing; its route is kept for \(Int(Self.lingerFor)) s in case it plays again")
                problems[b] = nil; notDelivering[b] = nil
                continue
            } else {
                // Round 3 (E7, the mild form): its audio processes have gone. For an app that makes its sounds
                // through short-lived helper programs (a Terminal child that plays a beep now and then) that is the
                // usual state between two sounds: the route is kept for a minute, and the next helper is added to
                // its tap in place, instead of a new tap and aggregate for every beep.
                lingering[b] = now
                Log.info("route \(b): its audio processes have gone; kept for \(Int(Self.lingerFor)) s in case the app plays again")
                problems[b] = nil; notDelivering[b] = nil
                continue
            }
            routes[b] = nil; problems[b] = nil; watch[b] = nil; notDelivering[b] = nil
        }
        heard.formIntersection(wanted.keys)
        heardApps = heardApps.filter { wanted[$0] != nil || parked[$0] != nil }
        updateListener(now: now)
        for (b, plan) in wanted where aside[b] == nil {
            if listening[b] != nil { continue }   // records only so far: no route
            if let r = routes[b], !plan.needsRebuild(from: r.plan) {
                r.update(tapPlan(b, plan, now: now, building: false))   // levels at once; the tap's list in place, by `syncProcessLists`
                handWishes.remove(b)
            }
        }
        buildWhatIsDue(now: now)
        state = plans.isEmpty && routes.keys.allSatisfy({ lingering[$0] != nil }) ? .off : .running
    }

    /// Does this app need a route built (none yet, or another output)?
    private func needsBuild(_ b: String, _ plan: RoutePlan) -> Bool {
        guard listening[b] == nil, !toListenTo.contains(b), aside[b] == nil, gonePlayers[b] == nil else { return false }
        // The controller keeps a quiet app in its plans for eight seconds. Keep an existing route
        // warm, but don't create a new one for the idle parent of a helper that just quit.
        guard let r = routes[b] else { return !plan.playingObjectIDs.isEmpty }
        return plan.needsRebuild(from: r.plan)
    }

    /// THE gate (round 3, I3): every route build that is not a repair goes through here, on every tick and after
    /// every `apply`. Nothing gets round it:
    ///  - nothing while the engine is off (I4), the sound service does not answer, or the app is set aside (I2);
    ///  - a wish made by hand: through the by-hand allowance only (six at once, then one every 5 s; one every 10 s in
    ///    the long calm). It passes the calm and every back-off, and it is counted in the engine's windows like
    ///    everything else;
    ///  - everything else: not while the engine holds still (looked at before EVERY build, not once per step), not
    ///    before the app's own back-off or hold is over, not while a device change is being gathered, and never more
    ///    than four builds a second.
    private func buildWhatIsDue(now: Date) {
        guard !halted, !suspended else { return }
        guard plans.contains(where: { needsBuild($0.key, $0.value) }) else { return }   // (the usual case: nothing to do)
        // wishes made by hand first, then the others by name (the same order every time)
        let due = plans.filter { needsBuild($0.key, $0.value) }.sorted {
            let h0 = handWishes.contains($0.key), h1 = handWishes.contains($1.key)
            return h0 != h1 ? h0 : $0.key < $1.key
        }
        var handSpent = false, autoSpent = false
        for (b, plan) in due {
            // A route whose speaker is gone plays nothing: its IO and aggregate stop at once, whatever else has to
            // wait; its (muted) tap stays until the new route exists (I1's guard lets it go after a second).
            if let r = routes[b], r.hasIO, r.realOutputUIDs.contains(where: { !isDeviceAlive($0) }) {
                guard fresh() else { cutShort("a look at \(b)'s speaker"); break }
                r.releaseOutput()
            }
            // Never onto a speaker that is not there (in the app this build fails; asked at the pace of the back-off,
            // not on every tick; not counted towards being set aside: it is not the app's doing).
            if speakerMissing.contains(b), let rt = retries[b], !Self.due(rt.next, now) { continue }
            if plan.outputUIDs.contains(where: { !isDeviceAlive($0) }) {
                guard fresh() else { cutShort("a look at \(b)'s speaker"); break }
                let n = (speakerMissing.contains(b) ? (retries[b]?.failures ?? 0) : 0) + 1
                retries[b] = (n, now.addingTimeInterval(RetryBackoff.delay(afterFailures: n)))
                if speakerMissing.insert(b).inserted { Log.error("route \(b): its speaker \(plan.outputUIDs) is not there; not built") }
                errors[b] = "The speaker this app is set to play on is not connected."
                continue
            }
            if speakerMissing.remove(b) != nil { retries[b] = nil; errors[b] = nil }
            let byHand = handWishes.contains(b)
            if byHand {
                if handSpent { continue }
                guard hand.mayBuild(now: now, longCalm: ops.isLongCalm(now)) else { handSpent = true; continue }
            } else {
                if autoSpent { continue }
                if ops.isCalm(now) { autoSpent = true; continue }
                // C5: a route that could not be built waits for its next try; the back-off belongs to the app
                if let rt = retries[b], !Self.due(rt.next, now) { continue }
                // 1c: let go a moment ago because its sound kept cutting out: routed again when its 30 s are over,
                // and not into a starved machine
                if let h = heldUntil[b] {
                    if now < h { continue }
                    if tooBusyNow, now.timeIntervalSince(h) < Self.busyWaitsAtMost { continue }
                }
                // 1d: another output for a live (or just parked) route, not picked by hand: once the wanted outputs
                // have settled
                if routes[b] != nil || parked[b] != nil, !outputsSettled(b, now) { continue }
                guard buildPacer.mayBuild(now: now) else { autoSpent = true; continue }
            }
            guard fresh() else { cutShort("building \(b)"); break }
            // a build after the route was let go is the route's own cost (the let-go booked it)
            heldUntil[b] = nil
            if byHand { hand.built(now: now); handWishes.remove(b) } else { buildPacer.built(now: now) }
            build(plan)
        }
    }

    /// A build that mends a live route (the watchdog, an app that moved to another device, I1's guard): never while
    /// the engine is off or holds still or the app is set aside, and paced like the others.
    private func mayMend(_ b: String, now: Date) -> Bool {
        guard !halted, !suspended, aside[b] == nil, overAllowance[b] == nil, !ops.isCalm(now) else { return false }
        return buildPacer.mayBuild(now: now)
    }

    /// An app with no route yet whose every output IO also records is listened to instead of routed (N1).
    private func listensInstead(_ plan: RoutePlan) -> Bool {
        let b = plan.bundleID
        guard routes[b] == nil, parked[b] == nil, !heard.contains(b), !plan.playingObjectIDs.isEmpty else { return false }
        return recordsOnly(plan.processObjectIDs)
    }

    /// Keeps the shared listener in step with the apps that only record. Fix round 24 Dec (C2): when only their
    /// process lists changed, the lists are sent to the existing taps (paced like a route's); the listener is made
    /// again only when the set of apps changed.
    private func updateListener(now: Date) {
        var want: [String: [UInt32]] = [:]
        if !suspended, !halted { for (b, plan) in plans where aside[b] == nil && listensInstead(plan) { want[b] = plan.processObjectIDs } }
        // (apps that only record are never built as routes while they wait for the listener: see `needsBuild`)
        toListenTo = Set(want.keys)
        if want.mapValues(Set.init) == listening.mapValues(Set.init) { return }
        guard fresh() else { return }   // "who only records" was read from a service that made us wait: not used
        let calm = ops.isCalm(now)
        if let l = listener, Set(want.keys) == Set(listening.keys) {
            guard !calm else { return }
            var added = false, removed = false
            for (b, objs) in want {
                let have = Set(listening[b] ?? []), w = Set(objs)
                if !w.subtracting(have).isEmpty { added = true }
                if !have.subtracting(w).isEmpty { removed = true }
            }
            // these apps run output (that is why they are listened to): an added process counts as playing
            guard listenerPacer.decide(added: added, addedPlaying: added, removed: removed, now: now) == .send else { return }
            listenerPacer.sent(urgent: added, now: now)
            if l.setProcesses(want) { listening = want; return }
            Log.error("listener: the new process lists were refused; making it again")
        }
        listener?.destroy(); listener = nil; listening = [:]
        guard !want.isEmpty, !calm else { return }
        guard now >= listenerNotBefore || now < listenerNotBefore.addingTimeInterval(-2) else { return }
        do {
            guard buildPacer.mayBuild(now: now) else { return }
            buildPacer.built(now: now)
            listener = try makeListener(want.sorted { $0.key < $1.key }.map { (bundleID: $0.key, objects: $0.value) }, note)
            listening = want
        } catch let e as EngineError where e.processesGone {
            // Round 3: one of these apps has no audio process any more (a helper that came and went). Nothing was
            // made. They are NOT routed instead (they only record); looked at again in half a second, with the
            // lists of then.
            listenerNotBefore = now.addingTimeInterval(0.5)
        } catch {
            // cannot listen: route them as before rather than leave them alone
            Log.error("\(error); routing \(want.keys.sorted()) as usual")
            heard.formUnion(want.keys)
            toListenTo = []
        }
    }

    /// Every 0.1 s: an app that was only recording sent sound -> its route now (the listener lets go of it first).
    private func checkListener(now: Date) {
        guard let l = listener else { return }
        let h = l.heard()
        guard !h.isEmpty else { return }
        Log.info("\(h) sent sound: routing")
        heard.formUnion(h)
        updateListener(now: now)
        buildWhatIsDue(now: now)
    }

    private func build(_ plan: RoutePlan) {
        let b = plan.bundleID
        let now = clock()
        speakerGoneAt[b] = nil
        buildAttempts[b, default: 0] += 1
        // Building takes a moment by itself (it waits up to 0.15 s for the new IO to run). That is not the sound
        // service making us wait: the step's clock starts again after a build of ordinary length.
        let began = Date()
        defer { if Date().timeIntervalSince(began) < Self.slowBuild { stepStartedWall = Date() } }
        // a parked route (the app was paused) hands over like a live one: its muted tap goes only once the new exists
        let fromParked = routes[b] == nil ? parked.removeValue(forKey: b) : nil
        let previousObjects = given[b]
        do {
            let old = routes[b] ?? fromParked
            let r = try makeRoute(tapPlan(b, plan, now: now, building: true), old == nil, noteFor(b))
            r.processor.setHeadPose(yaw: headPose.0, pitch: headPose.1, roll: headPose.2)
            if let old {
                old.handOver(to: r)
                // C4: the old route (its tap, and its aggregate if it still has one) goes once the new one has run 0.5 s
                destroyLater(b, successor: r) { old.destroy() }
            }
            let half = Int((old?.processor.sampleRate ?? 48_000) * 0.5)
            let soundBefore = (old.map { $0.hasIO && $0.processor.sawSignal && $0.processor.zeroFrames < half } ?? false)
                || ((old == nil || fromParked != nil) && heardApps.contains(b))
            routes[b] = r
            newRouteBuilt(b, soundBefore: soundBefore)
            errors[b] = nil
            retries[b] = nil
            gonePlayers[b] = nil
        } catch let e as EngineError where e.processesGone {
            // E3: nothing was made. Retrying the same stale plan by timer can turn a vanished
            // player into a route for its idle parent as the parent ages into the tap list.
            if let p = fromParked { parked[b] = p }
            given[b] = previousObjects
            gonePlayers[b] = Set(plan.playingObjectIDs)
            Log.info("route \(b): its audio processes have gone; nothing built")
            errors[b] = nil
            buildAttempts[b, default: 1] -= 1
        } catch {
            // Core Audio sometimes refuses a second tap on a process while the old one exists. The old route
            // is being replaced anyway: drop it (and anything of this app still waiting to go) and try once more
            // straight away instead of waiting. Only for that refusal: for any other failure the old route (and its
            // muted tap) stays, so the app is never let out onto its own output; the build is tried again with a
            // growing wait (C5).
            if let old = routes[b] ?? fromParked, "\(error)".hasPrefix("AudioHardwareCreateProcessTap") {
                destroyDoomed(for: b)
                old.destroy(); routes[b] = nil
                if let r = try? makeRoute(tapPlan(b, plan, now: now, building: true), true, noteFor(b)) {
                    routes[b] = r; errors[b] = nil; retries[b] = nil
                    newRouteBuilt(b, soundBefore: heardApps.contains(b))
                    Log.info("route \(b): built after removing the old route first")
                    return
                }
            }
            // still parked (keeps the app muted) until a build succeeds
            if let p = fromParked, routes[b] == nil, !"\(error)".hasPrefix("AudioHardwareCreateProcessTap") { parked[b] = p }
            errors[b] = "\(error)"
            let n = (retries[b]?.failures ?? 0) + 1
            let wait = RetryBackoff.delay(afterFailures: n)
            retries[b] = (n, now.addingTimeInterval(wait))
            Log.error("route \(b): \(error) (try \(n); next in \(wait) s)")
            // E3: six builds that fail in ten minutes: the app is set aside
            var a = allowances[b] ?? RouteBudget()
            if a.noteFailure(at: now), overAllowance[b] == nil { overAllowance[b] = .cannotBuild }
            allowances[b] = a
            // I1: a build that failed must not leave the app muted by an old or parked tap for longer than a second
            // (`muteGuard` sees to it on the next ticks)
        }
    }

    /// A new route has new counters (skipped cycles, dropouts, sound buffers): the watch must not mistake them for
    /// events, and the start-up of the new IO skips a cycle or two itself.
    private func newRouteBuilt(_ b: String, soundBefore: Bool) {
        var w = watch[b] ?? Watch()
        // E4 (a): a rebuild is an event that can leave the new tap deaf. If the app's sound was there right before
        // (the old route carried it, or the app is known to make sound and had no route), a new route that is silent
        // from its first moment gets its run of wakes.
        w.event(.rebuild, soundBefore: soundBefore, skips: 0, overloads: 0, at: clock())
        w.seenDropouts = 0; w.signalAtWake = 0
        w.lastToggle = clock(); w.slowWake = false; w.silentSince = nil; w.quietWakeAt = nil
        w.lastCycles = -1; w.lastMove = clock(); w.noOutputSince = nil
        watch[b] = w
        repairs.routeBuilt(b)
    }

    /// Repairs that replaced a route, counted once the new route has sound (or after a while in any case).
    private var repairs = RepairLedger()

    /// A tap made right after the app started can fail; it is tried again after 0.25, 0.5, 1, 2, 5, 10 s, then every
    /// 30 s (C5), by `buildWhatIsDue`, which every tick runs.
    /// `at` has come, to within half a tick (the engine looks every 50 ms).
    private static func due(_ at: Date, _ now: Date) -> Bool { now.timeIntervalSince(at) >= -0.025 }

    /// C1: process lists that changed are sent to the existing taps, at the pace `ProcessListPacer` allows. If the
    /// sound service refuses a list, that route falls back to a new tap with the new list (`retap`), at most once
    /// every 5 s and only for a process that plays.
    private func syncProcessLists(now: Date) {
        for (b, r) in routes {
            let d = r.processListDue(now: now)
            guard d.due else { continue }
            guard fresh() else { return }
            if Self.processUpdates == "inplace", !inPlaceRefused.contains(b) {
                if r.sendProcessList(now: now, urgent: d.urgent) { listRefusals[b] = nil; continue }
                // once can be a process that went away in that very moment; three times in a row is the tap
                listRefusals[b, default: 0] += 1
                guard listRefusals[b]! >= 3 else { continue }
                inPlaceRefused.insert(b)
                Log.error("route \(b): the tap did not take its new process list in place three times; using a new tap for it from now on")
            }
            guard d.urgent, now.timeIntervalSince(lastListRetap[b] ?? .distantPast) >= Self.listRetapGap else { continue }
            lastListRetap[b] = now
            var w = watch[b] ?? Watch(); w.lastToggle = now; watch[b] = w
            if let later = r.retap() { destroyLater(b, successor: r, later) }
        }
        for b in Array(lastListRetap.keys) where routes[b] == nil { lastListRetap[b] = nil }
        for b in inPlaceRefused where routes[b] == nil { inPlaceRefused.remove(b) }
        for b in Array(listRefusals.keys) where routes[b] == nil { listRefusals[b] = nil }
    }
    /// `SOUNDMAP_PROCESS_UPDATES=retap` forces the fallback (VM comparisons).
    static let processUpdates = ProcessInfo.processInfo.environment["SOUNDMAP_PROCESS_UPDATES"] ?? "inplace"
    static let listRetapGap: TimeInterval = 5
    private var inPlaceRefused: Set<String> = []
    private var listRefusals: [String: Int] = [:]
    private var lastListRetap: [String: Date] = [:]

    public func takeLevels() -> [String: (Float, Float)] {
        var out: [String: (Float, Float)] = [:]
        for (b, r) in routes { out[b] = r.processor.takePeaks() }
        return out
    }

    private var headPose: (Float, Float, Float) = (0, 0, 0)
    public func setHeadPose(yaw: Double, pitch: Double, roll: Double) {
        headPose = (Float(yaw), Float(pitch), Float(roll))
        for r in routes.values { r.processor.setHeadPose(yaw: headPose.0, pitch: headPose.1, roll: headPose.2) }
    }

    public func spatialInfo() -> SpatialInfo {
        let live = routes.values.compactMap { $0.processor.renderer }
        let binaural = routes.values.filter { $0.plan.outputs.contains { $0.mode == .binaural } }.count
        return SpatialInfo(binauralRoutes: binaural, personalizedHRTF: live.isEmpty ? nil : live.contains { $0.usesPersonalizedHRTF })
    }

    public func tick() {
        ticks += 1
        let now = clock()
        noteTick(now)
        beginStep()
        if now >= nextPermissionLook { lookAtPermission(now: now) }
        guard !suspended else { return }
        // E1 (I4): off means off. Nothing is looked at, built, sent or woken until `apply` is called again.
        guard !halted else { return }
        // E1: while the sound service does not answer: no structural change, no wake, no retry. Nothing at all.
        guard soundServiceOK() else {
            if !wasStalled {
                wasStalled = true
                Log.error("engine: the sound service is not answering; waiting and changing nothing")
                // what each route carried right before the stall decides whether its tap is woken after it (E4 a)
                for (b, r) in routes {
                    let pr = r.processor
                    var w = watch[b] ?? Watch()
                    w.soundBeforeStall = pr.sawSignal && pr.zeroFrames < Int(pr.sampleRate * 0.5)
                    watch[b] = w
                }
            }
            return
        }
        if wasStalled {
            wasStalled = false
            Log.error("engine: the sound service answers again; carrying on")
            // E4 (a): coming back from a stall is an event that can leave taps deaf. A route that carried sound right
            // before it gets its run of wakes; the silence of the stall itself is not judged.
            for (b, r) in routes {
                var w = watch[b] ?? Watch()
                w.event(.stall, soundBefore: w.soundBeforeStall, skips: r.processor.skips, overloads: r.overloads, at: now)
                w.lastMove = now
                watch[b] = w
            }
            for b in Array(notDelivering.keys) { notDelivering[b] = now }
            lastWatch = now
            applyPending = true
        }
        reapDoomed(now: now)
        if ticks % 20 == 0 || !overAllowance.isEmpty { settleAside(now: now) }
        if ticks % 20 == 7, !lingering.isEmpty { dropLingering(now: now) }
        if ticks % 20 == 13, !suspended, !halted { ageHelpers(now: now) }
        // I1: in every state
        muteGuard(now: now)
        let calm = ops.isCalm(now)
        if calm != wasCalm {
            wasCalm = calm
            if !calm {
                Log.error("engine: carrying on after holding still")
                heldUntil.removeAll()   // whatever was let go meanwhile is routed again now
                applyPending = true; lastWatch = now
                // what the routes counted while nobody looked (skipped cycles) is not a fresh event now
                for (b, r) in routes {
                    watch[b]?.seenSkips = r.processor.skips; watch[b]?.seenOverloads = r.overloads
                    watch[b]?.lastMove = now; watch[b]?.resumedAt = now
                }
            }
        }
        if calm {
            // teardown for apps that quit still goes through
            if ticks % 40 == 20 { dropGoneParked() }
            if ticks % 5 == 0 { letGoWhileCalm(now: now) }
            // I1 (found in the VM, 20 quick plug cycles of the main output ending in a calm): an app whose own output
            // moved while nothing may be rebuilt has a tap that listens on the wrong device, or a deaf one when the
            // app comes back: it stayed silent for the rest of the calm. It is let go at once and routed again when
            // the engine carries on.
            if ticks % 10 == 5 {
                for (b, r) in routes where lingering[b] == nil {
                    _ = r.refreshSourceChannels()
                    guard r.takeSourceMoved(), fresh() else { continue }
                    letGo(b, r, why: "its app changed its output while the engine holds still", speakerGone: false, hold: nil)
                }
            }
            // E5: a wish made by hand passes the calm, through its own allowance
            if !handWishes.isEmpty, fresh() { buildWhatIsDue(now: now) }
            return
        }
        if applyPending {
            applyPending = false
            apply(Array(plans.values), byUser: false)
        }
        if ticks % 2 == 0 { checkListener(now: now) }
        if ticks % 20 == 15 { updateListener(now: now) }   // an app stopped (or started) recording
        buildWhatIsDue(now: now)
        syncProcessLists(now: now)
        if ticks % 40 == 20 { dropGoneParked() }
        if ticks % 20 == 10 { for r in routes.values { r.processor.collectRenderers() } }
        if ticks % 10 == 5 {
            // make before break. (1d: not while another output for this route is being gathered: that build is on its
            // way and takes the app's new device along)
            for (b, r) in routes where r.refreshSourceChannels() {
                if let plan = plans[b], outputsSettled(b, now), !plan.needsRebuild(from: r.plan), mayMend(b, now: now), fresh() {
                    buildPacer.built(now: now)
                    build(plan)
                }
            }
            for r in routes.values { _ = r.takeSourceMoved() }   // (only a move seen while calm counts there)
        }
        guard fresh() else { cutShort("a look at the routes"); return }
        checkDeafTaps(now: now)   // every tick (20 Hz): a deaf tap is woken within about 0.15 s
        if ticks % 5 == 0, fresh() { watchdog(now: now) }
    }

    /// I1 (round 3): NEVER MUTE WITHOUT DELIVERING. In every state the engine can be in (normal, holding still, the
    /// long calm, a back-off, a by-hand wish that waits, a gather): a tap of ours that mutes an app which plays, with
    /// no running route for it, is let go after one second at the latest; the app is then heard on its own output and
    /// is routed again when the engine may build. (The states that hold no tap at all need no look: off, quitting,
    /// set aside. The time the sound service does not answer is the exception: nothing can be asked of it.)
    ///  - a parked tap (the app was paused) of an app that is wanted again, i.e. plays, and has no route yet;
    ///  - a route whose IO does not run (its speaker went away and its output was released; its IO stalled; a new
    ///    route that never started).
    /// "Delivering" means: its IO runs. A running route that hands on digital silence is not judged here: whether
    /// that silence is the app's own cannot be known (E4).
    private func muteGuard(now: Date) {
        for (b, p) in parked where plans[b] != nil && routes[b] == nil && listening[b] == nil {
            let since = notDelivering[b] ?? now
            notDelivering[b] = since
            guard now.timeIntervalSince(since) >= Self.muteWithoutRouteAtMost - 0.025 || now < since else { continue }
            Log.error("route \(b): it plays again and no route may be built for it yet; its paused tap is let go, the app plays on its own for now")
            p.destroy(); parked[b] = nil; notDelivering[b] = nil
            letGoCount += 1
        }
        for (b, r) in routes {
            let c = r.ioCycles
            let moving = r.hasIO && c != cyclesSeen[b]
            cyclesSeen[b] = c
            if moving || now.timeIntervalSince(r.builtAt) < Self.muteWithoutRouteAtMost { notDelivering[b] = nil; continue }
            let since = notDelivering[b] ?? now
            notDelivering[b] = since
            guard now.timeIntervalSince(since) >= Self.muteWithoutRouteAtMost - 0.025 || now < since else { continue }
            // only an app that plays is being kept silent (asked once the second is over, not on every tick)
            guard plans[b] != nil, r.isSourceRunning(), fresh() else { notDelivering[b] = now; continue }
            let gone = r.realOutputUIDs.contains(where: { !isDeviceAlive($0) })
            // a new route may be on its way within the rules (make before break): then that is the mend
            if !gone, let plan = plans[b], !plan.needsRebuild(from: r.plan), mayMend(b, now: now) {
                Log.error("route \(b): its IO has not run for a second; building it again")
                notDelivering[b] = nil
                buildPacer.built(now: now)
                charge(b, 4, now: now)
                if let e = repairs.begin(b, problem: "its sound stopped moving", at: now) { onRouteEvent?(e) }
                build(plan)
                continue
            }
            letGo(b, r, why: gone ? "its speaker went away and no other route may be built yet" : "its route has not run for a second and may not be built again yet",
                  speakerGone: gone, hold: nil, tell: false)
        }
        for b in Array(notDelivering.keys) where routes[b] == nil && parked[b] == nil { notDelivering[b] = nil }
        for b in Array(cyclesSeen.keys) where routes[b] == nil { cyclesSeen[b] = nil }
    }

    // MARK: permission

    private func lookAtPermission(now: Date) {
        permissionLooks += 1
        let p = permission()
        lastPermission = p
        nextPermissionLook = now.addingTimeInterval(p == .granted ? Self.permissionLookGranted : Self.permissionLookMissing)
        if p == .denied && !suspended {
            Log.error("System Audio Recording is not allowed: releasing taps so apps play normally")
            destroyAllRoutes()
            suspended = true
            state = .permissionMissing
        } else if p != .denied && suspended {
            Log.info("System Audio Recording allowed: setting routes up")
            suspended = false
            state = .off
            if !halted { apply(Array(plans.values), byUser: false) }
        }
    }

    /// "Try again" on the panel: by hand, so it also ends the holding still (C6) and every back-off (C5).
    public func retry() {
        beginStep()
        lookAtPermission(now: clock())
        guard !suspended else { return }
        halted = false
        guard soundServiceOK() else { applyPending = true; return }
        // (round 3: "Try again" no longer tears everything down and builds it in one go: every app becomes a wish made
        // by hand and is built through the by-hand allowance, six at once and then one every five seconds)
        retries.removeAll()
        let keep = Array(plans.values)
        destroyAllRoutes()
        apply(keep, byUser: true, force: true)
    }

    // MARK: watchdog

    private struct Watch {
        var lastCycles = -1
        var lastMove = Date()
        var noOutputSince: Date?
        var lastFix = Date.distantPast
        /// IO cycles were skipped (an overload, a stalled machine): a tap can stop handing over sound after that
        var seenSkips = 0
        var skippedAt = Date.distantPast
        /// the tap was woken / the route rebuilt because it went silent right after skipped cycles
        var wokeAt: Date?
        var rebuiltForSilence = false
        var hadSignalBeforeSkip = false
        /// slow-path wakes during the current silence
        var silentWakes = 0
        var slowWake = false
        /// how long the tap had been silent when it was woken
        var silenceAtWake = 0.0
        var seenDropouts = 0
        var lastRearm = Date.distantPast
        /// the last time we changed the tap's mute behaviour (wake or re-arm); its own skipped cycles follow it
        var lastToggle = Date.distantPast
        /// signalBuffers when the tap was woken: sound counts as back only when new buffers arrive after the wake
        var signalAtWake = 0
        /// round 4: the app's processes as the kernel sees them; a stopped app is never woken
        var source = SourceProcess.Tracker()
        var stopped = false
        var resumedAt = Date.distantPast
        /// fix round v2-3: the first skip of the current burst of skipped cycles (a busy machine skips many in a row),
        /// and our IO's skip count / frames when the tap was last woken
        var burstStart = Date.distantPast
        var skipsAtWake = 0
        var framesAtWake = 0
        /// fix round 24 Dec: a route of this app has carried sound (kept when the route is rebuilt)
        var heardBefore = false
        /// part 2 (1c): the pace of this route's wakes, and since when it has carried sound without a break
        var pacer = WakePacer()
        var soundSince: Date?
        /// since when (by the clock, not by frames: a starved machine skips most of them) nothing has come through
        var silentSince: Date?

        // round 3 (E4)
        /// what can leave a tap deaf: skipped cycles or an overload on OUR IO, the sound service back from a stall,
        /// a rebuild, the app's processes running again after being stopped
        enum EventKind { case skip, stall, rebuild, resumed }
        var eventKind = EventKind.skip
        var seenOverloads = 0
        var soundBeforeStall = false
        /// (b) the slow path: when its tap may be woken, and the wake that still waits for its verdict
        var quiet = QuietWakes()
        var quietWakeAt: Date?
        /// when silences of this route's own ended by themselves (sound that has gaps: a metronome, a game's blips)
        var ownGaps: [Date] = []
        var gappy: Bool { ownGaps.count >= 2 }
        /// how long those gaps were (same order as `ownGaps`)
        var ownGapLengths: [TimeInterval] = []
        /// A route whose sound has gaps of its own is woken after an event only when it has been silent for longer
        /// than its own gaps are (half as long again, 2 s at most): a metronome that is 0.1 s into its usual 0.65 s
        /// of quiet when the Mac skips a cycle is not deaf. (VM, `blip07`: two wakes in the first seconds.)
        var ownGapAllowance: TimeInterval { gappy ? min(2.0, (ownGapLengths.max() ?? 0) * 1.5) : 0 }
        /// wakes made since the current event (a route whose sound has gaps of its own gets one, no more)
        var wakesSinceEvent = 0

        mutating func event(_ kind: EventKind, soundBefore: Bool, skips: Int, overloads: Int, at now: Date) {
            eventKind = kind
            burstStart = now; skippedAt = now; hadSignalBeforeSkip = soundBefore
            rebuiltForSilence = false; wokeAt = nil; resumedAt = now
            seenSkips = skips; seenOverloads = overloads
            soundSince = nil; wakesSinceEvent = 0
        }
    }
    private var watch: [String: Watch] = [:]
    private var lastWatch = Date()
    /// VM measurements: `SOUNDMAP_WATCHDOG=off` only logs what the watchdog would do; `SOUNDMAP_TRACE=<file>` writes
    /// every route's signal 4 times a second (epoch, app, IO cycles, tap input peak, written peak, app running output,
    /// overloads, skipped IO cycles).
    static let watchdogActs = ProcessInfo.processInfo.environment["SOUNDMAP_WATCHDOG"] != "off"
    private static let trace: FileHandle? = {
        guard let path = ProcessInfo.processInfo.environment["SOUNDMAP_TRACE"] else { return nil }
        FileManager.default.createFile(atPath: path, contents: nil)
        return FileHandle(forWritingAtPath: path)
    }()
    private var recent: [String: [String]] = [:]

    /// Deaf taps (fix round 2, measured in the VM): after Core Audio skips IO cycles (an overload, CPU starvation,
    /// the machine pausing) or after the app itself froze for a while, a process tap can keep running but hand over
    /// only digital silence, for good. Unmuted taps and taps without drift compensation do it too, and nothing Core
    /// Audio reports (time stamps, flags, format) tells a deaf tap from an app that plays silence. Changing the tap's
    /// mute behaviour wakes it at once; restarting our IO or re-sending the same description does not. A wake is
    /// inaudible when the app is silent anyway, and nothing is rebuilt, so:
    ///  - silence that starts at skipped IO cycles is woken within about 0.1 s (then rebuilt once if that fails);
    ///  - any other silence of an app that played before and still has its output running gets a wake after 0.1 and
    ///    1 s, then (if those brought nothing back, so the app is really silent) after 30 s, 1, 2, 4 minutes and then
    ///    every 5 minutes; never a rebuild. A deaf tap came back at the first wake 10 times out of 10 (fix round 3).
    ///  - round 4: an app that stopped its output (paused), or whose processes are stopped (SIGSTOP) or use no CPU,
    ///    is not touched at all; when it runs again the schedule starts again from that moment.
    ///  - a dropout (1–300 ms of dead silence inside the app's sound) re-arms the tap, at most once a second.
    static let silentWakeAt: [Double] = [0.1, 1.0, 31, 91, 211, 451]
    /// The silence (in seconds) at which slow-path wake number `n` (from 0) is due.
    static func slowWakeDue(_ n: Int) -> Double {
        n < silentWakeAt.count ? silentWakeAt[n] : silentWakeAt.last! + Double(n - silentWakeAt.count + 1) * 300
    }
    /// A route that replaced one that carried sound, and has not carried any itself: silent from its first moment
    /// although its app plays. Every new route is silent for a moment, so not at 0.1 s; but it is a fault and not an
    /// app that went quiet, so sooner and more often than the sparse schedule: after 1, 3, 7 and 15 s, then 31 s …
    /// (VM, fix round 24 Dec: a route built while the machine starved stayed silent for a minute.)
    static let rebuiltWakeAt: [Double] = [1, 3, 7, 15]
    static func rebuiltWakeDue(_ n: Int) -> Double { n < rebuiltWakeAt.count ? rebuiltWakeAt[n] : slowWakeDue(n - rebuiltWakeAt.count + 2) }
    /// Apps one of whose routes has carried sound (kept while the app is wanted or parked: also across a route that
    /// was let go while the engine held still).
    private var heardApps: Set<String> = []

    /// E4 (a): the events on OUR IO that can leave a tap deaf: skipped cycles, or an overload notice. (Round 3: zeros
    /// in the app's sound, a "dropout", are NOT such an event: sound with gaps of its own looks exactly like that.)
    /// false: the change is the tap's own doing (a wake skips a cycle or two) and nothing more is to be judged now.
    private func noteIOEvents(_ w: inout Watch, _ r: EngineRoute, now: Date) -> Bool {
        let pr = r.processor
        let skips = pr.skips, overloads = r.overloads
        guard skips != w.seenSkips || overloads != w.seenOverloads else { return true }
        w.seenSkips = skips; w.seenOverloads = overloads
        // changing the tap's mute behaviour (a wake) skips a cycle or two itself: not a new event
        if now.timeIntervalSince(w.lastToggle) < 0.5 { return false }
        // Fix round v2-3 (soak C5): a busy machine skips cycles again and again. Within a burst (skips less than 4 s
        // apart, silent since) what was known at its first skip holds, and every busy moment starts the wakes again.
        // (the same while another event's run is on: a new route that is silent from its first moment on a machine
        // that keeps skipping stays "silent since it was built")
        let inBurst = now.timeIntervalSince(w.skippedAt) < 4 && pr.zeroFrames > 0 && w.hadSignalBeforeSkip
        if !inBurst {
            w.burstStart = now
            w.hadSignalBeforeSkip = pr.zeroFrames < Int(pr.sampleRate * 0.5) && pr.sawSignal
            w.rebuiltForSilence = false
            w.eventKind = .skip
            w.wakesSinceEvent = 0
        }
        w.skippedAt = now
        w.wokeAt = nil
        w.resumedAt = now
        w.soundSince = nil   // a break in the sound (1c)
        return true
    }

    /// Is this route inside a run of kind (a): silent since an event that can leave a tap deaf, having carried sound
    /// right before it?
    private func inEventRun(_ w: Watch, _ r: EngineRoute, now: Date) -> Bool {
        let pr = r.processor
        guard pr.zeroFrames > 0, w.hadSignalBeforeSkip, now.timeIntervalSince(w.skippedAt) < 4 else { return false }
        let silentFor = Double(pr.zeroFrames) / pr.sampleRate
        switch w.eventKind {
        case .skip:
            // the silence began during the burst of skipped cycles (an app paused later is left to the slow path)
            return silentFor <= now.timeIntervalSince(w.burstStart) + 1.0 && silentFor >= now.timeIntervalSince(w.skippedAt) - 0.5
        case .rebuild:
            return !pr.sawSignal   // silent from its first moment
        case .stall, .resumed:
            return w.silentSince.map { $0 <= w.burstStart.addingTimeInterval(0.5) } ?? true
        }
    }

    /// Deaf taps. After Core Audio skips IO cycles (an overload, CPU starvation, the machine pausing), after the sound
    /// service was stuck, after the app's processes were stopped, or in a freshly built route, a process tap can
    /// run and hand over only digital silence, for good; nothing Core Audio reports tells such a tap from an app that
    /// plays silence. Changing the tap's mute behaviour ("a wake") brings it back at once and is inaudible.
    ///
    /// Round 3 (E4, I5): SILENCE IS NOT A DEAF TAP. Until now any silence of an app that had played was woken after
    /// 0.1 and 1 s, and a short gap in its sound was re-armed: an app with sounds now and then (a metronome, a
    /// game, a chat app's blips) cost five new taps after every sound and was then let go, about 190 taps an hour.
    /// A wake is now made only:
    ///  (a) right after an event that is known to leave taps deaf (see `noteIOEvents`, the stall, a rebuild), for a
    ///      route that carried sound right before it. That run keeps part 2's pacing (0.6, 1.2, 2.5, 5 s) and its
    ///      let-go, and every wake of it is booked to the route's own allowance (E3). A route whose sound has
    ///      gaps of its own gets ONE wake per event and is not let go.
    ///  (b) on the slow path (silent with its output running, the app known to make sound): first after 30 s, and
    ///      every wake that did not bring sound back within half a second doubles the wait (10 minutes at most).
    ///      Never let go or set aside for it. That is about six wakes an hour at the very most.
    /// An app that stopped its output (paused), or whose processes are stopped (SIGSTOP) or use no CPU, is not touched.
    private func checkDeafTaps(now: Date) {
        for (b, r) in routes {
            var w = watch[b] ?? Watch()
            let pr = r.processor
            if !noteIOEvents(&w, r, now: now) { watch[b] = w; continue }
            let silentFor = Double(pr.zeroFrames) / pr.sampleRate
            if pr.sawSignal { w.heardBefore = true; heardApps.insert(b) }
            // 1d: this route is about to be replaced (another output is being gathered). It is not woken any more
            // (VM: four old taps were woken, 12 operations, a third of a second before their routes went). And if it
            // has gone silent while its speaker is still there, its app has already moved to the new main output:
            // nothing is left to wait for, the build is made now (waiting would only be silence).
            if pr.zeroFrames > 0, let g = wantedOutputs[b], g.gathered, !outputsSettled(b, now),
               plans[b].map({ $0.needsRebuild(from: r.plan) }) ?? false {
                if silentFor >= 0.1, !r.realOutputUIDs.contains(where: { !isDeviceAlive($0) }), running(r) {
                    wantedOutputs[b] = (g.uids, false)
                }
                watch[b] = w
                continue
            }
            if pr.zeroFrames == 0 {
                // sound. Did a silence of its own just end by itself (no wake of ours inside it)?
                if let since = w.silentSince, now.timeIntervalSince(since) >= 0.3, w.lastToggle < since {
                    w.ownGaps.append(now); w.ownGapLengths.append(now.timeIntervalSince(since))
                    while let first = w.ownGaps.first, now.timeIntervalSince(first) > 600 || first > now || w.ownGaps.count > 8 {
                        w.ownGaps.removeFirst(); w.ownGapLengths.removeFirst()
                    }
                }
                w.silentSince = nil
                // (b): a slow wake is only "what it took" when the sound is back within half a second of it
                if let q = w.quietWakeAt {
                    if now.timeIntervalSince(q) <= 0.5, pr.signalBuffers > w.signalAtWake { w.quiet.helped() } else { w.quiet.didNotHelp() }
                    w.quietWakeAt = nil
                }
                // 1c: five seconds of sound without a break end the run of wakes
                if w.soundSince == nil { w.soundSince = now }
                if w.pacer.wakes > 0, now.timeIntervalSince(w.soundSince!) >= WakePacer.soundResets { w.pacer.soundHeld() }
                w.stopped = false; watch[b] = w; continue
            }
            if w.silentSince == nil { w.silentSince = now }
            w.soundSince = nil
            if let q = w.quietWakeAt, now.timeIntervalSince(q) > 0.5 { w.quiet.didNotHelp(); w.quietWakeAt = nil }
            let quietClock = now.timeIntervalSince(w.silentSince!)
            // round 4: a stopped app (SIGSTOP, no CPU used for a second) is silent because it does not run: never woken
            let src = r.sourceSample()
            if w.source.update(allStopped: src.allStopped, cpu: src.cpu, at: now) {
                if !w.stopped {
                    w.stopped = true; w.soundBeforeStall = pr.sawSignal
                    Log.info("watchdog: \(b) is stopped (its processes do not run); not waking its tap")
                }
                watch[b] = w; continue
            }
            if w.stopped {
                // after a SIGCONT the tap hands over silence until it is woken (VM: with the first wake at 0.1 s the
                // sound came back at 0.6 s): an event of kind (a)
                w.stopped = false
                w.event(.resumed, soundBefore: w.soundBeforeStall, skips: pr.skips, overloads: r.overloads, at: now)
                Log.info("watchdog: \(b) runs again")
            }
            if inEventRun(w, r, now: now) {
                // our own IO since the wake: still skipping, or running well under real time -> the machine is still too
                // busy, and a rebuild (a new aggregate and tap, with its own hole) would only add silence: wake again
                let ranSinceWake = Double(pr.processedFrames &- w.framesAtWake) / pr.sampleRate
                let busy = w.wokeAt.map { pr.skips != w.skipsAtWake || ranSinceWake < 0.8 * now.timeIntervalSince($0) } ?? false
                // every new route is silent for a moment: its first wake comes a second after its silence began
                // Round 3c (VM, the mild form: 17 wakes in 30 beeps): an app whose processes "run again" (a helper that
                // starts to beep) is silent at that very tick, its sound is on its way. A wake for "its app ran again"
                // waits until the silence has lasted 0.3 s past that moment; a tap that really went deaf over a
                // stopped app is woken then (0.2 s later than before).
                let settled = w.eventKind != .resumed || now.timeIntervalSince(w.burstStart) >= 0.3
                let silentEnough = w.eventKind == .rebuild ? quietClock >= 1.0 : (settled && silentFor > max(0.08, w.ownGapAllowance))
                // sound with gaps of its own: one wake per event, never let go (when in doubt, do nothing)
                let onlyOne = w.gappy && w.wakesSinceEvent >= 1
                if !onlyOne, w.wokeAt == nil || (busy && now.timeIntervalSince(w.wokeAt!) > 0.6) || w.eventKind == .rebuild, silentEnough, running(r) {
                    // 1c: the gap between the wakes of one run grows; after the fifth the route is let go instead
                    switch w.pacer.ask(now: now) {
                    case .wait:
                        // Silence is not the price of the growing gaps. When the next wake is not due yet, this run
                        // of wakes began `letGoAfter` ago (so at least two were made) and nothing has come through
                        // for a second by the clock, the route is let go now and not after the fifth wake.
                        // (A new route that is silent from its first moment: only while the Mac is too busy.)
                        if Self.letGoAfter > 0, Self.watchdogActs, !w.gappy, w.pacer.wakes >= 2,
                           now.timeIntervalSince(w.pacer.began) >= Self.letGoAfter, quietClock >= 1,
                           w.eventKind != .rebuild || tooBusyNow {
                            letGo(b, r, why: "still silent \(String(format: "%.1f", now.timeIntervalSince(w.pacer.began))) s and \(w.pacer.wakes) wakes after the Mac became too busy", speakerGone: false,
                                  hold: now.addingTimeInterval(WakePacer.letGoFor))
                            continue
                        }
                    case .letGo:
                        if Self.watchdogActs, !w.gappy {
                            letGo(b, r, why: "still silent after \(w.pacer.wakes) wakes while the Mac is too busy", speakerGone: false,
                                  hold: now.addingTimeInterval(WakePacer.letGoFor))
                            continue
                        }
                    case .wake:
                        if busy { Log.info("watchdog: \(b) still silent while the Mac is too busy; waking again instead of rebuilding") }
                        w.wokeAt = now; w.lastToggle = now; w.signalAtWake = pr.signalBuffers; w.silenceAtWake = silentFor; w.slowWake = false
                        w.skipsAtWake = pr.skips; w.framesAtWake = pr.processedFrames
                        w.pacer.woke(now: now)
                        w.wakesSinceEvent += 1
                        Log.error("watchdog wake \(b): silent \(String(format: "%.2f", silentFor)) s right after \(w.eventKind == .skip ? "skipped IO cycles" : w.eventKind == .rebuild ? "it was built" : w.eventKind == .stall ? "the sound service was stuck" : "its app ran again") (wake \(w.pacer.wakes) of this run)\(Self.watchdogActs ? "" : " (watchdog off: not acting)")")
                        if Self.watchdogActs {
                            charge(b, 3, now: now)   // E3: the route's own cost
                            wakeRoute(b, r)
                        }
                    }
                } else if w.eventKind == .skip, let t = w.wokeAt, !busy, !w.rebuiltForSilence, !w.gappy, now.timeIntervalSince(t) > 0.6, silentFor > 0.6, running(r) {
                    // waking did not help: a new route, made before the old one goes
                    w.rebuiltForSilence = true
                    watch[b] = w
                    if Self.watchdogActs, mayMend(b, now: now) {
                        if let e = repairs.begin(b, problem: "went silent when the Mac was briefly too busy", at: now) { onRouteEvent?(e) }
                        rebuild(b, breakFirst: false, reason: "silent after skipped IO cycles, waking did not help")
                    }
                    continue
                }
            } else if pr.sawSignal || w.heardBefore || heardApps.contains(b) {
                // (b) the slow path. `heardBefore`: this route replaced one that carried sound.
                // A new route that stays silent on a Mac that is still too busy is not left like that: woken at least
                // twice, still nothing, `letGoAfter` since the first wake: let go again for 30 s (part 2, t24).
                if !pr.sawSignal, w.hadSignalBeforeSkip, w.eventKind == .rebuild, Self.letGoAfter > 0, Self.watchdogActs, !w.gappy, tooBusyNow,
                   w.pacer.wakes >= 2, now.timeIntervalSince(w.pacer.began) >= Self.letGoAfter, running(r) {
                    letGo(b, r, why: "silent since it was built \(String(format: "%.1f", now.timeIntervalSince(r.builtAt))) s ago (\(w.pacer.wakes) wakes) while the Mac is too busy", speakerGone: false,
                          hold: now.addingTimeInterval(WakePacer.letGoFor))
                    continue
                }
                // silence counted from when the app last ran again, if that was later than the silence began
                let quietFor = min(quietClock, now.timeIntervalSince(w.resumedAt))
                if w.quietWakeAt == nil, w.quiet.due(silentFor: quietFor, now: now), running(r) {
                    w.quiet.woke(now: now); w.quietWakeAt = now
                    w.wokeAt = now; w.lastToggle = now; w.signalAtWake = pr.signalBuffers; w.slowWake = true; w.silenceAtWake = silentFor
                    w.skipsAtWake = pr.skips; w.framesAtWake = pr.processedFrames
                    Log.info("watchdog: \(b) silent \(String(format: "%.0f", quietFor)) s with its output running; waking its tap (the next such wake not before \(Int(w.quiet.wait)) s of silence)")
                    if Self.watchdogActs { wakeRoute(b, r) }
                }
            }
            watch[b] = w
        }
    }

    private func watchdog(now: Date) {
        // after a long gap (the Mac slept, the whole machine stalled) judge nothing: start counting again
        let gap = now.timeIntervalSince(lastWatch)
        lastWatch = now
        for e in repairs.expire(now: now, live: Set(routes.keys)) {
            Log.error("watchdog: \(e.bundleID) set up again; its sound was not heard back yet (counted anyway)")
            onRouteEvent?(e)
        }
        for (b, r) in routes {
            var w = watch[b] ?? Watch()
            let pk = r.processor.takeWatchPeaks()
            let cycles = r.processor.cycles
            let running = pk.input == 0 ? r.isSourceRunning() : true
            let speakerGone = r.realOutputUIDs.contains(where: { !isDeviceAlive($0) })
            // both were questions to the sound service: if it made us wait, their answers are not used (see `fresh`)
            guard fresh() else { watch[b] = w; cutShort("the watchdog's look at \(b)"); return }
            var sample = String(format: "%d/%.4f/%.4f/%d/%d/%d/%d", cycles - max(0, w.lastCycles), pk.input, pk.written, running ? 1 : 0, r.overloads, r.processor.skips, r.processor.dropouts)
            if Self.trace != nil { sample += String(format: "/%.0f/%u/%@", r.processor.lastInputSampleTime, r.processor.lastInputFlags, r.tapInfo()) }
            recent[b, default: []].append(sample)
            if recent[b]!.count > 8 { recent[b]!.removeFirst() }
            if let t = Self.trace {
                t.write(Data(String(format: "%.2f %@ %@\n", now.timeIntervalSince1970, b, sample.replacingOccurrences(of: "/", with: " ")).utf8))
            }
            // The player can return a little before the first buffer arrives. Time we know
            // it was idle must not count as time waiting for that buffer in either guard.
            let needsSound = running && plans[b] != nil
            if !needsSound, notDelivering[b] != nil { notDelivering[b] = now }
            if cycles != w.lastCycles || gap > 1 || !needsSound { w.lastCycles = cycles; w.lastMove = now }
            let age = now.timeIntervalSince(r.builtAt)
            let gainOn = r.plan.gain > 0.01 && r.plan.outputs.contains { $0.gain > 0.01 }

            var problem: String?
            var breakFirst = false
            if speakerGone {
                problem = "its speaker went away"; breakFirst = true
            } else if needsSound, age > 1.5, now.timeIntervalSince(w.lastMove) > 1.0 {
                // A helper can also exit just after tap creation, before even one IO cycle.
                // Like muteGuard, only mend a motionless route if a player needs it.
                problem = "its sound stopped moving"
            } else if pk.input > 0.001 && pk.written == 0 && gainOn {
                if w.noOutputSince == nil { w.noOutputSince = now }
                if now.timeIntervalSince(w.noOutputSince!) > 1 { problem = "its sound did not reach the speaker" }
            } else {
                w.noOutputSince = nil
            }

            // sound came back after a wake or a rebuild for silence: that was a real repair. Only sound that arrived
            // after the wake counts (the meter can still hold a peak from before it).
            let freshSound = pk.input > 0 && r.processor.zeroFrames == 0
            // a route rebuilt for silence: counted once it has sound again (RepairLedger, also after a timeout)
            if let e = repairs.observe(b, freshSound: freshSound && r.processor.signalBuffers > 2, at: now) {
                Log.error("watchdog: \(b) has sound again (set up again)")
                onRouteEvent?(e)
                w.rebuiltForSilence = false
            }
            if freshSound, let t = w.wokeAt, r.processor.signalBuffers > w.signalAtWake + 2 {
                // only when the sound came back right after our wake: an app that simply started playing again later is not ours to claim
                if now.timeIntervalSince(t) < 0.6 {
                    Log.error("watchdog: \(b) has sound again (\(w.slowWake ? "woken while it played silence" : "woken"))")
                    let lost = w.silenceAtWake + now.timeIntervalSince(t)
                    // A slow wake is not reported: a silent app that is still "playing" (paused in a way that keeps its
                    // output running, or stopped) cannot be told apart from a deaf tap, so no History line is claimed.
                    if !w.slowWake {
                        onRouteEvent?(RouteEvent(bundleID: b, problem: "went silent when the Mac was briefly too busy",
                                                 fixed: true, date: now, quick: lost < 0.75))
                    }
                }
                w.wokeAt = nil; w.slowWake = false
            }
            if pk.input > 0, problem == nil, let old = problems[b] {
                problems[b] = nil
                Log.error("watchdog: \(b) works again (\(old))")
                onRouteEvent?(RouteEvent(bundleID: b, problem: old, fixed: true, date: now))
            }

            if let problem {
                if problems[b] == nil {
                    problems[b] = problem
                    Log.error("watchdog: \(b) \(problem); setting it up again")
                    onRouteEvent?(RouteEvent(bundleID: b, problem: problem, fixed: false, date: now))
                }
                if now.timeIntervalSince(w.lastFix) >= 1 {
                    w.lastFix = now; w.lastCycles = -1; w.lastMove = now; w.noOutputSince = nil
                    watch[b] = w
                    rebuild(b, breakFirst: breakFirst, reason: problem)
                    continue
                }
                watch[b] = w
                continue
            }
            if problems[b] != nil, pk.input == 0, cycles > 0 {
                // the route runs again; the app may simply be quiet now
                let old = problems[b]!
                problems[b] = nil
                onRouteEvent?(RouteEvent(bundleID: b, problem: old, fixed: true, date: now))
            }
            watch[b] = w
        }
    }

    /// How a deaf tap is woken (VM experiments, fix round 3): `toggle` switches the tap between muted and
    /// muted-when-tapped (never unmuted), `retap` puts a new muted tap into the same aggregate, `rebuild` makes a new
    /// route before the old one goes. SOUNDMAP_WAKE picks one for measurements.
    static let wakeMethod = ProcessInfo.processInfo.environment["SOUNDMAP_WAKE"] ?? "retap"
    /// See `checkDeafTaps`. SOUNDMAP_LETGO_AFTER=<seconds> changes it for VM comparisons; 0 = only after the fifth wake.
    static var letGoAfter: TimeInterval = ProcessInfo.processInfo.environment["SOUNDMAP_LETGO_AFTER"].flatMap(Double.init) ?? 2.5
    /// "Is the app playing?" asked of the sound service, and only believed if the service answered promptly.
    private func running(_ r: EngineRoute) -> Bool { r.isSourceRunning() && fresh() }
    /// false: the wake could not be made (the sound service refused the new tap).
    @discardableResult
    private func wakeRoute(_ b: String, _ r: EngineRoute) -> Bool {
        guard fresh() else { return false }
        Log.info("tap wake (\(Self.wakeMethod)) \(b)")
        switch Self.wakeMethod {
        case "rebuild": if let plan = plans[b] { build(plan) }
        // C4: the old tap goes once the new one has run for half a second, not in this call
        case "retap":
            guard let later = r.retap() else { return false }
            destroyLater(b, successor: r, later)
        default: r.wake()
        }
        return true
    }

    private func rebuild(_ b: String, breakFirst: Bool, reason: String) {
        // cycles/input peak/written peak/running output/overloads/skips, every 0.25 s, oldest first
        Log.error("watchdog repair \(b): \(reason); signal before: \((recent[b] ?? []).joined(separator: " "))\(Self.watchdogActs ? "" : " (watchdog off: not acting)")")
        guard Self.watchdogActs, let plan = plans[b], fresh() else { return }
        let nowR = clock()
        // round 3: mending is the route's own cost (E3), and goes through the same limits as every build
        guard breakFirst || mayMend(b, now: nowR) else { return }
        if breakFirst {
            routes[b]?.releaseOutput()   // keep the muted tap until the new route exists
            // 1d: its speaker went away. The plan that names another speaker is on its way from the controller (or has
            // just come and is still being gathered): the one build is made then, not one now onto the dead speaker
            // and another in a moment.
            // If no other speaker has been named after `waitForPlan` (2 s), it is built anyway, as it always was: that
            // fails, and the app shows that its speaker is not there (with the usual retries).
            let now = clock()
            if plan.outputUIDs.contains(where: { !isDeviceAlive($0) }) || !outputsSettled(b, now) {
                let since = speakerGoneAt[b] ?? now
                speakerGoneAt[b] = since
                if now.timeIntervalSince(since) < Self.waitForPlan { return }
            }
            guard mayMend(b, now: nowR) else { return }
        } else {
            charge(b, 4, now: nowR)
        }
        buildPacer.built(now: nowR)
        build(plan)   // make before break: the old route plays until the new one runs
    }

    /// PIDs of every process Soundmap holds a tap on now (routes and parked taps). The guardian process un-mutes these
    /// if Soundmap dies without letting go (fix round v2-1, H2).
    public func tappedPIDs() -> [Int32] {
        var out = Set<Int32>()
        for r in Array(routes.values) + Array(parked.values) { for p in r.sourcePIDs() { out.insert(p) } }
        return out.sorted()
    }

    /// E1 (I4): everything of ours goes, the plans too, and nothing is built until `apply` is called again.
    public func stopAll() {
        destroyAllRoutes()
        forgetPlans()
        if state != .permissionMissing { state = .off }
    }

    /// E6: the sound service is a new process. Our taps and aggregates died with it; their numbers may belong to
    /// someone else's device by now (a person's own Multi-Output Device). They are forgotten, not destroyed.
    public func serviceRestarted() {
        Log.error("engine: the sound service is a new process; forgetting \(routes.count + parked.count) routes without asking for their destruction")
        doomed.removeAll()   // (their closures would destroy old object numbers)
        for r in routes.values { r.forget() }
        for r in parked.values { r.forget() }
        routes.removeAll(); parked.removeAll(); problems.removeAll(); watch.removeAll()
        listener?.forget(); listener = nil; listening = [:]
        forgetPlans()
        if state != .permissionMissing { state = .off }
    }

    private func forgetPlans() {
        halted = true
        plans = [:]; applyPending = false
        handWishes.removeAll(); retries.removeAll(); gonePlayers.removeAll(); heldUntil.removeAll(); wantedOutputs.removeAll(); speakerGoneAt.removeAll()
        notDelivering.removeAll(); cyclesSeen.removeAll(); seenSince.removeAll(); given.removeAll(); countedPlaying.removeAll(); earlyAddAt.removeAll(); errors.removeAll(); speakerMissing.removeAll()
        lingering.removeAll(); toListenTo.removeAll()
        heard.removeAll(); heardApps.removeAll()
        // (apps that are set aside stay set aside, and what was counted stays counted: switching the engine off and
        // on is not a way round the limits)
    }

    /// Every route, every parked tap and everything still waiting to be destroyed: apps play on their own again.
    private func destroyAllRoutes() {
        destroyDoomed()
        for r in routes.values { r.destroy() }
        for r in parked.values { r.destroy() }
        routes.removeAll(); parked.removeAll(); problems.removeAll(); watch.removeAll()
        listener?.destroy(); listener = nil; listening = [:]
    }

    /// Holding still must never mean silence. While calm the engine neither rebuilds nor wakes, so
    ///  - a route whose speaker went away, and
    ///  - a route whose tap has handed over nothing for a second although its app plays (a deaf tap)
    /// would stay silent for up to a minute. Such a route is let go instead (teardown is allowed while calm): the app
    /// plays on the Mac's own output, not through Soundmap, until the engine carries on and routes it again.
    /// Measured in the VM (2-hour run, the host starved for a quarter of an hour): the watchdog's own wakes filled the
    /// budget four times, and each calm then left the music silent for 53 to 61 seconds. (4 times a second while calm.)
    private func letGoWhileCalm(now: Date) {
        for (b, r) in routes {
            var why: String?
            let gone = r.realOutputUIDs.contains(where: { !isDeviceAlive($0) })
            guard fresh() else { return }
            if gone {
                why = "its speaker went away"
            } else {
                var w = watch[b] ?? Watch()
                let pr = r.processor
                if pr.sawSignal { w.heardBefore = true; heardApps.insert(b) }
                if heardApps.contains(b) { w.heardBefore = true }
                _ = noteIOEvents(&w, r, now: now)
                if pr.zeroFrames == 0 { w.silentSince = nil } else if w.silentSince == nil { w.silentSince = now }
                let quietClock = w.silentSince.map { now.timeIntervalSince($0) } ?? 0
                // a stopped or paused app is silent because it does not play: left alone (as the watchdog does)
                let src = r.sourceSample()
                let stopped = w.source.update(allStopped: src.allStopped, cpu: src.cpu, at: now)
                // Round 3 (I5): only a silence that began at an event which leaves taps deaf (E4 a) is taken for a
                // deaf tap. No wake may be made while the engine holds still, so that route is let go instead.
                // Any other silence may be the app's own: nothing is done.
                let deaf = inEventRun(w, r, now: now) && !w.gappy
                watch[b] = w
                if deaf, quietClock >= Self.letGoAfterSilence, !stopped, running(r) { why = "it has been silent for \(String(format: "%.1f", quietClock)) s although its app plays" }
            }
            guard let why else { continue }
            letGo(b, r, why: "\(why) while the engine holds still", speakerGone: gone, hold: nil)
        }
    }
    static let letGoAfterSilence: TimeInterval = 1.0

    /// Parked taps of apps whose processes have gone (every 2 s).
    private func dropGoneParked() {
        for (b, r) in parked {
            let gone = !r.processesAlive()
            guard fresh() else { return }
            guard gone else { continue }
            r.destroy(); parked[b] = nil
            if plans[b] == nil { heardApps.remove(b) }   // a later start of the app is a new app to the watchdog
            Log.info("parked route \(b) removed: the app has gone")
        }
    }

    /// VM tests: break one app's route on purpose the way an IO stall would (`stall`), or mute its tap input (`deaf`).
    public func debugBreak(_ bundleID: String, how: String) {
        beginStep()
        guard let r = routes.first(where: { $0.key == bundleID || $0.key.hasSuffix(bundleID) })?.value else { return }
        Log.info("debug: breaking \(r.plan.bundleID) (\(how))")
        // round 3 (I3): the test hook is counted like everything else and cannot go on for ever: at twice the minute's
        // limit it is refused (it has to be able to push the engine into its calm, that is what the tests use it for)
        if ["wake", "retap", "rebuild"].contains(how), halted || ops.inWindow(clock()) >= 2 * EngineOps.limit {
            Log.error("debug: refused (\(halted ? "the engine is off" : "twice the minute's limit is reached"))")
            return
        }
        if how == "wake" {
            // the same bookkeeping as a watchdog wake: its own short gap is not a new dropout
            var w = watch[r.plan.bundleID] ?? Watch(); w.lastToggle = clock(); w.lastRearm = clock(); watch[r.plan.bundleID] = w
            wakeRoute(r.plan.bundleID, r); return
        }
        if how == "toggle" { r.wake(); return }
        if how == "retap" { if let later = r.retap() { destroyLater(r.plan.bundleID, successor: r, later) }; return }
        if how == "rebuild" { if let plan = plans[r.plan.bundleID], aside[r.plan.bundleID] == nil { build(plan) }; return }
        if how == "stall" { r.debugStopIO() } else { r.processor.debugDeaf = true }
    }

    /// For tests in the VM: sample rate and layout of each live route, then the counters (C6).
    public func debugDescription() -> String {
        (routes.values.map(\.describe).sorted() + ["ops: \(ops.line(now: clock())) waitingToGo=\(doomed.count) parked=\(parked.count) retries=\(retries.mapValues(\.failures)) staleSteps=\(staleSteps) letGo=\(letGoCount) held=\(heldUntil.keys.sorted())"])
            .joined(separator: "\n")
    }

    // test access
    var liveRouteIDs: [String] { routes.keys.sorted() }
    var parkedRouteIDs: [String] { parked.keys.sorted() }
    func liveRoute(_ b: String) -> EngineRoute? { routes[b] }
}

public struct EngineError: Error, CustomStringConvertible {
    public var description: String
    /// E3: no tap was requested because the players are gone, even if their idle parent remains.
    public var processesGone = false
    init(_ what: String, _ st: OSStatus) { description = "\(what) failed (\(CA.fourCC(st)))" }
    init(_ what: String) { description = what }
    static let gone: EngineError = { var e = EngineError("its audio processes have gone"); e.processesGone = true; return e }()
}

/// One app's live route.
final class AppRoute: EngineRoute {
    private(set) var plan: RoutePlan
    /// C6: every tap / aggregate made or destroyed and every description set is reported to the engine's budget
    private let note: (EngineOps.Kind) -> Void
    /// C1: the processes the tap(s) listen to now. May be behind `plan.processObjectIDs` (see `ProcessListPacer`).
    private(set) var tappedObjects: [UInt32]
    private var pacer = ProcessListPacer()
    /// a process object's PID never changes: asked once
    private var pidCache: [UInt32: Int32] = [:]
    /// The tap(s): one stereo mixdown, or one tap per device stream the app plays to (fix round v2-3)
    private var taps: [(id: AudioObjectID, desc: CATapDescription)] = []
    var tapID: AudioObjectID { taps.first?.id ?? AudioObjectID(kAudioObjectUnknown) }
    private(set) var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    let processor: RouteProcessor
    private(set) var layouts: [OutputLayout] = []
    private(set) var inputInfo = ""
    /// Core Audio reported an IO overload on this route's aggregate (count; read by the watchdog). Counted on the
    /// listener queue, read on the engine queue.
    private let overloadCount = LockedCounter()
    var overloads: Int { overloadCount.value }
    private var overloadListener: AudioObjectPropertyListenerBlock?
    var hasIO: Bool { procID != nil && aggregateID != kAudioObjectUnknown }
    var ioCycles: Int { processor.cycles }
    var describe: String {
        "\(plan.bundleID): agg=\(aggregateID) tap=\(tapID) sr=\(processor.sampleRate) in=\(inputInfo) out=\(layouts.map { $0.buffers.map(\.channels) }) procs=\(tappedObjects.count)/\(plan.processObjectIDs.count)"
    }
    /// The devices actually used (aggregates and Multi-Output Devices replaced by their sub-devices)
    let realOutputUIDs: [String]
    /// realOutputUIDs index -> plan.outputs index
    private let outputMap: [Int]
    /// realOutputUIDs index -> surround 5.1 channel map from the device's preferred layout
    private var surroundMaps: [[Int]] = []
    let builtAt = Date()

    /// What the tap listens to. Fix round v2-2 (H3-mono): an app that plays to one multichannel device is tapped on that
    /// device's stream (all its channels at full level) and folded to stereo by `ChannelFold`. Fix round v2-3 (F2): an
    /// app that plays to several devices gets one tap per device stream, each at its own full level (folded when it
    /// has more than two channels), summed; Core Audio's mixdown of several devices could not be set right with one
    /// gain. One 2-channel device (or not playing yet) keeps the stereo mixdown.
    struct DeviceStream: Equatable { let uid: String; let channels: Int }
    enum Source: Equatable, CustomStringConvertible {
        case mixdown
        case devices([DeviceStream])
        var description: String {
            guard case .devices(let ds) = self else { return "stereo mixdown" }
            return ds.map { "\($0.channels)-channel stream of \($0.uid)" }.joined(separator: " + ")
        }
    }
    let source: Source
    /// Per tap: the fold to stereo (nil: a 1- or 2-channel stream, taken as it is)
    private let folds: [ChannelFold?]
    private let foldStates: UnsafeMutablePointer<ChannelFold.State>
    /// Sum of all taps (foldL/R) and one tap's fold (partL/R)
    private let foldL: UnsafeMutablePointer<Float>, foldR: UnsafeMutablePointer<Float>
    private let partL: UnsafeMutablePointer<Float>, partR: UnsafeMutablePointer<Float>

    /// Where the app's processes play now: one device with more than two channels on its first stream, or several
    /// devices -> their streams; one 1- or 2-channel device -> the mixdown; nowhere yet -> nil (unknown).
    static func currentSource(_ objects: [UInt32]) -> Source? {
        CA.offMain()
        var devs = Set<AudioObjectID>()
        for o in objects { for d in CA.array(AudioObjectID(o), kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput, of: AudioObjectID.self) { devs.insert(d) } }
        guard !devs.isEmpty else { return nil }
        var streams: [DeviceStream] = []
        for d in devs {
            guard let uid = CA.string(d, kAudioDevicePropertyDeviceUID),
                  let first = CA.streamChannelCounts(d, scope: kAudioObjectPropertyScopeOutput).first,
                  first >= 1, first <= ChannelFold.maxChannels else { return .mixdown }
            streams.append(DeviceStream(uid: uid, channels: first))
        }
        if streams.count == 1 && streams[0].channels <= 2 { return .mixdown }
        return .devices(streams.sorted { $0.uid < $1.uid })
    }

    /// New tap descriptions for a source; the app is muted from the first moment (fix round 3).
    private static func tapDescriptions(for source: Source, objects: [UInt32], name: String) -> [CATapDescription] {
        let objs = objects.map { AudioObjectID($0) }
        let descs: [CATapDescription]
        switch source {
        case .mixdown: descs = [CATapDescription(stereoMixdownOfProcesses: objs)]
        case .devices(let ds): descs = ds.map { CATapDescription(processes: objs, deviceUID: $0.uid, stream: 0) }
        }
        for d in descs {
            d.uuid = UUID()
            d.name = name
            d.isPrivate = true
            d.muteBehavior = .muted
        }
        return descs
    }

    /// Creates the taps for `descs`; all or none.
    private static func createTaps(_ descs: [CATapDescription], note: (EngineOps.Kind) -> Void) -> (taps: [(id: AudioObjectID, desc: CATapDescription)], status: OSStatus) {
        CA.offMain()
        var made: [(id: AudioObjectID, desc: CATapDescription)] = []
        for d in descs {
            var tap = AudioObjectID(kAudioObjectUnknown)
            note(.tapCreate)
            let st = AudioHardwareCreateProcessTap(d, &tap)
            guard st == noErr, tap != kAudioObjectUnknown else {
                for m in made { note(.tapDestroy); AudioHardwareDestroyProcessTap(m.id) }
                return ([], st == noErr ? -1 : st)
            }
            made.append((tap, d))
        }
        return (made, noErr)
    }

    /// The plan's processes that still exist. The plan comes from a look that can be a fraction of a second old, and
    /// the sound service refuses a tap (or a process list) that names a process which has just gone. Found in the VM,
    /// fix round 24 Dec, with helpers that live 0.3 s: a wake's new tap was refused nine times in a row for that.
    private static func liveObjects() -> Set<AudioObjectID> {
        Set(CA.array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self))
    }

    /// The processes asked about "where does the app play": the playing ones when the plan knows them (a terminal
    /// with forty helper processes is not asked about each of them twice a second), else all.
    private var sourceObjects: [UInt32] {
        let playing = plan.playingObjectIDs.filter(plan.processObjectIDs.contains)
        return playing.isEmpty ? plan.processObjectIDs : playing
    }

    init(plan: RoutePlan, outputNow: Bool = true, note: @escaping (EngineOps.Kind) -> Void = { _ in }) throws {
        CA.offMain()
        self.plan = plan
        self.note = note
        tappedObjects = plan.processObjectIDs
        guard !plan.outputUIDs.isEmpty else { throw EngineError("no output device") }
        guard !plan.processObjectIDs.isEmpty else { throw EngineError("no process") }
        var real: [String] = [], map: [Int] = []
        for (i, uid) in plan.outputUIDs.enumerated() {
            for r in CA.realOutputs(forUID: uid) where !real.contains(r) { real.append(r); map.append(i) }
        }
        realOutputUIDs = real; outputMap = map

        // 1. the tap: the app's own multichannel stream, or a private stereo mix of its processes; the app itself is
        // muted from the first moment and for as long as the tap lives (fix round 3): it must never be heard on its own
        // output while Soundmap controls it, not even while our IO starts or stalls. ("Muted when tapped" let the app
        // through whenever our IO was not reading.) The price is a short hole when an app is first routed.
        let playingFirst = plan.playingObjectIDs.filter(plan.processObjectIDs.contains)
        var src = Self.currentSource(playingFirst.isEmpty ? plan.processObjectIDs : playingFirst) ?? .mixdown
        let tapName = "Soundmap-tap-\(plan.bundleID)"
        // E3: never a tap for a process that is gone. (In the replay of 23 Dec most of the 413 taps asked for were
        // refused ones for Terminal children that had already exited.) One question, before anything is made.
        let there = plan.tapObjects(stillIn: Self.liveObjects())
        guard !there.isEmpty else { throw EngineError.gone }
        var made = Self.createTaps(Self.tapDescriptions(for: src, objects: there, name: tapName), note: note)
        if made.status != noErr, src != .mixdown {
            Log.error("route \(plan.bundleID): no tap on the \(src) (\(CA.fourCC(made.status))); using the stereo mixdown")
            src = .mixdown
            made = Self.createTaps(Self.tapDescriptions(for: src, objects: there, name: tapName), note: note)
        }
        guard made.status == noErr, !made.taps.isEmpty else {
            let live = CA.array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self)
            Log.info("tap failed for objects \(plan.processObjectIDs); live process objects \(live)")
            throw EngineError("AudioHardwareCreateProcessTap", made.status)
        }
        taps = made.taps
        source = src
        func buffer() -> UnsafeMutablePointer<Float> {
            let b = UnsafeMutablePointer<Float>.allocate(capacity: RouteProcessor.maxFrames); b.initialize(repeating: 0, count: RouteProcessor.maxFrames); return b
        }
        foldL = buffer(); foldR = buffer(); partL = buffer(); partR = buffer()
        if case .devices(let ds) = src {
            folds = ds.map { d in
                guard d.channels > 2 else { return nil }
                return ChannelFold(labels: CA.deviceID(forUID: d.uid).map(SurroundMap.deviceLabels) ?? [], channels: d.channels)
            }
        } else { folds = [nil] }
        foldStates = .allocate(capacity: max(1, folds.count)); foldStates.initialize(repeating: ChannelFold.State(), count: max(1, folds.count))
        let tapList: [[String: Any]] = made.taps.map {
            [kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: CA.string($0.id, kAudioTapPropertyUID) ?? $0.desc.uuid.uuidString]
        }

        // 2. a private aggregate: the output device(s) + the tap
        var subs: [[String: Any]] = []
        for (i, uid) in real.enumerated() {
            subs.append([kAudioSubDeviceUIDKey: uid, kAudioSubDeviceDriftCompensationKey: i > 0])
        }
        let aggUID = "Soundmap-agg-\(UUID().uuidString)"
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Soundmap-\(plan.bundleID)",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceMainSubDeviceKey: real[0],
            kAudioAggregateDeviceClockDeviceKey: real[0],
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: subs,
            kAudioAggregateDeviceTapListKey: tapList,
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        note(.aggregateCreate)
        var st = AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg)
        guard st == noErr, agg != kAudioObjectUnknown else {
            for t in taps { note(.tapDestroy); AudioHardwareDestroyProcessTap(t.id) }
            taps = []
            // `processor` is not set yet, so deinit will not run: free the buffers here
            foldL.deallocate(); foldR.deallocate(); partL.deallocate(); partR.deallocate()
            foldStates.deinitialize(count: max(1, folds.count)); foldStates.deallocate()
            throw EngineError("AudioHardwareCreateAggregateDevice", st)
        }
        aggregateID = agg

        // 3. where each output device's channels are in the aggregate's buffer list
        let rate = CA.get(agg, kAudioDevicePropertyNominalSampleRate, default: Float64(48_000))
        processor = RouteProcessor(outputs: real.count, sampleRate: rate > 0 ? rate : 48_000)
        refreshSourceChannels(immediately: true)
        var index = 0
        for uid in real {
            let counts = CA.deviceID(forUID: uid).map { CA.streamChannelCounts($0, scope: kAudioObjectPropertyScopeOutput) } ?? []
            layouts.append(OutputLayout(buffers: counts.map { c in defer { index += 1 }; return (index, c) }))
        }
        surroundMaps = real.map { uid in
            let id = CA.deviceID(forUID: uid)
            let ch = id.map { CA.channelCount($0, scope: kAudioObjectPropertyScopeOutput) } ?? 2
            return SurroundMap.map(labels: id.map(SurroundMap.deviceLabels) ?? [], channels: ch)
        }
        let aggOut = CA.streamChannelCounts(agg, scope: kAudioObjectPropertyScopeOutput)
        if aggOut.count != index {
            Log.error("aggregate output streams \(aggOut) do not match sub-devices; sending everything to the first device")
            layouts = [OutputLayout(buffers: aggOut.enumerated().map { ($0.offset, $0.element) })]
                + Array(repeating: OutputLayout(buffers: []), count: max(0, real.count - 1))
        }
        let subInputBuffers = real.reduce(0) { n, uid in
            n + (CA.deviceID(forUID: uid).map { CA.streamChannelCounts($0, scope: kAudioObjectPropertyScopeInput).count } ?? 0)
        }
        let aggIn = CA.streamChannelCounts(agg, scope: kAudioObjectPropertyScopeInput)
        inputInfo = "aggIn=\(aggIn) subIn=\(subInputBuffers)"
        update(plan)

        // 4. the IO proc: tap in -> DSP -> every output device
        let proc = processor
        let lays = layouts
        let tapFirstBuffer = subInputBuffers   // tap streams come after the sub-devices' own input streams
        let folds = self.folds, states = foldStates, fL = foldL, fR = foldR, pL = partL, pR = partR
        let tapCount = taps.count
        let foldRate = processor.sampleRate
        let block: AudioDeviceIOBlock = { _, inInputData, inInputTime, outOutputData, inOutputTime in
            proc.lastInputSampleTime = inInputTime.pointee.mSampleTime
            proc.lastInputFlags = inInputTime.pointee.mFlags.rawValue
            proc.lastInputHostTime = inInputTime.pointee.mHostTime
            let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            let outList = UnsafeMutableAudioBufferListPointer(outOutputData)
            guard outList.count > 0 else { return }
            let o0 = outList[0]
            let frames = Int(o0.mDataByteSize) / (MemoryLayout<Float>.size * max(1, Int(o0.mNumberChannels)))
            if inOutputTime.pointee.mFlags.contains(.sampleTimeValid) { proc.noteCycleTime(inOutputTime.pointee.mSampleTime, frames: frames) }
            var l: UnsafePointer<Float>? = nil, r: UnsafePointer<Float>? = nil, stride = 1
            let ti = inList.count > tapFirstBuffer ? tapFirstBuffer : inList.count - 1
            if tapCount > 1 {
                // several device streams (F2, fix round v2-3): each at its own full level, folded if multichannel, summed
                let n = min(frames, RouteProcessor.maxFrames)
                fL.update(repeating: 0, count: n); fR.update(repeating: 0, count: n)
                for k in 0..<tapCount where tapFirstBuffer + k < inList.count {
                    let b = inList[tapFirstBuffer + k]
                    guard let d = b.mData else { continue }
                    let p = UnsafePointer(d.assumingMemoryBound(to: Float.self))
                    let ch = max(1, Int(b.mNumberChannels))
                    let m = min(n, Int(b.mDataByteSize) / (4 * ch))
                    if ch > 2, let fold = folds[k] {
                        fold.fold(p, channels: ch, frames: m, sampleRate: foldRate, state: &states[k], outL: pL, outR: pR)
                        for f in 0..<m { fL[f] += pL[f]; fR[f] += pR[f] }
                    } else if ch >= 2 {
                        for f in 0..<m { fL[f] += p[f * ch]; fR[f] += p[f * ch + 1] }
                    } else {
                        for f in 0..<m { fL[f] += p[f]; fR[f] += p[f] }
                    }
                }
                l = UnsafePointer(fL); r = UnsafePointer(fR); stride = 1
            } else if ti >= 0 && ti < inList.count, let d = inList[ti].mData {
                let p = UnsafePointer(d.assumingMemoryBound(to: Float.self))
                let ch = Int(inList[ti].mNumberChannels)
                if ch > 2, let fold = folds[0] {
                    let n = min(frames, RouteProcessor.maxFrames, Int(inList[ti].mDataByteSize) / (4 * ch))
                    fold.fold(p, channels: ch, frames: n, sampleRate: foldRate, state: &states[0], outL: fL, outR: fR)
                    l = UnsafePointer(fL); r = UnsafePointer(fR); stride = 1
                } else if ch >= 2 { l = p; r = p + 1; stride = ch }
                else {
                    l = p
                    if ti + 1 < inList.count, let d2 = inList[ti + 1].mData { r = UnsafePointer(d2.assumingMemoryBound(to: Float.self)) }
                }
            }
            proc.processInput(inL: l, inR: r, stride: stride, frames: frames)
            for (i, lay) in lays.enumerated() { proc.writeOutput(i, buffers: outList, layout: lay, frames: frames) }
            proc.endCycle(frames: frames)
        }
        var pid: AudioDeviceIOProcID?
        st = AudioDeviceCreateIOProcIDWithBlock(&pid, agg, nil, block)
        guard st == noErr, let pid else { destroy(); throw EngineError("AudioDeviceCreateIOProcIDWithBlock", st) }
        procID = pid
        // Only the tap is read: switch the output devices' own inputs (a headset mic, BlackHole's loopback) off,
        // so routing an app never opens a microphone or asks for Microphone access.
        if subInputBuffers > 0 && aggIn.count > subInputBuffers {
            Self.setInputStreamUsage(agg, pid, on: (0..<aggIn.count).map { $0 >= subInputBuffers })
        }
        processor.outputOn = false
        st = AudioDeviceStart(agg, pid)
        guard st == noErr else { destroy(); throw EngineError("AudioDeviceStart", st) }
        // wait (at most 0.15 s) until our IO runs; a route that replaces another one leaves its output off until
        // the old route has stopped writing (handOver), so the two are never heard together
        let waitUntil = Date().addingTimeInterval(0.15)
        while processor.cycles < 2 && Date() < waitUntil { usleep(1_000) }
        if outputNow { processor.outputOn = true }
        // overloads (the machine stalled, an IO cycle was skipped) can leave a tap handing over silence
        var oa = CA.address(kAudioDeviceProcessorOverload)
        let oc = overloadCount
        let ol: AudioObjectPropertyListenerBlock = { _, _ in oc.add() }
        if AudioObjectAddPropertyListenerBlock(agg, &oa, CoreAudioSystem.listenerQueue, ol) == noErr { overloadListener = ol }
        Log.info("route \(plan.bundleID) -> \(plan.outputUIDs)\(real != plan.outputUIDs ? " (plays on \(real))" : "") agg=\(agg) sr=\(rate) \(inputInfo) out=\(aggOut) tap=\(src)")
    }

    static func setInputStreamUsage(_ dev: AudioObjectID, _ proc: AudioDeviceIOProcID, on: [Bool]) {
        CA.offMain()
        let header = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \AudioHardwareIOProcStreamUsage.mStreamIsOn)!
        let size = header + MemoryLayout<UInt32>.size * on.count
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { raw.deallocate() }
        raw.storeBytes(of: UnsafeMutableRawPointer(unsafeBitCast(proc, to: OpaquePointer.self)), as: UnsafeMutableRawPointer.self)
        raw.storeBytes(of: UInt32(on.count), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        for (i, v) in on.enumerated() { raw.storeBytes(of: UInt32(v ? 1 : 0), toByteOffset: header + i * 4, as: UInt32.self) }
        var a = CA.address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        let st = AudioObjectSetPropertyData(dev, &a, 0, nil, UInt32(size), raw)
        if st != noErr { Log.info("input stream usage not set (\(CA.fourCC(st)))") }
    }

    /// Every 0.5 s (and when built): where does the app play now? Returns true when the route should be rebuilt on
    /// another source: the app moved to (or from) a multichannel device, twice in a row (fix round v2-2).
    /// With device-stream taps the level is exact (gain 1). The stereo mixdown is used for one 2-channel device (gain 1)
    /// and, only if a device-stream tap could not be made, as a fallback for a multichannel one: Core Audio hands stereo
    /// programme over at 2/N there (VM fix round v2-1), so that fallback keeps the N/2 gain.
    private var sourceMoved = false
    func takeSourceMoved() -> Bool { defer { sourceMoved = false }; return sourceMoved }
    func refreshSourceChannels() -> Bool { refreshSourceChannels(immediately: false) }
    @discardableResult
    func refreshSourceChannels(immediately: Bool) -> Bool {
        let objects = sourceObjects
        let now = Self.currentSource(objects)
        var n = 0
        for o in objects {
            for d in CA.array(AudioObjectID(o), kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput, of: AudioObjectID.self) {
                n = max(n, CA.channelCount(d, scope: kAudioObjectPropertyScopeOutput))
            }
        }
        var rebuild = false
        if let now, now != source { sourceMismatch += 1; sourceMoved = true; rebuild = sourceMismatch >= 2 } else { sourceMismatch = 0 }
        if rebuild { sourceMismatch = 0; Log.info("route \(plan.bundleID): the app now plays to the \(now.map { "\($0)" } ?? "?"), was \(source): rebuilding") }
        guard n > 0 else { return rebuild }
        let trim: Float = source == .mixdown ? Self.mixdownCompensation(deviceChannels: n) : 1
        if trim != processor.inputTrim {
            if sourceChannels != n { Log.info("route \(plan.bundleID): the app plays to a \(n)-channel device; mixdown level × \(trim)") }
            processor.setInputTrim(trim, immediately: immediately)
        }
        sourceChannels = n
        return rebuild
    }
    private var sourceMismatch = 0
    private(set) var sourceChannels = 0
    /// Gain that undoes Core Audio's stereo mixdown of an N-channel stream (2/N) for stereo programme.
    static func mixdownCompensation(deviceChannels n: Int) -> Float { n > 2 ? Float(n) / 2 : 1 }

    /// The PID behind a process object (asked once: it never changes).
    private func pid(of o: UInt32) -> Int32 {
        if let p = pidCache[o] { return p }
        let p: Int32 = CA.get(AudioObjectID(o), kAudioProcessPropertyPID, default: Int32(-1))
        if p > 0 { pidCache[o] = p }
        return p
    }

    /// PIDs of the tapped processes.
    func sourcePIDs() -> [Int32] {
        if pidCache.count > 4 * max(8, plan.processObjectIDs.count) { pidCache = pidCache.filter { plan.processObjectIDs.contains($0.key) } }
        return Set(plan.processObjectIDs + tappedObjects).compactMap { o in let p = pid(of: o); return p > 0 ? p : nil }.sorted()
    }

    /// VM traces: what Core Audio says about the tap right now (format rate, channels).
    func tapInfo() -> String {
        CA.offMain()
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var a = CA.address(kAudioTapPropertyFormat)
        let st = AudioObjectGetPropertyData(tapID, &a, 0, nil, &size, &asbd)
        let devs = plan.processObjectIDs.map { CA.array(AudioObjectID($0), kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput, of: AudioObjectID.self).count }
        return st == noErr ? "\(Int(asbd.mSampleRate))x\(asbd.mChannelsPerFrame)d\(devs)" : "fmt\(st)"
    }

    /// Core Audio says at least one of the app's processes is playing.
    /// The app's processes as the kernel sees them (round 4): all stopped? their summed CPU time.
    func sourceSample() -> (allStopped: Bool, cpu: UInt64) {
        var stopped = true, cpu: UInt64 = 0, n = 0
        for o in plan.processObjectIDs {
            let pid = pid(of: o)
            guard pid > 0 else { continue }
            n += 1
            if !SourceProcess.isStopped(pid: pid) { stopped = false }
            cpu &+= SourceProcess.cpuTime(pid: pid)
        }
        return (n > 0 && stopped, cpu)
    }

    /// Any of the app's Core Audio process objects still exists (the app still runs).
    func processesAlive() -> Bool {
        let live = Set(CA.array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self))
        return plan.processObjectIDs.contains { live.contains(AudioObjectID($0)) }
    }

    /// One question per process, the ones last seen playing first.
    func isSourceRunning() -> Bool {
        let playing = plan.playingObjectIDs.filter(plan.processObjectIDs.contains)
        if playing.contains(where: { CA.quick(AudioObjectID($0), kAudioProcessPropertyIsRunningOutput) != 0 }) { return true }
        return plan.processObjectIDs.contains { !playing.contains($0) && CA.quick(AudioObjectID($0), kAudioProcessPropertyIsRunningOutput) != 0 }
    }

    func debugStopIO() { CA.offMain(); if let pid = procID { AudioDeviceStop(aggregateID, pid) } }

    // MARK: C1: the process list, in place

    func processListDue(now: Date) -> (due: Bool, urgent: Bool) {
        pacer.due(want: plan.processObjectIDs, have: tappedObjects, playing: plan.playingObjectIDs, now: now)
    }

    /// Sends the plan's process list to the existing tap(s): no new tap, no new aggregate, the IO keeps running.
    /// Only the processes that still exist are sent, one description set per tap.
    func sendProcessList(now: Date, urgent: Bool) -> Bool {
        CA.offMain()
        pacer.sent(urgent: urgent, now: now)
        // Round 3 (E3, found in the replay of 23 Dec): only the processes that still exist are named. When none of
        // them does (a helper that came and went), there is nothing to tell the tap: nothing is asked of the sound
        // service, and it is not the tap refusing its list.
        let live = Self.liveObjects()
        let objs = plan.processObjectIDs.map { AudioObjectID($0) }.filter { live.isEmpty || live.contains($0) }
        guard !objs.isEmpty else { tappedObjects = plan.processObjectIDs; return true }
        let st = setProcesses(objs)
        guard st == noErr else {
            // a process that went away in that very moment: tried again at the pacer's next turn, not a refusal
            let after = Self.liveObjects()
            if !after.isEmpty, objs.contains(where: { !after.contains($0) }) { return true }
            Log.error("route \(plan.bundleID): process list not taken in place (\(CA.fourCC(st)))")
            return false
        }
        Log.info("route \(plan.bundleID): process list sent in place (\(tappedObjects.count) -> \(objs.count) processes\(urgent ? ", one already playing" : ""))")
        tappedObjects = plan.processObjectIDs
        return true
    }

    private func setProcesses(_ objs: [AudioObjectID]) -> OSStatus {
        var ta = CA.address(kAudioTapPropertyDescription)
        var result: OSStatus = noErr
        for t in taps {
            let before = t.desc.processes
            t.desc.processes = objs
            var d: CATapDescription = t.desc
            note(.descriptionSet)
            let st = AudioObjectSetPropertyData(t.id, &ta, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), &d)
            if st != noErr { t.desc.processes = before; result = st }
        }
        return result
    }

    /// Wakes a tap that hands over only silence (see TapEngine.checkDeafTaps) by changing its mute behaviour,
    /// without ever unmuting it: muted -> muted while tapped (our IO is running, so still muted) -> muted.
    func wake() {
        CA.offMain()
        var ta = CA.address(kAudioTapPropertyDescription)
        for t in taps {
            for m in [CATapMuteBehavior.mutedWhenTapped, .muted] {
                t.desc.muteBehavior = m
                var d: CATapDescription = t.desc
                note(.descriptionSet)
                let st = AudioObjectSetPropertyData(t.id, &ta, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), &d)
                if st != noErr { Log.error("wake \(plan.bundleID): \(CA.fourCC(st))") }
            }
        }
    }

    /// Wakes a deaf tap by putting a new muted tap (with the plan's current process list) into the same aggregate.
    /// The app has a muted tap at every moment. Fix round 24 Dec (C4): the old tap is NOT destroyed here; what is
    /// returned destroys it, and the engine calls that once the new tap has run for half a second.
    func retap() -> (() -> Void)? {
        CA.offMain()
        guard let old = taps.first?.desc, aggregateID != kAudioObjectUnknown else { return nil }
        // (never a tap for processes that are gone: nothing is asked for then)
        let there = plan.tapObjects(stillIn: Self.liveObjects())
        guard !there.isEmpty else { return nil }
        let made = Self.createTaps(Self.tapDescriptions(for: source, objects: there, name: old.name), note: note)
        guard made.status == noErr, made.taps.count == taps.count else {
            for t in made.taps { note(.tapDestroy); AudioHardwareDestroyProcessTap(t.id) }
            Log.error("retap \(plan.bundleID): no new tap"); return nil
        }
        var list = made.taps.map { (CA.string($0.id, kAudioTapPropertyUID) ?? $0.desc.uuid.uuidString) as CFString } as CFArray
        var a = CA.address(kAudioAggregateDevicePropertyTapList)
        note(.retap)
        let st = AudioObjectSetPropertyData(aggregateID, &a, 0, nil, UInt32(MemoryLayout<CFArray>.size), &list)
        guard st == noErr else {
            Log.error("retap \(plan.bundleID): \(CA.fourCC(st))")
            for t in made.taps { note(.tapDestroy); AudioHardwareDestroyProcessTap(t.id) }
            return nil
        }
        let oldTaps = taps.map(\.id)
        taps = made.taps
        tappedObjects = plan.processObjectIDs
        let note = self.note, madeIn = self.madeIn
        return {
            CA.offMain()
            // (E6: never by number in a sound-service process they were not made in)
            guard NumbersVerdict.of(madeIn: madeIn) == .destroy else { return }
            for t in oldTaps { note(.tapDestroy); AudioHardwareDestroyProcessTap(t) }
        }
    }

    /// Make before break, without the two routes ever playing together: this (old) route stops writing, then the
    /// new one starts. Both taps are muted the whole time. Fix round 24 Dec (C4): this route is not destroyed here;
    /// it keeps running silently and the engine destroys it once the new one has run for half a second.
    func handOver(to new: EngineRoute) {
        if procID != nil, aggregateID != kAudioObjectUnknown {
            processor.outputOn = false
            let c0 = processor.cycles, until = Date().addingTimeInterval(0.06)
            while processor.cycles < c0 + 2 && Date() < until { usleep(1_000) }
        }
        new.processor.outputOn = true
        unmuteOnDestroy = false
    }

    /// E6: the sound-service process this route's numbers were made in (see `ServiceIdentity`).
    private let madeIn: ServiceIdentity? = ServiceIdentity.current()
    /// true: the sound service is another process now. The numbers were forgotten; the caller asks for nothing.
    private func numbersAreStale() -> Bool {
        guard aggregateID != kAudioObjectUnknown || !taps.isEmpty else { return false }
        guard NumbersVerdict.of(madeIn: madeIn) == .forget else { return false }
        forget()
        return true
    }

    /// The speaker is gone: stop the IO and remove the aggregate, but keep the muted tap until a new route exists.
    func releaseOutput() {
        CA.offMain()
        if numbersAreStale() { return }
        if let pid = procID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, pid)
            AudioDeviceDestroyIOProcID(aggregateID, pid)
        }
        procID = nil
        if let ol = overloadListener, aggregateID != kAudioObjectUnknown {
            var oa = CA.address(kAudioDeviceProcessorOverload)
            AudioObjectRemovePropertyListenerBlock(aggregateID, &oa, CoreAudioSystem.listenerQueue, ol)
        }
        overloadListener = nil
        if aggregateID != kAudioObjectUnknown { Log.info("route \(plan.bundleID) released agg=\(aggregateID)"); note(.aggregateDestroy); AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
    }

    func update(_ p: RoutePlan) {
        let old = plan
        let first = layouts.isEmpty || !configured
        plan = p
        processor.targetGain = Float(p.gain)
        processor.limiterCeiling = Float(p.limiterCeiling)
        RouteSpace.apply(p, old: first ? nil : old, to: processor, outputMap: outputMap, surroundMaps: surroundMaps, name: p.bundleID)
        if p.eqGains != old.eqGains || first { processor.setEQ(gains: p.eqGains) }
        configured = true
    }
    private var configured = false

    func destroy() {
        if aggregateID != kAudioObjectUnknown || !taps.isEmpty { CA.offMain() }
        if numbersAreStale() { return }
        if aggregateID != kAudioObjectUnknown { Log.info("route \(plan.bundleID) destroyed agg=\(aggregateID)") }
        if let pid = procID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, pid)
            AudioDeviceDestroyIOProcID(aggregateID, pid)
        }
        procID = nil
        if let ol = overloadListener, aggregateID != kAudioObjectUnknown {
            var oa = CA.address(kAudioDeviceProcessorOverload)
            AudioObjectRemovePropertyListenerBlock(aggregateID, &oa, CoreAudioSystem.listenerQueue, ol)
        }
        overloadListener = nil
        if aggregateID != kAudioObjectUnknown { note(.aggregateDestroy); AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        for t in taps {
            // H2 (fix round v2-1): the tap is set back to unmuted before it goes, so nothing of its mute can stay with
            // the app (our IO and aggregate are already gone, so the app is not heard twice: it simply plays again).
            if unmuteOnDestroy {
                t.desc.muteBehavior = .unmuted
                var ta = CA.address(kAudioTapPropertyDescription)
                var d: CATapDescription = t.desc
                note(.descriptionSet)
                _ = AudioObjectSetPropertyData(t.id, &ta, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), &d)
            }
            note(.tapDestroy)
            AudioHardwareDestroyProcessTap(t.id)
        }
        taps = []
    }
    /// E6: the sound service is a new process. The numbers of our tap(s), aggregate and IO proc mean nothing any
    /// more (or mean someone else's objects): dropped without a single call to the sound service.
    func forget() {
        if aggregateID != kAudioObjectUnknown { Log.info("route \(plan.bundleID) forgotten agg=\(aggregateID) (the sound service restarted)") }
        procID = nil
        overloadListener = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        taps = []
    }
    /// Off while a route hands over to a new one (the new route's tap mutes the app; an unmuted moment would leak).
    var unmuteOnDestroy = true

    deinit {
        destroy()
        foldL.deallocate(); foldR.deallocate(); partL.deallocate(); partR.deallocate()
        foldStates.deinitialize(count: max(1, folds.count)); foldStates.deallocate()
    }
}

/// A count that one queue adds to and another reads.
final class LockedCounter: @unchecked Sendable {
    private var n = 0
    private let lock = NSLock()
    func add() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

/// Engine stand-in for tests and screenshots: remembers plans, returns scripted levels.
public final class FakeEngine: AudioEngineProtocol {
    public var state: EngineState = .off
    public var errors: [String: String] = [:]
    public var problems: [String: String] = [:]
    public var onStateChange: ((EngineState) -> Void)?
    public var onRouteEvent: ((RouteEvent) -> Void)?
    public var onNotice: ((EngineNotice) -> Void)?
    public var soundServiceOK: () -> Bool = { true }
    public private(set) var plans: [String: RoutePlan] = [:]
    public var applyCount = 0
    /// how many of the applies were changes made by hand
    public var userApplies = 0
    /// how often the controller said "the devices changed" (part 2, 1d), and the apply count at the last time
    public var deviceChanges = 0
    public var appliesAtDeviceChange = 0
    public func devicesChanged() { deviceChanges += 1; appliesAtDeviceChange = applyCount }
    public var stopCount = 0
    public var retryCount = 0
    public var tickCount = 0
    public var scriptedLevels: [String: (Float, Float)] = [:]
    public var scriptedCounters = EngineCounters()
    public init() {}
    public func apply(_ p: [RoutePlan], byUser: Bool) {
        applyCount += 1
        if halted { appliesWhileHalted += 1 }
        halted = false
        if byUser { userApplies += 1 }
        plans = Dictionary(p.map { ($0.bundleID, $0) }, uniquingKeysWith: { a, _ in a })
        state = p.isEmpty ? .off : .running
    }
    public func takeLevels() -> [String: (Float, Float)] {
        var out: [String: (Float, Float)] = [:]
        for (b, plan) in plans { let l = scriptedLevels[b] ?? (0, 0); out[b] = (l.0 * Float(min(1, plan.gain)), l.1 * Float(min(1, plan.gain))) }
        return out
    }
    public func tick() { tickCount += 1 }
    /// Like the real engine (round 3, E1): after `stopAll` it is halted until `apply` is called again; what a test
    /// reads as "built after stop" is every `apply` that arrives while it should be off.
    public private(set) var halted = false
    public var appliesWhileHalted = 0
    public var serviceRestarts = 0
    public func stopAll() { stopCount += 1; plans = [:]; state = .off; halted = true }
    public func serviceRestarted() { serviceRestarts += 1; plans = [:]; state = .off; halted = true }
    public var scriptedAside: [String: SetAside] = [:]
    public func setAsideApps() -> [String: SetAside] { scriptedAside }
    public var scriptedRecordingOnly: Set<String> = []
    public func recordingOnlyApps() -> Set<String> { scriptedRecordingOnly }
    public private(set) var idleProcessCalls = 0
    public func idleProcesses(_ byApp: [String: [UInt32]]) { idleProcessCalls += 1 }
    public func retry() { retryCount += 1 }
    public var headPose: (Double, Double, Double) = (0, 0, 0)
    public func setHeadPose(yaw: Double, pitch: Double, roll: Double) { headPose = (yaw, pitch, roll) }
    public var scriptedPersonalizedHRTF: Bool? = nil
    public func spatialInfo() -> SpatialInfo {
        let n = plans.values.filter { $0.outputs.contains { $0.mode == .binaural } }.count
        return SpatialInfo(binauralRoutes: n, personalizedHRTF: n > 0 ? scriptedPersonalizedHRTF : nil)
    }
    public func tappedPIDs() -> [Int32] { [] }
    public func counters() -> EngineCounters { scriptedCounters }
    public func debugDescription() -> String { plans.keys.sorted().joined(separator: "\n") }
}

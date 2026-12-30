import Foundation

/// Fix round 24 Dec (D1): the engine lives on its own serial queue with its own 20 Hz timer; the controller (main
/// thread) only ever talks to this front.
///
/// On 23 Dec the Mac's sound service stopped answering and Soundmap's main thread, which then did all engine work
/// (taps, aggregates, the watchdog), waited with it. Now every command is handed to the engine queue and returns at
/// once, and everything the window reads (state, errors, levels, tapped PIDs, counters) is a copy the engine queue
/// refreshes after each of its own steps. If the sound service hangs, only the engine queue waits.
public final class EngineFront: AudioEngineProtocol, @unchecked Sendable {
    /// The engine queue. Never the main queue.
    public let queue: DispatchQueue
    private let inner: AudioEngineProtocol
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?

    // copies for the main thread (under `lock`)
    private var cState: EngineState = .off
    private var cErrors: [String: String] = [:]
    private var cProblems: [String: String] = [:]
    private var cLevels: [String: (Float, Float)] = [:]
    private var cTapped: [Int32] = []
    private var cSpatial = SpatialInfo()
    private var cCounters = EngineCounters()
    private var cAside: [String: SetAside] = [:]
    private var cRecordingOnly: Set<String> = []
    private var cDebug = ""
    /// when the engine queue last finished a step (tests, the test CLI: is the engine alive?)
    private var cLastStep = Date.distantPast
    private var cTicks = 0

    // commands waiting for the engine queue (under `lock`): only the newest plans matter
    private var pendingPlans: [RoutePlan]?
    private var pendingByUser = false
    private var applyQueued = false

    public var onStateChange: ((EngineState) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return stateHandler }
        set { lock.lock(); stateHandler = newValue; lock.unlock() }
    }
    public var onRouteEvent: ((RouteEvent) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return routeHandler }
        set { lock.lock(); routeHandler = newValue; lock.unlock() }
    }
    public var onNotice: ((EngineNotice) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return noticeHandler }
        set { lock.lock(); noticeHandler = newValue; lock.unlock() }
    }
    private var stateHandler: ((EngineState) -> Void)?
    private var routeHandler: ((RouteEvent) -> Void)?
    private var noticeHandler: ((EngineNotice) -> Void)?

    /// Read on the engine queue at every step; set once, before the engine starts.
    public var soundServiceOK: () -> Bool {
        get { lock.lock(); defer { lock.unlock() }; return okHandler }
        set { lock.lock(); okHandler = newValue; lock.unlock(); let f = newValue; queue.async { self.inner.soundServiceOK = f } }
    }
    private var okHandler: () -> Bool = { true }

    /// `ticking`: start the 20 Hz timer on the engine queue (false in unit tests that step the engine by hand).
    public init(_ engine: AudioEngineProtocol, ticking: Bool = true,
                queue: DispatchQueue = DispatchQueue(label: "soundmap.engine", qos: .userInteractive)) {
        inner = engine
        self.queue = queue
        // the engine calls these on its queue; the handlers set on the front decide where they go from there
        engine.onStateChange = { [weak self] st in
            guard let self else { return }
            self.lock.lock(); self.cState = st; let h = self.stateHandler; self.lock.unlock()
            h?(st)
        }
        engine.onRouteEvent = { [weak self] e in
            guard let self else { return }
            self.lock.lock(); let h = self.routeHandler; self.lock.unlock()
            h?(e)
        }
        engine.onNotice = { [weak self] n in
            guard let self else { return }
            self.lock.lock(); let h = self.noticeHandler; self.lock.unlock()
            h?(n)
        }
        if ticking { startTicking() }
    }

    deinit { timer?.cancel() }

    private func startTicking() {
        let t = DispatchSource.makeTimerSource(flags: [], queue: queue)
        t.schedule(deadline: .now() + 0.05, repeating: .milliseconds(50), leeway: .milliseconds(5))
        t.setEventHandler { [weak self] in self?.step() }
        t.resume()
        timer = t
    }

    /// One engine tick plus fresh copies for the main thread (engine queue).
    private func step() {
        inner.tick()
        publish(levels: true)
    }

    /// Unit tests: one tick now, waited for.
    public func tickNow() { queue.sync { self.step() } }

    private func publish(levels: Bool) {
        let st = inner.state, er = inner.errors, pr = inner.problems
        let lv = levels ? inner.takeLevels() : [:]
        lock.lock()
        cTicks += levels ? 1 : 0
        let n = cTicks
        lock.unlock()
        // asked less often: each is a round of questions (PIDs: once per process, then remembered by the route)
        let slow = !levels || n % 5 == 0
        let tapped = slow ? inner.tappedPIDs() : nil
        let spatial = slow ? inner.spatialInfo() : nil
        let counters = slow ? inner.counters() : nil
        let asideNow = slow ? inner.setAsideApps() : nil
        let recordingOnly = slow ? inner.recordingOnlyApps() : nil
        let debug = slow ? inner.debugDescription() : nil
        lock.lock()
        cState = st; cErrors = er; cProblems = pr
        if levels {
            // keep the loudest value until the main thread takes it; drop apps that have no route any more
            var merged: [String: (Float, Float)] = [:]
            for (b, v) in lv { let o = cLevels[b] ?? (0, 0); merged[b] = (max(o.0, v.0), max(o.1, v.1)) }
            cLevels = merged
        }
        if let tapped { cTapped = tapped }
        if let spatial { cSpatial = spatial }
        if let counters { cCounters = counters }
        if let asideNow { cAside = asideNow }
        if let recordingOnly { cRecordingOnly = recordingOnly }
        if let debug { cDebug = debug }
        cLastStep = Date()
        lock.unlock()
    }

    // MARK: reads (any thread, never wait)

    public var state: EngineState { lock.lock(); defer { lock.unlock() }; return cState }
    public var errors: [String: String] { lock.lock(); defer { lock.unlock() }; return cErrors }
    public var problems: [String: String] { lock.lock(); defer { lock.unlock() }; return cProblems }
    public func takeLevels() -> [String: (Float, Float)] {
        lock.lock(); defer { lock.unlock() }
        let out = cLevels
        for k in cLevels.keys { cLevels[k] = (0, 0) }
        return out
    }
    public func spatialInfo() -> SpatialInfo { lock.lock(); defer { lock.unlock() }; return cSpatial }
    public func tappedPIDs() -> [Int32] { lock.lock(); defer { lock.unlock() }; return cTapped }
    public func counters() -> EngineCounters { lock.lock(); defer { lock.unlock() }; return cCounters }
    public func setAsideApps() -> [String: SetAside] { lock.lock(); defer { lock.unlock() }; return cAside }
    public func recordingOnlyApps() -> Set<String> { lock.lock(); defer { lock.unlock() }; return cRecordingOnly }
    public func debugDescription() -> String { lock.lock(); defer { lock.unlock() }; return cDebug }
    /// Seconds since the engine queue last finished a step (large while it waits on the sound service).
    public var secondsSinceStep: TimeInterval { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(cLastStep) }

    // MARK: commands (any thread, never wait)

    public func apply(_ plans: [RoutePlan], byUser: Bool) {
        lock.lock()
        pendingPlans = plans
        pendingByUser = pendingByUser || byUser
        let queued = applyQueued
        applyQueued = true
        let gen = applyGen
        lock.unlock()
        guard !queued else { return }   // the block already waiting will take the newest plans
        queue.async { [self] in
            lock.lock()
            // a `stopAll` asked for after this block was queued has thrown its plans away
            guard gen == applyGen, let plans = pendingPlans else { lock.unlock(); return }
            let user = pendingByUser
            pendingPlans = nil; pendingByUser = false; applyQueued = false
            lock.unlock()
            inner.apply(plans, byUser: user)
            publish(levels: false)
        }
    }
    /// goes up with every `stopAll`: plans handed over before it are never applied after it
    private var applyGen = 0

    /// The front ticks the engine itself; a tick from outside does nothing.
    public func tick() {}

    public func stopAll() {
        lock.lock(); pendingPlans = nil; pendingByUser = false; applyQueued = false; applyGen += 1; lock.unlock()
        queue.async { [self] in inner.stopAll(); publish(levels: false) }
    }

    /// The sound service is a new process: plans handed over before this are thrown away like with `stopAll`.
    public func serviceRestarted() {
        lock.lock(); pendingPlans = nil; pendingByUser = false; applyQueued = false; applyGen += 1; lock.unlock()
        queue.async { [self] in inner.serviceRestarted(); publish(levels: false) }
    }

    public func retry() { queue.async { [self] in inner.retry(); publish(levels: false) } }

    public func devicesChanged() { queue.async { [self] in inner.devicesChanged() } }
    public func idleProcesses(_ byApp: [String: [UInt32]]) { queue.async { [self] in inner.idleProcesses(byApp) } }

    public func setHeadPose(yaw: Double, pitch: Double, roll: Double) {
        queue.async { [self] in inner.setHeadPose(yaw: yaw, pitch: pitch, roll: roll) }
    }

    /// Runs `work` with the engine on its queue (test hooks: break a route on purpose).
    public func perform(_ work: @escaping (AudioEngineProtocol) -> Void) {
        queue.async { [self] in work(inner); publish(levels: false) }
    }

    /// Quit: everything queued so far (the final `stopAll`) is given `timeout` seconds to finish. Returns false when
    /// the engine queue did not get there (the sound service is not answering): the caller quits anyway, the taps end
    /// with the process and the guardian un-mutes what is left.
    @discardableResult
    public func flush(timeout: TimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        return done.wait(timeout: .now() + timeout) == .success
    }
}

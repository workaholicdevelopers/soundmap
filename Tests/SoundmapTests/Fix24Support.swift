import Foundation
@testable import SoundmapCore
import XCTest

// Stand-ins for the fix round of 24 Dec. Nothing here touches the Mac's sound.

/// Lets a test hold calls back the way a sound service that does not answer would: every gated call waits until
/// `open()` (or 30 s).
final class Gate: @unchecked Sendable {
    private let cond = NSCondition()
    private var closed = false
    private var waitingCount = 0
    func close() { cond.lock(); closed = true; cond.unlock() }
    func open() { cond.lock(); closed = false; cond.broadcast(); cond.unlock() }
    var waiting: Int { cond.lock(); defer { cond.unlock() }; return waitingCount }
    func pass() {
        cond.lock()
        if closed {
            waitingCount += 1
            let until = Date().addingTimeInterval(30)
            while closed && Date() < until { cond.wait(until: until) }
            waitingCount -= 1
        }
        cond.unlock()
    }
}

/// A sound system that takes its time: every call sleeps `delay`, and waits at the gate while it is closed (as long
/// as 30 s). It counts the calls that arrive on the main thread: there must be none. Its own state is behind a lock
/// (tests change it from the main thread while the gateway reads it on its queue).
final class SlowAudio: AudioSystemProviding, @unchecked Sendable {
    let gate = Gate()
    var delay: TimeInterval = 0.01
    private let lock = NSLock()
    private var devs: [AudioDevice]
    private var procs: [AudioProcess]
    private var out: String?, sys: String?, inp: String?
    private var mutes: [String: Bool] = [:]
    private var unmutable: Set<String> = []
    private var _calls = 0, _mainCalls = 0, _listening = false
    private var handler: ((AudioSystemChange) -> Void)?

    init(devices: [AudioDevice], processes: [AudioProcess], defaultOutput: String?) {
        devs = devices; procs = processes
        out = defaultOutput; sys = defaultOutput
        inp = devices.first(where: \.isInput)?.uid
    }
    convenience init(_ fake: FakeAudioSystem) {
        self.init(devices: fake.deviceList, processes: fake.processList, defaultOutput: fake.defaultOutput)
    }

    var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
    var mainThreadCalls: Int { lock.lock(); defer { lock.unlock() }; return _mainCalls }

    private func enter() {
        lock.lock(); _calls += 1; if Thread.isMainThread { _mainCalls += 1 }; lock.unlock()
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        gate.pass()
    }
    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    var onChange: ((AudioSystemChange) -> Void)? {
        get { locked { handler } }
        set { locked { handler = newValue } }
    }
    /// What Core Audio does: tells whoever listens, on a queue of its own.
    func fire(_ c: AudioSystemChange) { let h = onChange; DispatchQueue.global().async { h?(c) } }

    func devices() -> [AudioDevice] { enter(); return locked { devs } }
    func processes() -> [AudioProcess] { enter(); return locked { procs } }
    func newClients(excluding seen: Set<AudioObjectIDValue>) -> [AudioObjectIDValue: Int32] {
        enter()
        return locked { Dictionary(uniqueKeysWithValues: procs.filter { !seen.contains($0.id) }.prefix(4).map { ($0.id, $0.pid) }) }
    }
    func playingObjects() -> Set<AudioObjectIDValue> { enter(); return locked { Set(procs.filter(\.isRunningOutput).map(\.id)) } }
    func defaultOutputUID() -> String? { enter(); return locked { out } }
    func defaultSystemOutputUID() -> String? { enter(); return locked { sys } }
    func defaultInputUID() -> String? { enter(); return locked { inp } }
    func setDefaultOutput(uid: String) -> Bool {
        enter()
        let ok: Bool = locked { guard devs.contains(where: { $0.uid == uid }) else { return false }; out = uid; return true }
        if ok { fire(.defaultOutput) }
        return ok
    }
    func setDefaultSystemOutput(uid: String) -> Bool { enter(); locked { sys = uid }; fire(.defaultSystemOutput); return true }
    func setDefaultInput(uid: String) -> Bool { enter(); locked { inp = uid }; fire(.defaultInput); return true }
    func hardwareVolume(uid: String) -> Double? { enter(); return nil }
    func setHardwareVolume(uid: String, _ v: Double) -> Bool { enter(); return false }
    func hardwareMute(uid: String) -> Bool? { enter(); return nil }
    func setHardwareMute(uid: String, _ m: Bool) -> Bool { enter(); return false }
    func inputMute(uid: String) -> Bool? { enter(); return locked { mutes[uid] ?? false } }
    func setInputMute(uid: String, _ m: Bool) -> Bool {
        enter()
        return locked { guard !unmutable.contains(uid) else { return false }; mutes[uid] = m; return true }
    }
    func startListening() { enter(); locked { _listening = true } }
    func stopListening() { enter(); locked { _listening = false } }
    func syncListeners() { enter() }

    // what a test changes
    var currentDefaultOutput: String? { locked { out } }
    var currentDefaultInput: String? { locked { inp } }
    func isMuted(_ uid: String) -> Bool { locked { mutes[uid] ?? false } }
    func unplug(_ uid: String) {
        locked { devs.removeAll { $0.uid == uid }; if out == uid { out = devs.first(where: \.isOutput)?.uid } }
        fire(.devices)
    }
    func plug(_ d: AudioDevice) { locked { devs.append(d) }; fire(.devices) }
    func setProcesses(_ p: [AudioProcess]) { locked { procs = p }; fire(.processes) }
    func setInput(_ uid: String) { locked { inp = uid }; fire(.defaultInput) }
    // a frozen sound service answers "nothing there" to questions that were on their way (no notification)
    private var hidden: [AudioDevice] = []
    func unplugEverythingQuietly() { locked { hidden = devs; devs = [] } }
    func restoreQuietly() { locked { if !hidden.isEmpty { devs = hidden; hidden = [] } } }
}

/// An engine whose every call waits at the gate while it is closed, and counts calls made on the main thread.
final class GatedEngine: AudioEngineProtocol, @unchecked Sendable {
    let gate = Gate()
    private let lock = NSLock()
    private var _mainCalls = 0, _applies = 0, _ticks = 0, _stops = 0
    private var _log: [String] = []
    private var _plans: [String: RoutePlan] = [:]
    var state: EngineState = .off
    var errors: [String: String] = [:]
    var problems: [String: String] = [:]
    var onStateChange: ((EngineState) -> Void)?
    var onRouteEvent: ((RouteEvent) -> Void)?
    var onNotice: ((EngineNotice) -> Void)?
    var soundServiceOK: () -> Bool = { true }

    var mainThreadCalls: Int { lock.lock(); defer { lock.unlock() }; return _mainCalls }
    var applies: Int { lock.lock(); defer { lock.unlock() }; return _applies }
    var ticks: Int { lock.lock(); defer { lock.unlock() }; return _ticks }
    var stops: Int { lock.lock(); defer { lock.unlock() }; return _stops }
    var log: [String] { lock.lock(); defer { lock.unlock() }; return _log }
    var plans: [String: RoutePlan] { lock.lock(); defer { lock.unlock() }; return _plans }

    private func enter(_ what: String) {
        lock.lock(); if Thread.isMainThread { _mainCalls += 1 }; lock.unlock()
        gate.pass()
        lock.lock(); if what != "tick" && what != "read" { _log.append(what) }; lock.unlock()
    }
    func devicesChanged() { enter("devicesChanged") }
    func apply(_ p: [RoutePlan], byUser: Bool) {
        enter("apply(\(p.count)\(byUser ? ",user" : ""))")
        lock.lock(); _applies += 1; _plans = Dictionary(p.map { ($0.bundleID, $0) }, uniquingKeysWith: { a, _ in a }); lock.unlock()
        state = p.isEmpty ? .off : .running
    }
    func takeLevels() -> [String: (Float, Float)] { enter("read"); return plans.mapValues { _ in (0.5, 0.5) } }
    func tick() { enter("tick"); lock.lock(); _ticks += 1; lock.unlock() }
    func stopAll() { enter("stopAll"); lock.lock(); _stops += 1; _plans = [:]; lock.unlock(); state = .off }
    func retry() { enter("retry") }
    func setHeadPose(yaw: Double, pitch: Double, roll: Double) { enter("pose") }
    func spatialInfo() -> SpatialInfo { enter("read"); return SpatialInfo() }
    func tappedPIDs() -> [Int32] { enter("read"); return [] }
    func counters() -> EngineCounters { enter("read"); return EngineCounters() }
    func debugDescription() -> String { enter("read"); return "" }
}

/// A scripted route: what the engine asks of it is written down, nothing touches audio.
final class FakeRoute: EngineRoute {
    final class Journal {
        var built: [FakeRoute] = []
        var events: [String] = []
        /// times (engine clock) at which a process list was sent in place, with whether it was urgent
        var listSends: [(at: Date, urgent: Bool, count: Int)] = []
        var failBuilds = false
        var failListSends = false
        var buildTimes: [Date] = []
    }
    let journal: Journal
    let serial: Int
    private(set) var plan: RoutePlan
    let processor = RouteProcessor(outputs: 1, sampleRate: 48_000)
    let realOutputUIDs: [String]
    let builtAt: Date
    var overloads = 0
    var hasIO = true
    var ioCycles: Int { processor.cycles }
    var unmuteOnDestroy = true
    var describe: String { "\(plan.bundleID)#\(serial)" }
    var alive = true
    var running = true
    var destroyed = false
    var handedOver = false
    var retaps = 0
    var oldTapsDestroyed = 0
    /// false: its IO does not run (the engine's "ran for half a second" must not count)
    var ioRuns = true
    /// what its tap hands over on each cycle
    enum Feed { case nothing, silence, tone }
    var feed: Feed = .nothing
    private let toneBuffer: UnsafeMutablePointer<Float> = {
        let b = UnsafeMutablePointer<Float>.allocate(capacity: 256); b.initialize(repeating: 0.1, count: 256); return b
    }()
    /// true for one cycle: Core Audio skipped IO cycles before it (the Mac was too busy)
    var skipBefore = false
    private var sampleTime = 0.0
    /// One IO cycle of 50 ms, as its audio thread would run it.
    func cycle() {
        if skipBefore { sampleTime += 9600; skipBefore = false }
        processor.noteCycleTime(sampleTime, frames: 2400)
        sampleTime += 2400
        switch feed {
        case .nothing: break
        case .silence: processor.processInput(inL: nil, inR: nil, stride: 1, frames: 2400)
        case .tone: processor.processInput(inL: UnsafePointer(toneBuffer), inR: UnsafePointer(toneBuffer), stride: 1, frames: 256)
        }
        processor.endCycle(frames: 2400)
    }
    private(set) var tapped: [UInt32]
    private var pacer = ProcessListPacer()
    private let note: (EngineOps.Kind) -> Void

    init(plan: RoutePlan, journal: Journal, now: Date, note: @escaping (EngineOps.Kind) -> Void) {
        self.plan = plan; self.journal = journal; self.note = note
        serial = journal.built.count + 1
        realOutputUIDs = plan.outputUIDs
        builtAt = now
        tapped = plan.processObjectIDs
        note(.tapCreate); note(.aggregateCreate)
        journal.built.append(self)
        journal.events.append("build \(plan.bundleID)#\(serial)")
    }
    func update(_ p: RoutePlan) { plan = p; processor.targetGain = Float(p.gain) }
    func processesAlive() -> Bool { alive }
    func releaseOutput() {
        guard hasIO else { return }
        hasIO = false; note(.aggregateDestroy); journal.events.append("release \(describe)")
    }
    func destroy() {
        guard !destroyed else { return }
        if hasIO { note(.aggregateDestroy) }
        hasIO = false; destroyed = true; note(.tapDestroy)
        journal.events.append("destroy \(describe)")
    }
    func handOver(to new: EngineRoute) { handedOver = true; processor.outputOn = false; new.processor.outputOn = true; unmuteOnDestroy = false; journal.events.append("handOver \(describe)") }
    /// true: the sound service refuses the new tap
    var refuseRetap = false
    var refusedRetaps = 0
    func retap() -> (() -> Void)? {
        if refuseRetap { refusedRetaps += 1; note(.tapCreate); journal.events.append("retap refused \(describe)"); return nil }
        retaps += 1; note(.tapCreate); note(.retap)
        tapped = plan.processObjectIDs
        journal.events.append("retap \(describe)")
        return { [self] in oldTapsDestroyed += 1; note(.tapDestroy); journal.events.append("oldTapGone \(describe)") }
    }
    func wake() {}
    func processListDue(now: Date) -> (due: Bool, urgent: Bool) {
        pacer.due(want: plan.processObjectIDs, have: tapped, playing: plan.playingObjectIDs, now: now)
    }
    func sendProcessList(now: Date, urgent: Bool) -> Bool {
        pacer.sent(urgent: urgent, now: now)
        note(.descriptionSet)
        if journal.failListSends { return false }
        tapped = plan.processObjectIDs
        journal.listSends.append((now, urgent, tapped.count))
        return true
    }
    func refreshSourceChannels() -> Bool { false }
    /// the app was seen playing through another device than this route's tap listens on (round 3)
    var sourceMoved = false
    func takeSourceMoved() -> Bool { defer { sourceMoved = false }; return sourceMoved }
    func sourcePIDs() -> [Int32] { plan.processObjectIDs.map { Int32($0) } }
    /// the app's processes do not run (stopped, or simply idle): round 3c
    var sourceStopped = false
    func sourceSample() -> (allStopped: Bool, cpu: UInt64) { (sourceStopped, UInt64(processor.cycles)) }
    func isSourceRunning() -> Bool { running }
    func tapInfo() -> String { "" }
    func debugStopIO() { ioRuns = false }
    /// round 3 (E6): the sound service restarted: forgotten, nothing asked of the service (no operation counted)
    var forgotten = false
    func forget() { forgotten = true; hasIO = false; journal.events.append("forget \(describe)") }
}

final class FakeListener: EngineListener {
    var sets = 0
    var destroyed = false
    var heardNow: [String] = []
    var refuse = false
    func heard() -> [String] { heardNow }
    func setProcesses(_ apps: [String: [UInt32]]) -> Bool { sets += 1; return !refuse }
    func destroy() { destroyed = true }
    var forgotten = false
    func forget() { forgotten = true }
}

/// The real `TapEngine` on scripted routes and a clock the test moves: its rules run exactly as in the app.
class EngineRig {
    let engine = TapEngine()
    let journal = FakeRoute.Journal()
    var now = Date()
    var healthy = true
    var permission: CapturePermission = .granted
    var listeners: [FakeListener] = []
    var recordsOnly: Set<UInt32> = []
    /// the listener cannot be made: one of its apps' processes has gone (round 3)
    var listenerProcessesGone = false
    var listenerTries = 0
    var notices: [EngineNotice] = []
    var events: [RouteEvent] = []
    var deadDevices: Set<String> = []
    /// seconds each "is this device there?" question takes (a sound service that makes the engine wait)
    var deviceQuestionTakes: TimeInterval = 0

    init() {
        engine.clock = { [unowned self] in now }
        engine.permission = { [unowned self] in permission }
        engine.soundServiceOK = { [unowned self] in healthy }
        engine.isDeviceAlive = { [unowned self] in
            if deviceQuestionTakes > 0 { Thread.sleep(forTimeInterval: deviceQuestionTakes) }
            return !deadDevices.contains($0)
        }
        engine.recordsOnly = { [unowned self] objs in !objs.isEmpty && objs.allSatisfy(recordsOnly.contains) }
        engine.makeRoute = { [unowned self] plan, _, note in
            journal.buildTimes.append(now)
            if journal.failBuilds { note(.tapCreate); throw EngineError("AudioHardwareCreateAggregateDevice refused (test)") }
            return FakeRoute(plan: plan, journal: journal, now: now, note: note)
        }
        engine.makeListener = { [unowned self] _, note in
            if listenerProcessesGone { listenerTries += 1; throw EngineError.gone }
            note(.tapCreate); note(.aggregateCreate)
            let l = FakeListener(); listeners.append(l); return l
        }
        engine.onNotice = { [unowned self] in notices.append($0) }
        engine.onRouteEvent = { [unowned self] in events.append($0) }
    }

    /// (the tester's own rig is this one with plans at gain 0 by default: `TesterRig`)
    var defaultGain = 1.0
    func plan(_ b: String, _ objects: [UInt32], out: [String] = ["speaker"], playing: [UInt32]? = nil, gain: Double? = nil) -> RoutePlan {
        RoutePlan(bundleID: b, processObjectIDs: objects, outputUIDs: out, gain: gain ?? defaultGain, playingObjectIDs: playing ?? objects)
    }

    /// One engine tick, 50 ms later; live routes run an IO cycle first (as their audio thread would).
    func tick() {
        now = now.addingTimeInterval(0.05)
        for r in journal.built where r.hasIO && r.ioRuns { r.cycle() }
        engine.tick()
    }
    /// A tick that comes late (a starved machine): the clock moves `late` further first.
    func lateTick(_ late: TimeInterval) { now = now.addingTimeInterval(late); tick() }
    func run(_ seconds: Double, each: ((Int) -> Void)? = nil) {
        let n = Int((seconds / 0.05).rounded())
        for i in 0..<n { each?(i); tick() }
    }
    var counters: EngineCounters { engine.counters() }
    var live: [FakeRoute] { journal.built.filter { !$0.destroyed } }
}

/// Runs the main run loop until `done` says so (or the time is up).
@MainActor
func settle(_ timeout: TimeInterval = 3, until done: () -> Bool = { false }) {
    let end = Date().addingTimeInterval(timeout)
    while !done() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
}

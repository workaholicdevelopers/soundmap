import Foundation

/// Everything the controller knows about the Mac's sound and screens, as of the last look.
public struct SystemSnapshot: Equatable, Sendable {
    public var devices: [AudioDevice] = []
    public var processes: [AudioProcess] = []
    public var defaultOutputUID: String?
    public var defaultSystemOutputUID: String?
    public var defaultInputUID: String?
    /// input device UID -> muted (only devices that say)
    public var inputMutes: [String: Bool] = [:]
    public var displays: [DisplayInfo] = []
    public var displayDriverUIDs: [String] = []
    /// false until the first full look has come back
    public var loaded = false
    public init() {}
}

public struct ReadScope: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let devices = ReadScope(rawValue: 1)
    public static let defaults = ReadScope(rawValue: 2)
    public static let processes = ReadScope(rawValue: 4)
    public static let displays = ReadScope(rawValue: 8)
    public static let all: ReadScope = [.devices, .defaults, .processes, .displays]
}

/// A change Soundmap asks of the Mac's sound settings.
public enum AudioWrite: Equatable, Sendable {
    case defaultOutput(String), defaultSystemOutput(String), defaultInput(String), inputMute(String, Bool)
}

/// Fix round 24 Dec (D1): the only door between the controller (main thread) and the Mac's sound service.
///
/// On 23 Dec the sound service stopped answering and the main thread, which asked it for the device list and the
/// defaults on every change, waited with it: the panel and Studio froze. Now every look runs on this gateway's own
/// queue and the main thread only ever reads `snapshot`, a finished copy. Changes (default devices, mic mute) are
/// handed to the same queue and their answer comes back later. Looks never pile up: while one is on its way, further
/// requests are merged into the next one.
///
/// A provider that `answersInstantly` (the fakes in unit tests and screenshots) is read on the caller's thread, so
/// those tests see each change at once; the code path is the same otherwise.
///
/// All methods and `snapshot` are for the main thread.
public final class AudioGateway: @unchecked Sendable {
    public let audio: AudioSystemProviding
    public let displays: DisplayProviding
    /// read on the caller's thread (fakes)
    public let inline: Bool
    private let queue = DispatchQueue(label: "soundmap.sound-reads", qos: .userInitiated)

    public private(set) var snapshot = SystemSnapshot()
    /// A look came back and `snapshot` is new; the changes that asked for it (empty for a plain refresh).
    public var onUpdate: (([AudioSystemChange]) -> Void)?
    /// E1: false while the sound service is not answering. Nothing is asked or changed then; requests wait.
    public var mayAsk: () -> Bool = { true }

    // main thread
    private var reading = false
    private var polling = false
    private var listening = false
    private var wantScope: ReadScope = []
    private var wantChanges: [AudioSystemChange] = []
    private var wantThen: [() -> Void] = []
    /// looks started / finished (tests)
    public private(set) var looksStarted = 0
    public private(set) var looksFinished = 0
    /// changes refused because the sound service was not answering (tests)
    public private(set) var writesRefused = 0
    // reading queue (or the caller's thread when inline)
    private var lastPlaying: Set<AudioObjectIDValue> = []

    public init(audio: AudioSystemProviding, displays: DisplayProviding) {
        self.audio = audio
        self.displays = displays
        inline = audio.answersInstantly
    }

    /// First look, and (when `listen`) the listeners for everything that can change.
    public func start(listen: Bool, then: (() -> Void)? = nil) {
        audio.onChange = { [weak self] c in
            guard let self else { return }
            if self.inline { self.changed(c) } else { DispatchQueue.main.async { self.changed(c) } }
        }
        displays.onChange = { [weak self] in self?.refresh(.all) }
        if listen {
            listening = true
            let a = audio
            if inline { a.startListening() } else { queue.async { a.startListening() } }
            displays.startListening()
        }
        refresh(.all, then: then)
    }

    public func stop() {
        audio.onChange = nil
        displays.onChange = nil
        displays.stopListening()
        listening = false
    }

    private func changed(_ c: AudioSystemChange) {
        let scope: ReadScope
        switch c {
        case .devices, .deviceAlive, .serviceRestarted: scope = .all
        case .defaultOutput, .defaultSystemOutput, .defaultInput: scope = [.defaults]
        case .processes: scope = [.processes]
        }
        guard c == .processes, !inline else { refresh(scope, changes: [c]); return }
        processesChanged()
        checkForMutedHelper()
        // A new process often starts output before its "is running" listener is in place: look again 0.4 s after the
        // last change (one look, however many changes there were).
        relook?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.processesChanged() }
        relook = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
    }

    /// Process changes can come many times a second (helpers that start and stop). The first one is looked at at once;
    /// after that at most one look every `processLookGap`: each look is dozens of questions to the sound service.
    private func processesChanged() {
        let since = Date().timeIntervalSince(lastProcessLook)
        if since >= processLookGap {
            lastProcessLook = Date()
            refresh([.processes], changes: [.processes])
        } else if !processLookWaiting {
            processLookWaiting = true
            DispatchQueue.main.asyncAfter(deadline: .now() + (processLookGap - since)) { [weak self] in
                guard let self else { return }
                self.processLookWaiting = false
                self.lastProcessLook = Date()
                self.refresh([.processes], changes: [.processes])
            }
        }
    }
    public var processLookGap: TimeInterval = 0.25
    private var lastProcessLook = Date.distantPast
    private var processLookWaiting = false
    private var relook: DispatchWorkItem?

    // The two-second gap under churn can hide an entire short sound. On a notification during
    // that gap, check only the PIDs of newcomers, off the main thread. A hint never creates
    // a route. At most once per 15 seconds across ALL apps it can bring a normal look forward.
    var needsEarlyLook: ((Int32) -> Bool)?
    private var clientsSeen: Set<AudioObjectIDValue> = []
    private var hintPending = false
    private var nextHint: TimeInterval = 0
    private func checkForMutedHelper() {
        guard listening, needsEarlyLook != nil, processLookGap > 1, !hintPending, mayAsk(), !waitingAfterSlowLook else { return }
        let delay = nextHint - ProcessInfo.processInfo.systemUptime
        guard delay <= 0.125 else { return }
        hintPending = true
        // Registration can precede the first output buffers. Merge the first few notifications.
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.035, delay)) { [weak self] in
            guard let self else { return }
            self.hintPending = false
            guard self.listening, self.needsEarlyLook != nil, self.processLookGap > 1,
                  !self.reading, !self.polling, self.mayAsk(), !self.waitingAfterSlowLook else { return }
            self.polling = true
            let start = ProcessInfo.processInfo.systemUptime
            self.nextHint = start + 0.125
            let seen = self.clientsSeen
            self.queue.async {
                let clients = self.audio.newClients(excluding: seen)
                DispatchQueue.main.async { self.checkNewClients(clients, started: start) }
            }
        }
    }

    private func checkNewClients(_ clients: [AudioObjectIDValue: Int32], started: TimeInterval) {
        polling = false
        let now = ProcessInfo.processInfo.systemUptime
        guard now - started < staleAfter else { nextHint = now + 15; return }
        guard listening, let needsEarlyLook, processLookGap > 1, !reading, mayAsk(), !waitingAfterSlowLook else { return }
        for (id, pid) in clients where pid > 1 { clientsSeen.insert(id) }
        guard clients.values.contains(where: { $0 > 1 && needsEarlyLook($0) }) else { return }
        nextHint = now + 15
        Log.info("new helper of a quiet muted app: looking early")
        refresh([.processes], changes: [.processes])
    }

    /// Asks for a fresh look. Returns at once; `onUpdate` (then `then`) is called on the main thread when it is back.
    public func refresh(_ scope: ReadScope = .all, changes: [AudioSystemChange] = [], then: (() -> Void)? = nil) {
        wantScope.formUnion(inline ? .all : scope)
        for c in changes where !wantChanges.contains(c) { wantChanges.append(c) }
        if let then { wantThen.append(then) }
        pump()
    }

    /// The sound service answers again: whatever waited is asked now, in one look (the wait after slow looks ends
    /// too: the pulse has seen the service answer quickly several times in a row).
    public func resume() {
        slowLooks = 0; notBefore = 0
        askLater?.cancel(); askLater = nil
        wantScope.formUnion(.all); pump()
    }

    // Fix round 3 (B5): a look that waited on the sound service was thrown away and asked again AT ONCE, so a
    // service that answers slowly (the tester saw looks of 39 s and 24 s) was asked without a pause. Now the next
    // look waits: 1 s after the first slow one, then 2, 4, 8, 16, and 30 s from there on. A look that comes back in
    // time ends the waiting.
    /// Slow looks in a row (each was thrown away); 0 again after one that came back in time.
    public private(set) var slowLooks = 0
    /// How long the next look waits after `n` slow looks in a row.
    public var slowLookWait: (Int) -> TimeInterval = AudioGateway.defaultSlowLookWait
    public static func defaultSlowLookWait(_ n: Int) -> TimeInterval {
        n <= 0 ? 0 : min(30, pow(2, Double(min(n, 8) - 1)))
    }
    /// no look before this moment (`systemUptime`)
    private var notBefore: TimeInterval = 0
    private var askLater: DispatchWorkItem?
    /// true while the gateway waits after a slow look (nothing is asked of the sound service then)
    public var waitingAfterSlowLook: Bool { notBefore > ProcessInfo.processInfo.systemUptime }

    private func pump() {
        guard !reading, !wantScope.isEmpty, mayAsk() else { return }
        let wait = notBefore - ProcessInfo.processInfo.systemUptime
        if wait > 0, !inline {
            // one timer, however many requests come in meanwhile (they are merged into the look it starts)
            if askLater == nil {
                let w = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.askLater = nil
                    self.pump()
                }
                askLater = w
                DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: w)
            }
            return
        }
        let scope = wantScope, changes = wantChanges, thens = wantThen
        wantScope = []; wantChanges = []; wantThen = []
        looksStarted += 1
        if inline {
            let part = read(scope, changes)
            deliver(part, changes, thens)
            return
        }
        reading = true
        queue.async { [self] in
            let t0 = Date()
            let part = read(scope, changes)
            let took = Date().timeIntervalSince(t0)
            DispatchQueue.main.async { [self] in
                reading = false
                // A look that waited on the sound service is thrown away: questions that were on their way when the
                // service froze come back as "nothing there" (an empty device list would read as every speaker
                // unplugged). It is asked again once the service answers.
                if took > staleAfter || !mayAsk() {
                    looksDiscarded += 1
                    wantScope.formUnion(scope)
                    for c in changes where !wantChanges.contains(c) { wantChanges.append(c) }
                    wantThen = thens + wantThen
                    if took > staleAfter {
                        // B5: the next look waits (1, 2, 4 … 30 s) instead of being asked at once
                        slowLooks += 1
                        let wait = max(0, slowLookWait(slowLooks))
                        notBefore = ProcessInfo.processInfo.systemUptime + wait
                        Log.error("a look at the sound system took \(String(format: "%.1f", took)) s; not using it, asking again in \(String(format: "%.0f", wait)) s (slow look \(slowLooks) in a row)")
                    } else {
                        Log.error("the sound service stopped answering during a look; not using it, asking again when it answers")
                    }
                } else {
                    slowLooks = 0
                    deliver(part, changes, thens)
                }
                pump()
            }
        }
    }
    /// a look that took longer than this waited on the sound service (a full look takes 40–100 ms)
    public var staleAfter: TimeInterval = 3
    public private(set) var looksDiscarded = 0

    private struct Part {
        var devices: [AudioDevice]?
        var inputMutes: [String: Bool]?
        var defaults: (out: String?, system: String?, input: String?)?
        var processes: [AudioProcess]?
        var displays: [DisplayInfo]?
        var drivers: [String]?
    }

    /// The look itself (reading queue; the caller's thread when inline).
    private func read(_ scope: ReadScope, _ changes: [AudioSystemChange]) -> Part {
        var p = Part()
        if listening, changes.contains(where: { $0 != .defaultOutput && $0 != .defaultSystemOutput && $0 != .defaultInput }) {
            audio.syncListeners()
        }
        if scope.contains(.devices) {
            let devs = audio.devices()
            p.devices = devs
            var mutes: [String: Bool] = [:]
            for d in devs where d.isInput && !d.isHidden { if let m = audio.inputMute(uid: d.uid) { mutes[d.uid] = m } }
            p.inputMutes = mutes
        }
        if scope.contains(.defaults) {
            p.defaults = (audio.defaultOutputUID(), audio.defaultSystemOutputUID(), audio.defaultInputUID())
        }
        if scope.contains(.processes) {
            let procs = audio.processes()
            p.processes = procs
            lastPlaying = Set(procs.filter(\.isRunningOutput).map(\.id))
        }
        if scope.contains(.displays) {
            p.displays = displays.displays()
            p.drivers = displays.displayAudioDriverUIDs()
        }
        return p
    }

    private func deliver(_ p: Part, _ changes: [AudioSystemChange], _ thens: [() -> Void]) {
        looksFinished += 1
        if let d = p.devices { snapshot.devices = d }
        if let m = p.inputMutes { snapshot.inputMutes = m }
        if let d = p.defaults { snapshot.defaultOutputUID = d.out; snapshot.defaultSystemOutputUID = d.system; snapshot.defaultInputUID = d.input }
        if let pr = p.processes { snapshot.processes = pr; clientsSeen = Set(pr.map(\.id)) }
        if let d = p.displays { snapshot.displays = d }
        if let d = p.drivers { snapshot.displayDriverUIDs = d }
        if p.devices != nil && p.defaults != nil && p.processes != nil && p.displays != nil { snapshot.loaded = true }
        onUpdate?(changes)
        for t in thens { t() }
    }

    /// Four times a second: did an app start or stop playing without a notification? One cheap question per process;
    /// the full look follows only when the answer changed. Skipped while another look is on its way.
    public func pollPlaying() {
        if inline {
            let now = audio.playingObjects()
            if now != lastPlaying { refresh([.processes], changes: [.processes]) }
            return
        }
        guard listening, !polling, !reading, mayAsk(), !waitingAfterSlowLook else { return }
        polling = true
        queue.async { [self] in
            let changed = audio.playingObjects() != lastPlaying
            DispatchQueue.main.async { [self] in
                polling = false
                if changed { refresh([.processes], changes: [.processes]) }
            }
        }
    }

    /// Hands a change to the sound service. Returns at once; `then` gets the answer on the main thread. `snapshot`
    /// shows the new value straight away (and is corrected by a fresh look if the change was refused). While the
    /// sound service is not answering nothing is sent: `then(false)`.
    public func write(_ w: AudioWrite, then: ((Bool) -> Void)? = nil) {
        guard mayAsk() else { writesRefused += 1; then?(false); return }
        if inline {
            let ok = perform(w)
            if ok { expect(w) }
            then?(ok)
            return
        }
        expect(w)
        queue.async { [self] in
            let ok = perform(w)
            DispatchQueue.main.async { [self] in
                if !ok { refresh(.all) }
                then?(ok)
            }
        }
    }

    private func perform(_ w: AudioWrite) -> Bool {
        switch w {
        case .defaultOutput(let uid): return audio.setDefaultOutput(uid: uid)
        case .defaultSystemOutput(let uid): return audio.setDefaultSystemOutput(uid: uid)
        case .defaultInput(let uid): return audio.setDefaultInput(uid: uid)
        case .inputMute(let uid, let m): return audio.setInputMute(uid: uid, m)
        }
    }

    /// What the snapshot should say once the change went through.
    private func expect(_ w: AudioWrite) {
        func present(_ uid: String) -> Bool { snapshot.devices.contains { $0.uid == uid } }
        switch w {
        case .defaultOutput(let uid): if present(uid) { snapshot.defaultOutputUID = uid }
        case .defaultSystemOutput(let uid): if present(uid) { snapshot.defaultSystemOutputUID = uid }
        case .defaultInput(let uid): if inline || present(uid) { snapshot.defaultInputUID = uid }
        case .inputMute(let uid, let m): snapshot.inputMutes[uid] = m
        }
    }

    /// Runs `work` on the reading queue (speaker test, mic meter: they talk to the sound service too).
    public func background(_ work: @escaping () -> Void) {
        if inline { work() } else { queue.async(execute: work) }
    }
}

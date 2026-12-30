import Combine
import Foundation
import Observation

/// Restarts the Mac's sound service through the privileged helper (implemented by the app; faked in tests).
/// Only ever on the person's own press of "Repair now" (fix round 24 Dec, A1).
public protocol RepairService: AnyObject {
    /// true when the helper is installed and approved
    var isReady: Bool { get }
    var statusText: String { get }
    /// Installs (registers) the helper; may need the user's approval in System Settings.
    func install() -> Bool
    func restartSoundService(completion: @escaping (Bool, String) -> Void)
    /// May the sound service be restarted now? The helper decides (A3); nil = it could not be asked.
    func allowance(completion: @escaping (RepairAllowance?) -> Void)
    /// Part 2 (4): takes the registered helper away and registers the one inside this copy of the app, so a helper
    /// left behind by an older Soundmap (still running: launchd keeps the old process) is replaced without a restart
    /// of the Mac. `completion(ready, what to tell the person if not)`.
    func replaceHelper(completion: @escaping (Bool, String) -> Void)
}

/// Stands in for the helper, with the helper's own limit (10 minutes apart, 3 a day).
public final class FakeRepairService: RepairService {
    public var isReady = true
    public var statusText = "Helper installed"
    /// restarts that really happened
    public var restarts = 0
    /// calls the limit refused
    public var refused = 0
    public var result = true
    /// E9: what the helper answers instead ("the AirPlay part could not be stopped / restarted"); `ok` true counts
    /// as a restart that happened
    public var scripted: (ok: Bool, line: String)?
    public var limiter = RestartLimiter()
    public var now: () -> Date = Date.init
    /// true: behaves like 2.0.2's helper: it cannot say whether a restart is allowed, and it has no limit
    public var oldHelper = false
    public init() {}
    public func install() -> Bool { isReady = true; return true }
    public func restartSoundService(completion: @escaping (Bool, String) -> Void) {
        let t = now()
        if oldHelper { restarts += 1; completion(result, "ok"); return }
        if case .refused(let until, let tooSoon) = limiter.verdict(now: t) {
            refused += 1
            completion(false, RestartLimiter.reason(until: until, tooSoon: tooSoon, now: t)); return
        }
        if let scripted {
            if scripted.ok { limiter.record(now: t); restarts += 1 }
            completion(scripted.ok, scripted.line); return
        }
        limiter.record(now: t)
        restarts += 1
        completion(result, result ? "ok" : "failed")
    }
    public func allowance(completion: @escaping (RepairAllowance?) -> Void) {
        completion(oldHelper ? nil : RepairAllowance(limiter.verdict(now: now()), now: now()))
    }
    public var replacements = 0
    /// false: macOS wants the person's approval again after the replacement
    public var replaceSucceeds = true
    /// true: the old helper goes, but macOS does not start the new one (it stays registered and silent)
    public var replaceStuck = false
    public static let stuckText = "macOS has not started the new helper yet. One more step, once: in System Settings › General › Login Items & Extensions, under “Allow in the Background”, switch Soundmap off and then on again. Soundmap notices by itself."
    public func replaceHelper(completion: @escaping (Bool, String) -> Void) {
        replacements += 1
        if replaceStuck { oldHelper = true; isReady = true; completion(false, Self.stuckText); return }
        if replaceSucceeds { oldHelper = false; isReady = true; completion(true, "") }
        else {
            // the old helper is gone either way; the new one may not run before the approval
            oldHelper = false; isReady = false; statusText = "Repair helper waits for approval in Login Items"
            completion(false, "The old helper is gone. macOS asks once more before the new one may run: switch Soundmap on in System Settings › General › Login Items & Extensions. Nothing else is needed.")
        }
    }
}

/// Live meter values, kept apart from the main state so 20 Hz updates only redraw meters.
@Observable
public final class LevelStore {
    public var apps: [String: [Float]] = [:]
    public var master: [Float] = [0, 0]
    public var devices: [String: Float] = [:]
    public var mic: Float = 0
    public init() {}
    public func level(_ bundleID: String) -> Float { apps[bundleID].map { max($0[0], $0[1]) } ?? 0 }
}

/// One row of "Playing now" / one mixer strip.
public struct AppRow: Identifiable, Hashable {
    public var id: String { bundleID }
    public var bundleID: String
    public var name: String
    public var pids: [Int32]
    public var playing: Bool
    public var volume: Double
    public var muted: Bool
    public var soloed: Bool
    public var ducked: Bool
    public var outputs: [String]
    public var reason: Router.OutputReason
    public var eq: EQSettings
    public var pinned: Bool
    public var isCallApp: Bool
    public var error: String?
}

/// One output device as the UI shows it.
public struct OutputRow: Identifiable, Hashable {
    public var id: String { uid }
    public var uid: String
    public var name: String
    public var systemName: String
    public var kind: DeviceKind
    public var subtitle: String
    public var active: Bool
    public var isMain: Bool
    public var isAlert: Bool
    public var channels: Int
    public var sampleRate: Double
    public var display: DisplayInfo?
    public var settings: DeviceSettings
    public var hasHardwareVolume: Bool
}

@MainActor
@Observable
public final class SoundmapController {
    // MARK: services
    @ObservationIgnored public let audio: AudioSystemProviding
    /// Fix round 24 Dec (D1): every look at, and every change to, the Mac's sound goes through here, off the main thread.
    @ObservationIgnored public let gateway: AudioGateway
    /// E1: does the sound service answer? (nil in screenshots and most unit tests: always taken as answering)
    @ObservationIgnored public let pulse: SoundServicePulse?
    @ObservationIgnored public let displaysProvider: DisplayProviding
    @ObservationIgnored public let processInfoProvider: ProcessInfoProviding
    @ObservationIgnored public let windowList: WindowListProviding
    @ObservationIgnored public let engine: AudioEngineProtocol
    @ObservationIgnored public let store: SettingsStore?
    @ObservationIgnored public let repair: RepairService
    @ObservationIgnored public var now: () -> Date = Date.init

    // MARK: state
    public var settings: SoundmapSettings {
        didSet {
            // round 4 (F1): the model's hard caps hold whoever writes it (500 apps, 100 scenes, 10 phones …)
            if settings.overCounts { settings.enforceLimits(keepFirst: { [apps] id in apps.contains { $0.bundleID == id } }) }
            scheduleSave()
        }
    }
    public private(set) var devices: [AudioDevice] = []
    public private(set) var displays: [DisplayInfo] = []
    public private(set) var screenAudio: [UInt32: String] = [:]
    public private(set) var apps: [AppAudio] = []
    public private(set) var systemDefaultUID: String?
    public private(set) var systemAlertUID: String?
    public private(set) var history: [HistoryEvent] = []
    public private(set) var doctor: DoctorReport = .empty
    public private(set) var engineState: EngineState = .off
    /// Round 3 (E1, I4): why nothing may be handed to the engine right now (nil = nothing holds it). While this is
    /// set, no timer, look or device change makes the engine build anything.
    public enum EngineHold: Equatable, Sendable { case quitting, repairing }
    public private(set) var engineHold: EngineHold?
    public private(set) var soloBundleID: String?
    public private(set) var ducked: Set<String> = []
    public private(set) var followDisplays: [String: UInt32] = [:]
    /// bundleID -> display holding the app's frontmost window (all playing apps; drives the Desk Map orbs)
    public private(set) var windowDisplays: [String: UInt32] = [:]
    public private(set) var repairing = false
    public private(set) var lastRepairResult: String?
    /// A3: what the helper says about restarting the sound service now (nil = not asked yet)
    public private(set) var repairAllowance: RepairAllowance?
    /// Part 2 (4): a helper is registered but cannot say whether a restart is allowed: it is one left behind by an
    /// older Soundmap (2.0.2's has no limit). It is never used; Sound Doctor offers "Update helper".
    public private(set) var helperOutdated = false
    public private(set) var replacingHelper = false
    /// "Update helper" took the old helper away, but macOS has not started the new one: the person is asked to
    /// switch Soundmap off and on under "Allow in the Background" (`lastRepairResult` says so). Soundmap keeps asking
    /// the helper every few seconds and notices by itself when it answers.
    public private(set) var helperUpdateStuck = false
    @ObservationIgnored private var askingAllowance = false
    @ObservationIgnored private var lastHelperLook = Date.distantPast
    /// E1: how the Mac's sound service answers. While it is not `.ok` Soundmap waits and changes nothing.
    public private(set) var soundService: SoundServiceHealth = .ok
    public var soundServiceWaiting: Bool { soundService != .ok }
    /// The one calm line the panel and Sound Doctor show while the sound service is not answering.
    public static let waitingText = "The Mac's sound service is not answering. Soundmap is waiting and changing nothing."
    public let levels = LevelStore()
    public let remote = RemoteStatus()
    /// Fix round 3 (B6 / E3): apps the engine has set aside (bundle ID → status); the screens read it.
    public var routeStatus: [String: RouteStatus] = [:]
    public private(set) var micMuted = false
    // v2
    /// connected Bluetooth headphones with battery (AirPods card)
    public internal(set) var headphones: [HeadphoneInfo] = []
    /// Bluetooth address -> class of device minor type (from system_profiler; speakers never get binaural)
    public internal(set) var bluetoothClasses: [String: String] = [:]
    /// the Bluetooth headset that is the main output, as the Hi-Fi Guard sees it
    public internal(set) var headset: HeadsetStatus?
    /// live Space routes + ear profile answer
    public internal(set) var spatial = SpatialInfo()
    /// head tracking as it runs now (set by the app's tracker)
    public var headTracking = HeadTrackingStatus()
    /// the connected headphones report head motion (set by the app: CMHeadphoneMotionManager / known model)
    public var headphoneMotion = false { didSet { if headphoneMotion != oldValue { applyPlans() } } }
    /// "Switch back to hi-fi" was pressed at (advice appears if call mode stays)
    public internal(set) var hiFiSwitchBackAt: Date?
    /// `hiFiAdvice` as last published by the slow tick (so the banner redraws when it appears)
    public internal(set) var shownHiFiAdvice: String?
    @ObservationIgnored public var battery: HeadphoneBatteryProviding?
    @ObservationIgnored var batteryAlerts = BatteryAlerts()
    @ObservationIgnored var lastBatteryRead = Date.distantPast
    @ObservationIgnored var hadHeadset = false
    @ObservationIgnored var classAsked: Set<String> = []
    /// the last Bluetooth headset that was the main output (its disconnect ends "use its mic on purpose")
    @ObservationIgnored var lastHeadsetOutputUID: String?
    /// low-battery alert for the app to show as a notification
    @ObservationIgnored public var onLowBattery: ((BatteryAlerts.Alert) -> Void)?
    @ObservationIgnored private var lastPlayingPIDs = Set<Int32>()
    @ObservationIgnored private var micMeter: MicMeter?
    /// Fix round v2-1 (H2): the apps Soundmap holds a tap on changed (the app writes them for the guardian process).
    @ObservationIgnored public var onTappedPIDsChange: (([Int32]) -> Void)?
    @ObservationIgnored private var lastTappedPIDs: [Int32] = []
    /// Apps shown even when quiet for a moment (bundleID -> last time they played)
    @ObservationIgnored private var lastPlayed: [String: Date] = [:]
    @ObservationIgnored private var wasPlaying: Set<String> = []
    @ObservationIgnored private var knownOutputUIDs: Set<String> = []
    @ObservationIgnored private var firstSeenMissing: [String: Date] = [:]
    @ObservationIgnored private var ingestedOnce = false
    /// the input the Hi-Fi Guard is switching to right now (its answer has not come back yet)
    @ObservationIgnored var guardSwitchingTo: String?
    @ObservationIgnored private var waitingSince: Date?
    /// Time given to the sound service to come back before checking again (shorter in tests).
    @ObservationIgnored public var repairSettleDelay: TimeInterval = 3
    @ObservationIgnored private var debouncer = FollowDebouncer()
    @ObservationIgnored private var timers: [Timer] = []
    @ObservationIgnored private var saveWork: DispatchWorkItem?
    @ObservationIgnored private var inTimeWindow: Set<String> = []
    @ObservationIgnored private var started = false
    @ObservationIgnored private var smoothed: [String: [Float]] = [:]
    /// Fired (throttled by the listener) whenever something the remote shows changed.
    @ObservationIgnored public var onChange: (() -> Void)?

    public static let quietGrace: TimeInterval = 8

    public init(audio: AudioSystemProviding, displays: DisplayProviding, processInfo: ProcessInfoProviding,
                windows: WindowListProviding, engine: AudioEngineProtocol, store: SettingsStore?, repair: RepairService,
                pulse: SoundServicePulse? = nil) {
        self.audio = audio
        self.gateway = AudioGateway(audio: audio, displays: displays)
        self.pulse = pulse
        self.displaysProvider = displays
        self.processInfoProvider = processInfo
        self.windowList = windows
        // the real engine never runs on the main thread: it gets its own queue and timer (D1)
        self.engine = engine is TapEngine ? EngineFront(engine) : engine
        self.store = store
        self.repair = repair
        self.settings = store?.loadSettings() ?? SoundmapSettings()
        self.history = store?.loadHistory() ?? []
        self.routeFixes = store?.loadRepairs() ?? []
    }

    // MARK: lifecycle

    /// Starts listening and the timers. `live` = false for screenshots/tests (no timers).
    public func start(live: Bool = true) {
        guard !started else { return }
        started = true
        gateway.onUpdate = { [weak self] changes in MainActor.assumeIsolated { self?.ingest(changes) } }
        engine.onStateChange = { [weak self] st in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.engineChanged(st) } }
        }
        engine.onRouteEvent = { [weak self] e in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.routeEvent(e) } }
        }
        engine.onNotice = { [weak self] n in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.engineNotice(n) } }
        }
        if let pulse {
            // E1: while the sound service does not answer, the engine changes nothing and nothing is asked or sent
            engine.soundServiceOK = { [weak pulse] in (pulse?.health ?? .ok) == .ok }
            gateway.mayAsk = { [weak pulse] in (pulse?.health ?? .ok) == .ok }
            pulse.onChange = { [weak self] h in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.soundServiceChanged(h) } }
            }
            soundService = pulse.health
            if soundService != .ok { waitingSince = now() }
            if live { pulse.start() }
        }
        // the first look: with the real sound system it comes back a moment later (`ingest`), with fakes at once
        gateway.start(listen: live)
        refreshRepairAllowance()   // also tells an older helper apart (part 2, 4)
        guard live else { return }
        // The engine (watchdog, retries, permission) ticks itself at 20 Hz on its own queue (`EngineFront`); the meters
        // at 15 Hz — the remote's rate too. Every level update redraws each visible meter, and that redraw is most of
        // the app's CPU with a window open.
        timers.append(Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tickLevels() } })
        timers.append(Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tickFollow() } })
        timers.append(Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.runDoctor() } })
        timers.append(Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tickSlow() } })
        for t in timers { RunLoop.main.add(t, forMode: .common) }
    }

    /// Tears every tap down (app quit / SIGTERM). Apps play normally again.
    public func shutdown() {
        timers.forEach { $0.invalidate() }
        timers.removeAll()
        // The Core Audio listeners end with the process: taking 100 or more of them off one by one only made quitting slow.
        gateway.stop()
        pulse?.stop()
        engineHold = .quitting   // E1: nothing is built after this, whatever still arrives
        engine.stopAll()
        // the engine lets go on its own queue; quitting waits for that, but never for long: if the sound service is
        // not answering, the taps end with the process and the guardian un-mutes what is left
        if let front = engine as? EngineFront, !front.flush(timeout: shutdownWait) {
            Log.error("quit: the engine did not finish letting go within \(shutdownWait) s; leaving the rest to the guardian")
        }
        saveNow()
    }
    @ObservationIgnored public var shutdownWait: TimeInterval = 2

    // MARK: derived

    public var router: Router {
        var r = Router(settings: settings, outputs: devices.filter(\.isOutput), systemDefaultUID: systemDefaultUID)
        r.soloBundleID = soloBundleID
        r.duckedBundleIDs = ducked
        r.activeScene = activeScene
        r.headphoneMotion = headphoneMotion
        r.bluetoothClasses = bluetoothClasses
        var targets: [String: String] = [:]
        for (b, d) in followDisplays { if let uid = screenAudio[d] { targets[b] = uid } }
        r.followTargets = targets
        return r
    }

    public var activeScene: SoundScene? { settings.scenes.first { $0.id == settings.activeSceneID } }
    public var outputDevices: [AudioDevice] { devices.filter { $0.isOutput && !$0.isHidden } }
    public var inputDevices: [AudioDevice] { devices.filter { $0.isInput && !$0.isHidden } }
    public var mainOutputUID: String? { router.mainOutputUID }
    public var externalScreens: [DisplayInfo] { displays.filter { !$0.isBuiltin } }

    public var playingApps: [AppRow] {
        let r = router
        let t = now()
        // Round 3b: an app that only records (its output "runs" because its microphone device also plays) is not
        // playing: the engine listens to it without routing it, and it does not belong under "Playing now".
        let recording = engine.recordingOnlyApps()
        return apps.filter { !recording.contains($0.bundleID) }
            .filter { $0.isPlaying || (lastPlayed[$0.bundleID].map { t.timeIntervalSince($0) < Self.quietGrace } ?? false) }
            .map { row(for: $0, router: r) }
    }

    public func row(for a: AppAudio, router r: Router? = nil) -> AppRow {
        let r = r ?? router
        let s = settings.app(a.bundleID)
        let o = r.outputs(for: a.bundleID)
        return AppRow(bundleID: a.bundleID, name: a.name, pids: a.pids, playing: a.isPlaying, volume: s.volume, muted: s.muted,
                      soloed: soloBundleID == a.bundleID, ducked: ducked.contains(a.bundleID), outputs: o.uids, reason: o.reason,
                      eq: s.eq, pinned: s.pinned, isCallApp: settings.isCallApp(a.bundleID), error: engine.errors[a.bundleID])
    }

    public func kind(of d: AudioDevice) -> DeviceKind {
        if let k = settings.device(d.uid).kind { return k }
        if d.transport.isScreenLink, let disp = display(forDeviceUID: d.uid) { return disp.looksLikeTV ? .tv : .screen }
        return d.guessedKind
    }

    public func display(forDeviceUID uid: String) -> DisplayInfo? {
        guard let id = screenAudio.first(where: { $0.value == uid })?.key else { return nil }
        return displays.first { $0.id == id }
    }

    public func screenName(_ d: DisplayInfo) -> String {
        if let n = settings.screenNames[d.stableKey], !n.isEmpty { return n }
        let same = displays.filter { $0.name == d.name }
        if same.count > 1, let idx = same.sorted(by: { $0.frame.minY < $1.frame.minY }).firstIndex(of: d) {
            return "\(d.name) (\(idx == 0 ? "upper" : idx == same.count - 1 ? "lower" : "\(idx + 1)"))"
        }
        return d.name
    }

    public func deviceName(_ uid: String) -> String {
        if let n = settings.device(uid).friendlyName, !n.isEmpty { return n }
        if let d = display(forDeviceUID: uid) { return screenName(d) }
        if let d = devices.first(where: { $0.uid == uid }) { return d.name }
        return settings.device(uid).lastSeenName ?? "Missing device"
    }

    /// "via Samsung (lower) · HDMI" / "USB · mic + output" / "Built-in"
    public func deviceSubtitle(_ uid: String, short: Bool = false) -> String {
        guard let d = devices.first(where: { $0.uid == uid }) else { return "not connected" }
        let k = kind(of: d)
        if let disp = display(forDeviceUID: uid) {
            let sname = screenName(disp)
            let chans = d.outputChannels >= 6 ? " · \(d.outputChannels == 6 ? "5.1" : d.outputChannels == 8 ? "7.1" : "\(d.outputChannels) ch")" : ""
            if deviceName(uid) != sname { return "\(short ? "" : "via ")\(sname) · \(d.transport.label)" }
            return "\(disp.name)\(chans) · \(d.transport.label)"
        }
        switch k {
        case .usb, .bluetooth: return "\(d.transport.label)\(d.isInput ? " · mic + output" : "")"
        case .virtual: return "Virtual · for recording"
        case .builtin: return "Built-in"
        case .airplay: return "AirPlay"
        default: return d.typeLabel
        }
    }

    public var outputRows: [OutputRow] {
        let main = mainOutputUID
        var active = Set<String>()
        for a in playingApps where !a.muted { active.formUnion(a.outputs) }
        let order = settings.preferredOutputOrder
        // A fixed order (your preferred order, then by name): picking a device must never move it under the pointer.
        let devs = outputDevices.sorted { a, b in
            let ia = order.firstIndex(of: a.uid) ?? Int.max, ib = order.firstIndex(of: b.uid) ?? Int.max
            if ia != ib { return ia < ib }
            let na = deviceName(a.uid), nb = deviceName(b.uid)
            return na != nb ? na.localizedStandardCompare(nb) == .orderedAscending : a.uid < b.uid
        }
        return devs.map { d in
            OutputRow(uid: d.uid, name: deviceName(d.uid), systemName: d.name, kind: kind(of: d), subtitle: deviceSubtitle(d.uid, short: true),
                      active: active.contains(d.uid), isMain: d.uid == main, isAlert: d.uid == systemAlertUID,
                      channels: d.outputChannels, sampleRate: d.sampleRate, display: display(forDeviceUID: d.uid),
                      settings: settings.device(d.uid), hasHardwareVolume: d.hasHardwareVolume)
        }
    }

    // MARK: refresh

    /// E1: the sound service started or stopped answering.
    private func soundServiceChanged(_ h: SoundServiceHealth) {
        guard h != soundService else { return }
        let was = soundService
        soundService = h
        if h != .ok {
            if was == .ok { waitingSince = now(); Log.error("the sound service is not answering (\(h.rawValue)): waiting, changing nothing") }
        } else {
            let secs = waitingSince.map { max(1, Int(now().timeIntervalSince($0).rounded())) }
            waitingSince = nil
            Log.error("the sound service answers again: one fresh look, then as usual")
            addHistory("The Mac's sound service did not answer for \(secs.map { $0 >= 120 ? "\($0 / 60) minutes" : "\($0) seconds" } ?? "a while"). Soundmap waited and changed nothing.", .info)
            // ten seconds of quick answers have passed: one refresh, then normal
            gateway.resume()
        }
        onChange?()
    }

    /// C6: the engine holds still because too much was asked of the sound service in a short time.
    private func engineNotice(_ n: EngineNotice) {
        switch n {
        case .calm(let seconds):
            addHistory("A lot changed at once (apps or speakers coming and going), so Soundmap is holding still for \(seconds >= 60 ? "\(seconds / 60) minute\(seconds >= 120 ? "s" : "")" : "\(seconds) seconds") to keep the Mac's sound steady. Sound that is already playing goes on.", .info)
        case .longCalm(let minutes):
            addHistory("Soundmap has changed a lot about the Mac's sound in the last hour, so it is holding still for \(minutes) minutes to give the sound service a rest. Sound that is already playing goes on; an app that starts now plays on the Mac's own output until then.", .info)
        case .letGo(let bundleID, let speakerGone):
            let name = apps.first { $0.bundleID == bundleID }?.name ?? AppGrouper.fallbackName(bundleID)
            addHistory(speakerGone
                ? "**\(name)**'s speaker went away while Soundmap was holding still, so it plays on the Mac's own output for a moment. Soundmap takes it back by itself."
                : "**\(name)**'s sound kept cutting out (the Mac is very busy), so Soundmap let it play on the Mac's own output for a moment. Soundmap takes it back by itself.", .route)
        case .setAside(let bundleID, let until, let reason):
            // (the words are builder B's `RouteStatus`: the same on the panel row, in Sound Doctor and in History)
            let name = appName(bundleID)
            let why: String
            switch reason {
            case .helpers: why = SetAsideReason.manyHelpers(name)
            case .unsteady: why = SetAsideReason.keepsBreaking(name)
            case .cannotBuild: why = SetAsideReason.cannotTakeOver(name)
            }
            routeStatus[bundleID] = .setAside(until: until, reason: why)
            if let line = setAsideLine(bundleID) {
                addHistory(line.replacingOccurrences(of: name, with: "**\(name)**", options: [], range: line.range(of: name)) + " " + RouteStatus.meanwhile(app: name), .route)
            }
            runDoctor()
        case .backFromAside(let bundleID):
            guard routeStatus[bundleID] != nil else { return }
            routeStatus[bundleID] = nil
            addHistory("Soundmap is carrying **\(appName(bundleID))**'s sound again.", .route)
            runDoctor()
        }
    }

    /// Hands a change to the sound service (never waits for it). Nothing is sent while the service is not answering.
    @discardableResult
    func change(_ w: AudioWrite, then: ((Bool) -> Void)? = nil) -> Bool {
        guard !soundServiceWaiting else { then?(false); return false }
        gateway.write(w, then: then)
        // the gateway's snapshot already shows the new value: keep our copies in step so the next plan uses it
        systemDefaultUID = gateway.snapshot.defaultOutputUID
        systemAlertUID = gateway.snapshot.defaultSystemOutputUID
        return true
    }

    @discardableResult
    func sendDefaultInput(_ uid: String) -> Bool { change(.defaultInput(uid)) }

    /// A look came back from the gateway (`changes`: what asked for it).
    private func ingest(_ changes: [AudioSystemChange]) {
        let restarted = changes.contains(.serviceRestarted)
        if restarted {
            // every tap and aggregate died with the sound service: their numbers are forgotten (not destroyed: they may
            // belong to someone else's device by now), and the routes are built again by the `applyPlans` below
            engine.serviceRestarted()
            quietUntil = now().addingTimeInterval(6)
            addHistory("The Mac's sound service restarted, so Soundmap set every app up again.", .info)
        }
        guard ingestedOnce else {
            process()
            // nothing is compared before the first full look
            if gateway.snapshot.loaded {
                ingestedOnce = true
                knownOutputUIDs = Set(gateway.snapshot.devices.filter(\.isOutput).map(\.uid))
                micMuted = inputUID.flatMap { gateway.snapshot.inputMutes[$0] } ?? false
                if micMuted, let u = inputUID { mutedInputs.insert(u) }
                runDoctor()
            }
            return
        }
        let deviceChange = restarted || changes.contains { c in
            if c == .devices { return true }
            if case .deviceAlive = c { return true }
            return false
        }
        // part 2 (1d): the engine gathers the output changes that follow a change of devices or of the main output
        if deviceChange || changes.contains(.defaultOutput) { engine.devicesChanged() }
        noteProcessList(looked: changes.contains(.processes))
        if deviceChange { devicesChanged() } else { process() }
        if restarted { applyPlans(); runDoctor() }
    }

    /// Asks for a fresh look at the screens (the answer arrives through `ingest`; at once with fakes).
    public func refreshDisplays() { gateway.refresh([.displays]) }

    /// Asks for a fresh look at devices, apps and screens, then re-plans the engine. Never waits: with the real sound
    /// system the look comes back a moment later; meanwhile the plan is made again from what is known.
    public func refresh() {
        gateway.refresh(.all)
        if !gateway.inline { process() }
    }

    /// "Check again" in Sound Doctor: a fresh look, then the checks.
    public func checkAgain() {
        gateway.refresh(.all) { [weak self] in MainActor.assumeIsolated { self?.runDoctor() } }
        refreshRepairAllowance()
    }

    /// Takes the gateway's snapshot (devices, apps, defaults, screens) and re-plans the engine. No look, no waiting.
    private func process() {
        let snap = gateway.snapshot
        if displays != snap.displays { displays = snap.displays }
        let drivers = Set(snap.displayDriverUIDs)
        for d in displays where !d.isBuiltin {
            if let e = d.edidUUID, drivers.contains(e), !settings.screensWithAudio.contains(d.stableKey) {
                settings.screensWithAudio.append(d.stableKey)
            }
        }
        devices = snap.devices.filter { !$0.isHidden && $0.isAlive }
        systemDefaultUID = snap.defaultOutputUID
        systemAlertUID = snap.defaultSystemOutputUID
        screenAudio = ScreenAudioMatcher.match(displays: displays, devices: devices)
        for d in devices { if settings.devices[d.uid]?.lastSeenName != d.name { settings.devices[d.uid, default: DeviceSettings()].lastSeenName = d.name } }
        let grouper = AppGrouper(info: processInfoProvider)
        let newApps = grouper.group(snap.processes)
        let t = now()
        for a in newApps where a.isPlaying { lastPlayed[a.bundleID] = t }
        apps = newApps
        // transitions: app started playing
        let playingNow = Set(newApps.filter(\.isPlaying).map(\.bundleID))
        for b in playingNow.subtracting(wasPlaying) { appStartedPlaying(b) }
        wasPlaying = playingNow
        // ducking
        let playingApps = newApps.filter { playingNow.contains($0.bundleID) }
        let newDucked = Router.ducked(playing: playingApps, settings: settings)
        if newDucked != ducked {
            if !newDucked.isEmpty && ducked.isEmpty, let call = playingApps.first(where: { settings.isCallApp($0.bundleID) }) {
                addHistory("**\(call.name)** started, so other sound dropped to \(Safe.int(settings.duckingLevel * 100))%.", .ducking)
            } else if newDucked.isEmpty && !ducked.isEmpty {
                addHistory("The call ended, so other sound went back to its own volume.", .ducking)
            }
            ducked = newDucked
        }
        runHiFiGuard()
        followInputForMute()
        updateMicMeter()
        let live = inputUID
        if live != shownInputUID { shownInputUID = live }
        applyPlans()
        onChange?()
    }

    /// Re-plans from what is known (a setting changed; nothing needs to be asked of the sound service).
    public func replan() { process() }

    /// `byUser`: the person changed where an app plays just now (goes through even while the engine holds still, C6).
    public func applyPlans(byUser: Bool = false) {
        gateway.needsEarlyLook = nil
        // E1 (I4): quitting, or a repair is under way: nothing is handed to the engine
        guard engineHold == nil else { return }
        // switched off: every tap goes (also the muted taps kept for paused apps), apps play on their own again
        guard settings.engineEnabled else {
            if !engineStopped { engineStopped = true; engine.stopAll() }
            return
        }
        engineStopped = false
        let t = now()
        if processChurn, settings.apps.contains(where: { b, s in
            (s.muted || s.volume == 0) && routeStatus[b]?.isSetAside(now: t) != true
        }) {
            gateway.needsEarlyLook = { [weak self] pid in
                MainActor.assumeIsolated { self?.isQuietMutedClient(pid) ?? false }
            }
        }
        let r = router
        let wanted = apps.filter { $0.isPlaying || (lastPlayed[$0.bundleID].map { t.timeIntervalSince($0) < Self.quietGrace } ?? false) }
        engine.apply(wanted.compactMap { r.plan(for: $0) }, byUser: byUser)
        // round 3c: the apps that are there but not playing, for routes the engine keeps between two sounds
        let playingOrJust = Set(wanted.map(\.bundleID))
        let idle = apps.filter { !playingOrJust.contains($0.bundleID) && !$0.processObjectIDs.isEmpty }
        if !idle.isEmpty { engine.idleProcesses(Dictionary(idle.map { ($0.bundleID, $0.processObjectIDs) }, uniquingKeysWith: { a, _ in a })) }
    }
    @ObservationIgnored private var engineStopped = false

    /// Only a hint. Routing still uses the normal process snapshot and AppGrouper.
    private func isQuietMutedClient(_ pid: Int32) -> Bool {
        guard engineHold == nil, settings.engineEnabled, processChurn else { return false }
        // Opening the parent is often silent. Reserve the extra look for a child that follows it.
        guard let owner = processInfoProvider.responsiblePID(for: pid), owner > 1, owner != pid else { return false }
        guard let b = processInfoProvider.bundleID(forPID: owner), let s = settings.apps[b], s.muted || s.volume == 0,
              routeStatus[b]?.isSetAside(now: now()) != true else { return false }
        return !apps.contains { $0.bundleID == b && $0.isPlaying }
    }

    /// The device list changed (the fresh look is already in the gateway's snapshot).
    private func devicesChanged() {
        let before = knownOutputUIDs
        let oldNames = Dictionary(devices.map { ($0.uid, deviceName($0.uid)) }, uniquingKeysWith: { a, _ in a })
        let oldDefault = systemDefaultUID
        process()
        let now = Set(outputDevices.map(\.uid))
        knownOutputUIDs = now
        let gone = before.subtracting(now), came = now.subtracting(before)
        // right after the sound service restarts, devices blink out and back: no alarms, no switching
        let quiet = self.now() < quietUntil
        for uid in gone where !quiet {
            let name = oldNames[uid] ?? settings.device(uid).lastSeenName ?? "A device"
            var target = mainOutputUID
            if uid == oldDefault || systemDefaultUID == nil || !router.isPresent(systemDefaultUID ?? "") {
                if let fb = router.fallbackUID(excluding: [uid]) {
                    if fb != systemDefaultUID { change(.defaultOutput(fb)) }
                    target = fb
                }
            }
            let to = target.map(deviceName) ?? "another output"
            addHistory("**\(name)** dropped out, so sound moved to **\(to)** until \(name.hasSuffix("s") ? "they return" : "it returns").", .device)
        }
        for uid in came where !quiet {
            if let back = router.preferredSwitch(), back == uid {
                change(.defaultOutput(uid))
                addHistory("**\(deviceName(uid))** came back, so sound moved back to \(deviceName(uid).hasSuffix("s") ? "them" : "it").", .device)
            } else if settings.apps.values.contains(where: { $0.outputs.contains(uid) }) {
                addHistory("**\(deviceName(uid))** came back, so its apps play there again.", .device)
            }
            deviceConnected(uid)
        }
        if !gone.isEmpty || !came.isEmpty {
            if !gateway.inline { applyPlans() }
            gateway.refresh(.all) { [weak self] in MainActor.assumeIsolated { self?.runDoctor() } }
        }
    }

    @ObservationIgnored private var routeFixes: [AppSoundProblem] = []
    @ObservationIgnored private var brokenSince: [String: Date] = [:]

    /// The engine watchdog found a route without sound, or set one up again.
    public func routeEvent(_ e: RouteEvent) {
        let name = apps.first { $0.bundleID == e.bundleID }?.name ?? AppGrouper.fallbackName(e.bundleID)
        if e.fixed {
            brokenSince[e.bundleID] = nil
            if e.quick {
                // a blip of a fraction of a second: one history line (with a count), not a Doctor issue
                addHistory("**\(name)** went quiet for a moment; Soundmap brought it straight back.", .route)
                runDoctor()
                return
            }
            routeFixes.append(AppSoundProblem(id: e.bundleID, name: name, problem: e.problem, date: e.date))
            let hourAgo = e.date.addingTimeInterval(-3600)
            routeFixes.removeAll { $0.date < hourAgo }
            if routeFixes.count > 500 { routeFixes.removeFirst(routeFixes.count - 500) }
            store?.save(repairs: routeFixes, now: now())
            addHistory("**\(name)** lost its sound (\(e.problem)), so Soundmap set it up again.", .route)
        } else if brokenSince[e.bundleID] == nil {
            brokenSince[e.bundleID] = e.date
        }
        runDoctor()
    }

    /// For screenshots / tests.
    public func debugSetEngineState(_ st: EngineState) { engineChanged(st) }

    private func engineChanged(_ st: EngineState) {
        let old = engineState
        engineState = st
        if st == .permissionMissing && old != .permissionMissing {
            addHistory("Soundmap cannot hear apps yet, so it left them playing normally. Allow **System Audio Recording** to use per-app volume.", .info)
        }
    }

    // MARK: timers

    private func tickLevels() {
        let raw = engine.takeLevels()
        var appsL: [String: [Float]] = [:]
        var m: [Float] = [0, 0]
        var dev: [String: Float] = [:]
        let decay: Float = 0.743   // = 0.8 per 1/20 s: meters fall as fast as before at 15 updates a second
        let r = router
        // values are rounded to 1/256 and tiny tails snap to 0, so silence stops redrawing the meters entirely
        func q(_ x: Float) -> Float { x < 0.004 ? 0 : (x * 256).rounded() / 256 }
        for (b, v) in raw {
            let prev = smoothed[b] ?? [0, 0]
            let l = q(max(v.0, prev[0] * decay)), rr = q(max(v.1, prev[1] * decay))
            appsL[b] = [l, rr]
            m[0] = max(m[0], l); m[1] = max(m[1], rr)
            for uid in r.outputs(for: b).uids { dev[uid] = max(dev[uid] ?? 0, max(l, rr)) }
        }
        smoothed = appsL
        if let mm = micMeter, mm.isRunning {
            let v = q(max(mm.takePeak(), levels.mic * decay))
            if v != levels.mic { levels.mic = v }
        }
        // assign only on change: every assignment of an observed property redraws whatever reads it
        if appsL != levels.apps { levels.apps = appsL }
        if m != levels.master { levels.master = m }
        if dev != levels.devices { levels.devices = dev }
    }

    @ObservationIgnored private var followTick = 0
    @ObservationIgnored private var quietUntil = Date.distantPast

    private func tickFollow() {
        followTick += 1
        checkPlayingSet()
        if onTappedPIDsChange != nil {
            let pids = engine.tappedPIDs()
            if pids != lastTappedPIDs { lastTappedPIDs = pids; onTappedPIDsChange?(pids) }
        }
        // without "follows window" the map only needs a slow refresh
        guard settings.followWindow || followTick % 4 == 0 else { return }
        let wins = windowList.windows()
        var all: [String: UInt32] = [:]
        for a in playingApps {
            if let d = WindowTracker.display(forPIDs: Set(a.pids), windows: wins, displays: displays) { all[a.bundleID] = d }
        }
        if all != windowDisplays { windowDisplays = all }
        guard settings.followWindow else {
            if !followDisplays.isEmpty { followDisplays = [:]; debouncer.reset(); applyPlans() }
            return
        }
        let observed = all.filter { !settings.app($0.key).pinned }
        let changes = debouncer.update(observed)
        let cur = debouncer.current.filter { observed[$0.key] != nil || followDisplays[$0.key] != nil }
        if cur != followDisplays {
            followDisplays = cur
            applyPlans()
            for (b, _, new) in changes {
                guard let disp = displays.first(where: { $0.id == new }) else { continue }
                let appName = apps.first { $0.bundleID == b }?.name ?? b
                let sname = screenName(disp)
                if let uid = screenAudio[new] {
                    addHistory("You moved the **\(appName)** window to the **\(sname)**, so its sound moved to \(deviceName(uid) == sname ? "the \(sname)" : "**\(deviceName(uid))**").", .route)
                } else {
                    addHistory("You moved the **\(appName)** window to the **\(sname)**, which has no sound, so it kept playing where it was.", .route)
                }
            }
        }
    }

    /// Test / fixture hook: runs one follow-window pass now.
    public func runFollowPass() { followTick = 3; tickFollow() }
    public func setWindowDisplays(_ m: [String: UInt32]) { windowDisplays = m }

    /// Safety net, 4 times a second: an app that started or stopped playing without a Core Audio notification.
    /// Round 4 (VM): a paused Safari that plays again after its route was released came through no listener, only
    /// this check; at the old 2 s rate it played on its own output, at its own level, for up to 2.5 s first.
    /// The look itself runs on the gateway's queue; a change arrives through `ingest`.
    private func checkPlayingSet() {
        guard !soundServiceWaiting else { return }
        // round 3: while processes come and go all the time, once every two seconds (see `noteProcessList`)
        pollCount += 1
        if processChurn, pollCount % Self.churnPollEvery != 0 { return }
        gateway.pollPlaying()
    }

    // MARK: round 3 (E3, E7): Soundmap's own load on the sound service under process churn

    /// Every look at the processes is dozens of questions to the Mac's sound service, and the "who plays" check four
    /// times a second is one question per process. On 23 Dec (and in the tester's replay: ten short-lived audio
    /// clients a second) that was Soundmap's share of a sound service that was already at its limit; new audio clients
    /// then hung in their first question to it. While the list of audio processes changes all the time ("churn"),
    /// Soundmap looks at it once every two seconds instead of four times a second, and checks who plays every two
    /// seconds; a new app is then picked up within about two seconds instead of a quarter. It is back to normal when
    /// the list has stood still again.
    public private(set) var processChurn = false
    @ObservationIgnored private var pollCount = 0
    @ObservationIgnored private var processListChanges: [Date] = []
    static let churnWindow: TimeInterval = 10
    /// this many changes of the process list in `churnWindow` seconds: churn
    static let churnEnter = 12
    /// at most this many (with the slow looks of churn that is "it has stood still for most of the window"): over
    static let churnLeave = 1
    static let churnLookGap: TimeInterval = 2
    static let normalLookGap: TimeInterval = 0.25
    static let churnPollEvery = 8

    /// `looked`: a look at the processes has just come back that was asked for because the sound service said its
    /// list of audio processes (or who plays) had changed. (Round 3b: counted as such, not by comparing the lists:
    /// helpers that come and go without playing are no longer read at all, see `CoreAudioSystem.processes`.)
    private func noteProcessList(looked: Bool = false) {
        let t = now()
        processListChanges.removeAll { t.timeIntervalSince($0) > Self.churnWindow || $0 > t }
        if looked { processListChanges.append(t) }
        if !processChurn, processListChanges.count >= Self.churnEnter {
            processChurn = true
            gateway.processLookGap = Self.churnLookGap
            Log.info("audio processes come and go all the time: looking at them every \(Int(Self.churnLookGap)) s for now")
        } else if processChurn, processListChanges.count <= Self.churnLeave {
            processChurn = false
            gateway.processLookGap = Self.normalLookGap
            Log.info("the audio processes have settled: looking at them as usual again")
        }
    }

    /// Every 2 s (its timer runs while the app is live; tests call it).
    func tickSlow() {
        noteProcessList()   // (round 3: the churn mode ends here when nothing changes any more)
        // quiet apps drop out of "Playing now" after the grace period
        let t = now()
        if apps.contains(where: { !$0.isPlaying && (lastPlayed[$0.bundleID].map { t.timeIntervalSince($0) >= Self.quietGrace && t.timeIntervalSince($0) < Self.quietGrace + 2.5 } ?? false) }) {
            applyPlans(); onChange?()
        }
        // an app that could not be set up for a few seconds shows in the Doctor
        if !engine.errors.isEmpty || !brokenSince.isEmpty { runDoctor() }
        // A3: the Repair button comes back on when the helper's wait is over
        if let until = repairAllowance?.until, t >= until { refreshRepairAllowance() }
        // part 2 (4): a helper that does not answer is asked again every few seconds, so the window follows by
        // itself when the person has updated it (or switched it off and on in System Settings)
        if helperOutdated || helperUpdateStuck, t.timeIntervalSince(lastHelperLook) >= 5 { refreshRepairAllowance() }
        checkTimeTriggers()
        tickV2()
    }

    /// VM tests: break a route on purpose to see the watchdog mend it.
    public func debugBreakRoute(_ bundleID: String, how: String) {
        (engine as? EngineFront)?.perform { ($0 as? TapEngine)?.debugBreak(bundleID, how: how) }
    }

    // MARK: doctor

    public func runDoctor() {
        let t = now()
        let missingNow = externalScreens.filter { screenAudio[$0.id] == nil }.map(\.stableKey)
        for k in missingNow where firstSeenMissing[k] == nil { firstSeenMissing[k] = t }
        for k in firstSeenMissing.keys where !missingNow.contains(k) { firstSeenMissing[k] = nil }
        var groups: [[String]] = playingApps.map(\.outputs).filter { $0.count > 1 }
        if let m = mainOutputUID { groups.append([m]) }
        var input = DoctorInput(displays: displays, outputs: outputDevices, settings: settings, screenAudio: screenAudio,
                                systemAlertUID: systemAlertUID, systemDefaultUID: systemDefaultUID, usedTogether: groups,
                                serviceStart: serviceStartProvider(), now: t, firstSeenMissing: firstSeenMissing,
                                nameOfDevice: { [unowned self] in self.deviceName($0) }, nameOfScreen: { [unowned self] in self.screenName($0) })
        let nameOf: (String) -> String = { [unowned self] b in self.apps.first { $0.bundleID == b }?.name ?? AppGrouper.fallbackName(b) }
        var broken = engine.problems.map { AppSoundProblem(id: $0.key, name: nameOf($0.key), problem: $0.value, date: brokenSince[$0.key] ?? t) }
        // an app that plays but could not be set up for a while also counts
        for (b, err) in engine.errors where engine.problems[b] == nil && apps.contains(where: { $0.bundleID == b && $0.isPlaying }) {
            if brokenSince[b] == nil { brokenSince[b] = t }
            if t.timeIntervalSince(brokenSince[b]!) >= 3 {
                broken.append(AppSoundProblem(id: b, name: nameOf(b), problem: "could not be set up (\(err))", date: brokenSince[b]!))
            }
        }
        for b in brokenSince.keys where engine.problems[b] == nil && engine.errors[b] == nil { brokenSince[b] = nil }
        input.brokenApps = broken.sorted { $0.name < $1.name }
        input.recentFixes = routeFixes
        input.appsCarried = engineState == .running ? apps.filter(\.isPlaying).count : 0
        // A4: a screen whose sound device is back is no longer "restarting did not help"
        let haveSound = Set(externalScreens.filter { screenAudio[$0.id] != nil }.map(\.stableKey))
        for k in Array(settings.restartDidNotHelp.keys) where haveSound.contains(k) { settings.restartDidNotHelp[k] = nil }
        input.settings = settings
        let report = SoundDoctor.run(input)
        let oldScreenIssues = doctor.issues.filter { $0.kind == .screenWithoutSound }.map(\.id)
        doctor = report
        for i in report.issues where i.kind == .screenWithoutSound && !oldScreenIssues.contains(i.id) {
            addHistory("**\(i.title.replacingOccurrences(of: " has a picture but no sound", with: ""))** lost its sound.", .doctor)
        }
        // Fix round 24 Dec (A1): Soundmap never restarts the sound service on its own. There was an automatic repair
        // here; on 23 Dec it ran 14 times for a screen that a restart could not help. "Repair now" is by hand only.
        if report.needsRepair && repairAllowance == nil { refreshRepairAllowance() }
        onChange?()
    }

    @ObservationIgnored public var serviceStartProvider: () -> Date? = { SoundDoctor.coreaudiodStart() }

    /// A3: asks the helper whether a restart is allowed now (the Repair button shows the answer).
    public func refreshRepairAllowance() {
        guard repair.isReady else {
            if repairAllowance != nil { repairAllowance = nil }
            if helperOutdated { helperOutdated = false }
            return
        }
        guard !askingAllowance else { return }
        askingAllowance = true
        repair.allowance { [weak self] a in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.askingAllowance = false
                self.lastHelperLook = self.now()
                // a registered helper that does not know the question is an older one
                if (a == nil) != self.helperOutdated { self.helperOutdated = a == nil }
                if a != nil, self.helperUpdateStuck {
                    // the person did the one step by hand: the new helper answers
                    self.helperUpdateStuck = false
                    self.lastRepairResult = "The repair helper was updated."
                    self.onChange?()
                }
                guard let a, a != self.repairAllowance else { return }
                self.repairAllowance = a
            }
        }
    }

    /// "Update helper": replaces a helper left behind by an older Soundmap with the one in this copy of the app.
    public func replaceHelper() {
        guard !replacingHelper else { return }
        replacingHelper = true
        repair.replaceHelper { [weak self] ok, msg in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.replacingHelper = false
                self.repairAllowance = nil
                // (either way the old helper is gone: also when macOS wants the approval again)
                self.addHistory("You updated Soundmap's repair helper (the one from the older version was removed).", .doctor)
                self.lastRepairResult = ok ? "The repair helper was updated." : msg
                // not ready = macOS wants the approval again (its own switch); ready but silent = stuck
                self.helperUpdateStuck = !ok && self.repair.isReady
                self.refreshRepairAllowance()
                self.onChange?()
            }
        }
    }

    /// Why "Repair now" is off right now (nil = it can be pressed).
    public var repairBlockedText: String? {
        if soundServiceWaiting { return Self.waitingText }
        if let stuck = airPlayStuckLine { return stuck }
        if helperOutdated { return helperUpdateStuck ? (lastRepairResult ?? Self.oldHelperText) : Self.oldHelperText }
        if let a = repairAllowance, !a.allowed { return a.reason }
        return nil
    }

    /// E9: the helper said that the AirPlay part of macOS could not be stopped or restarted (on macOS 27 it ignored
    /// the polite stop the older helper sent, and every Repair doubled its registrations). The helper's line, shown as
    /// it is; while it is set, Repair is not offered and the helper is not asked again (until Soundmap is started
    /// again, which a restart of the Mac does; the helper would prove it again before touching anything).
    public private(set) var airPlayStuckLine: String?

    /// "Repair now": restarts the Mac's sound service through the helper. Only ever called by the person's own press.
    public func repairNow() {
        guard !repairing, !soundServiceWaiting else { return }
        if let stuck = airPlayStuckLine { lastRepairResult = stuck; return }
        // the screens without sound that this restart is for
        let missing = doctor.issues.filter { $0.kind == .screenWithoutSound }
        let missingKeys = Set(externalScreens.filter { screenAudio[$0.id] == nil }.map(\.stableKey))
            .intersection(Set(missing.map { String($0.id.dropFirst("screen-".count)) }))
        let broken = missing.map { $0.title.replacingOccurrences(of: " has a picture but no sound", with: "") }
        guard repair.isReady || repair.install() else {
            lastRepairResult = "Approve the Soundmap helper in System Settings › General › Login Items, then press Repair again."
            return
        }
        if let a = repairAllowance, !a.allowed, let until = a.until, now() < until {
            lastRepairResult = a.reason
            return
        }
        // The helper itself must say that a restart is allowed, right now. A helper that cannot answer that is an older
        // one (2.0.2's, still running after an update: launchd keeps the old process until the Mac restarts), and that
        // one has no limit and does not restart the AirPlay helper: it is never asked to restart anything.
        repairing = true
        repair.allowance { [weak self] a in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard let a else {
                    self.repairing = false
                    self.helperOutdated = true
                    self.lastRepairResult = Self.oldHelperText
                    return
                }
                self.repairAllowance = a
                guard a.allowed else { self.repairing = false; self.lastRepairResult = a.reason; return }
                self.restartThroughHelper(broken: broken, missingKeys: missingKeys)
            }
        }
    }
    public static let oldHelperText = "The repair helper on this Mac is from an older version of Soundmap, so it is not used. Press Update helper; after that Repair works again. Nothing was restarted."

    private func restartThroughHelper(broken: [String], missingKeys: Set<String>) {
        let started = now()
        // taps die with the sound service anyway; release them cleanly first. E1: and nothing is built while the
        // service restarts (the tester saw taps and aggregates being made at that very moment): held until
        // `finishRepair`.
        engineHold = .repairing
        gateway.needsEarlyLook = nil
        engine.stopAll()
        repair.restartSoundService { [weak self] ok, msg in
            // refused by the helper's limit (or it could not be reached): nothing was restarted, carry on at once
            let settle = ok ? (self?.repairSettleDelay ?? 3) : 0
            DispatchQueue.main.asyncAfter(deadline: .now() + settle) {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.gateway.refresh(.all) { MainActor.assumeIsolated { self.finishRepair(ok: ok, msg: msg, started: started, broken: broken, missingKeys: missingKeys) } }
                }
            }
        }
    }

    private func finishRepair(ok: Bool, msg: String, started: Date, broken: [String], missingKeys: Set<String>) {
        repairing = false
        if engineHold == .repairing { engineHold = nil }
        // A4: the restart happened and these screens still have no sound: remembered, so the Doctor stops offering it
        if ok {
            let still = Set(externalScreens.filter { screenAudio[$0.id] == nil }.map(\.stableKey)).intersection(missingKeys)
            for k in still { settings.restartDidNotHelp[k] = now() }
        }
        // E9: the AirPlay part could not be stopped (nothing was restarted) or did not restart with the sound service.
        // Either way no further Repair is offered: the button is off and says why (`repairBlockedText`). When the
        // sound service did restart, the Repair also counts as "did not help" for every screen it was pressed for.
        // (When nothing was restarted the screens are not marked "restart tried": that would not be true.)
        if RestartSequence.saysAirPlayStuck(msg) {
            airPlayStuckLine = msg
            if ok { for k in missingKeys { settings.restartDidNotHelp[k] = now() } }
            applyPlans(); runDoctor()
            refreshRepairAllowance()
            lastRepairResult = msg
            addHistory(ok ? "You pressed Repair. \(msg)" : "Repair was not run. \(msg)", .doctor)
            return
        }
        applyPlans(); runDoctor()
        refreshRepairAllowance()
        let secs = max(1, Int(now().timeIntervalSince(started).rounded()))
        let who = broken.isEmpty ? "The sound service" : "**\(broken.joined(separator: ", "))**"
        let stillMissing = !externalScreens.filter { screenAudio[$0.id] == nil && missingKeys.contains($0.stableKey) }.isEmpty
        if ok && !stillMissing {
            lastRepairResult = "Repaired in \(secs) seconds."
            addHistory(broken.isEmpty ? "You restarted the sound service."
                       : "\(who) lost \(broken.count > 1 ? "their" : "its") sound. You pressed Repair and it came back in \(secs) seconds.", .doctor)
        } else if ok {
            lastRepairResult = "The sound service restarted, but the screen still has no sound. \(SoundDoctor.restartDidNotHelpText)"
            addHistory("You pressed Repair for \(who), but restarting the sound service did not bring the sound back. Soundmap will not offer it again for \(broken.count > 1 ? "these screens" : "this screen").", .doctor)
        } else {
            lastRepairResult = msg
            // (round 4, F3: a helper that was ended in the middle says itself what happened; "was not run" would be wrong)
            addHistory(UnfinishedRepair.isUnfinished(msg) ? msg : "Repair was not run: \(msg)", .doctor)
        }
    }

    // MARK: user actions

    public func setMaster(_ v: Double) { settings.masterVolume = max(0, min(1, v)); applyPlans(); onChange?() }
    public func setMasterMuted(_ m: Bool) { settings.masterMuted = m; applyPlans(); onChange?() }
    public func setVolume(_ bundleID: String, _ v: Double) { settings.apps[bundleID, default: AppSettings()].volume = max(0, min(4, v)); applyPlans(); onChange?() }
    public func setMuted(_ bundleID: String, _ m: Bool) { settings.apps[bundleID, default: AppSettings()].muted = m; applyPlans(); onChange?() }
    public func toggleMute(_ bundleID: String) { setMuted(bundleID, !settings.app(bundleID).muted) }
    public func toggleSolo(_ bundleID: String) { soloBundleID = soloBundleID == bundleID ? nil : bundleID; applyPlans(); onChange?() }
    public func setEQ(_ bundleID: String, _ eq: EQSettings) { settings.apps[bundleID, default: AppSettings()].eq = eq; applyPlans() }
    public func setPinned(_ bundleID: String, _ p: Bool) { settings.apps[bundleID, default: AppSettings()].pinned = p; applyPlans() }
    public func setCallApp(_ bundleID: String, _ c: Bool) { settings.apps[bundleID, default: AppSettings()].isCallApp = c; replan() }

    /// Sends an app to one or more outputs (empty = follow the main output).
    public func setOutputs(_ bundleID: String, _ uids: [String], log: Bool = true) {
        settings.apps[bundleID, default: AppSettings()].outputs = uids
        if settings.followWindow && !uids.isEmpty { settings.apps[bundleID, default: AppSettings()].pinned = true }
        applyPlans(byUser: true)
        if log {
            let name = apps.first { $0.bundleID == bundleID }?.name ?? AppGrouper.fallbackName(bundleID)
            let to = uids.isEmpty ? "the main output" : uids.map { "**\(deviceName($0))**" }.joined(separator: " and ")
            addHistory("You sent **\(name)** to \(to).", .route)
        }
        onChange?()
    }

    public func toggleOutput(_ bundleID: String, _ uid: String) {
        var o = settings.app(bundleID).outputs
        if o.isEmpty { o = router.outputs(for: bundleID).uids }
        if let i = o.firstIndex(of: uid) { if o.count > 1 { o.remove(at: i) } } else { o.append(uid) }
        setOutputs(bundleID, o)
    }

    /// Desk Map drop: app onto a screen.
    public func moveApp(_ bundleID: String, toDisplay id: UInt32) {
        guard let uid = screenAudio[id] else {
            let n = displays.first { $0.id == id }.map(screenName) ?? "That screen"
            addHistory("**\(n)** has no sound device, so the app stayed where it was.", .route)
            return
        }
        setOutputs(bundleID, [uid])
    }

    public func setMainOutput(_ uid: String) {
        guard change(.defaultOutput(uid)) else { return }   // the sound service is not answering: nothing is changed
        if !settings.preferredOutputOrder.contains(uid) { settings.preferredOutputOrder.insert(uid, at: 0) }
        if !gateway.inline { applyPlans(byUser: true) }
        gateway.refresh(.all)
    }

    public func setAlertDevice(_ uid: String) {
        guard change(.defaultSystemOutput(uid)) else { return }
        settings.alertDeviceUID = uid
        if !gateway.inline { runDoctor() }
        gateway.refresh(.all) { [weak self] in MainActor.assumeIsolated { self?.runDoctor() } }
    }

    public func renameDevice(_ uid: String, _ name: String) {
        let t = name.trimmingCharacters(in: .whitespaces)
        settings.devices[uid, default: DeviceSettings()].friendlyName = t.isEmpty ? nil : t
        onChange?()
    }
    public func renameScreen(_ d: DisplayInfo, _ name: String) { settings.screenNames[d.stableKey] = name.isEmpty ? nil : name }
    public func setDeviceVolume(_ uid: String, _ v: Double) { settings.devices[uid, default: DeviceSettings()].volume = max(0, min(1, v)); applyPlans() }
    public func setDeviceBalance(_ uid: String, _ b: Double) { settings.devices[uid, default: DeviceSettings()].balance = max(-1, min(1, b)); applyPlans() }
    public func setDeviceDelay(_ uid: String, _ ms: Double) { settings.devices[uid, default: DeviceSettings()].delayMs = max(0, min(500, ms)); applyPlans() }
    public func setDeviceKind(_ uid: String, _ k: DeviceKind?) { settings.devices[uid, default: DeviceSettings()].kind = k }
    public func setPreferredOrder(_ uids: [String]) { settings.preferredOutputOrder = uids; runDoctor() }
    public func setInputDevice(_ uid: String) {
        // Picking the headset's own mic while it is the output is a choice: the guard leaves it (until it disconnects)
        if let hs = headset, hs.micUID == uid, settings.hiFiGuard.enabled, !settings.hiFiGuard.allowHeadsetMic {
            settings.hiFiGuard.allowHeadsetMic = true
            addHistory("You picked the **\(deviceName(uid))** microphone, so Hi-Fi Guard leaves it on until the headphones disconnect. Sound drops to call quality while an app uses it.", .device)
        }
        guard change(.defaultInput(uid)) else { return }
        settings.inputDeviceUID = uid
        shownInputUID = inputUID
        followInputForMute()
        updateMicMeter()
    }
    /// The input in use as the Microphone page shows it: stored (observable), so a change made outside Soundmap (System
    /// Settings, another app) redraws the tick (fix round v2-2; `inputUID` itself asks Core Audio and is not observed).
    public internal(set) var shownInputUID: String?
    /// The microphone apps really use: the system default input (fix round v2-1, H1). Mute, the level meter and the
    /// Microphone page all follow it; `settings.inputDeviceUID` only remembers the last pick.
    public var inputUID: String? { gateway.snapshot.defaultInputUID ?? settings.inputDeviceUID.flatMap { u in inputDevices.contains { $0.uid == u } ? u : nil } }

    public func setMicMuted(_ m: Bool) {
        guard let uid = inputUID, !soundServiceWaiting else { return }
        if m {
            // the answer comes back from the gateway's queue (at once with fakes); the badge goes on only when it is true
            change(.inputMute(uid, true)) { [weak self] ok in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // (no answer because the sound service stopped answering is not "this mic has no mute switch")
                    guard ok else { if !self.soundServiceWaiting { self.cannotMute(uid) }; return }
                    self.mutedInputs.insert(uid)
                    self.micMuted = true
                    self.onMicMuteChange?(true)
                }
            }
        } else {
            // every mic muted while this mute lasted (the input may have moved meanwhile) is unmuted again
            for u in mutedInputs.union([uid]) where u == uid || devices.contains(where: { $0.uid == u }) { change(.inputMute(u, false)) }
            mutedInputs = []
            micMuted = false
            onMicMuteChange?(false)
        }
    }
    @ObservationIgnored public var onMicMuteChange: ((Bool) -> Void)?
    /// Mics muted by the current mute (H1: when the input moves while muted, the new input is muted too).
    @ObservationIgnored var mutedInputs: Set<String> = []
    @ObservationIgnored private var mutingInput: String?
    /// The default input moved (Hi-Fi Guard, the person, another app) while the mic is muted: mute the new one as well,
    /// so "Mic muted" is always true of the mic apps record from.
    func followInputForMute() {
        guard micMuted, let uid = inputUID, !mutedInputs.contains(uid), mutingInput != uid, !soundServiceWaiting else { return }
        mutingInput = uid
        change(.inputMute(uid, true)) { [weak self] ok in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.mutingInput = nil
                guard ok || !self.soundServiceWaiting else { return }
                guard ok else {
                    // the new mic has no mute: the badge must not go on saying "muted"
                    for u in self.mutedInputs where self.devices.contains(where: { $0.uid == u }) { self.change(.inputMute(u, false)) }
                    self.mutedInputs = []; self.micMuted = false; self.onMicMuteChange?(false)
                    self.cannotMute(uid); return
                }
                if self.micMuted { self.mutedInputs.insert(uid) }
            }
        }
    }
    /// The mic has neither a mute switch nor an input volume macOS lets other apps set: say so instead of a false badge.
    private func cannotMute(_ uid: String) {
        addHistory("**\(deviceName(uid))** has no mute switch Soundmap can use, so the microphone is **not** muted. Mute it in the app you talk in, or pick another microphone.", .device)
    }

    /// Why the level meter is not running (nil = it runs): Soundmap never opens a Bluetooth headset's mic itself (H1).
    public internal(set) var micMeterNote: String?
    /// The input the level meter listens to now (nil = none).
    @ObservationIgnored public private(set) var meteredInputUID: String?
    @ObservationIgnored private var meterWanted = false

    /// Microphone page: live input level (needs microphone permission; only while the page is open).
    public func startMicMeter() { meterWanted = true; updateMicMeter() }
    public func stopMicMeter() {
        meterWanted = false; meteredInputUID = nil
        micMeter?.stop(); levels.mic = 0
    }
    /// Keeps the meter on the input apps really use; never on a Bluetooth headset mic (that alone puts the headphones
    /// into call mode, and the guard could neither name nor undo it).
    func updateMicMeter() {
        guard meterWanted else { return }
        let uid = inputUID
        let dev = uid.flatMap { u in devices.first { $0.uid == u } }
        let bluetooth = dev.map(HiFiGuard.isBluetooth) ?? false
        let note: String? = bluetooth ? "Not metered: listening to a Bluetooth headset's mic would put the headphones into call mode." : nil
        if note != micMeterNote { micMeterNote = note }
        guard let uid, !bluetooth else {
            if meteredInputUID != nil { micMeter?.stop(); meteredInputUID = nil; levels.mic = 0 }
            return
        }
        guard uid != meteredInputUID else { return }
        meteredInputUID = uid
        guard audio is CoreAudioSystem else { return }   // never touches real hardware under fakes
        if micMeter == nil { micMeter = MicMeter() }
        micMeter?.start(uid: uid)   // on the meter's own queue: opening a device is a call into the sound service
    }

    public func setFollowWindow(_ on: Bool) {
        settings.followWindow = on
        debouncer.reset(); followDisplays = [:]
        addHistory(on ? "**Sound follows window** is on: moving a window moves its sound." : "**Sound follows window** is off.", .route)
        applyPlans(byUser: true)
    }

    /// Off: `applyPlans` stops the engine and it stays stopped (E1). On: the routes are built as for apps that start
    /// (four a second), not as wishes made by hand.
    public func setEngineEnabled(_ on: Bool) { settings.engineEnabled = on; applyPlans() }
    public func retryEngine() { engine.retry() }

    // MARK: scenes

    public func activateScene(_ id: String, reason: String? = nil) {
        guard let s = settings.scenes.first(where: { $0.id == id }) else { return }
        if let m = s.masterVolume { settings.masterVolume = m }
        for (b, st) in s.apps {
            settings.apps[b, default: AppSettings()].volume = st.volume
            settings.apps[b, default: AppSettings()].muted = st.muted
            if let o = st.outputs { settings.apps[b, default: AppSettings()].outputs = o }
        }
        let r = router
        var target = s.defaultOutputUID.flatMap { r.isPresent($0) ? $0 : nil }
        if target == nil {
            switch s.symbol {
            case "movie": target = outputDevices.first { kind(of: $0) == .tv }?.uid
            case "meeting": target = outputDevices.first { ($0.transport == .usb || $0.transport == .bluetooth) && $0.isInput }?.uid
            case "work": target = settings.preferredOutputOrder.first(where: r.isPresent)
            default: break
            }
        }
        if let t = target, t != systemDefaultUID { change(.defaultOutput(t)) }
        settings.activeSceneID = id
        addHistory(reason ?? "You switched to the **\(s.name)** scene\(target.map { ", so sound plays on **\(deviceName($0))**" } ?? "").", .scene)
        refresh()
    }

    /// Saves the current mix as a new scene.
    @discardableResult
    public func saveCurrentAsScene(name: String) -> SoundScene {
        var apps: [String: SceneAppState] = [:]
        for a in self.apps { let s = settings.app(a.bundleID); apps[a.bundleID] = SceneAppState(volume: s.volume, muted: s.muted, outputs: s.outputs) }
        let sc = SoundScene(id: "user-\(UUID().uuidString.prefix(8))", name: name, subtitle: mainOutputUID.map(deviceName) ?? "custom",
                            symbol: "custom", masterVolume: settings.masterVolume, defaultOutputUID: mainOutputUID, apps: apps,
                            limiter: activeScene?.limiter ?? false)
        settings.scenes.append(sc)
        settings.activeSceneID = sc.id
        addHistory("You saved the scene **\(name)**.", .scene)
        return sc
    }

    public func updateScene(_ s: SoundScene) {
        if let i = settings.scenes.firstIndex(where: { $0.id == s.id }) { settings.scenes[i] = s }
    }

    public func deleteScene(_ id: String) {
        settings.scenes.removeAll { $0.id == id && !$0.builtIn }
        if settings.activeSceneID == id { settings.activeSceneID = nil }
    }

    private func appStartedPlaying(_ bundleID: String) {
        for s in settings.scenes where s.autoEnabled && s.id != settings.activeSceneID {
            if s.triggers.contains(.appStarts(bundleID: bundleID)) {
                let name = apps.first { $0.bundleID == bundleID }?.name ?? AppGrouper.fallbackName(bundleID)
                activateScene(s.id, reason: "**\(name)** started playing, so Soundmap switched to **\(s.name)**.")
                return
            }
        }
    }

    private func deviceConnected(_ uid: String) {
        for s in settings.scenes where s.autoEnabled && s.id != settings.activeSceneID && s.triggers.contains(.deviceConnects(uid: uid)) {
            activateScene(s.id, reason: "**\(deviceName(uid))** connected, so Soundmap switched to **\(s.name)**.")
            return
        }
    }

    public func checkTimeTriggers() {
        let cal = Calendar.current
        let t = now()
        let minute = cal.component(.hour, from: t) * 60 + cal.component(.minute, from: t)
        for s in settings.scenes where s.autoEnabled {
            for case let .timeWindow(a, b) in s.triggers {
                let inside = a <= b ? (minute >= a && minute < b) : (minute >= a || minute < b)
                if inside && !inTimeWindow.contains(s.id) {
                    inTimeWindow.insert(s.id)
                    if settings.activeSceneID != s.id {
                        activateScene(s.id, reason: String(format: "It is %02d:%02d, so Soundmap switched to **%@**.", minute / 60, minute % 60, s.name))
                    }
                } else if !inside { inTimeWindow.remove(s.id) }
            }
        }
    }

    // MARK: history + persistence

    public func addHistory(_ text: String, _ kind: HistoryEvent.Kind = .info) {
        // the same line again within an hour joins the earlier one ("… · 5 times") instead of filling the list
        let t = now()
        if let i = history.firstIndex(where: { $0.text == text && $0.kind == kind }), t.timeIntervalSince(history[i].date) < 3600 {
            var e = history.remove(at: i)
            e.count = (e.count ?? 1) + 1
            e.date = t
            history.insert(e, at: 0)
            store?.save(history: history)
            return
        }
        history.insert(HistoryEvent(date: t, text: text, kind: kind), at: 0)
        if history.count > SettingsStore.historyLimit { history.removeLast(history.count - SettingsStore.historyLimit) }
        store?.save(history: history)
    }

    public func clearHistory() { history = []; store?.save(history: []) }

    /// For screenshots / fixtures.
    public func setHistory(_ h: [HistoryEvent]) { history = h }
    public func setLevels(_ apps: [String: [Float]]) {
        levels.apps = apps
        levels.master = [apps.values.map { $0[0] }.max() ?? 0, apps.values.map { $0[1] }.max() ?? 0]
        var dev: [String: Float] = [:]
        let r = router
        for (b, v) in apps { for uid in r.outputs(for: b).uids { dev[uid] = max(dev[uid] ?? 0, max(v[0], v[1])) } }
        levels.devices = dev
    }

    public func resetEverything() {
        engine.stopAll()
        store?.reset()
        routeFixes = []
        settings = SoundmapSettings()
        history = []
        soloBundleID = nil
        refresh(); runDoctor()
    }

    private func scheduleSave() {
        guard store != nil else { return }
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.saveNow() } }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
    }

    public func saveNow() { store?.save(settings) }
}

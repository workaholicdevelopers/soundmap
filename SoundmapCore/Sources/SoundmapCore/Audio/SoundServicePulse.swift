import CoreAudio
import Foundation

/// How the Mac's sound service answers right now.
public enum SoundServiceHealth: String, Sendable, Equatable {
    /// answers quickly
    case ok
    /// an answer took more than half a second (or it is answering again, but not yet for ten seconds)
    case slow
    /// no answer for three seconds
    case stalled
}

/// Something that knows whether the sound service answers (`HALPulse` for real, `FakePulse` in tests).
public protocol SoundServicePulse: AnyObject {
    /// Any thread.
    var health: SoundServiceHealth { get }
    /// Called on a background queue whenever `health` changes.
    var onChange: ((SoundServiceHealth) -> Void)? { get set }
    func start()
    func stop()
}

public final class FakePulse: SoundServicePulse, @unchecked Sendable {
    private let lock = NSLock()
    private var value: SoundServiceHealth = .ok
    public var onChange: ((SoundServiceHealth) -> Void)?
    public init(_ h: SoundServiceHealth = .ok) { value = h }
    public var health: SoundServiceHealth { lock.lock(); defer { lock.unlock() }; return value }
    public func set(_ h: SoundServiceHealth) {
        lock.lock(); let changed = h != value; value = h; lock.unlock()
        if changed { onChange?(h) }
    }
    public func start() {}
    public func stop() {}
}

/// Fix round 24 Dec (E1): a stall guard for the Mac's sound service.
///
/// On 23 Dec the service was flooded and every question to it waited without limit. Soundmap kept asking and kept
/// trying to mend things, which only added to the pile. This asks ONE trivial question every 2 s on a thread of its
/// own and times the answer: over 0.5 s is `slow`, no answer for 3 s is `stalled`. While the answer is not `ok` the
/// engine changes nothing and the controller sends nothing; after three quick answers in a row (about 6 s; it was
/// ten seconds in part 1 of the round) everything carries on with one fresh look.
///
/// Time is counted only while Soundmap itself runs (a 50 ms beat on its own queue): a Mac that slept, a virtual
/// machine that was frozen, or a moment in which nothing at all got processor time does not look like a sound
/// service that hangs.
public final class HALPulse: SoundServicePulse, @unchecked Sendable {
    public struct Timing: Sendable {
        public var interval: TimeInterval = 2
        public var slowAfter: TimeInterval = 0.5
        public var stalledAfter: TimeInterval = 3
        /// quick answers in a row before it counts as answering again
        public var okReads = 3
        public var beat: TimeInterval = 0.05
        public init() {}
    }

    private let timing: Timing
    private let probe: () -> Void
    private let lock = NSLock()
    private let beatQueue = DispatchQueue(label: "soundmap.pulse-beat", qos: .userInitiated)
    private var beatTimer: DispatchSourceTimer?
    private var thread: Thread?
    private var running = false

    // under `lock`
    private var value: SoundServiceHealth = .ok
    /// seconds Soundmap has run since the pulse started (the beat adds to it; a late beat adds at most 4 beats)
    private var ran: TimeInterval = 0
    private var lastBeat = DispatchTime.now()
    private var probing = false
    private var probeStart: TimeInterval = 0
    private var goodInRow = 0
    /// how long the last finished question took (seconds of our own running time)
    public private(set) var lastAnswer: TimeInterval = 0
    public private(set) var probes = 0

    public var onChange: ((SoundServiceHealth) -> Void)?

    /// The real question: which device is the default output (4 bytes; answered by the sound service itself).
    public static func askDefaultOutput() {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var id = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id)
    }

    public init(timing: Timing = Timing(), probe: @escaping () -> Void = HALPulse.askDefaultOutput) {
        self.timing = timing
        self.probe = probe
    }

    deinit { stop() }

    public var health: SoundServiceHealth { lock.lock(); defer { lock.unlock() }; return value }

    public func start() {
        lock.lock()
        guard !running else { lock.unlock(); return }
        running = true
        lastBeat = .now()
        lock.unlock()
        let t = DispatchSource.makeTimerSource(queue: beatQueue)
        t.schedule(deadline: .now() + timing.beat, repeating: timing.beat, leeway: .milliseconds(5))
        t.setEventHandler { [weak self] in self?.beat() }
        t.resume()
        beatTimer = t
        let th = Thread { [weak self] in self?.loop() }
        th.name = "soundmap.pulse"
        th.qualityOfService = .userInitiated
        thread = th
        th.start()
    }

    public func stop() {
        lock.lock(); running = false; lock.unlock()
        beatTimer?.cancel(); beatTimer = nil
    }

    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    /// Every 50 ms: counts our own running time and judges the question in flight.
    private func beat() {
        let now = DispatchTime.now()
        lock.lock()
        let dt = Double(now.uptimeNanoseconds &- lastBeat.uptimeNanoseconds) / 1e9
        lastBeat = now
        ran += min(max(0, dt), 4 * timing.beat)
        var new = value
        if probing {
            let waited = ran - probeStart
            if waited >= timing.stalledAfter { new = .stalled; goodInRow = 0 }
            else if waited > timing.slowAfter { if new == .ok { new = .slow }; goodInRow = 0 }
        }
        let changed = new != value
        value = new
        let handler = onChange
        lock.unlock()
        if changed { handler?(new) }
    }

    private func loop() {
        while isRunning {
            lock.lock(); probing = true; probeStart = ran; lock.unlock()
            probe()
            lock.lock()
            probing = false
            probes += 1
            lastAnswer = ran - probeStart
            var new = value
            if lastAnswer > timing.slowAfter {
                goodInRow = 0
                if new == .ok { new = .slow }
            } else {
                goodInRow += 1
                if new != .ok, goodInRow >= timing.okReads { new = .ok }
            }
            let changed = new != value
            value = new
            let handler = onChange
            lock.unlock()
            if changed { handler?(new) }
            // sleep in short steps so `stop` ends the thread soon
            var left = timing.interval
            while left > 0 && isRunning { let s = min(left, 0.1); Thread.sleep(forTimeInterval: s); left -= s }
        }
    }
}

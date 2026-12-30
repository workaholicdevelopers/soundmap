import Darwin
import Foundation

/// Fix round 3 (B3, E9): HOW the root helper restarts the Mac's sound service, and in which ORDER.
///
/// Why an order at all: on macOS 26/27 the AirPlay helper process, when it outlives a restart of the sound service,
/// registers its driver again for everything it ever registered and keeps the old ones (2, 4, 8 … 16385 on 23 Dec).
/// A fresh AirPlay helper registers once.
///
/// What was tried, and what the VMs said:
///  - Round 1: `killall AirPlayXPCHelper`, then `killall coreaudiod`. On macOS 26.6.2 the tester got 1, 1, 2: launchd
///    started a fresh AirPlay helper at once, it registered with the sound service that was still on its way out,
///    lived through the change and registered twice with the new one. On macOS 27.2, `killall`
///    (a polite stop, SIGTERM) is simply IGNORED by the AirPlay helper: the same process stayed and every Repair
///    doubled the registrations again (the tester's Defect 1).
///  - Round 3, first form (B3 + E9 as planned): stop the AirPlay helper with SIGKILL and wait until it is gone, stop
///    the sound service, wait for the new one, stop the AirPlay helper again. Measured on macOS 27.2 under load, ten
///    restarts: the AirPlay helper was another process every time and ONE registration was left alive, but the new
///    sound service's log showed 3 registrations each time (4 with the next restart's): launchd starts a new AirPlay
///    helper the moment the old one is killed, that one registers with the OLD sound service, and registers twice
///    with the new one before the second stop takes it away. (`Tests/VM/data-fix24/round3/27.2/e9-t34-kill-first`.)
///  - Now: the AirPlay helper is FROZEN first (SIGSTOP: it cannot be ignored, and launchd starts no second one while
///    the frozen one exists), the sound service is restarted, and only then is the frozen helper killed. A frozen
///    process registers nothing; the helper launchd starts after the kill has only ever seen the new sound service
///    and registers once. Measured by hand on 27.2 under load: 1 registration per new sound-service process, 5 of 5.
///
/// The sequence. Nothing is assumed; every step is looked at:
///   1. the AirPlay helper's process numbers are written down and each is frozen (SIGSTOP). The helper WAITS, at
///      most 1 s, until each one is seen frozen (or gone). Not frozen? Then NOTHING is restarted, and the reply
///      says so: the sound service is only ever restarted while the old AirPlay helper provably cannot act.
///   2. the restart is written down by the caller (`record`: the limit of 3 a day lives in the helper);
///   3. the sound service is asked to stop (SIGTERM, as before: it honours it and closes its devices properly);
///      not gone after 1.5 s: SIGKILL, once; the helper waits until the old process number is gone;
///   4. it waits until a NEW sound-service process is there (another number), at most 4 s;
///   5. every AirPlay helper process there is now (the frozen one, and any other) is stopped with SIGKILL, and the
///      helper waits, at most 2 s, until those process numbers no longer exist;
///   6. a last look: does an AirPlay process from before the restart still exist? Then the reply says that the
///      AirPlay part could not be restarted, and the app offers no further Repair.
/// A helper that was frozen is NEVER let run again: on every way out it is killed, not continued (continued, it
/// would double its registrations the moment it sees the new sound service).
/// No loop and no retry: bounded waits only, at most 10 s in all. Every step is written to the log.
///
/// Fix round 4 (F3): "on every way out" was true of the sequence's own ways out, not of the helper PROCESS being
/// ended in the middle (the re-tester: kill -9 after 60 ms / 1 s, "Update helper" mid-Repair → the AirPlay helper
/// stayed frozen for minutes). So before step 1 freezes anything, the processes it is about to freeze are written
/// down (`Steps.noteFrozen`, a root-owned note), and the note is cleared when they are proven gone
/// (`Steps.noteGone`). A helper that starts later, and a timer in it, act on what a note still says
/// (`FrozenCleanup`). A note that cannot be written means nothing is frozen and nothing is restarted.
///
/// The steps themselves (signalling a process, listing process numbers, the clock) are handed in, so all of this is
/// tested on the host against a made-up process table (`Round3RestartSequenceTests`). The helper supplies the real ones.
public enum RestartSequence {
    public static let service = "coreaudiod"
    public static let airPlay = "AirPlayXPCHelper"
    /// The most the helper waits to see the AirPlay helper frozen.
    public static let airPlayFrozenWait: TimeInterval = 1
    /// The most the helper waits for a killed AirPlay helper to be gone.
    public static let airPlayGoneWait: TimeInterval = 2
    /// How long the sound service gets to stop when asked, and again after it was stopped the hard way.
    public static let serviceGoneWait: TimeInterval = 1.5
    public static let serviceKilledWait: TimeInterval = 1
    /// How long step 4 waits for the new sound-service process.
    public static let waitForNewService: TimeInterval = 4
    /// How often the waits look.
    public static let look: TimeInterval = 0.05
    /// The whole sequence never takes longer than this.
    public static let totalLimit: TimeInterval = 10

    public struct Steps {
        /// The process numbers of the running processes of that name.
        public var pids: (String) -> Set<Int32>
        /// Sends a signal (SIGSTOP / SIGKILL / SIGTERM) to ONE process. true = sent, or that process is gone already.
        public var signal: (Int32, Int32) -> Bool
        /// Is that process frozen (stopped by SIGSTOP) right now?
        public var isFrozen: (Int32) -> Bool
        public var sleep: (TimeInterval) -> Void
        /// A clock that only goes forward, in seconds.
        public var uptime: () -> TimeInterval
        public var log: (String) -> Void
        /// F3: writes down the processes that are about to be frozen, BEFORE they are. false = it could not be
        /// written down: nothing is frozen and nothing is restarted.
        public var noteFrozen: (Set<Int32>) -> Bool
        /// F3: these processes are proven gone; their lines are taken out of the note.
        public var noteGone: (Set<Int32>) -> Void
        public init(pids: @escaping (String) -> Set<Int32>, signal: @escaping (Int32, Int32) -> Bool, isFrozen: @escaping (Int32) -> Bool,
                    sleep: @escaping (TimeInterval) -> Void, uptime: @escaping () -> TimeInterval, log: @escaping (String) -> Void,
                    noteFrozen: @escaping (Set<Int32>) -> Bool = { _ in true }, noteGone: @escaping (Set<Int32>) -> Void = { _ in }) {
            self.pids = pids; self.signal = signal; self.isFrozen = isFrozen; self.sleep = sleep; self.uptime = uptime; self.log = log
            self.noteFrozen = noteFrozen; self.noteGone = noteGone
        }
    }

    public enum Step: Equatable, Sendable {
        /// `frozen` false = at least one of `pids` was neither frozen nor gone after the wait
        case freezeAirPlay(pids: Set<Int32>, frozen: Bool, after: TimeInterval)
        case stopService(pids: Set<Int32>, gone: Bool, hard: Bool, after: TimeInterval)
        /// `pid` nil = no new sound-service process within the wait
        case newService(pid: Int32?, after: TimeInterval)
        /// `gone` false = at least one of `pids` still existed after the wait
        case stopAirPlay(pids: Set<Int32>, gone: Bool, after: TimeInterval)
    }

    public enum Result: Int32, Equatable, Sendable {
        /// the sound service was stopped (its old process is gone)
        case restarted = 0
        /// there was no sound-service process to stop
        case serviceNotRunning = 1
        /// the sound service did not go, not even the hard way
        case serviceDidNotStop = 2
        /// the AirPlay helper could not be frozen: nothing was restarted
        case airPlayDidNotStop = 3
        /// the caller could not write the restart down: nothing was restarted
        case notRecorded = 4
    }

    public struct Outcome: Equatable, Sendable {
        public var result: Result
        /// a new sound-service process was seen before the AirPlay helper was killed
        public var newServiceSeen: Bool
        /// the AirPlay helper's process numbers before anything was done
        public var airPlayBefore: Set<Int32>
        /// after everything: an AirPlay process from before the restart (or one killed in step 5) still exists
        public var airPlayStayed: Bool
        public var took: TimeInterval
        public var steps: [Step]
        /// the sound service is a new process AND no old AirPlay helper lived through it
        public var clean: Bool { result == .restarted && !airPlayStayed }
    }

    // What the person reads (the helper's reply; the app shows it as it is). `airPlayMark` is how the app knows.
    public static let airPlayMark = "the AirPlay part of macOS"
    public static let restartedLine = "Sound service restarted."
    public static let nothingRestartedLine = "Nothing was restarted: \(airPlayMark) could not be stopped, and restarting the sound service without it makes sound problems worse. Restart the Mac instead."
    public static let airPlayStayedLine = "The sound service restarted, but \(airPlayMark) could not be restarted with it. Soundmap will not offer Repair again: restart the Mac if sound is still wrong."
    /// The helper's reply for an outcome: (did the sound service restart, the line).
    public static func reply(for o: Outcome) -> (ok: Bool, line: String) {
        if o.airPlayStayed, o.result != .restarted { return (false, nothingRestartedLine) }
        switch o.result {
        case .restarted: return (true, o.airPlayStayed ? airPlayStayedLine : restartedLine)
        case .airPlayDidNotStop: return (false, nothingRestartedLine)
        case .serviceNotRunning: return (false, "The sound service was not running, so there was nothing to restart.")
        case .serviceDidNotStop: return (false, "The sound service could not be stopped. Nothing was restarted.")
        case .notRecorded: return (false, "The helper could not keep its record of restarts, so it did not restart the sound service.")
        }
    }
    /// Does a reply say that the AirPlay part is stuck (no further Repair must be offered)?
    public static func saysAirPlayStuck(_ line: String) -> Bool { line.contains(airPlayMark) }

    /// `record`: called once, after the AirPlay helper is proven frozen and before the sound service is touched;
    /// false = the restart could not be written down, and the sound service is not touched.
    public static func run(_ s: Steps, record: () -> Bool = { true }) -> Outcome {
        let t0 = s.uptime()
        let deadline = t0 + totalLimit
        func at() -> String { String(format: "+%.2f s", s.uptime() - t0) }
        func list(_ p: Set<Int32>) -> String { p.isEmpty ? "none" : p.sorted().map(String.init).joined(separator: ",") }
        var steps: [Step] = []
        /// Waits until none of `pids` is among the running processes called `name`, at most until `end`.
        func waitGone(_ pids: Set<Int32>, _ name: String, until end: TimeInterval) -> Bool {
            while true {
                if s.pids(name).isDisjoint(with: pids) { return true }
                if s.uptime() + look > end { return false }
                s.sleep(look)
            }
        }
        let before = s.pids(service)
        let airBefore = s.pids(airPlay)

        /// Step 5 and every early way out: every AirPlay helper there is now (the frozen ones among them) is killed
        /// and proven gone. true = none of them, and none from before the restart, exists any more.
        func killAirPlay() -> Bool {
            let start = s.uptime()
            let now = s.pids(airPlay)
            for p in now.sorted() { _ = s.signal(p, SIGKILL) }
            let all = now.union(airBefore)
            let gone = all.isEmpty || waitGone(all, airPlay, until: min(s.uptime() + airPlayGoneWait, deadline))
            steps.append(.stopAirPlay(pids: now, gone: gone, after: s.uptime() - start))
            if gone {
                s.noteGone(all)
                s.log("restart 4/4: stopped the AirPlay helper (pid \(list(now))); it is gone at \(at())")
            } else {
                // (its line stays in the note: the helper's timer and its next start try the kill again)
                s.log("restart 4/4: an AirPlay helper from before is STILL THERE (before \(list(airBefore)), killed \(list(now)), now \(list(s.pids(airPlay)))) at \(at()); it stays frozen")
            }
            return gone
        }
        func outcome(_ r: Result, new: Bool, stayed: Bool) -> Outcome {
            let took = s.uptime() - t0
            var o = Outcome(result: r, newServiceSeen: new, airPlayBefore: airBefore, airPlayStayed: stayed, took: took, steps: steps)
            s.log(String(format: "restart done in %.2f s: %@", took, reply(for: o).line))
            o.took = s.uptime() - t0
            return o
        }

        // 0. (F3) written down before anything is frozen: whatever happens to this process from here on, a later
        // helper knows what was frozen and finishes the job
        guard airBefore.isEmpty || s.noteFrozen(airBefore) else {
            s.log("restart 0/4: could not write down the AirPlay helper (pid \(list(airBefore))) before freezing it; nothing is frozen, nothing is restarted (\(at()))")
            return outcome(.notRecorded, new: false, stayed: false)
        }
        // 1. the AirPlay helper, proven frozen (a frozen process registers nothing, and launchd starts no other)
        let freezeStart = s.uptime()
        for p in airBefore.sorted() { _ = s.signal(p, SIGSTOP) }
        let freezeEnd = min(freezeStart + airPlayFrozenWait, deadline)
        var frozen = false
        while true {
            let there = s.pids(airPlay).intersection(airBefore)
            if there.allSatisfy({ s.isFrozen($0) }) { frozen = true; break }
            if s.uptime() + look > freezeEnd { break }
            s.sleep(look)
        }
        steps.append(.freezeAirPlay(pids: airBefore, frozen: frozen, after: s.uptime() - freezeStart))
        guard frozen else {
            s.log("restart 1/4: the AirPlay helper (pid \(list(airBefore))) could NOT be frozen (\(at())); nothing is restarted")
            // (what was frozen in part is not let run again: a fresh helper with the same sound service registers once)
            let gone = killAirPlay()
            return outcome(.airPlayDidNotStop, new: false, stayed: !gone)
        }
        s.log("restart 1/4: froze the AirPlay helper (pid \(list(airBefore))) at \(at())")

        // 2. written down before the sound service is touched
        guard record() else {
            s.log("restart: could not be written down; the sound service is not touched (\(at()))")
            let gone = killAirPlay()
            return outcome(.notRecorded, new: false, stayed: !gone)
        }

        // 3. the sound service: asked first, the hard way once if it does not go
        guard !before.isEmpty else {
            steps.append(.stopService(pids: [], gone: false, hard: false, after: 0))
            s.log("restart 2/4: no sound-service process to stop (\(at()))")
            let gone = killAirPlay()
            return outcome(.serviceNotRunning, new: false, stayed: !gone)
        }
        let stopStart = s.uptime()
        for p in before.sorted() { _ = s.signal(p, SIGTERM) }
        var hard = false
        var serviceGone = waitGone(before, service, until: min(s.uptime() + serviceGoneWait, deadline))
        if !serviceGone {
            hard = true
            for p in s.pids(service).intersection(before).sorted() { _ = s.signal(p, SIGKILL) }
            serviceGone = waitGone(before, service, until: min(s.uptime() + serviceKilledWait, deadline))
        }
        steps.append(.stopService(pids: before, gone: serviceGone, hard: hard, after: s.uptime() - stopStart))
        guard serviceGone else {
            s.log("restart 2/4: the sound service (pid \(list(before))) did not stop, not even the hard way (\(at()))")
            // (it may still go a moment later: the frozen helper must not be there to see a new one)
            let gone = killAirPlay()
            return outcome(.serviceDidNotStop, new: false, stayed: !gone)
        }
        s.log("restart 2/4: stopped the sound service (was pid \(list(before))\(hard ? ", the hard way" : "")); it is gone at \(at())")

        // 4. the new sound-service process: another number than before. One bounded wait, never past the total limit
        // (the stop of the AirPlay helper still has to fit in).
        let waitStart = s.uptime()
        let waitEnd = min(waitStart + waitForNewService, deadline - airPlayGoneWait - 2 * look)
        var fresh: Int32?
        while true {
            if let p = s.pids(service).subtracting(before).min() { fresh = p; break }
            if s.uptime() + look > waitEnd { break }
            s.sleep(look)
        }
        let waited = s.uptime() - waitStart
        steps.append(.newService(pid: fresh, after: waited))
        if let fresh {
            s.log(String(format: "restart 3/4: new sound-service process %d after %.2f s", fresh, waited))
        } else {
            s.log(String(format: "restart 3/4: no new sound-service process after %.2f s; going on", waited))
        }

        // 5 + 6. the frozen AirPlay helper (and any other there is now), proven gone; the last look
        let gone = killAirPlay()
        return outcome(.restarted, new: fresh != nil, stayed: !gone)
    }
}

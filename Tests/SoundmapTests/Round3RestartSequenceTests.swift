import Darwin
import Foundation
@testable import SoundmapCore
import XCTest

/// Fix round 3 (25 Dec), B3 + E9: after a Repair there is ONE AirPlay registration on the new sound service, and one
/// line of it in the service's log, whatever launchd and a busy Mac do with the timing and whatever the AirPlay helper
/// does with a polite stop. The helper's sequence is tested here with a made-up process table and a clock the test
/// moves: no real process is asked or stopped.
final class Round3RestartSequenceTests: XCTestCase {
    /// A small model of what the tester and builder A saw in their VMs (REPORT.md Defects 1 and 8; evidence-fix24
    /// "E9").
    /// - every process has a number; a new process gets a new number;
    /// - launchd starts a fresh AirPlay helper `airPlayRespawn` seconds after one is gone (never while one exists,
    ///   frozen or not);
    /// - a new AirPlay helper registers once with the sound service that is alive at that moment;
    /// - a sound service told to stop lingers for `serviceLinger` seconds, the new one is there `serviceRespawn`
    ///   seconds after the old one is gone;
    /// - an AirPlay helper that lives through a change of the sound service registers again for everything it ever
    ///   registered and keeps the old ones (the doubling); a FROZEN one does nothing;
    /// - a helper that is gone takes its registrations with it;
    /// - macOS 27.2: the AirPlay helper IGNORES SIGTERM (`airPlayIgnoresTerm`); SIGKILL ends it `killLinger` later;
    /// - `airPlayCannotBeFrozen` / `airPlayCannotBeKilled`: a macOS on which that does not work (none is known; the
    ///   helper must still never double anything there).
    final class World {
        var t: TimeInterval = 100
        var servicePid: Int32? = 500
        var nextPid: Int32 = 501
        var serviceDiesAt: TimeInterval?
        var serviceBornAt: TimeInterval?
        var airPlayPid: Int32? = 300
        var airPlayFrozen = false
        var airPlayDiesAt: TimeInterval?
        /// what the living AirPlay helper has registered so far (its history)
        var airPlayHistory = 1
        var airPlayBornAt: TimeInterval?
        /// registrations on the sound service that is alive now, by the living AirPlay helper
        var live = 1
        /// "Registering remote driver" lines per sound-service process (what the tester's `regs.sh` counts)
        var lines: [Int32: Int] = [:]
        var signals: [(pid: Int32, sig: Int32, t: TimeInterval)] = []
        var logLines: [String] = []
        var serviceChanges = 0
        /// a frozen helper was let run again (must never happen)
        var continued = 0

        var airPlayRespawn: TimeInterval = 0.02
        var serviceLinger: TimeInterval = 0.3
        var serviceRespawn: TimeInterval = 0.05
        var signalCost: TimeInterval = 0.002
        var killLinger: TimeInterval = 0.01
        var freezeLinger: TimeInterval = 0
        var airPlayFreezesAt: TimeInterval?
        var serviceComesBack = true
        var airPlayIgnoresTerm = true
        var airPlayCannotBeFrozen = false
        var airPlayCannotBeKilled = false
        var serviceIgnoresTerm = false
        var serviceCannotBeKilled = false

        func advance(_ dt: TimeInterval) {
            let end = t + dt
            while true {
                // the next thing that happens on its own
                let next = [serviceDiesAt, serviceBornAt, airPlayBornAt, airPlayDiesAt, airPlayFreezesAt].compactMap { $0 }.filter { $0 <= end }.min()
                guard let n = next else { break }
                t = max(t, n)
                if airPlayFreezesAt == n {
                    airPlayFreezesAt = nil; if airPlayPid != nil { airPlayFrozen = true }
                } else if airPlayDiesAt == n {
                    airPlayDiesAt = nil; airPlayPid = nil; airPlayFrozen = false; live = 0; airPlayHistory = 0
                    airPlayBornAt = t + airPlayRespawn
                } else if serviceDiesAt == n {
                    serviceDiesAt = nil; servicePid = nil; live = 0
                    if serviceComesBack { serviceBornAt = t + serviceRespawn }
                } else if serviceBornAt == n {
                    serviceBornAt = nil; servicePid = nextPid; nextPid += 1; serviceChanges += 1
                    if airPlayPid != nil, !airPlayFrozen, airPlayHistory > 0 {
                        // the helper lived through the change: everything again, and the old ones kept
                        airPlayHistory *= 2
                        live = airPlayHistory
                        lines[servicePid!, default: 0] += airPlayHistory
                    } else if airPlayPid != nil, !airPlayFrozen {
                        // a helper that started while there was no sound service registers now, once
                        register()
                    }
                } else if airPlayBornAt == n {
                    airPlayBornAt = nil; airPlayPid = nextPid; nextPid += 1; airPlayHistory = 0; airPlayFrozen = false
                    if servicePid != nil { register() }
                }
            }
            t = end
        }

        private func register() {
            airPlayHistory += 1; live = airPlayHistory
            if let s = servicePid { lines[s, default: 0] += 1 }
        }

        func signal(_ pid: Int32, _ sig: Int32) -> Bool {
            signals.append((pid, sig, t))
            advance(signalCost)
            if pid == airPlayPid, airPlayDiesAt == nil {
                switch sig {
                case SIGTERM: if !airPlayIgnoresTerm, !airPlayFrozen { airPlayDiesAt = t + killLinger }
                case SIGSTOP: if !airPlayCannotBeFrozen { if freezeLinger > 0 { airPlayFreezesAt = t + freezeLinger } else { airPlayFrozen = true } }
                case SIGCONT: if airPlayFrozen { airPlayFrozen = false; continued += 1 }
                default: if !airPlayCannotBeKilled { airPlayDiesAt = t + killLinger }
                }
            } else if pid == servicePid, serviceDiesAt == nil {
                if sig == SIGTERM, serviceIgnoresTerm { return true }
                if sig == SIGKILL, serviceCannotBeKilled { return true }
                serviceDiesAt = t + (sig == SIGKILL ? 0.01 : serviceLinger)
            }
            return true
        }

        var steps: RestartSequence.Steps {
            RestartSequence.Steps(
                pids: { [unowned self] name in Set([name == RestartSequence.service ? self.servicePid : self.airPlayPid].compactMap { $0 }) },
                signal: { [unowned self] in self.signal($0, $1) },
                isFrozen: { [unowned self] in $0 == self.airPlayPid && self.airPlayFrozen },
                sleep: { [unowned self] in self.advance($0) },
                uptime: { [unowned self] in self.t },
                log: { [unowned self] in self.logLines.append($0) })
        }

        /// Lets launchd finish (the last AirPlay helper comes up and registers).
        func settle() { advance(12) }
        func sent(_ sig: Int32, to pid: Int32) -> Int { signals.filter { $0.sig == sig && $0.pid == pid }.count }
        var order: [String] {
            signals.map { s in
                let what = s.sig == SIGKILL ? "kill" : s.sig == SIGSTOP ? "freeze" : s.sig == SIGTERM ? "ask" : "signal \(s.sig)"
                return "\(what) \(s.pid >= 500 && (s.pid == 500 || servicePidsSeen.contains(s.pid)) ? "service" : "airplay")"
            }
        }
        var servicePidsSeen: Set<Int32> { Set(lines.keys).union([servicePid].compactMap { $0 }) }
    }

    /// What the 2.1.0 helper of 24 Dec did: `killall AirPlayXPCHelper` (SIGTERM), `killall coreaudiod`.
    func politeOrder(_ w: World) {
        if let p = w.airPlayPid { _ = w.signal(p, SIGTERM) }
        if let p = w.servicePid { _ = w.signal(p, SIGTERM) }
    }
    /// The first form of this round: kill the AirPlay helper and wait until it is gone, stop the sound service, wait
    /// for the new one, kill the AirPlay helper once more.
    func killFirstOrder(_ w: World) {
        func killAir() { if let p = w.airPlayPid { _ = w.signal(p, SIGKILL); while w.airPlayPid == p { w.advance(0.05) } } }
        killAir()
        let old = w.servicePid
        if let p = old { _ = w.signal(p, SIGTERM) }
        while w.servicePid == old || w.servicePid == nil { w.advance(0.05) }
        killAir()
    }

    // MARK: E9: the tester's Defect 1 (macOS 27.2)

    /// The defect itself, in the model: with the polite stop the same AirPlay process stays and three restarts give
    /// 2, 4, 8. With the sequence: 1, 1, 1 … ten times, one line in each new sound service's log, and the AirPlay
    /// helper is another process every time.
    func testOnAMacWhereTheAirPlayHelperIgnoresAPoliteStopEveryRestartStillLeavesOneRegistration() {
        let old = World()
        var counts: [Int] = []
        for _ in 0..<3 { politeOrder(old); old.settle(); counts.append(old.live) }
        XCTAssertEqual(counts, [2, 4, 8], "the model reproduces what the tester measured on 27.2")
        XCTAssertEqual(old.airPlayPid, 300, "the same process all along")

        let w = World()
        var seen: [Int] = [], pids: [Int32] = [300], perService: [Int] = []
        for i in 0..<10 {
            let out = RestartSequence.run(w.steps)
            w.settle()
            seen.append(w.live); pids.append(w.airPlayPid ?? -1); perService.append(w.lines[w.servicePid ?? -1] ?? 0)
            XCTAssertTrue(out.clean, "restart \(i + 1)")
            XCTAssertFalse(out.airPlayStayed)
            XCTAssertEqual(RestartSequence.reply(for: out).line, RestartSequence.restartedLine)
        }
        XCTAssertEqual(seen, Array(repeating: 1, count: 10), "one registration alive after every restart")
        XCTAssertEqual(perService, Array(repeating: 1, count: 10), "and one line in each new sound service's log")
        XCTAssertEqual(Set(pids).count, 11, "the AirPlay helper is another process after every restart")
        XCTAssertEqual(w.sent(SIGTERM, to: 300), 0, "the AirPlay helper is never asked politely")
        XCTAssertEqual(w.continued, 0)
    }

    /// What builder A measured with "kill first, wait until it is gone": launchd starts a new AirPlay helper at once,
    /// it registers with the OLD sound service and twice with the new one before it is stopped again: 3 lines per new
    /// sound service (one registration alive). Frozen first: 1 line.
    func testKillingFirstLeavesThreeLinesFreezingFirstLeavesOne() {
        let k = World()
        killFirstOrder(k)
        k.settle()
        XCTAssertEqual(k.live, 1)
        XCTAssertEqual(k.lines[k.servicePid!], 3, "the model reproduces the 3 lines measured on 27.2 under load")

        let w = World()
        let out = RestartSequence.run(w.steps)
        w.settle()
        XCTAssertTrue(out.clean)
        XCTAssertEqual(w.live, 1)
        XCTAssertEqual(w.lines[w.servicePid!], 1)
        XCTAssertEqual(w.lines[500] ?? 0, 0, "and nothing registered with the old sound service on its way out")
    }

    /// The sound service is touched only once the AirPlay helper is SEEN frozen (here that takes 0.4 s).
    func testTheSoundServiceIsTouchedOnlyAfterTheAirPlayHelperIsProvenFrozen() throws {
        let w = World()
        w.freezeLinger = 0.4
        let out = RestartSequence.run(w.steps)
        w.settle()
        let freeze = try XCTUnwrap(w.signals.first { $0.pid == 300 })
        let serviceStop = try XCTUnwrap(w.signals.first { $0.pid == 500 })
        XCTAssertEqual(freeze.sig, SIGSTOP)
        XCTAssertGreaterThanOrEqual(serviceStop.t - freeze.t, 0.4, "waited for it")
        XCTAssertLessThan(serviceStop.t - freeze.t, 0.4 + 3 * RestartSequence.look, "and went on as soon as it was frozen")
        XCTAssertTrue(out.clean)
        XCTAssertEqual(w.live, 1); XCTAssertEqual(w.lines[w.servicePid!], 1)
    }

    /// An AirPlay helper that cannot be frozen: NOTHING is restarted (so nothing can double), nothing is written
    /// down as a restart, the reply says so in plain words, and it took about a second, once.
    func testAnAirPlayHelperThatCannotBeFrozenMeansNothingIsRestarted() {
        let w = World()
        w.airPlayCannotBeFrozen = true; w.airPlayCannotBeKilled = true
        var recorded = 0
        let out = RestartSequence.run(w.steps, record: { recorded += 1; return true })
        w.settle()
        XCTAssertEqual(out.result, .airPlayDidNotStop)
        XCTAssertTrue(out.airPlayStayed)
        XCTAssertEqual(recorded, 0, "it costs none of the three restarts a day")
        XCTAssertEqual(w.signals.filter { $0.pid == 500 }.count, 0, "the sound service was never touched")
        XCTAssertEqual(w.servicePid, 500); XCTAssertEqual(w.serviceChanges, 0)
        XCTAssertEqual(w.live, 1, "nothing doubled")
        XCTAssertEqual(w.sent(SIGSTOP, to: 300), 1, "one try, no loop")
        XCTAssertLessThanOrEqual(out.took, RestartSequence.airPlayFrozenWait + RestartSequence.airPlayGoneWait + 4 * RestartSequence.look)
        let reply = RestartSequence.reply(for: out)
        XCTAssertFalse(reply.ok)
        XCTAssertEqual(reply.line, RestartSequence.nothingRestartedLine)
        XCTAssertTrue(RestartSequence.saysAirPlayStuck(reply.line))
        XCTAssertFalse(reply.line.lowercased().contains("coreaudiod")); XCTAssertFalse(reply.line.contains("SIG")); XCTAssertFalse(reply.line.contains("pid"))
        // pressed again and again: still nothing is restarted
        for _ in 0..<5 { _ = RestartSequence.run(w.steps); w.settle() }
        XCTAssertEqual(w.serviceChanges, 0); XCTAssertEqual(w.live, 1)
    }

    /// The frozen AirPlay helper cannot be killed afterwards: the reply says that the AirPlay part could not be
    /// restarted; the helper stays frozen (it is never let run again), so nothing doubles, now or at a later Repair.
    func testAFrozenHelperThatCannotBeKilledIsSaidAndNeverRunsAgain() {
        let w = World()
        w.airPlayCannotBeKilled = true
        let out = RestartSequence.run(w.steps)
        w.settle()
        XCTAssertEqual(out.result, .restarted)
        XCTAssertTrue(out.airPlayStayed); XCTAssertFalse(out.clean)
        let reply = RestartSequence.reply(for: out)
        XCTAssertTrue(reply.ok, "the sound service did restart")
        XCTAssertEqual(reply.line, RestartSequence.airPlayStayedLine)
        XCTAssertTrue(RestartSequence.saysAirPlayStuck(reply.line))
        XCTAssertLessThanOrEqual(out.took, RestartSequence.totalLimit + 0.001)
        XCTAssertTrue(w.airPlayFrozen); XCTAssertEqual(w.continued, 0)
        XCTAssertEqual(w.lines[w.servicePid!] ?? 0, 0, "the frozen helper registered nothing with the new sound service")
        for _ in 0..<3 { _ = RestartSequence.run(w.steps); w.settle() }
        XCTAssertEqual(w.lines.values.reduce(0, +), 0, "and nothing doubles at later Repairs either")
        XCTAssertEqual(w.continued, 0)
    }

    func testARestartThatCannotBeWrittenDownStopsBeforeTheSoundService() {
        let w = World()
        let out = RestartSequence.run(w.steps, record: { false })
        w.settle()
        XCTAssertEqual(out.result, .notRecorded)
        XCTAssertEqual(w.signals.filter { $0.pid == 500 }.count, 0)
        XCTAssertEqual(w.serviceChanges, 0)
        XCTAssertEqual(w.continued, 0, "the frozen helper is replaced, not let run again")
        XCTAssertEqual(w.live, 1, "a fresh AirPlay helper with the same sound service registers once")
        XCTAssertFalse(RestartSequence.reply(for: out).ok)
        XCTAssertFalse(out.airPlayStayed)
    }

    // MARK: the sound service itself is proven gone too

    func testASoundServiceThatIgnoresThePoliteStopIsStoppedTheHardWayOnce() {
        let w = World()
        w.serviceIgnoresTerm = true
        let out = RestartSequence.run(w.steps)
        w.settle()
        XCTAssertTrue(out.clean)
        XCTAssertEqual(w.sent(SIGTERM, to: 500), 1); XCTAssertEqual(w.sent(SIGKILL, to: 500), 1)
        guard case .stopService(_, let gone, let hard, let after) = out.steps[1] else { return XCTFail("\(out.steps)") }
        XCTAssertTrue(gone); XCTAssertTrue(hard)
        XCTAssertGreaterThanOrEqual(after, RestartSequence.serviceGoneWait - 2 * RestartSequence.look)
        XCTAssertEqual(w.live, 1); XCTAssertEqual(w.lines[w.servicePid!], 1)
    }

    func testASoundServiceThatDoesNotGoAtAllIsSaid() {
        let w = World()
        w.serviceIgnoresTerm = true; w.serviceCannotBeKilled = true
        let out = RestartSequence.run(w.steps)
        w.settle()
        XCTAssertEqual(out.result, .serviceDidNotStop)
        XCTAssertFalse(RestartSequence.reply(for: out).ok)
        XCTAssertLessThanOrEqual(out.took, RestartSequence.totalLimit)
        XCTAssertEqual(w.continued, 0)
        XCTAssertEqual(w.live, 1, "the AirPlay helper was replaced by a fresh one with the same sound service: one registration")
    }

    // MARK: B3: the order

    func testOrderIsFreezeAirPlayServiceWaitForNewServiceKillAirPlay() {
        let w = World()
        w.serviceRespawn = 0.6
        let out = RestartSequence.run(w.steps)
        XCTAssertEqual(out.result, .restarted)
        XCTAssertTrue(out.newServiceSeen)
        guard out.steps.count == 4, case .freezeAirPlay(let p1, let f1, _) = out.steps[0], case .stopService(let sp, let sg, let hard, _) = out.steps[1],
              case .newService(let pid, let after) = out.steps[2], case .stopAirPlay(let p2, let g2, _) = out.steps[3] else {
            return XCTFail("steps were \(out.steps)")
        }
        XCTAssertEqual(p1, [300]); XCTAssertTrue(f1)
        XCTAssertEqual(sp, [500]); XCTAssertTrue(sg); XCTAssertFalse(hard, "the sound service honours the polite stop")
        XCTAssertEqual(pid, 501, "the NEW sound-service process, not the one that was told to stop")
        XCTAssertEqual(p2, [300], "the frozen helper: launchd started no other in between"); XCTAssertTrue(g2)
        // the new service needs 0.6 s after the old one is gone: the kill comes right after that
        XCTAssertGreaterThanOrEqual(after, 0.55)
        XCTAssertLessThan(after, 0.6 + 2 * RestartSequence.look, "and right after it, not seconds later")
        XCTAssertEqual(w.signals.map { "\($0.sig == SIGKILL ? "kill" : $0.sig == SIGSTOP ? "freeze" : "ask") \($0.pid == 500 ? "service" : "airplay")" },
                       ["freeze airplay", "ask service", "kill airplay"], "three signals, in this order, no more")
        XCTAssertLessThanOrEqual(out.took, RestartSequence.totalLimit)
    }

    /// The tester's Defect 8 (26.6.2, where the polite stop works): a fresh AirPlay helper registers with the sound
    /// service that is on its way out, lives through the change and registers twice with the new one. One polite stop
    /// leaves 2; the sequence leaves 1.
    func testOneRegistrationWhenAFreshAirPlayHelperWouldHaveCaughtTheOldService() {
        let old = World()
        old.airPlayIgnoresTerm = false
        politeOrder(old)
        old.settle()
        XCTAssertEqual(old.live, 2, "the model reproduces what the tester measured with one stop (1, 1, 2)")

        let w = World()
        w.airPlayIgnoresTerm = false
        _ = RestartSequence.run(w.steps)
        w.settle()
        XCTAssertEqual(w.live, 1, "one registration on the new sound service")
        XCTAssertNotNil(w.airPlayPid)
        XCTAssertEqual(w.lines[w.servicePid!], 1)
    }

    /// Whatever the timing (a busy Mac: launchd slow or quick, the old service slow to go, the new one slow to come,
    /// the AirPlay helper slow to freeze and to die): always exactly one registration, one line, a new AirPlay
    /// process, never more than 10 s.
    func testOneRegistrationForEveryTiming() {
        var rng = SystemRandomNumberGenerator()
        for i in 0..<3000 {
            let w = World()
            w.airPlayRespawn = Double.random(in: 0.001...1.5, using: &rng)
            w.serviceLinger = Double.random(in: 0.0...1.4, using: &rng)
            w.serviceRespawn = Double.random(in: 0.01...2.5, using: &rng)
            w.signalCost = Double.random(in: 0.0005...0.05, using: &rng)
            w.killLinger = Double.random(in: 0.001...1.0, using: &rng)
            w.freezeLinger = Bool.random(using: &rng) ? 0 : Double.random(in: 0.001...0.8, using: &rng)
            w.airPlayIgnoresTerm = Bool.random(using: &rng)
            let out = RestartSequence.run(w.steps)
            w.settle()
            let what = "run \(i): airPlayRespawn \(w.airPlayRespawn) linger \(w.serviceLinger) respawn \(w.serviceRespawn) signal \(w.signalCost) kill \(w.killLinger) freeze \(w.freezeLinger)"
            XCTAssertEqual(w.live, 1, what)
            XCTAssertEqual(w.lines[w.servicePid ?? -1], 1, what)
            XCTAssertTrue(out.clean, what)
            XCTAssertTrue(out.newServiceSeen, what)
            XCTAssertNotEqual(w.airPlayPid, 300, what)
            XCTAssertEqual(w.continued, 0, what)
            XCTAssertLessThanOrEqual(out.took, RestartSequence.totalLimit, what)
            if w.live != 1 { break }
        }
    }

    // MARK: bounded

    func testASoundServiceThatDoesNotComeBackIsWaitedForOnce() {
        let w = World()
        w.serviceComesBack = false
        let out = RestartSequence.run(w.steps)
        XCTAssertFalse(out.newServiceSeen)
        guard case .newService(let pid, let after) = out.steps[2] else { return XCTFail("\(out.steps)") }
        XCTAssertNil(pid)
        XCTAssertEqual(after, RestartSequence.waitForNewService, accuracy: 2 * RestartSequence.look)
        XCTAssertEqual(out.steps.count, 4, "the frozen AirPlay helper is still killed; nothing is tried again")
        XCTAssertLessThanOrEqual(out.took, RestartSequence.totalLimit)
        XCTAssertEqual(out.result, .restarted, "the sound service was stopped: that is what the app is told")
        XCTAssertFalse(out.airPlayStayed)
    }

    func testNeverLongerThanTenSecondsEvenWhenEverythingIsSlow() {
        for hardService in [false, true] {
            let w = World()
            w.freezeLinger = RestartSequence.airPlayFrozenWait - 0.1
            w.serviceIgnoresTerm = hardService
            w.serviceLinger = RestartSequence.serviceGoneWait - 0.1
            w.serviceComesBack = false
            w.signalCost = 0.05
            w.airPlayCannotBeKilled = true
            let out = RestartSequence.run(w.steps)
            XCTAssertLessThanOrEqual(out.took, RestartSequence.totalLimit + RestartSequence.look, "\(out.steps)")
            XCTAssertLessThanOrEqual(w.signals.count, 4, "at most: freeze, service politely, service the hard way, kill")
        }
    }

    func testASoundServiceThatWasNotRunningIsNotWaitedFor() {
        let w = World()
        w.servicePid = nil
        let out = RestartSequence.run(w.steps)
        XCTAssertEqual(out.result, .serviceNotRunning)
        XCTAssertFalse(out.newServiceSeen)
        XCTAssertLessThan(out.took, 0.5, "no wait when nothing was stopped")
        XCTAssertFalse(RestartSequence.reply(for: out).ok)
        XCTAssertEqual(w.continued, 0)
    }

    func testNoAirPlayHelperRunningIsNotAProblem() {
        let w = World()
        w.airPlayPid = nil; w.live = 0; w.airPlayHistory = 0
        let out = RestartSequence.run(w.steps)
        XCTAssertTrue(out.clean)
        XCTAssertEqual(out.airPlayBefore, [])
    }

    // MARK: the log

    func testEveryStepIsWrittenToTheLogInPlainWords() {
        let w = World()
        _ = RestartSequence.run(w.steps)
        XCTAssertEqual(w.logLines.count, 5)
        XCTAssertTrue(w.logLines[0].hasPrefix("restart 1/4: froze the AirPlay helper (pid 300) at +0."), w.logLines[0])
        XCTAssertTrue(w.logLines[1].hasPrefix("restart 2/4: stopped the sound service (was pid 500); it is gone at +0."), w.logLines[1])
        XCTAssertTrue(w.logLines[2].hasPrefix("restart 3/4: new sound-service process 501 after 0."), w.logLines[2])
        XCTAssertTrue(w.logLines[3].hasPrefix("restart 4/4: stopped the AirPlay helper (pid 300); it is gone at +"), w.logLines[3])
        XCTAssertTrue(w.logLines[4].hasPrefix("restart done in "), w.logLines[4])
        XCTAssertTrue(w.logLines[4].hasSuffix(RestartSequence.restartedLine))
    }

    /// The helper itself uses the sequence, nothing else in it stops a process, and nothing ever lets a frozen
    /// process run again.
    func testTheHelperUsesTheSequenceAndNoPoliteStop() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func code(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
                .split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        }
        let helper = try code("Helper/main.swift")
        XCTAssertTrue(helper.contains("RestartSequence.run("), "Helper/main.swift restarts through RestartSequence")
        XCTAssertFalse(helper.contains("killall"), "no `killall` any more: it asks politely, and macOS 27 does not listen")
        XCTAssertEqual(helper.components(separatedBy: "kill(").count - 1, 1, "one place sends a signal: `signal(_:_:)`")
        XCTAssertTrue(helper.contains("n == RestartSequence.service || n == RestartSequence.airPlay"), "and only to these two programs")
        XCTAssertFalse(helper.contains("\"coreaudiod\""), "the process names come from RestartSequence")
        let sequence = try code("SoundmapCore/Sources/SoundmapCore/Doctor/RestartSequence.swift")
        XCTAssertFalse(helper.contains("SIGCONT")); XCTAssertFalse(sequence.contains("SIGCONT"), "a frozen helper is never let run again")
        XCTAssertFalse(sequence.contains("SIGTERM) }\n        let gone"), "the AirPlay helper is never asked politely")
    }
}

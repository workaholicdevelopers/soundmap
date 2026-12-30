import Darwin
import Foundation
@testable import SoundmapCore
import XCTest

/// Fix round 4 (26 Dec), F3: a frozen AirPlay helper can never be left behind, also not when Soundmap's root helper
/// is ended in the middle of a Repair. (The re-tester: kill -9 of the helper 60 ms / 1 s into the sequence, and
/// "Update helper" landing mid-Repair: the AirPlay helper stayed frozen for minutes, 3 of 3.)
/// A made-up process table and a clock the test moves: no real process is asked, frozen or stopped.
final class Round4FrozenTests: XCTestCase {
    typealias Table = Round3RestartSequenceTests.World

    /// The helper process on top of builder A's process table: it writes the note, and it can be ended at a moment
    /// of the test's choosing (from then on nothing it does has any effect, as for a process that is gone).
    final class Helper {
        let w: Table
        var note = FrozenNote()
        let pid: Int32
        var alive = true
        var dieAt: TimeInterval?
        var noteWritable = true
        var events: [String] = []
        var cleanupLog: [String] = []
        /// processes the table does not model: number → facts (look-alikes, a recycled number)
        var extra: [Int32: ProcFacts] = [:]
        var extraKilled: [Int32] = []
        var unkillable: Set<Int32> = []
        let wall0 = Date(timeIntervalSince1970: 1_798_300_000)

        init(_ w: Table, pid: Int32 = 900) { self.w = w; self.pid = pid }

        var dead: Bool {
            if let d = dieAt, w.t >= d { alive = false }
            return !alive
        }
        func start(of pid: Int32) -> Double { 1000 + Double(pid) }
        var now: Date { wall0.addingTimeInterval(w.t) }

        var steps: RestartSequence.Steps {
            RestartSequence.Steps(
                pids: { [unowned self] name in Set([name == RestartSequence.service ? self.w.servicePid : self.w.airPlayPid].compactMap { $0 }) },
                signal: { [unowned self] pid, sig in
                    if self.dead { return true }
                    self.events.append(sig == SIGSTOP ? "freeze \(pid)" : sig == SIGKILL ? "kill \(pid)" : "ask \(pid)")
                    return self.w.signal(pid, sig)
                },
                isFrozen: { [unowned self] in $0 == self.w.airPlayPid && self.w.airPlayFrozen },
                sleep: { [unowned self] in self.w.advance($0) },
                uptime: { [unowned self] in self.w.t },
                log: { _ in },
                noteFrozen: { [unowned self] pids in
                    if self.dead { return true }
                    guard self.noteWritable else { self.events.append("note refused"); return false }
                    self.events.append("note \(pids.sorted())")
                    for p in pids { self.note.entries.append(.init(pid: p, start: self.start(of: p), at: self.now, byPid: self.pid, byStart: self.start(of: self.pid))) }
                    return true
                },
                noteGone: { [unowned self] pids in
                    if self.dead { return }
                    self.events.append("struck \(pids.sorted())")
                    self.note.entries.removeAll { pids.contains($0.pid) }
                })
        }

        func facts(_ p: Int32) -> ProcFacts? {
            if let e = extra[p] { return e }
            if p == w.airPlayPid { return ProcFacts(name: RestartSequence.airPlay, start: start(of: p), stopped: w.airPlayFrozen, path: "/usr/libexec/AirPlayXPCHelper") }
            if p == w.servicePid { return ProcFacts(name: RestartSequence.service, start: start(of: p), stopped: false, path: "/usr/sbin/coreaudiod") }
            if p == pid, alive { return ProcFacts(name: FrozenCleanup.helperName, start: start(of: p), stopped: false) }
            return nil
        }

        /// The world a (new) helper process sees when it looks at the note.
        var world: FrozenCleanup.World {
            FrozenCleanup.World(
                facts: { [unowned self] in self.facts($0) },
                pids: { [unowned self] name in
                    var s = Set(self.extra.filter { $0.value.name == name }.keys)
                    if name == RestartSequence.airPlay, let p = self.w.airPlayPid { s.insert(p) }
                    return s
                },
                kill: { [unowned self] p in
                    if self.extra[p] != nil { self.extraKilled.append(p); if !self.unkillable.contains(p) { self.extra[p] = nil }; return true }
                    return self.w.signal(p, SIGKILL)
                },
                sleep: { [unowned self] in self.w.advance($0) },
                uptime: { [unowned self] in self.w.t },
                now: { [unowned self] in self.now },
                log: { [unowned self] in self.cleanupLog.append($0) })
        }

        /// A look by a helper process with the number `me`.
        @discardableResult
        func sweep(me: Int32) -> FrozenCleanup.Report { FrozenCleanup.sweep(&note, me: me, world) }
    }

    // MARK: the note is written first

    func testWhatIsAboutToBeFrozenIsWrittenDownBeforeItIsFrozenAndStruckWhenItIsGone() {
        let w = Table(); let h = Helper(w)
        let out = RestartSequence.run(h.steps)
        XCTAssertTrue(out.clean)
        XCTAssertEqual(Array(h.events.prefix(2)), ["note [300]", "freeze 300"], "written down, then frozen")
        XCTAssertEqual(h.events.last, "struck [300]", "struck from the note once it is proven gone")
        XCTAssertTrue(h.note.entries.isEmpty)
        // on the early ways out too
        for setUp in [{ (w: Table) in w.airPlayCannotBeFrozen = true }, { (w: Table) in w.serviceCannotBeKilled = true; w.serviceIgnoresTerm = true }] {
            let w2 = Table(); setUp(w2); let h2 = Helper(w2)
            _ = RestartSequence.run(h2.steps)
            XCTAssertEqual(h2.events.first, "note [300]")
            XCTAssertTrue(h2.note.entries.isEmpty, "\(h2.events)")
        }
    }

    func testANoteThatCannotBeWrittenMeansNothingIsFrozenAndNothingIsRestarted() {
        let w = Table(); let h = Helper(w)
        h.noteWritable = false
        let out = RestartSequence.run(h.steps)
        XCTAssertEqual(out.result, .notRecorded)
        XCTAssertFalse(RestartSequence.reply(for: out).ok)
        XCTAssertEqual(h.events, ["note refused"], "no signal to anything")
        XCTAssertTrue(w.signals.isEmpty)
        XCTAssertFalse(w.airPlayFrozen)
        XCTAssertEqual(w.servicePid, 500)
    }

    /// A frozen helper that could not be killed keeps its line: the next looks try again.
    func testAFrozenHelperThatCouldNotBeKilledKeepsItsLine() {
        let w = Table(); w.airPlayCannotBeKilled = true; let h = Helper(w)
        let out = RestartSequence.run(h.steps)
        XCTAssertTrue(out.airPlayStayed)
        XCTAssertEqual(h.note.entries.map(\.pid), [300])
        // 15 s later a look tries again; this time it works
        w.advance(16); w.airPlayCannotBeKilled = false
        let r = h.sweep(me: h.pid)
        XCTAssertEqual(r.killed, [300])
        XCTAssertTrue(h.note.entries.isEmpty)
    }

    // MARK: the helper is ended in the middle

    /// The re-tester's cases: the helper is ended 60 ms, 300 ms, 1 s, 2 s, 4 s into a Repair whose new sound service
    /// is held back. Before: the AirPlay helper stayed frozen for good. Now the next helper process ends it at once.
    func testAHelperEndedMidSequenceLeavesAFrozenAirPlayHelperThatTheNextHelperEnds() {
        for ms in [60.0, 300, 1000, 2000, 4000] {
            let w = Table(); w.serviceRespawn = 6; w.serviceLinger = 0.05      // launchd holds the next start back
            let h = Helper(w)
            h.dieAt = w.t + ms / 1000
            _ = RestartSequence.run(h.steps)
            XCTAssertTrue(h.dead)
            XCTAssertTrue(w.airPlayFrozen, "\(ms) ms: the defect: frozen, and its freezer is gone")
            XCTAssertEqual(h.note.entries.map(\.pid), [300], "\(ms) ms: but it is written down")
            w.advance(60)
            XCTAssertTrue(w.airPlayFrozen, "\(ms) ms: nothing ends it by itself (what the tester saw for minutes)")

            // a helper started later (by the app's second knock, or by launchd after the kill): one look
            let r = h.sweep(me: 901)
            XCTAssertEqual(r.killed, [300], "\(ms) ms")
            XCTAssertTrue(h.note.entries.isEmpty)
            XCTAssertTrue(h.cleanupLog.last!.contains("the helper process that froze it (900) is gone"), h.cleanupLog.last!)
            w.settle()
            XCTAssertFalse(w.airPlayFrozen, "\(ms) ms: no frozen AirPlay helper")
            XCTAssertNotEqual(w.airPlayPid, 300, "\(ms) ms: a new AirPlay helper")
            XCTAssertEqual(w.live, 1, "\(ms) ms: registered once")
            XCTAssertEqual(w.continued, 0, "a frozen helper is never let run again")
        }
    }

    /// Any moment, any timing: after the next helper's look nothing is frozen, and never more than one registration.
    func testAHelperEndedAtAnyMomentLeavesNothingFrozenAfterTheNextLook() {
        var rng = SystemRandomNumberGenerator()
        var frozenLeft = 0
        for i in 0..<3000 {
            let w = Table()
            w.airPlayRespawn = Double.random(in: 0.001...1.0, using: &rng)
            w.serviceLinger = Double.random(in: 0.0...1.2, using: &rng)
            w.serviceRespawn = Double.random(in: 0.01...6.0, using: &rng)
            w.signalCost = Double.random(in: 0.0005...0.05, using: &rng)
            w.freezeLinger = Bool.random(using: &rng) ? 0 : Double.random(in: 0.0...0.5, using: &rng)
            let h = Helper(w)
            h.dieAt = w.t + Double.random(in: 0...7, using: &rng)
            _ = RestartSequence.run(h.steps)
            h.alive = false
            if w.airPlayFrozen { frozenLeft += 1 }
            // the next helper process starts some time later and looks once; a line that is still young and not
            // stopped (the freeze had not landed) is looked at again when it has come of age
            w.advance(Double.random(in: 0.2...12, using: &rng))
            var r = h.sweep(me: 901)
            if let next = r.nextLook { w.advance(next + 0.1); r = h.sweep(me: 901) }
            w.settle()
            let what = "run \(i): died at +\(h.dieAt! - 100), linger \(w.serviceLinger), respawn \(w.serviceRespawn)"
            XCTAssertFalse(w.airPlayFrozen, what)
            XCTAssertTrue(h.note.entries.isEmpty, "\(what): \(h.note.entries)")
            XCTAssertEqual(w.continued, 0, what)
            if w.servicePid != nil { XCTAssertEqual(w.live, 1, what) }
            if w.airPlayFrozen || w.live > 1 { break }
        }
        XCTAssertGreaterThan(frozenLeft, 500, "the generator really left frozen helpers behind (\(frozenLeft) of 3000)")
    }

    // MARK: the rules of a look

    func testAYoungNoteOfALivingHelperWaitsAnOldOneIsActedOn() {
        let w = Table(); let h = Helper(w)
        _ = w.signal(300, SIGSTOP)
        h.note.entries = [.init(pid: 300, start: h.start(of: 300), at: h.now, byPid: 900, byStart: h.start(of: 900))]
        // 5 s old, its writer (another helper process, 900) is alive and may still be at work: hands off
        w.advance(5)
        var r = h.sweep(me: 901)
        XCTAssertEqual(r.killed, []); XCTAssertEqual(r.waiting, [300])
        XCTAssertEqual(r.nextLook ?? 0, 10, accuracy: 0.1, "and it says when to look again")
        XCTAssertTrue(w.airPlayFrozen)
        // the writer looking at its own young line (its sequence is over, or the lock would not be free): waits too
        r = h.sweep(me: 900)
        XCTAssertEqual(r.killed, [])
        // 15 s old: acted on, whoever wrote it
        w.advance(10.1)
        r = h.sweep(me: 901)
        XCTAssertEqual(r.killed, [300])
        XCTAssertTrue(h.cleanupLog.last!.contains("frozen more than 15 s ago"))
        XCTAssertNil(r.nextLook)
    }

    func testAWriterWhoseNumberNowBelongsToAnotherProcessCountsAsGone() {
        let w = Table(); let h = Helper(w)
        _ = w.signal(300, SIGSTOP)
        h.note.entries = [.init(pid: 300, start: h.start(of: 300), at: h.now, byPid: 900, byStart: 42)]   // 900 exists, but started at another time
        XCTAssertEqual(h.sweep(me: 901).killed, [300])
        // and one that is called something else now
        let w2 = Table(); let h2 = Helper(w2)
        _ = w2.signal(300, SIGSTOP)
        h2.alive = false
        h2.extra[900] = ProcFacts(name: "zsh", start: h2.start(of: 900), stopped: false)
        h2.note.entries = [.init(pid: 300, start: h2.start(of: 300), at: h2.now, byPid: 900, byStart: h2.start(of: 900))]
        XCTAssertEqual(h2.sweep(me: 901).killed, [300])
    }

    /// A line whose process is gone, or whose number was given to another process, is removed and NOTHING is killed.
    func testALineForAProcessThatIsGoneOrIsAnotherProcessNowIsRemovedWithoutAKill() {
        let w = Table(); let h = Helper(w); h.alive = false
        let old = h.now.addingTimeInterval(-100)
        h.note.entries = [
            .init(pid: 4000, start: 1, at: old, byPid: 900, byStart: 1),                       // no such process
            .init(pid: 4001, start: 5, at: old, byPid: 900, byStart: 1),                       // same number, started at another time
            .init(pid: 4002, start: 7, at: old, byPid: 900, byStart: 1),                       // same number and time, another program
            .init(pid: 4003, start: 9, at: old, byPid: 900, byStart: 1),                       // the AirPlay helper, but running: old line
        ]
        h.extra[4001] = ProcFacts(name: RestartSequence.airPlay, start: 6, stopped: true, path: "/usr/libexec/AirPlayXPCHelper")
        h.extra[4002] = ProcFacts(name: "Finder", start: 7, stopped: true)
        h.extra[4003] = ProcFacts(name: RestartSequence.airPlay, start: 9, stopped: false, path: "/usr/libexec/AirPlayXPCHelper")
        let before = w.signals.count
        let r = h.sweep(me: 901)
        XCTAssertEqual(r.removed.sorted(), [4000, 4001, 4002, 4003], "the line for 4001 named a process that started at another time")
        XCTAssertEqual(h.extraKilled, [], "nothing that is not the noted process is ever killed")
        XCTAssertEqual(w.signals.count, before)
        // 4001 is a stopped system AirPlay helper nobody noted: it is written down as "found stopped", not killed yet
        XCTAssertEqual(r.found, [4001])
        XCTAssertEqual(h.note.entries.map(\.pid), [4001])
        XCTAssertEqual(h.note.entries[0].byPid, 0)
    }

    /// Independent of any note: the system's AirPlay helper found stopped is ended once it has stayed stopped 15 s.
    func testAStoppedAirPlayHelperNobodyNotedIsEndedAfterFifteenSeconds() {
        let w = Table(); let h = Helper(w)
        _ = w.signal(300, SIGSTOP)          // by somebody else; no note
        var r = h.sweep(me: 901)
        XCTAssertEqual(r.found, [300]); XCTAssertEqual(r.killed, [])
        XCTAssertEqual(r.nextLook ?? 0, 15, accuracy: 0.01)
        w.advance(14)
        XCTAssertEqual(h.sweep(me: 901).killed, [], "not before 15 s")
        w.advance(1.1)
        r = h.sweep(me: 901)
        XCTAssertEqual(r.killed, [300])
        XCTAssertTrue(h.cleanupLog.last!.contains("found stopped and stayed stopped for 15 s"))
        w.settle()
        XCTAssertFalse(w.airPlayFrozen); XCTAssertEqual(w.live, 1)

        // one that runs again before the 15 s are over is left alone
        let w2 = Table(); let h2 = Helper(w2)
        _ = w2.signal(300, SIGSTOP)
        h2.sweep(me: 901)
        w2.advance(5); _ = w2.signal(300, SIGCONT)
        w2.advance(11)
        let r2 = h2.sweep(me: 901)
        XCTAssertEqual(r2.killed, []); XCTAssertEqual(r2.removed, [300])
        XCTAssertEqual(w2.sent(SIGKILL, to: 300), 0)

        // a running AirPlay helper, and a normal user's stopped look-alike of the same name, are never touched
        let w3 = Table(); let h3 = Helper(w3)
        h3.extra[7000] = ProcFacts(name: RestartSequence.airPlay, start: 3, stopped: true, path: "/tmp/fk/AirPlayXPCHelper")
        h3.extra[7001] = ProcFacts(name: RestartSequence.airPlay, start: 3, stopped: true, path: nil)
        for _ in 0..<3 { w3.advance(20); let r3 = h3.sweep(me: 901); XCTAssertEqual(r3.found, []); XCTAssertEqual(r3.killed, []) }
        XCTAssertEqual(h3.extraKilled, [])
        XCTAssertTrue(w3.signals.isEmpty)
    }

    func testAKillThatDoesNotWorkKeepsTheLineAndIsTriedAgain() {
        let w = Table(); let h = Helper(w); h.alive = false
        h.extra[5000] = ProcFacts(name: RestartSequence.airPlay, start: 3, stopped: true, path: "/usr/libexec/AirPlayXPCHelper")
        h.unkillable = [5000]
        h.note.entries = [.init(pid: 5000, start: 3, at: h.now, byPid: 900, byStart: 1)]
        let t = w.t
        let r = h.sweep(me: 901)
        XCTAssertEqual(r.notGone, [5000]); XCTAssertEqual(r.killed, [])
        XCTAssertEqual(h.note.entries.map(\.pid), [5000])
        XCTAssertEqual(w.t - t, FrozenCleanup.goneWait, accuracy: 0.11, "one bounded wait")
        h.unkillable = []
        XCTAssertEqual(h.sweep(me: 901).killed, [5000])
    }

    // MARK: the helper does not end mid-sequence

    func testAskedToStopDuringASequenceTheHelperFinishesItFirst() {
        var exits: [Int32] = []
        let l = HelperLifecycle(exit: { exits.append($0) })
        l.settle = 0
        // idle: goes at once
        XCTAssertFalse(l.exitWhenIdle(0))
        XCTAssertEqual(exits, [0])
        // in a sequence: waits, however often it is asked, and goes when the sequence has ended
        exits = []
        l.begin()
        XCTAssertTrue(l.inSequence)
        XCTAssertTrue(l.exitWhenIdle(0)); XCTAssertTrue(l.exitWhenIdle(3))
        XCTAssertEqual(exits, [], "not in the middle")
        XCTAssertTrue(l.exitPending)
        l.end()
        XCTAssertEqual(exits, [0], "once, with the first reason")
        XCTAssertFalse(l.inSequence)
        // a sequence that ends without anybody having asked: stays
        exits = []
        let l2 = HelperLifecycle(exit: { exits.append($0) }); l2.settle = 0
        l2.begin(); l2.end()
        XCTAssertEqual(exits, [])
        // the real helper: SIGTERM is caught, every way out goes through the lifecycle, the note is looked at at start
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let src = (try? String(contentsOf: root.appendingPathComponent("Helper/main.swift"), encoding: .utf8)) ?? ""
        let code = src.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        XCTAssertTrue(code.contains("signal(SIGTERM, SIG_IGN)"))
        XCTAssertTrue(code.contains("lifecycle.begin()") && code.contains("lifecycle.end()"))
        XCTAssertEqual(code.components(separatedBy: "exit(").count - 1, 3, "three places end the helper: the lifecycle's own exit, and two before anything else runs (not started by launchd: round 5; its app is in the wrong place)")
        XCTAssertLessThan(code.range(of: "Leave.ifMisplaced()\n")!.lowerBound, code.range(of: "enum SoundServiceRestart")!.lowerBound)
        XCTAssertTrue(code.contains("Frozen.startWatching()"))
        XCTAssertTrue(code.contains("noteFrozen: { Frozen.writeDown($0) }"))
        // launchd starts the helper at load and again after a crash or a kill, so the clean-up needs no app
        let plist = NSDictionary(contentsOf: root.appendingPathComponent("Helper/com.workaholicdevelopers.soundmap.helper.plist"))
        XCTAssertEqual(plist?["RunAtLoad"] as? Bool, true)
        XCTAssertEqual((plist?["KeepAlive"] as? [String: Any])?["SuccessfulExit"] as? Bool, false)
    }

    // MARK: the note file

    func testTheNoteFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("soundmap-round4-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("frozen.json")
        XCTAssertEqual(FrozenNote.load(from: url), FrozenNote(), "no file: an empty note")
        let n = FrozenNote(entries: [.init(pid: 668, start: 1_798_300_000.25, at: Date(timeIntervalSince1970: 1_798_300_100), byPid: 1565, byStart: 1_798_299_000.5)])
        XCTAssertTrue(n.save(to: url))
        XCTAssertEqual(FrozenNote.load(from: url), n, "start times survive the file to the microsecond")
        let mode = (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(mode, 0o644, "only its owner can change it")
        XCTAssertTrue(FrozenNote().save(to: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "an empty note is no file")
        // a damaged note reads as empty (the "found stopped" rule still finds what is frozen), wild numbers are dropped
        try Data("{broken".utf8).write(to: url)
        XCTAssertEqual(FrozenNote.load(from: url), FrozenNote())
        try Data(#"{"entries":[{"pid":-4,"start":1,"at":0,"byPid":0,"byStart":0},{"pid":1,"start":1,"at":0,"byPid":0,"byStart":0},{"pid":77,"start":1,"at":0,"byPid":0,"byStart":0}]}"#.utf8).write(to: url)
        XCTAssertEqual(FrozenNote.load(from: url).entries.map(\.pid), [77])
    }

    // MARK: what the app says, and what it can see

    func testTheLinesWhenTheHelperGaveNoAnswer() {
        let cleaned = UnfinishedRepair.line(helperBack: true, airPlayStopped: false, serviceRestarted: true)
        XCTAssertEqual(cleaned, "The repair helper stopped in the middle of the restart. Soundmap started it again and it cleaned up after itself. The sound service did restart.")
        XCTAssertEqual(UnfinishedRepair.line(helperBack: true, airPlayStopped: false, serviceRestarted: false),
                       "The repair helper stopped in the middle of the restart. Soundmap started it again and it cleaned up after itself. The sound service was not restarted.")
        XCTAssertFalse(RestartSequence.saysAirPlayStuck(cleaned), "cleaned up: Repair is offered again when the limit allows")
        // (seen in the VM: the helper had told the sound service to stop before it was ended; no sound-service process
        // for a few seconds, then macOS started one)
        let t = Date()
        XCTAssertEqual(UnfinishedRepair.Service(before: t, now: t), .untouched)
        XCTAssertEqual(UnfinishedRepair.Service(before: t, now: t.addingTimeInterval(3)), .restarted)
        XCTAssertEqual(UnfinishedRepair.Service(before: t, now: nil), .starting)
        XCTAssertEqual(UnfinishedRepair.line(helperBack: true, airPlayStopped: false, service: .starting),
                       "The repair helper stopped in the middle of the restart. Soundmap started it again and it cleaned up after itself. The sound service was stopped, and macOS is starting it again.")
        let stuck = UnfinishedRepair.line(helperBack: false, airPlayStopped: true, serviceRestarted: true)
        XCTAssertEqual(stuck, "The repair helper stopped in the middle of the restart. The sound service did restart. One thing is left: the AirPlay part of macOS is still stopped and the helper could not be started again. Restart the Mac.")
        XCTAssertTrue(RestartSequence.saysAirPlayStuck(stuck), "still stopped: no further Repair is offered")
        XCTAssertTrue(RestartSequence.saysAirPlayStuck(UnfinishedRepair.line(helperBack: true, airPlayStopped: true, serviceRestarted: false)))
        XCTAssertEqual(UnfinishedRepair.line(helperBack: false, airPlayStopped: false, serviceRestarted: false),
                       "The repair helper could not be reached, so nothing was restarted.")
        for a in [true, false] { for b in [true, false] { for c in [true, false] {
            let l = UnfinishedRepair.line(helperBack: a, airPlayStopped: b, serviceRestarted: c)
            XCTAssertFalse(l.lowercased().contains("coreaudiod")); XCTAssertFalse(l.contains("SIG"))
            XCTAssertEqual(UnfinishedRepair.isUnfinished(l), a || b || c)
        } } }
    }

    /// The app (not root) can see whether a process is stopped: read from the process table, nothing is asked.
    func testTheProcessTableIsReadableForAnyUser() {
        let me = SoundDoctor.processes(named: ProcFacts.of(getpid())?.name ?? "")
        XCTAssertTrue(me.contains { $0.pid == getpid() && !$0.stopped })
        let f = ProcFacts.of(getpid())
        XCTAssertNotNil(f)
        XCTAssertEqual(f?.stopped, false)
        XCTAssertGreaterThan(f?.start ?? 0, 1_700_000_000)
        XCTAssertEqual(me.first { $0.pid == getpid() }?.start.timeIntervalSince1970 ?? 0, f?.start ?? 1, accuracy: 0.001, "both ways of asking agree on the start time")
        XCTAssertNil(ProcFacts.of(-1))
        // launchd is root's: its facts are readable too (the app looks at the AirPlay helper, which is not its own)
        XCTAssertNotNil(SoundDoctor.processes(named: "launchd").first { $0.pid == 1 })
    }
}

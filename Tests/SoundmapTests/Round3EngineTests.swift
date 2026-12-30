import Foundation
@testable import SoundmapCore
import XCTest

/// Fix round 3 (25 Dec, review/incident-2026-12-23/FIX-PLAN-3.md): the engine's rules E1, E2, E3, E5, E6 on the real
/// `TapEngine` with scripted routes (no audio). E4 and the set-aside tests are in `Fix24EngineTests`; the tester's own
/// checks are in `TesterChecks`.
final class Round3EngineTests: XCTestCase {
    private func ops(_ c: EngineCounters) -> Int { c.tapCreate + c.tapDestroy + c.aggregateCreate + c.aggregateDestroy + c.retap + c.descriptionSet }

    // MARK: E1: off means off (I4)

    /// After `stopAll` nothing is built by anything: not by the engine's own tick, a retry that was due, the look at
    /// who only records, a device change, or a wish made by hand that was still waiting. Until `apply` is called.
    func testStopAllHoldsThroughEverythingUntilApply() {
        let rig = EngineRig()
        rig.recordsOnly = [9]
        var plans = (1...3).map { rig.plan("app\($0)", [UInt32($0)], gain: 0) } + [rig.plan("recorder", [9], gain: 0)]
        rig.engine.apply(plans)
        rig.run(2)
        for r in rig.live { r.feed = .tone }
        XCTAssertEqual(rig.live.count, 3)
        XCTAssertEqual(rig.listeners.count, 1, "the app that only records is listened to")
        // a paused app (parked tap), a wish by hand that waits, a route in back-off
        plans.removeFirst()
        rig.engine.apply(plans)
        rig.run(1)
        XCTAssertEqual(rig.engine.parkedRouteIDs, ["app1"])
        let built = rig.journal.built.count, made = rig.listeners.count
        let before = rig.counters
        rig.engine.stopAll()
        XCTAssertTrue(rig.engine.halted)
        XCTAssertEqual(rig.live.count, 0, "everything of ours is gone, the parked tap too")
        XCTAssertTrue(rig.listeners.allSatisfy(\.destroyed))
        XCTAssertEqual(rig.engine.state, .off)
        // a minute of ticks, with device changes and the service going away and coming back
        rig.run(60) { i in
            if i % 100 == 50 { rig.engine.devicesChanged() }
            if i == 300 { rig.healthy = false }
            if i == 400 { rig.healthy = true }
        }
        let after = rig.counters
        XCTAssertEqual(rig.journal.built.count, built, "nothing was built")
        XCTAssertEqual(rig.listeners.count, made, "and no listener for the app that only records")
        XCTAssertEqual(after.tapCreate, before.tapCreate); XCTAssertEqual(after.aggregateCreate, before.aggregateCreate)
        XCTAssertEqual(rig.engine.state, .off)
        // the test hook cannot wake or build either
        rig.engine.debugBreak("app2", how: "rebuild")
        XCTAssertEqual(rig.journal.built.count, built)
        // the controller hands plans over again: the engine is on
        rig.engine.apply(plans)
        rig.run(1)
        XCTAssertFalse(rig.engine.halted)
        XCTAssertEqual(rig.live.filter(\.hasIO).count, 2)
        XCTAssertEqual(rig.listeners.count, made + 1)
    }

    /// "Try again" on the panel is by hand and starts the engine again; nothing else does.
    func testRetryStartsAStoppedEngineButATickDoesNot() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], gain: 0)]); rig.run(1)
        rig.engine.stopAll()
        rig.run(5)
        XCTAssertEqual(rig.journal.built.count, 1)
        rig.engine.retry()   // (no plans are kept across a stop: the controller's apply follows)
        rig.engine.apply([rig.plan("app", [1], gain: 0)])
        XCTAssertEqual(rig.journal.built.count, 2)
    }

    // MARK: E6: after the sound service was restarted, our object numbers are forgotten, not destroyed

    func testAfterAServiceRestartNothingOfOursIsDestroyedByItsOldNumber() {
        let rig = EngineRig()
        rig.recordsOnly = [9]
        rig.engine.apply((1...3).map { rig.plan("app\($0)", [UInt32($0)], gain: 0) } + [rig.plan("recorder", [9], gain: 0)])
        rig.run(2)
        for r in rig.live { r.feed = .tone }
        rig.engine.debugBreak("app1", how: "retap")   // (an old tap waits to be destroyed)
        rig.engine.apply([rig.plan("app2", [2], gain: 0), rig.plan("app3", [3], gain: 0), rig.plan("recorder", [9], gain: 0)])
        rig.run(0.1)
        let before = rig.counters
        let events = rig.journal.events.count
        rig.engine.serviceRestarted()
        rig.run(10)
        let after = rig.counters
        XCTAssertEqual(after.tapDestroy, before.tapDestroy, "no tap was destroyed by its old number")
        XCTAssertEqual(after.aggregateDestroy, before.aggregateDestroy, "and no aggregate")
        XCTAssertEqual(after.descriptionSet, before.descriptionSet)
        XCTAssertEqual(after.waitingToGo, 0)
        let later = rig.journal.events.suffix(from: events)
        XCTAssertFalse(later.contains { $0.hasPrefix("destroy") || $0.hasPrefix("release") || $0.hasPrefix("oldTapGone") }, "\(Array(later))")
        XCTAssertEqual(later.filter { $0.hasPrefix("forget") }.count, 3, "two routes and the parked tap: forgotten")
        XCTAssertTrue(rig.listeners.allSatisfy { $0.forgotten && !$0.destroyed })
        XCTAssertTrue(rig.engine.halted, "and nothing is built until the controller says so")
        XCTAssertEqual(rig.journal.built.count, 3)
        rig.engine.apply((2...3).map { rig.plan("app\($0)", [UInt32($0)], gain: 0) })
        XCTAssertEqual(rig.journal.built.count, 5, "built again when the controller hands the plans over")
    }

    // MARK: E6: old routes do not wait for ever

    /// An old tap whose replacement has not run for ten seconds goes anyway (the app is paused, so the guard of I1 has
    /// nothing to say), and never more than two wait per app.
    func testAnOldTapGoesAfterTenSecondsAndNeverMoreThanTwoWait() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], gain: 0), rig.plan("B", [2], gain: 0)])
        let r = rig.journal.built.first { $0.plan.bundleID == "app" }!
        for x in rig.live { x.feed = .tone }
        rig.run(2)
        // (the engine holds still, so nothing mends the route meanwhile; the app is paused and its IO does not advance)
        while !rig.counters.calm { rig.engine.debugBreak("B", how: "retap"); rig.tick() }
        rig.run(1)
        r.running = false; r.ioRuns = false
        let gone0 = r.oldTapsDestroyed
        rig.engine.debugBreak("app", how: "retap")
        rig.run(0.1)
        rig.engine.debugBreak("app", how: "retap")
        rig.run(0.1)
        rig.engine.debugBreak("app", how: "retap")
        func waiting() -> Int { rig.journal.events.filter { $0 == "retap app#\(r.serial)" }.count - (r.oldTapsDestroyed - gone0) }
        XCTAssertEqual(r.retaps, 3)
        XCTAssertEqual(waiting(), 2, "the oldest went when the third came")
        rig.run(9.5)
        XCTAssertEqual(waiting(), 2)
        rig.run(1)
        XCTAssertEqual(waiting(), 0, "ten seconds: destroyed anyway")
        XCTAssertFalse(r.destroyed)
    }

    // MARK: E2: never mute without delivering (I1), in every state

    /// The same promise in each state in which no route may be built: holding still, the long calm, a build that
    /// keeps failing (back-off), a wish made by hand that waits for its allowance. Each time: an app that plays and
    /// has only a muting tap of ours (parked, or a route whose output is gone) is let go within about a second.
    func testAParkedAppThatPlaysAgainIsNeverLeftMutedInAnyState() {
        enum State: String, CaseIterable { case calm, longCalm, backOff, handWaits }
        for state in State.allCases {
            let rig = EngineRig()
            let a = rig.plan("A", [1], gain: 0), b = rig.plan("B", [2], gain: 0)
            rig.engine.apply([a, b])
            rig.run(2)
            for r in rig.live { r.feed = .tone }
            rig.run(3)
            rig.engine.apply([b])   // A pauses: parked, its muted tap stays
            rig.run(1)
            let parked = rig.journal.built.last { $0.plan.bundleID == "A" }!
            XCTAssertFalse(parked.destroyed, "\(state)")
            switch state {
            case .calm:
                while !rig.counters.calm { rig.engine.debugBreak("B", how: "retap"); rig.tick() }
            case .longCalm:
                // 600 operations in the hour without the short limit: 85 a minute
                var n = 0
                while !rig.counters.longCalm && n < 400 { rig.engine.debugBreak("B", how: "retap"); rig.run(2.2); n += 1 }
                XCTAssertTrue(rig.counters.longCalm, "\(rig.counters)")
            case .backOff:
                rig.journal.failBuilds = true
            case .handWaits:
                break
            }
            let built = rig.journal.built.count
            // A plays again
            var mutedFor = 0.0
            for i in 0..<(20 * 20) {
                rig.tick()
                if state == .handWaits && i == 0 {
                    // seven wishes by hand at once for other apps use the allowance up; A's own wish must wait
                    let others = (10..<17).map { rig.plan("x\($0)", [UInt32($0)], out: ["a"], gain: 0) }
                    rig.engine.apply([b] + others); rig.tick()
                    rig.engine.apply([a.movedTo("elsewhere"), b] + others.map { $0.movedTo("b") }, byUser: true)
                } else if state != .handWaits {
                    rig.engine.apply([a, b])
                }
                let aLive = rig.live.contains { $0.plan.bundleID == "A" && $0.hasIO }
                if aLive { break }
                if !parked.destroyed { mutedFor += 0.05 }
            }
            XCTAssertLessThanOrEqual(mutedFor, 1.15, "\(state): A was muted with no route for \(mutedFor) s")
            if state == .calm || state == .longCalm { XCTAssertEqual(rig.journal.built.count, built, "\(state): and nothing was built to get there") }
        }
    }

    /// A route whose speaker goes away while the engine holds still, and whose plan names another speaker at once:
    /// no route may be built, so after a second the app is let go rather than kept silent; routed again after the calm.
    func testSpeakerGoneWhileCalmIsNotSilence() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], out: ["tv"], gain: 0), rig.plan("B", [2], gain: 0)])
        rig.run(2)
        for r in rig.live { r.feed = .tone }
        rig.run(2)
        while !rig.counters.calm { rig.engine.debugBreak("B", how: "retap"); rig.tick() }
        let r = rig.journal.built.first { $0.plan.bundleID == "app" }!
        rig.deadDevices = ["tv"]
        rig.engine.devicesChanged()
        rig.engine.apply([rig.plan("app", [1], out: ["mac"], gain: 0), rig.plan("B", [2], gain: 0)])
        rig.run(1.3)
        XCTAssertTrue(r.destroyed, "let go within about a second")
        XCTAssertTrue(r.unmuteOnDestroy)
        XCTAssertFalse(rig.live.contains { $0.plan.bundleID == "app" })
        rig.run(70)
        XCTAssertTrue(rig.live.contains { $0.plan.bundleID == "app" && $0.hasIO && $0.plan.outputUIDs == ["mac"] }, "routed again when the engine carries on")
    }

    /// Found in the VM (one app that follows the main output, 20 quick plug cycles): the calm began in the middle of
    /// the storm, the app's own output went on moving, and its route (which may not be rebuilt while calm) stayed
    /// silent for the rest of the minute. An app whose output moves while the engine holds still is let go at once.
    func testAnAppWhoseOutputMovesWhileCalmIsLetGoNotLeftSilent() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], gain: 0), rig.plan("B", [2], gain: 0)])
        rig.run(2)
        for r in rig.live { r.feed = .tone }
        rig.run(2)
        // outside the calm a move that is seen once and is over again changes nothing
        let r = rig.journal.built.first { $0.plan.bundleID == "app" }!
        r.sourceMoved = true
        rig.run(1)
        XCTAssertFalse(r.destroyed)
        while !rig.counters.calm { rig.engine.debugBreak("B", how: "retap"); rig.tick() }
        rig.run(1)
        XCTAssertFalse(r.destroyed, "nothing moved since the calm began")
        r.sourceMoved = true
        r.feed = .nothing
        rig.run(0.6)
        XCTAssertTrue(r.destroyed, "let go at the next look")
        XCTAssertTrue(r.unmuteOnDestroy)
        XCTAssertEqual(rig.counters.letGo, 1)
        rig.run(70)
        XCTAssertTrue(rig.live.contains { $0.plan.bundleID == "app" && $0.hasIO }, "routed again when the engine carries on")
    }

    /// A new route whose IO never starts: its app is not kept muted behind it. Within the rules it is built again
    /// (that is the route's own cost); when it keeps happening the app is set aside.
    func testARouteWhoseIONeverRunsDoesNotKeepItsAppMuted() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], gain: 0)])
        rig.journal.built[0].ioRuns = false
        var silentWithTap = 0.0, longest = 0.0
        rig.run(60) { _ in
            for r in rig.journal.built { r.ioRuns = false }
            if rig.live.isEmpty { silentWithTap = 0 } else { silentWithTap += 0.05; longest = max(longest, silentWithTap) }
        }
        XCTAssertEqual(rig.counters.asideNow, 1, "set aside in the end: \(rig.notices)")
        XCTAssertTrue(rig.live.isEmpty, "no tap of ours on it")
        XCTAssertLessThanOrEqual(rig.journal.built.count, 7)
        XCTAssertEqual(rig.counters.calmCount, 0)
    }

    // MARK: E7, the mild form: an app that makes its sounds through short-lived helper programs

    /// A Terminal child plays a one-second beep every 20 s. Each beep is a new audio process, and between two beeps
    /// the app has none. The route is kept (for a minute) and each new helper is added to its tap in place on the next
    /// tick: ONE tap and one aggregate for ten minutes of beeps, never let go, never set aside.
    func testABeepEveryTwentySecondsFromAShortLivedHelperKeepsOneRoute() {
        let rig = EngineRig()
        var child: UInt32 = 1000
        var routesSeen = Set<Int>()
        var worstAdd = 0.0, waiting: Date?
        rig.run(600) { i in
            let phase = i % 400
            if phase == 0 { child += 1; waiting = rig.now }
            let plays = phase < 20   // one second
            if plays {
                rig.engine.apply([rig.plan("com.apple.Terminal", [child], gain: 0)])
            } else {
                for r in rig.journal.built where !r.destroyed { r.alive = false }   // the helper has exited
                rig.engine.apply([])
            }
            for r in rig.live { r.feed = plays ? .tone : .nothing; routesSeen.insert(r.serial) }
            if let w = waiting, let r = rig.live.first, r.plan.processObjectIDs == [child], rig.journal.listSends.last.map({ $0.at >= w }) ?? (rig.journal.built.count == 1) {
                worstAdd = max(worstAdd, rig.now.timeIntervalSince(w)); waiting = nil
            }
        }
        let c = rig.counters
        XCTAssertEqual(rig.journal.built.count, 1, "one route for all thirty beeps")
        XCTAssertEqual(c.tapCreate, 1); XCTAssertEqual(c.aggregateCreate, 1)
        XCTAssertEqual(c.letGo, 0); XCTAssertEqual(c.setAside, 0); XCTAssertEqual(c.calmCount, 0)
        XCTAssertGreaterThanOrEqual(rig.journal.listSends.count, 29, "each new helper was added to the tap in place")
        XCTAssertLessThanOrEqual(worstAdd, 0.11, "on the next tick")
        // no more beeps: a minute later the route is gone
        for r in rig.journal.built { r.alive = false }
        rig.engine.apply([])
        rig.run(62)
        XCTAssertTrue(rig.live.isEmpty)
        XCTAssertEqual(rig.engine.state, .off)
    }

    /// Found in the VM replay: the listener for apps that only record could not be made because a helper process had
    /// gone in that moment, and the engine then ROUTED those apps instead (the monitor program got a muted route for
    /// the rest of the run). Now nothing is made, nothing is routed, and it is tried again half a second later.
    func testAListenerThatCannotBeMadeBecauseAProcessWentAwayRoutesNobody() {
        let rig = EngineRig()
        rig.recordsOnly = [1, 2]
        rig.listenerProcessesGone = true
        let plans = [rig.plan("recorder", [1]), rig.plan("terminal", [2])]
        rig.run(3) { _ in rig.engine.apply(plans) }
        XCTAssertTrue(rig.journal.built.isEmpty, "apps that only record are not routed instead")
        XCTAssertTrue(rig.listeners.isEmpty)
        XCTAssertLessThanOrEqual(rig.listenerTries, 7, "tried again every half second, not on every look: \(rig.listenerTries)")
        XCTAssertGreaterThanOrEqual(rig.listenerTries, 4)
        XCTAssertEqual(rig.counters.tapCreate, 0); XCTAssertEqual(rig.counters.aggregateCreate, 0)
        // the processes are there again: listened to
        rig.listenerProcessesGone = false
        rig.run(1) { _ in rig.engine.apply(plans) }
        XCTAssertEqual(rig.listeners.count, 1)
        XCTAssertTrue(rig.journal.built.isEmpty)
    }

    // MARK: E6: never destroy by number in another sound-service process

    /// Found in the VM: for half a second after the sound service was killed, the watchdog "released" aggregates by
    /// their old numbers into the NEW process. Every object now looks, right before it destroys by number, whether the
    /// sound service is still the process its numbers were made in.
    func testNumbersMadeInAnotherSoundServiceProcessAreForgottenNotDestroyed() {
        let made = ServiceIdentity(pid: 500, started: 1_000_000)
        XCTAssertEqual(NumbersVerdict.of(madeIn: made, stillThere: { _ in true }), .destroy)
        XCTAssertEqual(NumbersVerdict.of(madeIn: made, stillThere: { _ in false }), .forget, "the service is another process, or gone")
        XCTAssertEqual(NumbersVerdict.of(madeIn: nil, stillThere: { _ in false }), .destroy, "could not be told when it was made: as before")
    }

    /// The look itself, against this Mac's process table (read only: nothing is asked of the sound service).
    func testTheSoundServiceProcessIsToldApartByNumberAndStartTime() throws {
        let now = try XCTUnwrap(ServiceIdentity.current(), "this Mac has a sound-service process")
        XCTAssertGreaterThan(now.pid, 1)
        XCTAssertTrue(now.isStillTheService())
        XCTAssertEqual(ServiceIdentity.current(), now, "the same answer twice")
        // the same process number with another start time is another process (numbers are given out again)
        XCTAssertFalse(ServiceIdentity(pid: now.pid, started: now.started - 1).isStillTheService())
        // a process that is not the sound service, and a number nobody has
        XCTAssertFalse(ServiceIdentity(pid: getpid(), started: now.started).isStillTheService())
        XCTAssertFalse(ServiceIdentity(pid: 99_999_999, started: now.started).isStillTheService())
        XCTAssertEqual(NumbersVerdict.of(madeIn: now), .destroy)
    }

    /// The mild form as the VM showed it: Terminal itself stays an audio process (its bell), only its child comes
    /// and goes. Between two beeps the app "stopped playing" but is still there. Parking its route at once cost a new
    /// tap and aggregate for every beep (30 in 10 minutes, measured). Now the whole route is kept for a minute:
    /// one tap, one aggregate; an app that has not played for a minute is parked as before (its muted tap stays).
    func testAnAppThatStopsPlayingButIsStillThereKeepsItsRouteForAMinute() {
        let rig = EngineRig()
        var child: UInt32 = 1000
        rig.run(600) { i in
            let phase = i % 400
            if phase == 0 { child += 1 }
            let plays = phase < 20
            for r in rig.live { r.running = plays; r.feed = plays ? .tone : .nothing }
            // the plan is there while the app counts as playing (the controller's grace: 8 s after the sound)
            if phase < 180 { rig.engine.apply([rig.plan("com.apple.Terminal", plays ? [1, child] : [1], gain: 0)]) } else { rig.engine.apply([]) }
        }
        let c = rig.counters
        XCTAssertEqual(rig.journal.built.count, 1, "one route for all thirty beeps")
        XCTAssertEqual(c.tapCreate, 1); XCTAssertEqual(c.aggregateCreate, 1); XCTAssertEqual(c.aggregateDestroy, 0)
        XCTAssertEqual(c.letGo, 0); XCTAssertEqual(c.setAside, 0); XCTAssertEqual(c.calmCount, 0)
        let r = rig.journal.built[0]
        XCTAssertTrue(r.hasIO, "the whole route, not only its tap")
        // no more beeps: after a minute the route is parked (output released, the muted tap stays)
        r.running = false
        rig.engine.apply([])
        rig.run(62)
        XCTAssertFalse(r.hasIO); XCTAssertFalse(r.destroyed, "parked: its muted tap stays")
        XCTAssertTrue(rig.live.isEmpty || rig.live.allSatisfy { !$0.hasIO })
        // an app that still plays when its plan goes away is parked at once, as before
        let rig2 = EngineRig()
        rig2.engine.apply([rig2.plan("app", [1])]); rig2.run(1)
        rig2.journal.built[0].running = true
        rig2.engine.apply([]); rig2.tick()
        XCTAssertFalse(rig2.journal.built[0].hasIO, "parked at once")
    }

    // MARK: round 3b, E11: helpers that do not play are none of the tap's business

    /// Two-hour workload: an app that plays while five helper programs a
    /// second come and go WITHOUT playing. Ten minutes: not one list update, nothing counted against the route, the
    /// route kept, nothing built, never set aside.
    func testHelpersThatComeAndGoWithoutPlayingCostNothing() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("music", [1], playing: [1], gain: 0)])
        for r in rig.live { r.feed = .tone }
        rig.run(2)
        var helpers: [UInt32] = [], next: UInt32 = 100
        let before = rig.counters
        rig.run(600) { i in
            if i % 4 == 0 { helpers.append(next); next += 1; if helpers.count > 2 { helpers.removeFirst() } }   // each lives 0.4 s
            if i % 2 == 0 { rig.engine.apply([rig.plan("music", [1] + helpers, playing: [1], gain: 0)]) }
        }
        let c = rig.counters
        XCTAssertTrue(rig.journal.listSends.isEmpty, "\(rig.journal.listSends.count) list updates for 3000 helpers")
        XCTAssertEqual(c.descriptionSet, before.descriptionSet)
        XCTAssertEqual(rig.journal.built.count, 1); XCTAssertEqual(c.tapCreate, before.tapCreate)
        XCTAssertEqual(c.setAside, 0); XCTAssertEqual(c.letGo, 0); XCTAssertEqual(c.calmCount, 0); XCTAssertEqual(c.retap, 0)
        XCTAssertTrue(rig.live.first?.hasIO ?? false)
    }

    /// The same app when its helpers DO play (short sounds from short-lived processes) while its own player plays on:
    /// each playing helper goes into the tap (paced as before), and the app is NOT set aside: its sound is being held.
    /// Set aside is for an app whose every sound is a new process, with nothing in the tap playing (the Terminal of
    /// 23 Dec: `testAnAppWhoseHelpersComeAndGoIsSetAsideNotChased`).
    func testPlayingHelpersNextToASteadyPlayerDoNotSetTheAppAside() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("music", [1], playing: [1], gain: 0)])
        for r in rig.live { r.feed = .tone }
        rig.run(2)
        var helper: UInt32 = 100
        rig.run(180) { i in
            if i % 6 == 0 { helper += 1 }   // a new playing helper every 0.3 s
            if i % 2 == 0 { rig.engine.apply([rig.plan("music", [1, helper], playing: [1, helper], gain: 0)]) }
        }
        XCTAssertEqual(rig.counters.setAside, 0, "its own player is in the tap and plays: held, not chased")
        XCTAssertEqual(rig.journal.built.count, 1)
        XCTAssertGreaterThan(rig.journal.listSends.count, 10, "playing helpers are brought in")
        XCTAssertLessThanOrEqual(rig.journal.listSends.count, 3 * 21, "at the pacer's pace: \(rig.journal.listSends.count) in 3 minutes")
        XCTAssertEqual(rig.counters.calmCount, 0)
    }

    /// At build time the tap gets the processes of that moment, without those younger than a second that do not play.
    func testARouteIsBuiltWithoutHelpersThatHaveJustAppearedAndDoNotPlay() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1, 2], out: ["a"], playing: [1])])
        XCTAssertEqual(rig.journal.built.count, 1)
        XCTAssertEqual(Set(rig.journal.built[0].plan.processObjectIDs), [1], "2 is younger than a second and does not play")
        rig.run(3)
        rig.engine.apply([rig.plan("app", [1, 2, 3], out: ["b"], playing: [1])], byUser: true)
        XCTAssertEqual(Set(rig.journal.built[1].plan.processObjectIDs), [1, 2], "2 has been there for 3 s; 3 has just come")
    }

    // MARK: round 3c: a new process of an app whose route is being kept between two sounds

    /// The mild form under E11: a helper that goes into the tap only once it plays could be heard for a quarter of a
    /// second. An app that HAS a route and is NOT playing takes a new process into its tap at once, before it plays:
    /// one list update in place, nothing built, and not again inside 15 s.
    func testANewProcessOfAKeptRouteGoesInAtOnceAndNotAgainInsideFifteenSeconds() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("terminal", [1], playing: [1], gain: 0)])
        for r in rig.live { r.feed = .tone }
        rig.run(20)
        // the app stops playing; its route is kept (round 3)
        for r in rig.live { r.running = false; r.feed = .nothing }
        rig.engine.apply([])
        rig.run(1)
        let before = rig.counters
        XCTAssertTrue(rig.journal.listSends.isEmpty)
        // the controller's next look: a new helper, not playing yet
        rig.engine.idleProcesses(["terminal": [1, 2]])
        rig.tick()
        XCTAssertEqual(rig.journal.listSends.count, 1, "in the tap on the next tick, before it plays")
        XCTAssertEqual(rig.journal.listSends[0].count, 2)
        XCTAssertEqual(rig.journal.built.count, 1, "nothing rebuilt")
        // counted like every other update
        XCTAssertEqual(rig.counters.descriptionSet, before.descriptionSet + 1)
        XCTAssertEqual(rig.counters.inWindow, before.inWindow + 1)
        // more new helpers within the next 15 s: nothing
        for i in 0..<28 { rig.engine.idleProcesses(["terminal": [1, 2, UInt32(10 + i)]]); rig.run(0.5) }
        XCTAssertEqual(rig.journal.listSends.count, 1, "not again inside 15 s")
        rig.run(1.5)
        rig.engine.idleProcesses(["terminal": [1, 50]]); rig.run(0.2)
        XCTAssertEqual(rig.journal.listSends.count, 2, "15 s later the next one")
        // the helper plays: it is in the tap already, nothing more to send
        for r in rig.live { r.running = true }
        rig.engine.apply([rig.plan("terminal", [1, 50], playing: [50], gain: 0)])
        rig.run(1)
        XCTAssertEqual(rig.journal.listSends.count, 2)
        XCTAssertEqual(rig.counters.setAside, 0); XCTAssertEqual(rig.counters.calmCount, 0)
    }

    /// The same inside the controller's grace (the plan is still there, nobody plays): once, then not for 15 s.
    func testANewProcessOfARoutedAppThatIsNotPlayingGoesInAtOnce() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("terminal", [1], playing: [1], gain: 0)])
        for r in rig.live { r.feed = .tone }
        rig.run(20)
        rig.engine.apply([rig.plan("terminal", [1, 2], playing: [], gain: 0)])
        rig.tick()
        XCTAssertEqual(rig.journal.listSends.count, 1)
        rig.engine.apply([rig.plan("terminal", [1, 2, 3], playing: [], gain: 0)])
        rig.run(10)
        XCTAssertEqual(rig.journal.listSends.count, 1, "not again inside 15 s")
    }

    /// An app that is playing is untouched by the rule: its helpers that do not play still cost nothing.
    func testTheRuleDoesNothingWhileTheAppPlays() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("music", [1], playing: [1], gain: 0)])
        for r in rig.live { r.feed = .tone }
        rig.run(20)
        var helper: UInt32 = 100
        rig.run(60) { i in
            if i % 4 == 0 { helper += 1 }
            if i % 2 == 0 {
                rig.engine.apply([rig.plan("music", [1, helper], playing: [1], gain: 0)])
                rig.engine.idleProcesses(["music": [1, helper]])   // (the controller never says this of a playing app)
            }
        }
        XCTAssertTrue(rig.journal.listSends.isEmpty, "\(rig.journal.listSends.count) updates")
    }

    /// Nothing while the engine holds still, is off, or the app is set aside or parked.
    func testTheRuleDoesNothingWhileCalmOffSetAsideOrParked() {
        // calm
        var rig = EngineRig()
        rig.engine.apply([rig.plan("terminal", [1], playing: [1], gain: 0), rig.plan("B", [9], playing: [9], gain: 0)])
        for r in rig.live { r.feed = .tone }
        rig.run(20)
        let t = rig.journal.built.first { $0.plan.bundleID == "terminal" }!
        t.running = false; t.feed = .nothing
        rig.engine.apply([rig.plan("B", [9], playing: [9], gain: 0)])
        rig.run(1)
        while !rig.counters.calm { rig.engine.debugBreak("B", how: "retap"); rig.tick() }
        let sends = rig.journal.listSends.count
        rig.engine.idleProcesses(["terminal": [1, 2]]); rig.run(2)
        XCTAssertEqual(rig.journal.listSends.count, sends, "nothing while the engine holds still")
        // off
        rig = EngineRig()
        rig.engine.apply([rig.plan("terminal", [1], playing: [1], gain: 0)]); rig.run(20)
        rig.engine.stopAll()
        rig.engine.idleProcesses(["terminal": [1, 2]]); rig.run(2)
        XCTAssertTrue(rig.journal.listSends.isEmpty, "nothing while the engine is off")
        XCTAssertEqual(rig.journal.built.count, 1)
        // parked: an app that still runs and has not played for a minute has no running route
        rig = EngineRig()
        rig.engine.apply([rig.plan("terminal", [1], playing: [1], gain: 0)])
        for r in rig.live { r.feed = .tone }
        rig.run(20)
        for r in rig.live { r.running = false; r.feed = .nothing }
        rig.engine.apply([]); rig.run(62)
        XCTAssertFalse(rig.journal.built[0].hasIO, "parked")
        rig.engine.idleProcesses(["terminal": [1, 2]]); rig.run(2)
        XCTAssertTrue(rig.journal.listSends.isEmpty, "nothing for a parked app")
        // set aside: no route, nothing to add to (and the notice of round 3 says so)
        rig = EngineRig()
        var next: UInt32 = 100
        rig.engine.apply([rig.plan("terminal", [1], gain: 0)]); rig.run(2)
        rig.run(30) { i in
            if i % 4 == 0 { next += 1 }
            if i % 2 == 0 { rig.engine.apply([rig.plan("terminal", [1, next], playing: [next], gain: 0)]) }
        }
        XCTAssertEqual(rig.counters.asideNow, 1)
        let n = rig.journal.listSends.count
        rig.engine.apply([]); rig.engine.idleProcesses(["terminal": [1, 500]]); rig.run(2)
        XCTAssertEqual(rig.journal.listSends.count, n, "nothing for an app that is set aside")
    }

    /// Found in the VM with the rule above (the mild form: 17 wakes in 30 beeps): when an app's processes "run
    /// again" its route is silent at that very tick, because the sound is on its way; that was taken for a deaf tap
    /// at once. The wake now waits until the silence has lasted 0.3 s past that moment.
    func testAnAppThatRunsAgainIsNotWokenWhileItsSoundIsOnItsWay() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("terminal", [1], playing: [1], gain: 0)])
        let r = rig.journal.built[0]
        r.feed = .tone
        rig.run(20)
        for beep in 0..<10 {
            r.feed = .silence; r.sourceStopped = true
            rig.run(19)
            r.sourceStopped = false           // its processes run again; the sound arrives 0.15 s later
            rig.run(0.15)
            r.feed = .tone
            rig.run(1)
            XCTAssertEqual(r.retaps, 0, "beep \(beep + 1)")
        }
        XCTAssertEqual(rig.counters.tapCreate, 1); XCTAssertEqual(rig.counters.letGo, 0)
        // a tap that really is deaf after its app ran again is still woken, a moment later than before
        r.feed = .silence; r.sourceStopped = true
        rig.run(19)
        r.sourceStopped = false
        rig.run(0.25)
        XCTAssertEqual(r.retaps, 0, "not yet")
        rig.run(0.4)
        XCTAssertEqual(r.retaps, 1, "woken once the silence has lasted 0.3 s past the moment it ran again")
    }

    // MARK: E5: changes by hand are counted (I3)

    /// Six route builds by hand at once, then one every five seconds; the latest wish per app wins; all of them are
    /// counted in the engine's windows; nothing else gets through with them.
    func testChangesByHandHaveTheirOwnAllowanceAndAreCounted() {
        let rig = EngineRig()
        let n = 10
        func plans(_ out: String) -> [RoutePlan] { (0..<n).map { rig.plan("app\($0)", [UInt32($0 + 1)], out: [out], gain: 0) } }
        rig.engine.apply(plans("a"))
        rig.run(5)
        XCTAssertEqual(rig.live.filter(\.hasIO).count, n)
        let c0 = rig.counters
        let built0 = rig.journal.built.count
        // the person (or a paired phone) moves all ten at once, and then changes its mind twice
        rig.engine.apply(plans("b"), byUser: true)
        XCTAssertEqual(rig.journal.built.count, built0 + HandAllowance.burst, "six at once")
        XCTAssertEqual(rig.counters.byHandWaiting, n - HandAllowance.burst)
        rig.engine.apply(plans("c"), byUser: true)
        rig.engine.apply(plans("d"), byUser: true)
        XCTAssertEqual(rig.journal.built.count, built0 + HandAllowance.burst, "the allowance is used up: the rest waits")
        var builtAt: [Double] = []
        let t0 = rig.now
        var seen = rig.journal.built.count
        rig.run(60) { _ in
            if rig.journal.built.count != seen { seen = rig.journal.built.count; builtAt.append(rig.now.timeIntervalSince(t0)) }
        }
        XCTAssertEqual(rig.journal.built.count, built0 + HandAllowance.burst + n, "every app ends on the last wish, each built once more")
        XCTAssertTrue(rig.live.filter(\.hasIO).allSatisfy { $0.plan.outputUIDs == ["d"] }, "the latest wish won")
        XCTAssertEqual(rig.live.filter(\.hasIO).count, n)
        for (x, y) in zip(builtAt, builtAt.dropFirst()) { XCTAssertGreaterThanOrEqual(y - x, HandAllowance.refill - 0.051, "one every five seconds: \(builtAt)") }
        let c1 = rig.counters
        XCTAssertEqual(c1.tapCreate - c0.tapCreate, HandAllowance.burst + n, "and every one of them is counted")
        XCTAssertEqual(rig.counters.byHandWaiting, 0)
    }

    /// In the long calm a wish by hand is still served, one every ten seconds.
    func testInTheLongCalmOneBuildByHandEveryTenSeconds() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], out: ["a"], gain: 0), rig.plan("B", [2], gain: 0)])
        rig.run(2)
        var n = 0
        while !rig.counters.longCalm && n < 400 { rig.engine.debugBreak("B", how: "retap"); rig.run(2.2); n += 1 }
        XCTAssertTrue(rig.counters.longCalm)
        let built0 = rig.journal.built.count
        var flips = 0
        rig.run(60) { i in
            guard i % 20 == 0 else { return }
            flips += 1
            rig.engine.apply([rig.plan("app", [1], out: [flips % 2 == 0 ? "a" : "b"], gain: 0), rig.plan("B", [2], gain: 0)], byUser: true)
        }
        let builds = rig.journal.built.count - built0
        XCTAssertGreaterThanOrEqual(builds, 5); XCTAssertLessThanOrEqual(builds, 7, "60 changes in a minute: one build every ten seconds")
        XCTAssertEqual(rig.live.first { $0.plan.bundleID == "app" && $0.hasIO }?.plan.outputUIDs, [flips % 2 == 0 ? "a" : "b"])
    }

    // MARK: E3: the calm is looked at before every build, and first builds are paced

    func testManyAppsStartingTogetherArePacedAndStopAtTheLimit() {
        let rig = EngineRig()
        let plans = (0..<100).map { rig.plan("pid:\($0)", [UInt32($0 + 10)], gain: 0) }
        rig.engine.apply(plans)
        XCTAssertEqual(rig.journal.built.count, BuildPacer.perSecond, "four in the first instant, not a hundred")
        var most = 0, last = rig.journal.built.count, lastAt = rig.now
        rig.run(60) { _ in
            if rig.now.timeIntervalSince(lastAt) >= 1 { most = max(most, rig.journal.built.count - last); last = rig.journal.built.count; lastAt = rig.now }
            rig.engine.apply(plans)
        }
        XCTAssertLessThanOrEqual(most, BuildPacer.perSecond + 1, "never more than four builds a second")
        XCTAssertLessThanOrEqual(rig.counters.inWindow, EngineOps.limit + 2, "and the engine stops at its limit: \(rig.counters.inWindow)")
        XCTAssertTrue(rig.counters.calm)
        XCTAssertLessThan(rig.journal.built.count, 50)
    }

    /// The test hook is counted like everything else and is refused at twice the minute's limit.
    func testTheTestHookCannotGoOnForEver() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], gain: 0)])
        rig.run(1)
        for _ in 0..<400 { rig.engine.debugBreak("app", how: "retap"); rig.tick() }
        XCTAssertLessThanOrEqual(rig.counters.inWindow, 2 * EngineOps.limit + 4)
        XCTAssertLessThan(rig.journal.built[0].retaps, 100)
    }
}

private extension RoutePlan {
    func movedTo(_ uid: String) -> RoutePlan { var p = self; p.outputUIDs = [uid]; return p }
}

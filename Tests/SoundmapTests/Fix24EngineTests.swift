import Foundation
@testable import SoundmapCore
import XCTest

/// Fix round 24 Dec, section C (and the engine's part of E and F): the real `TapEngine` on scripted routes.
/// What these prove on the host is the engine's rules; that Core Audio accepts an in-place process list is proven
/// in the VM (TESTS.md "Fix round 24 Dec").
final class Fix24EngineTests: XCTestCase {

    // MARK: C1: process churn never rebuilds a route

    /// C1, the heart of the round: helper processes that come and go must never rebuild a route.
    /// Round 3: at a pace within the route's allowance (here one helper every 4 s: 20 changes a minute would be the
    /// limit) the list is sent in place and nothing is built. Faster than that the app is set aside: next test.
    func testTenMinutesOfProcessChurnBuildNothing() {
        let rig = EngineRig()
        var helpers: [UInt32] = []
        var next: UInt32 = 100
        rig.engine.apply([rig.plan("app", [1], gain: 0)])
        let first = rig.journal.built[0]
        first.feed = .tone
        rig.run(600) { i in
            guard i % 80 == 0 else { return }
            helpers.append(next); next += 1
            if helpers.count > 3 { helpers.removeFirst() }
            rig.engine.apply([rig.plan("app", [1] + helpers, playing: [1], gain: 0)])
        }
        let c = rig.counters
        XCTAssertEqual(rig.journal.built.count, 1, "no route was built again")
        XCTAssertEqual(c.tapCreate, 1); XCTAssertEqual(c.aggregateCreate, 1)
        XCTAssertEqual(c.tapDestroy, 0); XCTAssertEqual(c.aggregateDestroy, 0); XCTAssertEqual(c.retap, 0)
        XCTAssertFalse(first.destroyed)
        XCTAssertEqual(c.calmCount, 0); XCTAssertEqual(c.setAside, 0)
        XCTAssertGreaterThan(rig.journal.listSends.count, 10, "the list does follow")
        XCTAssertLessThanOrEqual(rig.journal.listSends.count, 150)
    }

    /// Round 3 (E3, I2): the Terminal of 23 Dec. Helper programs that PLAY and come and go faster than a tap can
    /// follow (here 5 a second, each sound a new process; round 3b: helpers that do not play no longer count) are
    /// not chased: the app is SET ASIDE (its tap and aggregate go, it plays on its own, one plain
    /// line), nothing is built, sent or woken for it, other apps keep their routes, and the engine never goes calm.
    /// When its time is over and the helpers still come and go, the time is made longer and nothing is built; when
    /// they have stopped, the app is carried again.
    func testAnAppWhoseHelpersComeAndGoIsSetAsideNotChased() {
        let rig = EngineRig()
        var helpers: [UInt32] = []
        var next: UInt32 = 100
        let music = rig.plan("music", [50], gain: 0)
        rig.engine.apply([rig.plan("terminal", [1], gain: 0), music])
        rig.run(2)
        for r in rig.live { r.feed = .tone }
        let t0 = rig.now
        var asideAt: Date?
        var churn = true
        func step(_ i: Int) {
            if churn, i % 4 == 0 { helpers.append(next); next += 1; if helpers.count > 3 { helpers.removeFirst() } }
            if i % 2 == 0 { rig.engine.apply([rig.plan("terminal", [1] + helpers, playing: Array(helpers.suffix(1)), gain: 0), music]) }
            if asideAt == nil, rig.counters.asideNow == 1 { asideAt = rig.now }
        }
        rig.run(60, each: step)
        let at = try! XCTUnwrap(asideAt)
        XCTAssertLessThan(at.timeIntervalSince(t0), 15, "set aside within seconds (the plan allows two minutes)")
        guard case .setAside("terminal", let until, .helpers)? = rig.notices.first else { return XCTFail("\(rig.notices)") }
        XCTAssertEqual(until.timeIntervalSince(at), 300, accuracy: 2, "5 minutes the first time")
        XCTAssertEqual(rig.engine.setAsideApps()["terminal"]?.reason, .helpers)
        XCTAssertFalse(rig.live.contains { $0.plan.bundleID == "terminal" }, "no tap of ours on it")
        XCTAssertTrue(rig.live.contains { $0.plan.bundleID == "music" && $0.hasIO }, "the other app keeps its route")
        let c0 = rig.counters
        let built0 = rig.journal.built.count, lists0 = rig.journal.listSends.count
        // 12 more minutes of the same: its 5 minutes end, the helpers still come and go: 10 more, and nothing is built
        rig.run(720, each: step)
        let c1 = rig.counters
        XCTAssertEqual(rig.journal.built.count, built0, "nothing built for it while the helpers still come and go")
        XCTAssertEqual(rig.journal.listSends.count, lists0, "nothing sent")
        XCTAssertEqual(c1.tapCreate, c0.tapCreate); XCTAssertEqual(c1.aggregateCreate, c0.aggregateCreate); XCTAssertEqual(c1.retap, c0.retap)
        XCTAssertEqual(c1.calmCount, 0, "one app's churn never puts the engine into its calm")
        XCTAssertEqual(c1.inHour, c0.inHour, "and costs nothing more")
        XCTAssertEqual(rig.notices.filter { if case .setAside = $0 { return true }; return false }.count, 2, "the time was made longer once: \(rig.notices)")
        guard case .setAside("terminal", let until2, .helpers)? = rig.notices.last else { return XCTFail() }
        XCTAssertEqual(until2.timeIntervalSince(until), 600, accuracy: 3, "10 minutes the second time")
        // the helpers stop: when its time is over the app is carried again, with one build
        churn = false
        rig.run(until2.timeIntervalSince(rig.now) + 10, each: step)
        XCTAssertEqual(rig.counters.asideNow, 0)
        XCTAssertEqual(rig.journal.built.count, built0 + 1, "back on its route within its time + 10 s, one build")
        XCTAssertEqual(rig.notices.last, .backFromAside(bundleID: "terminal"))
        XCTAssertEqual(rig.counters.calmCount, 0)
    }

    /// A change made by hand to an app that is set aside tries once, at once; if the trouble is still there the app
    /// is set aside again, for twice as long.
    func testAChangeByHandTriesAnAppThatIsSetAsideOnce() {
        let rig = EngineRig()
        var helpers: [UInt32] = []
        var next: UInt32 = 100
        var out = "a"
        rig.engine.apply([rig.plan("terminal", [1], out: [out])])
        rig.run(2)
        func step(_ i: Int) {
            if i % 4 == 0 { helpers.append(next); next += 1; if helpers.count > 3 { helpers.removeFirst() } }
            if i % 2 == 0 { rig.engine.apply([rig.plan("terminal", [1] + helpers, out: [out], playing: Array(helpers.suffix(1)))]) }
        }
        rig.run(30, each: step)
        XCTAssertEqual(rig.counters.asideNow, 1)
        let built = rig.journal.built.count
        out = "b"
        rig.engine.apply([rig.plan("terminal", [1] + helpers, out: [out], playing: Array(helpers.suffix(1)))], byUser: true)
        XCTAssertEqual(rig.journal.built.count, built + 1, "tried once at once")
        XCTAssertEqual(rig.counters.asideNow, 0)
        rig.run(30, each: step)
        XCTAssertEqual(rig.counters.asideNow, 1, "the helpers still come and go: set aside again")
        XCTAssertEqual(rig.engine.setAsideApps()["terminal"]?.level, 1, "for twice as long")
        XCTAssertEqual(rig.journal.built.count, built + 1)
    }

    func testPlayingProcessGoesInOnTheNextTick() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1])])
        rig.run(2)
        rig.engine.apply([rig.plan("app", [1, 2], playing: [1, 2])])
        XCTAssertTrue(rig.journal.listSends.isEmpty, "not in the apply call itself")
        rig.tick()
        XCTAssertEqual(rig.journal.listSends.count, 1, "on the next tick")
        XCTAssertTrue(rig.journal.listSends[0].urgent)
        XCTAssertEqual(rig.journal.listSends[0].count, 2)
        XCTAssertEqual(rig.journal.built.count, 1)
    }

    /// Round 3b (E11): a helper that does not play goes into the tap only when it has been there for 10 s, and such
    /// additions are gathered: at most one update per route per 15 s.
    func testAHelperThatStaysIsAddedOnceAfterTenSeconds() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], playing: [1])])
        rig.run(0.5)
        rig.engine.apply([rig.plan("app", [1, 2], playing: [1])])
        rig.run(9)
        XCTAssertTrue(rig.journal.listSends.isEmpty, "a helper younger than 10 s is none of the tap's business")
        rig.run(2.5)
        XCTAssertEqual(rig.journal.listSends.count, 1, "added once it has been there for 10 s")
        XCTAssertFalse(rig.journal.listSends[0].urgent)
        XCTAssertEqual(rig.journal.listSends[0].count, 2)
        // three more helpers that stay: gathered into ONE update, not before 15 s after the last one
        let t = rig.now
        rig.engine.apply([rig.plan("app", [1, 2, 3], playing: [1])]); rig.run(0.3)
        rig.engine.apply([rig.plan("app", [1, 2, 3, 4], playing: [1])]); rig.run(0.3)
        rig.engine.apply([rig.plan("app", [1, 2, 3, 4, 5], playing: [1])])
        rig.run(13)
        XCTAssertEqual(rig.journal.listSends.count, 1, "\(rig.now.timeIntervalSince(t)) s on: still gathering")
        rig.run(4)
        XCTAssertEqual(rig.journal.listSends.count, 2)
        XCTAssertEqual(rig.journal.listSends[1].count, 5, "all of them in one update")
        XCTAssertEqual(rig.journal.built.count, 1); XCTAssertEqual(rig.counters.setAside, 0)
    }

    /// Round 3b (E11): processes that left are taken out after a minute, all in one update (was ten seconds).
    func testRemovalsAloneWaitAMinute() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1, 2, 3], playing: [1])])
        rig.run(30)
        XCTAssertEqual(rig.journal.listSends.count, 1, "2 and 3 went in together once they had been there for 10 s")
        rig.engine.apply([rig.plan("app", [1], playing: [1])])   // 2 and 3 quit
        rig.run(58)
        XCTAssertEqual(rig.journal.listSends.count, 1, "processes that only left cost nothing for a minute")
        rig.run(4)
        XCTAssertEqual(rig.journal.listSends.count, 2, "a minute after it was noticed, both in one update")
        XCTAssertEqual(rig.journal.listSends[1].count, 1)
        // a helper that comes and goes without playing: never in the tap, so nothing to take out either
        rig.engine.apply([rig.plan("app", [1, 4], playing: [1])]); rig.run(1.5)
        rig.engine.apply([rig.plan("app", [1], playing: [1])])
        rig.run(90)
        XCTAssertEqual(rig.journal.listSends.count, 2)
    }

    func testRemovalRidesWithTheNextAddition() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1, 2])])
        rig.run(30)
        rig.engine.apply([rig.plan("app", [1])]); rig.run(1)
        XCTAssertTrue(rig.journal.listSends.isEmpty)
        rig.engine.apply([rig.plan("app", [1, 3], playing: [1, 3])]); rig.tick()
        XCTAssertEqual(rig.journal.listSends.count, 1)
        XCTAssertEqual(rig.journal.listSends[0].count, 2, "the list sent is the whole wanted list: 2 is out, 3 is in")
    }

    func testStormOfPlayingProcessesIsHeldToTheGatherPace() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1])])
        rig.run(1)
        var next: UInt32 = 10
        // a new PLAYING process five times a second for a minute
        rig.run(60) { i in
            guard i % 4 == 0 else { return }
            next += 1
            rig.engine.apply([rig.plan("app", [1, next], playing: [1, next])])
        }
        XCTAssertEqual(rig.journal.built.count, 1)
        XCTAssertLessThanOrEqual(rig.journal.listSends.count, EngineOps.limit, "under the budget even then: \(rig.journal.listSends.count)")
        XCTAssertEqual(rig.counters.calmCount, 0)
    }

    /// Only another output rebuilds a route.
    func testOnlyAnOutputChangeRebuilds() {
        let rig = EngineRig()
        var p = rig.plan("app", [1])
        rig.engine.apply([p]); rig.run(1)
        p.gain = 0.3; p.eqGains = [1, 2, 3]; p.processObjectIDs = [1, 2, 3]; p.playingObjectIDs = [2]
        rig.engine.apply([p]); rig.run(3)
        XCTAssertEqual(rig.journal.built.count, 1)
        XCTAssertTrue(RoutePlan(bundleID: "a", processObjectIDs: [1], outputUIDs: ["x"], gain: 1)
            .needsRebuild(from: RoutePlan(bundleID: "a", processObjectIDs: [1], outputUIDs: ["y"], gain: 1)))
        XCTAssertFalse(RoutePlan(bundleID: "a", processObjectIDs: [1, 2], outputUIDs: ["x"], gain: 1)
            .needsRebuild(from: RoutePlan(bundleID: "a", processObjectIDs: [9], outputUIDs: ["x"], gain: 0.2)))
        p.outputUIDs = ["tv"]; p.outputs = [RoutePlan.OutputSpec()]
        rig.engine.apply([p]); rig.run(0.6)   // (an output change not made by hand is gathered for half a second)
        XCTAssertEqual(rig.journal.built.count, 2)
    }

    /// C3's fallback: a tap that refuses its list in place gets a new tap with the list, at most every 5 s and only
    /// for a process that plays.
    func testRefusedListFallsBackToARetapEveryFiveSecondsAndOnlyForPlayingProcesses() {
        let rig = EngineRig()
        rig.journal.failListSends = true
        rig.engine.apply([rig.plan("app", [1])]); rig.run(1)
        let route = rig.journal.built[0]
        // (one refusal can be a process that went away in that very moment: the fallback starts after three in a row)
        var n: UInt32 = 10
        for _ in 0..<3 { n += 1; rig.engine.apply([rig.plan("app", [1, n], playing: [1])]); rig.run(12) }
        XCTAssertEqual(route.retaps, 0, "never for a process that is not playing")
        rig.engine.apply([rig.plan("app", [1, 2, 3], playing: [1, 3])]); rig.run(0.2)
        XCTAssertEqual(route.retaps, 1)
        rig.engine.apply([rig.plan("app", [1, 2, 3, 4], playing: [1, 3, 4])]); rig.run(4)
        XCTAssertEqual(route.retaps, 1, "not again within 5 s")
        rig.run(1.5)
        XCTAssertEqual(route.retaps, 2)
        XCTAssertEqual(rig.journal.built.count, 1)
    }

    /// A wake that the sound service refuses (the new tap cannot be made) is paced and counted like one that worked:
    /// three tries in the run, then the route is let go. (Until round 3 a refused re-arm after a "dropout" was the
    /// case here; zeros in an app's sound are no longer taken for anything: see the metronome test.)
    func testARefusedWakeIsPacedLikeAnyOther() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], gain: 0)])
        let r = rig.journal.built[0]
        r.feed = .tone
        rig.run(2)
        r.refuseRetap = true
        r.feed = .silence
        rig.run(10) { i in if i % 11 == 0 { r.skipBefore = true } }
        XCTAssertGreaterThanOrEqual(r.refusedRetaps, 1)
        XCTAssertLessThanOrEqual(r.refusedRetaps, 3, "not once a second")
        XCTAssertTrue(r.destroyed, "let go: the app is heard on its own output")
    }

    // MARK: C2: the listener

    func testListenerProcessListsChangeInPlace() {
        let rig = EngineRig()
        rig.recordsOnly = [1, 2, 3, 4]
        rig.engine.apply([rig.plan("call", [1])]); rig.run(1)
        XCTAssertEqual(rig.listeners.count, 1)
        XCTAssertTrue(rig.journal.built.isEmpty, "listened to, not routed")
        for objs in [[1, 2], [1, 2, 3], [2, 3], [2, 3, 4]] as [[UInt32]] {
            rig.engine.apply([rig.plan("call", objs)]); rig.run(12)
        }
        XCTAssertEqual(rig.listeners.count, 1, "never made again for a changed process list")
        XCTAssertFalse(rig.listeners[0].destroyed)
        XCTAssertGreaterThanOrEqual(rig.listeners[0].sets, 3)
        // another app starts recording: the set of apps changed, so the listener is made again (once)
        rig.engine.apply([rig.plan("call", [2, 3, 4]), rig.plan("game", [1])]); rig.run(2)
        XCTAssertEqual(rig.listeners.count, 2)
        XCTAssertTrue(rig.listeners[0].destroyed)
    }

    // MARK: C4: old objects go late

    func testHandOverDestroysTheOldRouteOnlyAfterTheNewOneRanHalfASecond() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], out: ["a"])]); rig.run(1)
        let old = rig.journal.built[0]
        rig.engine.apply([rig.plan("app", [1], out: ["b"])], byUser: true)
        XCTAssertEqual(rig.journal.built.count, 2)
        XCTAssertTrue(old.handedOver)
        XCTAssertFalse(old.destroyed, "never in the same call")
        XCTAssertTrue(old.hasIO, "it keeps running silently meanwhile")
        XCTAssertFalse(old.processor.outputOn, "and writes nothing")
        XCTAssertEqual(rig.counters.waitingToGo, 1)
        rig.run(0.45)
        XCTAssertFalse(old.destroyed, "not before 0.5 s")
        rig.run(0.1)
        XCTAssertTrue(old.destroyed, "after the new one ran 0.5 s")
        XCTAssertEqual(rig.counters.waitingToGo, 0)
    }

    func testOldRouteWaitsWhileTheNewOnesIODoesNotAdvance() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], out: ["a"])]); rig.run(1)
        let old = rig.journal.built[0]
        rig.engine.apply([rig.plan("app", [1], out: ["b"])], byUser: true)
        let new = rig.journal.built[1]
        new.ioRuns = false
        rig.run(0.9)
        XCTAssertFalse(old.destroyed, "0.9 s of clock, but the new route's IO did not run")
        new.ioRuns = true
        rig.run(0.3)
        XCTAssertFalse(old.destroyed)
        rig.run(0.3)
        XCTAssertTrue(old.destroyed)
    }

    func testRetapDestroysTheOldTapLate() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1])]); rig.run(1)
        let r = rig.journal.built[0]
        rig.engine.debugBreak("app", how: "retap")
        XCTAssertEqual(r.retaps, 1)
        XCTAssertEqual(r.oldTapsDestroyed, 0, "never in the same call")
        rig.run(0.45)
        XCTAssertEqual(r.oldTapsDestroyed, 0)
        rig.run(0.1)
        XCTAssertEqual(r.oldTapsDestroyed, 1)
    }

    func testStopAllReleasesEverythingAtOnceIncludingWhatWaited() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], out: ["a"]), rig.plan("other", [2])]); rig.run(1)
        rig.engine.apply([rig.plan("app", [1], out: ["b"]), rig.plan("other", [2])], byUser: true)
        rig.engine.debugBreak("other", how: "retap")
        XCTAssertEqual(rig.counters.waitingToGo, 2)
        rig.engine.stopAll()
        XCTAssertTrue(rig.journal.built.allSatisfy(\.destroyed), "every route, also the one waiting to go")
        XCTAssertEqual(rig.journal.built.first { $0.plan.bundleID == "other" }?.oldTapsDestroyed, 1, "and the old tap of the retap")
        XCTAssertEqual(rig.counters.waitingToGo, 0)
        XCTAssertEqual(rig.engine.state, .off)
    }

    func testOldRouteGoesAtOnceWhenItsReplacementIsGone() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], out: ["a"])]); rig.run(1)
        rig.engine.apply([rig.plan("app", [1], out: ["b"])], byUser: true)
        rig.journal.built[1].alive = false
        rig.engine.apply([])   // the app quit
        rig.run(1)
        XCTAssertTrue(rig.journal.built[0].destroyed, "the old route goes as soon as the new one has run its half second")
        // (round 3: the route of an app whose audio processes have gone is kept for a minute, in case it plays again)
        XCTAssertFalse(rig.journal.built[1].destroyed)
        rig.run(61)
        XCTAssertTrue(rig.journal.built.allSatisfy(\.destroyed), "nothing left")
        XCTAssertEqual(rig.engine.state, .off)
    }

    // MARK: C5: back-off

    func testFailedBuildsBackOff() {
        let rig = EngineRig()
        rig.journal.failBuilds = true
        let t0 = rig.now
        rig.engine.apply([rig.plan("app", [1])])
        rig.run(120)
        let at = rig.journal.buildTimes.map { ($0.timeIntervalSince(t0) * 100).rounded() / 100 }
        // waits of 0.25, 0.5, 1, 2, 5 s (on a 50 ms tick) ... and round 3: the sixth failure in ten minutes sets the
        // app aside (before: 10 s, then every 30 s, for good)
        let expected: [Double] = [0, 0.25, 0.75, 1.75, 3.75, 8.75]
        XCTAssertEqual(at.count, expected.count, "\(at)")
        for (a, e) in zip(at, expected) { XCTAssertEqual(a, e, accuracy: 0.051, "\(at)") }
        XCTAssertEqual(rig.engine.setAsideApps()["app"]?.reason, .cannotBuild)
        guard case .setAside("app", _, .cannotBuild)? = rig.notices.last else { return XCTFail("\(rig.notices)") }
        XCTAssertEqual(rig.counters.calmCount, 0)
        // 2.0.2 tried 4 times a second for good: 480 tries in these two minutes
        // its five minutes later it is tried again (and, still failing, set aside for ten)
        rig.run(200)
        XCTAssertGreaterThan(rig.journal.buildTimes.count, expected.count)
        XCTAssertLessThanOrEqual(rig.journal.buildTimes.count, expected.count + 6)
        XCTAssertEqual(rig.engine.setAsideApps()["app"]?.level, 1)
    }

    /// Round 3 (the tester: 182 tries in 120 s): the back-off belongs to the app. A process list that changes (helpers
    /// that come and go) does not start it again; another output, or a change by hand, does.
    func testBackOffSurvivesAChangedProcessList() {
        let rig = EngineRig()
        rig.journal.failBuilds = true
        var next: UInt32 = 100
        rig.run(8) { i in
            if i % 10 == 0 { next += 1 }   // a helper every half second: within the allowance of 20 list changes a minute
            rig.engine.apply([rig.plan("app", [1, next], playing: [1])])
        }
        XCTAssertLessThanOrEqual(rig.journal.buildTimes.count, 5, "0, 0.25, 0.75, 1.75, 3.75 s: \(rig.journal.buildTimes.count) tries")
    }

    func testBackOffStartsAgainOnAPlanChangeAndOnSuccess() {
        let rig = EngineRig()
        rig.journal.failBuilds = true
        rig.engine.apply([rig.plan("app", [1])])
        rig.run(1)
        let before = rig.journal.buildTimes.count   // 0, 0.25, 0.75 s
        XCTAssertEqual(before, 3)
        // the same plan again and again (every refresh re-applies it): no extra tries
        for _ in 0..<40 { rig.engine.apply([rig.plan("app", [1], gain: 0.5)]) }
        XCTAssertEqual(rig.journal.buildTimes.count, before, "re-applying the same plan does not jump the wait")
        // another output: tried at once, and the waits start from 0.25 s again
        let t = rig.now
        rig.engine.apply([rig.plan("app", [1], out: ["tv"])])
        XCTAssertEqual(rig.journal.buildTimes.count, before + 1)
        rig.run(0.3)
        let after = rig.journal.buildTimes.suffix(from: before).map { ($0.timeIntervalSince(t) * 100).rounded() / 100 }
        XCTAssertEqual(after.count, 2, "\(after)")
        XCTAssertEqual(after[1], 0.25, accuracy: 0.051)
        // success ends it
        rig.journal.failBuilds = false
        rig.run(2)
        XCTAssertEqual(rig.live.count, 1)
        XCTAssertNil(rig.engine.errors["app"])
        let n = rig.journal.buildTimes.count
        rig.run(60)
        XCTAssertEqual(rig.journal.buildTimes.count, n)
    }

    // MARK: C6: the budget

    func testMoreThanNinetyOperationsInAMinuteMeansCalm() {
        let rig = EngineRig()
        // the output changes every second (not by hand: a speaker that comes and goes, a scene): each is a new route
        // (tap + aggregate) and, half a second later, the old one's teardown
        var flip = false
        var applied = 0
        while rig.counters.calmCount == 0 && applied < 60 {
            flip.toggle(); applied += 1
            rig.engine.apply([rig.plan("app", [1], out: [flip ? "a" : "b"])])
            rig.run(1)
        }
        XCTAssertGreaterThan(applied, 20, "twenty rebuilds in twenty seconds are not yet too much (they were, at 30)")
        XCTAssertGreaterThan(rig.counters.inWindow, EngineOps.limit)
        XCTAssertTrue(rig.counters.calm)
        XCTAssertEqual(rig.notices, [.calm(seconds: 60)], "one History line")
        XCTAssertEqual(rig.counters.setAside, 0, "an output that changes is not the app's doing")
        let builtAtCalm = rig.journal.built.count
        let calmStart = rig.now
        // while calm: no rebuild for another output (not made by hand), no new route for another app, no retry, no wake
        rig.engine.apply([rig.plan("app", [1], out: ["c"]), rig.plan("new", [7])])
        rig.run(20)
        XCTAssertEqual(rig.journal.built.count, builtAtCalm, "nothing is built while calm")
        // … but levels still follow
        rig.engine.apply([rig.plan("app", [1], out: [flip ? "a" : "b"], gain: 0.25), rig.plan("new", [7])])
        XCTAssertEqual(rig.live.last?.processor.targetGain, 0.25)
        // … a change made by hand goes through (round 3: through the by-hand allowance, and it is counted)
        let before = rig.counters.tapCreate
        rig.engine.apply([rig.plan("app", [1], out: ["hand"], gain: 0.25), rig.plan("new", [7])], byUser: true)
        XCTAssertEqual(rig.journal.built.count, builtAtCalm + 1, "the person's own change is not held back")
        XCTAssertEqual(rig.journal.built.last?.plan.outputUIDs, ["hand"])
        XCTAssertEqual(rig.counters.tapCreate, before + 1, "and it is counted")
        XCTAssertFalse(rig.live.contains { $0.plan.bundleID == "new" }, "the app that merely came along in that apply still waits")
        // … and teardown for an app that quit goes through
        let live = rig.live.filter { $0.plan.bundleID == "app" && $0.hasIO }
        live.forEach { $0.alive = false }
        rig.engine.apply([rig.plan("new", [7])])
        XCTAssertTrue(rig.journal.built.filter { $0.plan.bundleID == "app" }.allSatisfy { $0.destroyed || !$0.hasIO || rig.counters.waitingToGo > 0 })
        // calm ends 60 s after the last operation; then the waiting app gets its route
        rig.run(75)
        XCTAssertFalse(rig.counters.calm, "calm for 60 s (since \(calmStart))")
        XCTAssertTrue(rig.live.contains { $0.plan.bundleID == "new" }, "what waited is done after the calm")
        XCTAssertEqual(rig.notices.count, 1)
    }

    /// Holding still must never mean silence: a route whose speaker goes away while the engine is calm is let go
    /// (the app plays on the Mac's own output) and routed again when the engine carries on.
    func testWhileCalmARouteWhoseSpeakerWentAwayIsLetGoNotLeftSilent() {
        let rig = EngineRig()
        var flip = false
        while rig.counters.calmCount == 0 {
            flip.toggle()
            rig.engine.apply([rig.plan("app", [1], out: [flip ? "a" : "b"])]); rig.run(1)
        }
        let out = flip ? "a" : "b"
        let route = rig.live.last { $0.hasIO && $0.plan.outputUIDs == [out] }!
        rig.deadDevices = [out]
        // the controller's router moves the app to another speaker; while calm that rebuild is not made …
        rig.engine.apply([rig.plan("app", [1], out: ["backup"])])
        let built = rig.journal.built.count
        rig.run(1.5)
        XCTAssertEqual(rig.journal.built.count, built, "nothing is built while calm")
        XCTAssertTrue(route.destroyed, "but the route on the dead speaker is let go, so the app is heard (on its own output)")
        XCTAssertTrue(route.unmuteOnDestroy, "un-muted")
        // … and when the calm is over the app gets its route on the other speaker
        rig.run(62)
        XCTAssertTrue(rig.live.contains { $0.plan.bundleID == "app" && $0.plan.outputUIDs == ["backup"] && $0.hasIO })
    }

    /// Measured in the VM (2-hour run, the host starved): the calm left a deaf tap, and so the music, silent for a
    /// minute, four times. While calm a route that went silent at skipped IO cycles, having carried sound right
    /// before, is let go (no wake may be made): the app is heard on the Mac's own output.
    /// Round 3 (I5): a route that is simply silent while the engine holds still is NOT let go: that silence may be
    /// the app's own.
    func testWhileCalmADeafRouteIsLetGoNotLeftSilent() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], gain: 0), rig.plan("paused", [2], gain: 0), rig.plan("quiet", [3], gain: 0), rig.plan("pusher", [4], gain: 0)])
        func route(_ b: String) -> FakeRoute { rig.journal.built.last { $0.plan.bundleID == b }! }
        for r in rig.live { r.feed = .tone }
        rig.run(2)
        // something fills the budget (the test hook on another app)
        var n = 0
        while rig.counters.calmCount == 0 && n < 60 { rig.engine.debugBreak("pusher", how: "retap"); rig.run(0.2); n += 1 }
        XCTAssertTrue(rig.counters.calm, "\(rig.counters)")
        XCTAssertGreaterThan(n, 25, "thirty wakes a minute fit the budget now (ten did not, at 30)")
        // now: "app" goes deaf at skipped cycles; "paused" stops playing; "quiet" just goes silent
        let app = route("app"), paused = route("paused"), quiet = route("quiet")
        app.skipBefore = true; app.feed = .silence
        paused.feed = .silence; paused.running = false
        quiet.feed = .silence
        let retapsBefore = app.retaps
        rig.run(0.8)
        XCTAssertFalse(app.destroyed, "not for a silence of under a second")
        rig.run(0.7)
        XCTAssertEqual(app.retaps, retapsBefore, "no wake while calm")
        XCTAssertTrue(app.destroyed, "but the route that went deaf is let go after a second")
        XCTAssertTrue(app.unmuteOnDestroy, "un-muted: the app is heard on the Mac's own output")
        XCTAssertFalse(paused.destroyed, "an app that is not playing keeps its route")
        XCTAssertFalse(rig.live.contains { $0.plan.bundleID == "app" }, "and nothing is built while calm")
        rig.run(20)
        XCTAssertFalse(quiet.destroyed, "an app that is merely silent is left alone (when in doubt, do nothing)")
        XCTAssertEqual(quiet.retaps, 0)
        // the calm ends (60 s after the last counted operation): the app is routed again
        var again: FakeRoute?
        for _ in 0..<(60 * 20) {
            rig.tick()
            if let r = rig.live.first(where: { $0.plan.bundleID == "app" && $0.hasIO }) { again = r; break }
        }
        XCTAssertFalse(rig.counters.calm)
        let new = try! XCTUnwrap(again)
        XCTAssertFalse(new === app)
        // and if that new route is silent from its first moment (the Mac still starves), it is woken: the engine
        // remembers that this app makes sound, although the route that carried it was let go
        new.feed = .silence
        rig.run(1.5)
        XCTAssertEqual(new.retaps, 1)
    }

    func testCalmHistoryLineAtMostOnceAnHour() {
        var ops = EngineOps()
        var t = Date(timeIntervalSince1970: 1_800_000_000)
        var short = 0, long = 0
        // three hours of a storm: 2 operations a second
        for _ in 0..<(3 * 3600 * 2) {
            t = t.addingTimeInterval(0.5)
            switch ops.note(.tapCreate, at: t) {
            case .calm: if ops.takeNotice(t) { short += 1 }
            case .longCalm: long += 1
            case .nothing: break
            }
        }
        XCTAssertLessThanOrEqual(short, 3, "the short calm's line at most once an hour")
        XCTAssertGreaterThanOrEqual(long, 1)
        XCTAssertLessThanOrEqual(long, 18, "one line per long calm: at most one every ten minutes")
    }

    func testBudgetWindowRolls() {
        var ops = EngineOps()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<90 { XCTAssertEqual(ops.note(.descriptionSet, at: t0.addingTimeInterval(Double(i) * 0.5)), .nothing) }
        XCTAssertFalse(ops.isCalm(t0.addingTimeInterval(45)), "90 in a minute is allowed")
        // the 91st within the same minute tips it
        XCTAssertEqual(ops.note(.retap, at: t0.addingTimeInterval(46)), .calm)
        XCTAssertTrue(ops.isCalm(t0.addingTimeInterval(105)))
        XCTAssertFalse(ops.isCalm(t0.addingTimeInterval(106.5)), "60 s later it is over")
        // 85 a minute, spread out, for six minutes: never the short calm (but see the long one below)
        var steady = EngineOps()
        for i in 0..<510 { XCTAssertNotEqual(steady.note(.tapCreate, at: t0.addingTimeInterval(Double(i) * 60.0 / 85)), .calm) }
        XCTAssertEqual(steady.calmCount, 0)
    }

    /// Part 2 (1b): a Mac that sits just under the short limit for a long time. Every tap made and destroyed leaves
    /// 3-4 ports in the sound service (measured), so there is an hourly limit too: 600, then 10 minutes of calm.
    func testSixHundredOperationsInAnHourMeanTenMinutesOfCalm() {
        var ops = EngineOps()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        // 80 a minute: under the short limit for good
        var t = t0
        var tipped: [EngineOps.Tipped] = []
        var at: Date?
        for i in 0..<700 {
            t = t0.addingTimeInterval(Double(i) * 0.75)
            let r = ops.note(.retap, at: t)
            if r != .nothing { tipped.append(r); if at == nil { at = t } }
            if ops.isLongCalm(t) { break }
        }
        XCTAssertEqual(tipped, [.longCalm], "the 601st operation of the hour")
        XCTAssertEqual(ops.inLongWindow(t), 601)
        XCTAssertEqual(ops.calmCount, 0, "the short limit was never reached")
        let start = try! XCTUnwrap(at)
        XCTAssertTrue(ops.isCalm(start.addingTimeInterval(599)), "calm for ten minutes")
        XCTAssertFalse(ops.isCalm(start.addingTimeInterval(601)))
        // after the ten minutes the hour is still full: the next operation starts another long calm
        XCTAssertEqual(ops.note(.tapDestroy, at: start.addingTimeInterval(602)), .longCalm)
        XCTAssertEqual(ops.longCalmCount, 2)
        // an hour after the storm it is forgotten
        XCTAssertEqual(ops.note(.tapCreate, at: start.addingTimeInterval(602 + 3601)), .nothing)
        XCTAssertFalse(ops.isCalm(start.addingTimeInterval(602 + 3602)))
    }

    /// Process lists sent to an existing tap do not count in the hour (they leave nothing behind in the sound service):
    /// an app whose helpers come and go all day (12 lists a minute, measured) never reaches the long calm by that
    /// alone. They do count in the minute.
    func testProcessListsDoNotCountInTheHour() {
        var ops = EngineOps()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<(12 * 180) { XCTAssertEqual(ops.note(.descriptionSet, at: t0.addingTimeInterval(Double(i) * 5)), .nothing) }   // 3 hours
        let end = t0.addingTimeInterval(3 * 3600)
        XCTAssertEqual(ops.longCalmCount, 0)
        XCTAssertEqual(ops.inLongWindow(end), 0)
        XCTAssertEqual(ops.inWindow(end), 11, "they are in the minute's count (one every 5 s; the one exactly 60 s ago has just left)")
        // taps on top of that are counted as before: the 601st within the hour starts the long calm
        var t = end
        var tipped = 0
        for i in 0..<620 {
            t = end.addingTimeInterval(Double(i) * 1.2)
            if ops.note(i % 2 == 0 ? .tapCreate : .tapDestroy, at: t) == .longCalm { tipped = i + 1; break }
        }
        XCTAssertEqual(tipped, 601)
        // and 91 lists in a minute still mean the short calm
        var burst = EngineOps()
        var short = false
        for i in 0..<91 { if burst.note(.descriptionSet, at: t0.addingTimeInterval(Double(i) * 0.5)) == .calm { short = true } }
        XCTAssertTrue(short)
        // the window forgets: an hour later the count is empty again
        XCTAssertEqual(ops.inLongWindow(t.addingTimeInterval(3601)), 0)
    }

    /// The long calm in the engine: nothing is started, a route that would be silent is let go, a change made by
    /// hand goes through, and History gets one line.
    func testLongCalmInTheEngine() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], gain: 0)])
        let route = rig.journal.built[0]
        route.feed = .tone
        rig.run(1)
        // 200 wakes at one every 3 s (60 operations a minute: under the short limit) fill the hour
        var n = 0
        while !rig.counters.longCalm && n < 260 { rig.engine.debugBreak("app", how: "retap"); rig.run(3); n += 1 }
        XCTAssertTrue(rig.counters.longCalm, "\(rig.counters)")
        XCTAssertEqual(rig.counters.calmCount, 0, "never the short one")
        XCTAssertEqual(n, 200, accuracy: 3)
        XCTAssertEqual(rig.notices, [.longCalm(minutes: 10)], "one History line")
        // while it lasts: no new route for an app that starts, but a change by hand goes through
        rig.engine.apply([rig.plan("app", [1], gain: 0), rig.plan("new", [7], gain: 0)])
        rig.run(60)
        XCTAssertFalse(rig.live.contains { $0.plan.bundleID == "new" })
        rig.engine.apply([rig.plan("app", [1], out: ["hand"], gain: 0), rig.plan("new", [7], gain: 0)], byUser: true)
        XCTAssertTrue(rig.live.contains { $0.plan.bundleID == "app" && $0.plan.outputUIDs == ["hand"] })
        // it ends after ten minutes; the hour is still full, so the first thing the engine then starts (the waiting
        // app's route) is the 600-and-something-th operation and the calm begins again: nothing piles up
        rig.run(600)
        XCTAssertTrue(rig.counters.longCalmCount >= 2, "\(rig.counters)")
        XCTAssertLessThanOrEqual(rig.counters.inHour, EngineOps.longLimit + 12)
    }

    func testCountersAreReadableInDebugDescription() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1])]); rig.run(1)
        let d = rig.engine.debugDescription()
        XCTAssertTrue(d.contains("ops: tapCreate=1 tapDestroy=0 aggregateCreate=1 aggregateDestroy=0 retap=0 descriptionSet=0 window=2 hour=2 calm=no"), d)
        XCTAssertEqual(rig.counters.dictionary["tapCreate"] as? Int, 1)
    }

    // MARK: E1 (engine part): nothing while the sound service does not answer

    func testEngineChangesNothingWhileTheSoundServiceDoesNotAnswer() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], out: ["a"])]); rig.run(1)
        let before = rig.counters
        rig.healthy = false
        // an output change, a new app, an app that quit, a process list change, a failed route: all wait
        rig.engine.apply([rig.plan("app", [1, 2], out: ["b"], playing: [1, 2], gain: 0.4), rig.plan("new", [5])])
        rig.run(60)
        XCTAssertEqual(rig.journal.built.count, 1, "no structural change")
        var after = rig.counters
        after.inWindow = before.inWindow   // (the rolling window has moved on; the totals are what matters)
        XCTAssertEqual(after, before, "nothing at all was asked of the sound service")
        XCTAssertTrue(rig.journal.listSends.isEmpty)
        XCTAssertEqual(rig.journal.built[0].retaps, 0, "no wake")
        XCTAssertEqual(rig.journal.events, ["build app#1"])
        // "Try again" by hand also waits
        rig.engine.retry()
        XCTAssertEqual(rig.journal.events, ["build app#1"])
        // it answers again: what waited is done
        rig.healthy = true
        rig.run(1)
        XCTAssertTrue(rig.live.contains { $0.plan.bundleID == "new" })
        XCTAssertTrue(rig.live.contains { $0.plan.bundleID == "app" && $0.plan.outputUIDs == ["b"] })
    }

    func testLevelsStillFollowWhileWaiting() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1])]); rig.run(1)
        rig.healthy = false
        rig.engine.apply([rig.plan("app", [1], gain: 0.2)])
        XCTAssertEqual(rig.journal.built[0].processor.targetGain, 0.2, "a volume slider is our own code: it still works")
    }

    /// Found in the VM (sound service frozen for 62 s): a question that was on its way when the service froze came
    /// back as "that device is not there", and the watchdog rebuilt the route on it. An answer that kept the engine
    /// waiting is not used.
    func testAnAnswerThatKeptTheEngineWaitingIsNotActedOn() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1])]); rig.run(2)
        XCTAssertEqual(rig.journal.built.count, 1)
        // the service takes 0.6 s over the question and then says the speaker is gone
        rig.deviceQuestionTakes = 0.6
        rig.deadDevices = ["speaker"]
        for _ in 0..<6 { rig.tick() }   // one of these is a watchdog look
        XCTAssertEqual(rig.journal.built.count, 1, "no rebuild on an answer that made the engine wait")
        XCTAssertTrue(rig.engine.problems.isEmpty, "and no alarm either")
        XCTAssertTrue(rig.events.isEmpty)
        XCTAssertGreaterThanOrEqual(rig.engine.staleSteps, 1)
        XCTAssertEqual(rig.journal.events, ["build app#1"])
        // the same answer given promptly IS believed: the route is set up again
        rig.deviceQuestionTakes = 0
        rig.run(0.5)
        XCTAssertEqual(rig.engine.problems["app"], "its speaker went away")
        XCTAssertTrue(rig.journal.events.contains("release app#1"))
    }

    /// A route that replaces one that carried sound right before is woken when it stays silent from its first
    /// moment while the app plays (E4 a: a rebuild is an event that can leave a tap deaf): a second after its silence
    /// began, then at the pace of a run (0.6 s, 1.2 s later). After that it is on the slow path (30 s, then doubling).
    func testARebuiltRouteThatStaysSilentIsWoken() {
        let rig = EngineRig()
        // (gain 0: the scripted route writes nothing to a speaker, which is none of this test's business)
        rig.engine.apply([rig.plan("app", [1], out: ["a"], gain: 0)])
        rig.journal.built[0].feed = .tone
        rig.run(2)
        XCTAssertEqual(rig.journal.built.count, 1)
        rig.engine.apply([rig.plan("app", [1], out: ["b"], gain: 0)], byUser: true)
        XCTAssertEqual(rig.journal.built.count, 2)
        let second = rig.journal.built[1]
        second.feed = .silence          // its tap hands over nothing although the app plays
        rig.run(0.8)
        XCTAssertEqual(second.retaps, 0, "every new route is silent for its first moment: no wake for that")
        rig.run(0.5)
        XCTAssertEqual(second.retaps, 1, "woken after a second of silence")
        rig.run(3)
        XCTAssertEqual(second.retaps, 3, "again 0.6 s and 1.2 s later")
        rig.run(24)
        XCTAssertEqual(second.retaps, 3, "then nothing until the slow path")
        XCTAssertFalse(second.destroyed, "the Mac is not busy: not let go")
        rig.run(4)
        XCTAssertEqual(second.retaps, 4, "(after 30 s of silence)")
        rig.run(50)
        XCTAssertEqual(second.retaps, 4, "that wake brought nothing back: the next one not before 60 s of silence")
        XCTAssertEqual(rig.journal.built.count, 2, "woken, not rebuilt")
        XCTAssertEqual(rig.counters.calmCount, 0, "and all of that stays inside the budget")
        XCTAssertEqual(rig.counters.setAside, 0)
        // an app's FIRST route that is silent is left alone, as before (nobody knows yet that it makes sound)
        rig.engine.apply([rig.plan("app", [1], out: ["b"], gain: 0), rig.plan("quiet", [9], gain: 0)])
        XCTAssertEqual(rig.journal.built.count, 3)
        let quiet = rig.journal.built[2]
        quiet.feed = .silence
        rig.run(100)
        XCTAssertEqual(quiet.retaps, 0)
    }

    // MARK: part 2, 1c: the pace of wakes on one route

    func testWakePacerGapsAndRuns() {
        var p = WakePacer()
        var t = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(p.ask(now: t), .wake); p.woke(now: t)
        // the gap before the next wake of the run: 0.6, 1.2, 2.5, 5 s
        for gap in [0.6, 1.2, 2.5, 5.0] {
            XCTAssertEqual(p.ask(now: t.addingTimeInterval(gap - 0.05)), .wait)
            t = t.addingTimeInterval(gap)
            XCTAssertEqual(p.ask(now: t), .wake); p.woke(now: t)
        }
        XCTAssertEqual(p.wakes, 5)
        // after the fifth: no sixth wake (it would wait 10 s); the route is let go once the fifth has had its second
        XCTAssertEqual(p.ask(now: t.addingTimeInterval(0.5)), .wait)
        XCTAssertEqual(p.ask(now: t.addingTimeInterval(1.0)), .letGo)
        XCTAssertEqual(WakePacer.gaps, [0.6, 1.2, 2.5, 5, 10])
        // five seconds of sound without a break: a new run
        p.soundHeld()
        XCTAssertEqual(p.ask(now: t.addingTimeInterval(2)), .wake)
        // wakes that come minutes apart (an app that is merely quiet) never add up to a run
        var q = WakePacer()
        var u = t
        for _ in 0..<20 { XCTAssertEqual(q.ask(now: u), .wake); q.woke(now: u); u = u.addingTimeInterval(31) }
    }

    /// A Mac that stays too busy: Core Audio skips IO cycles again and again and the tap is deaf after each wake.
    /// 2.0 woke it twice a second for as long as that lasted. Now: five wakes with growing gaps, then the route is let
    /// go (the app is heard on the Mac's own output) and built once, 30 s later.
    func testAStarvedRouteIsWokenFiveTimesWithGrowingGapsThenLetGoFor30Seconds() {
        // the rule as it was given (let go only after the fifth wake); the next test has what was added to it
        let keep = TapEngine.letGoAfter
        TapEngine.letGoAfter = 0
        defer { TapEngine.letGoAfter = keep }
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], gain: 0)])
        let r = rig.journal.built[0]
        r.feed = .tone
        rig.run(2)
        var wakeTimes: [Date] = []
        var seen = 0
        var letGoAt: Date?
        let t0 = rig.now
        r.feed = .silence
        // skipped cycles every 0.55 s, and nothing ever comes through the tap
        rig.run(14) { i in
            if i % 11 == 0 { r.skipBefore = true }
            if r.retaps != seen { seen = r.retaps; wakeTimes.append(rig.now) }
            if r.destroyed, letGoAt == nil { letGoAt = rig.now }
        }
        XCTAssertEqual(r.retaps, 5, "five wakes, not twenty-five")
        let gaps = zip(wakeTimes, wakeTimes.dropFirst()).map { ($1.timeIntervalSince($0) * 100).rounded() / 100 }
        XCTAssertEqual(gaps.count, 4, "\(gaps)")
        for (g, least) in zip(gaps, [0.6, 1.2, 2.5, 5.0]) { XCTAssertGreaterThanOrEqual(g, least - 0.051, "\(gaps)") }
        // after the fifth: let go (un-muted), not silent and not woken for ever
        XCTAssertTrue(r.destroyed, "let go")
        XCTAssertTrue(r.unmuteOnDestroy)
        XCTAssertLessThan(wakeTimes.last!.timeIntervalSince(t0), 11.5, "\(wakeTimes.map { $0.timeIntervalSince(t0) })")
        XCTAssertEqual(rig.notices, [.letGo(bundleID: "app", speakerGone: false)])
        XCTAssertEqual(rig.counters.letGo, 1)
        XCTAssertEqual(rig.counters.calmCount, 0, "one route cannot fill the budget with its wakes: \(rig.counters.inWindow) operations")
        XCTAssertLessThanOrEqual(rig.counters.inWindow, 25)
        // routed again after 30 s, with ONE build (the plan keeps arriving from the controller meanwhile)
        let builtBefore = rig.journal.built.count
        let goneAt = try! XCTUnwrap(letGoAt)
        XCTAssertLessThan(goneAt.timeIntervalSince(wakeTimes.last!), 1.3, "let go about a second after the fifth wake")
        rig.run(29 - rig.now.timeIntervalSince(goneAt)) { _ in rig.engine.apply([rig.plan("app", [1], gain: 0)]) }
        XCTAssertEqual(rig.journal.built.count, builtBefore, "not before its 30 s are over")
        rig.run(20) { _ in rig.engine.apply([rig.plan("app", [1], gain: 0)]) }
        XCTAssertEqual(rig.journal.built.count, builtBefore + 1, "one build")
        XCTAssertEqual(rig.journal.buildTimes.last!.timeIntervalSince(goneAt), 30, accuracy: 0.3)
    }

    /// Added after the VM run: with nothing coming through at all, waiting for the fifth wake is ten seconds of
    /// silence. Two and a half seconds after the first wake (three wakes made, the fourth not due before 4.3 s) the
    /// route is let go.
    func testAStarvedRouteThatStaysSilentIsLetGoAfterTwoAndAHalfSeconds() {
        XCTAssertEqual(TapEngine.letGoAfter, 2.5)
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], gain: 0)])
        let r = rig.journal.built[0]
        r.feed = .tone
        rig.run(2)
        var firstWake: Date?, letGoAt: Date?
        r.feed = .silence
        rig.run(6) { i in
            if i % 11 == 0 { r.skipBefore = true }
            if r.retaps > 0, firstWake == nil { firstWake = rig.now }
            if r.destroyed, letGoAt == nil { letGoAt = rig.now }
        }
        XCTAssertEqual(r.retaps, 3, "wakes at 0, 0.6 and 1.8 s")
        let gone = try! XCTUnwrap(letGoAt), first = try! XCTUnwrap(firstWake)
        XCTAssertEqual(gone.timeIntervalSince(first), 2.5, accuracy: 0.2)
        XCTAssertTrue(r.unmuteOnDestroy)
        XCTAssertEqual(rig.notices, [.letGo(bundleID: "app", speakerGone: false)])
        // a route whose sound comes back after each wake is not let go for the age of its run alone
        let rig2 = EngineRig()
        rig2.engine.apply([rig2.plan("app", [1], gain: 0)])
        let r2 = rig2.journal.built[0]
        r2.feed = .tone
        rig2.run(2)
        var seen = 0, back = -1
        rig2.run(8) { i in
            if i % 70 == 0 { r2.skipBefore = true; r2.feed = .silence }   // deaf at 0 and at 3.5 s
            if r2.retaps != seen { seen = r2.retaps; back = i + 2 }     // each wake brings the sound back
            if i == back { r2.feed = .tone }
        }
        XCTAssertEqual(r2.retaps, 3)
        XCTAssertFalse(r2.destroyed, "woken \(r2.retaps) times, sound back each time: not let go")
    }

    /// A route that was let go is not built again while the Mac is still too busy (the engine's own tick comes late):
    /// built into that, it would be silent from its first moment.
    func testALetGoRouteIsNotBuiltIntoAStarvedMachine() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], gain: 0)])
        let r = rig.journal.built[0]
        r.feed = .tone
        rig.run(2)
        r.feed = .silence
        rig.run(4) { i in if i % 11 == 0 { r.skipBefore = true } }
        XCTAssertTrue(r.destroyed)
        let built = rig.journal.built.count
        rig.run(24)
        XCTAssertEqual(rig.journal.built.count, built)
        // its 30 s end now, but the ticks come 200 ms apart: the Mac is starved
        for _ in 0..<60 { rig.lateTick(0.15) }
        XCTAssertEqual(rig.journal.built.count, built, "not built into a starved machine")
        // the ticks are on time again: two seconds later it is built
        rig.run(2.5)
        XCTAssertEqual(rig.journal.built.count, built + 1)
        // and it does not wait for ever: a Mac that stays busy gets its route back after a minute at most
        let rig3 = EngineRig()
        rig3.engine.apply([rig3.plan("app", [1], gain: 0)])
        let r3 = rig3.journal.built[0]
        r3.feed = .tone
        rig3.run(2)
        r3.feed = .silence
        rig3.run(4) { i in if i % 11 == 0 { r3.skipBefore = true } }
        XCTAssertTrue(r3.destroyed)
        for _ in 0..<(5 * 100) { rig3.lateTick(0.15) }   // 100 s of late ticks
        XCTAssertEqual(rig3.journal.built.count, 2)
    }

    /// The second line of defence: a route that WAS built into a starved machine (the busy spell began a moment before
    /// its 30 s ended) and is silent from its first moment is woken a second after it was built, by the clock, then at
    /// the pace of a run (0.6 s, 1.2 s later), and let go again 2.5 s after that first wake. (VM: it sat silent for
    /// 12 s, its wake schedule starting again at every skipped cycle.)
    func testARouteBuiltIntoAStarvedMachineIsWokenByTheClockAndLetGoAgain() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], gain: 0)])
        let first = rig.journal.built[0]
        first.feed = .tone
        rig.run(2)
        // its speaker changes (by hand): the new route never carries sound, and the machine is starved: ticks 100 ms
        // apart, skipped cycles all the time
        rig.engine.apply([rig.plan("app", [1], out: ["b"], gain: 0)], byUser: true)
        let second = rig.journal.built[1]
        second.feed = .silence
        let t0 = rig.now
        var wakeTimes: [Double] = [], seen = 0, goneAt: Double?
        for i in 0..<60 {
            rig.now = rig.now.addingTimeInterval(0.05)   // 100 ms a tick (the rig's own tick adds the other 50)
            if i % 3 == 0 { second.skipBefore = true }
            rig.tick()
            if second.retaps != seen { seen = second.retaps; wakeTimes.append(rig.now.timeIntervalSince(t0)) }
            if second.destroyed, goneAt == nil { goneAt = rig.now.timeIntervalSince(t0) }
        }
        XCTAssertEqual(wakeTimes.count, 3, "\(wakeTimes)")
        XCTAssertEqual(wakeTimes[0], 1.1, accuracy: 0.2, "a second after its silence began, although cycles keep being skipped")
        XCTAssertGreaterThanOrEqual(wakeTimes[1] - wakeTimes[0], 0.6 - 0.051)
        XCTAssertGreaterThanOrEqual(wakeTimes[2] - wakeTimes[1], 1.2 - 0.051)
        XCTAssertEqual(try XCTUnwrap(goneAt), wakeTimes[0] + 2.5, accuracy: 0.25, "let go 2.5 s after its first wake")
        XCTAssertTrue(rig.notices.contains(.letGo(bundleID: "app", speakerGone: false)))
        // on a Mac that is NOT busy the same silent route keeps its schedule (1, 3, 7, 15 s) and is not let go: its
        // app may simply be quiet
        let calm = EngineRig()
        calm.engine.apply([calm.plan("app", [1], gain: 0)])
        calm.journal.built[0].feed = .tone
        calm.run(2)
        calm.engine.apply([calm.plan("app", [1], out: ["b"], gain: 0)], byUser: true)
        let quiet = calm.journal.built[1]
        quiet.feed = .silence
        calm.run(20)
        XCTAssertEqual(quiet.retaps, 3, "a second after its silence began, then 0.6 s and 1.2 s later; then the slow path")
        XCTAssertFalse(quiet.destroyed)
    }

    /// Sound that holds for five seconds ends the run: the next trouble starts at the short gap again.
    func testFiveSecondsOfSoundStartTheGapsAgain() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], gain: 0)])
        let r = rig.journal.built[0]
        r.feed = .tone
        rig.run(2)
        // the tap goes deaf at skipped cycles; each wake brings the sound back two ticks later
        var seen = 0, back = -1, i = 0
        func deaf() { r.skipBefore = true; r.feed = .silence }
        func run(_ secs: Double) {
            rig.run(secs) { _ in
                i += 1
                if r.retaps != seen { seen = r.retaps; back = i + 2 }
                if i == back { r.feed = .tone }
            }
        }
        // three times, 1.3 s apart: woken each time (the gaps 0.6 and 1.2 s are met)
        for _ in 0..<3 { deaf(); run(1.3) }
        XCTAssertEqual(r.retaps, 3)
        // a fourth must wait for its gap (2.5 s after the third wake)
        deaf(); run(0.5)
        XCTAssertEqual(r.retaps, 3, "the gap grows inside one run")
        r.feed = .tone   // (this time the sound came back by itself)
        // six seconds of clean sound: the run is over, the next trouble is woken at once
        run(6)
        deaf(); run(0.3)
        XCTAssertEqual(r.retaps, 4)
        XCTAssertFalse(r.destroyed)
    }

    /// Sound with short gaps of its own (a metronome: a click, 250 ms of nothing, a click) is just that. Round 3
    /// (E4, I5): zeros in an app's sound are not an event that leaves a tap deaf. No tap is made for them at all
    /// (2.0: one a second; part 2: five, and then the app was let go and built again every half minute).
    func testSoundWithItsOwnShortGapsIsNotLetGoAndNotRearmedForEver() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], gain: 0)])
        let r = rig.journal.built[0]
        r.feed = .tone
        rig.run(1)
        rig.run(1800) { i in r.feed = (i % 6 == 5) ? .silence : .tone }   // 250 ms of tone, 50 ms of nothing, half an hour
        XCTAssertEqual(r.retaps, 0, "no wake for a gap in the sound")
        XCTAssertFalse(r.destroyed, "never let go: its sound is there")
        XCTAssertTrue(rig.notices.isEmpty)
        XCTAssertEqual(rig.counters.letGo, 0); XCTAssertEqual(rig.counters.setAside, 0)
        XCTAssertEqual(rig.counters.inHour, 2, "the build, nothing else")
    }

    /// The same app on a Mac that now and then skips IO cycles: a silence that happens to begin at such a moment gets
    /// ONE wake (it might be a deaf tap), no more, and the app is never let go for it: its sound has gaps of its own.
    func testSoundWithGapsOnABusyMacGetsOneWakePerEventAndIsNotLetGo() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("game", [1], gain: 0)])
        let r = rig.journal.built[0]
        // a 50 ms sound every 2 s; our IO skips cycles right after every fifteenth sound (every 30 s)
        rig.run(600) { i in
            r.feed = i % 40 == 0 ? .tone : .silence
            if i % 600 == 121 { r.skipBefore = true }
        }
        XCTAssertFalse(r.destroyed, "never let go")
        XCTAssertEqual(rig.counters.letGo, 0); XCTAssertEqual(rig.counters.setAside, 0); XCTAssertEqual(rig.counters.calmCount, 0)
        // Round 3 (VM, the metronome `blip07`: two wakes in its first seconds): while its silence is no longer than
        // its own gaps are, a route with gaps of its own is not woken at all. (The first event comes before two of
        // its gaps have been seen: one wake at most there.)
        XCTAssertLessThanOrEqual(r.retaps, 1, "\(r.retaps) wakes for 20 events")
        // the same route really goes deaf after an event: silent for longer than its own gaps -> ONE wake, not let go
        rig.run(0.3) { _ in r.feed = .tone }
        let before = r.retaps
        r.skipBefore = true
        rig.run(8) { _ in r.feed = .silence }
        XCTAssertEqual(r.retaps, before + 1, "one wake for the event, once the silence is longer than its own gaps")
        XCTAssertFalse(r.destroyed)
        XCTAssertEqual(rig.counters.letGo, 0)
    }

    /// The metronome of the tester's `blip07` run: a 50 ms sound every 0.7 s, and our IO skips cycles a tenth of a
    /// second into one of its quiet stretches, twice (as in the VM, 3.5 and 4.3 s after the route was built): no wake.
    func testAMetronomeIsNotWokenForSkippedCyclesInsideItsOwnGap() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("metronome", [1], gain: 0)])
        let r = rig.journal.built[0]
        rig.run(600) { i in
            r.feed = i % 14 == 0 ? .tone : .silence
            if i == 72 || i == 86 || (i > 200 && i % 1400 == 2) { r.skipBefore = true }
        }
        XCTAssertEqual(r.retaps, 0, "\(r.retaps) wakes")
        XCTAssertEqual(rig.counters.tapCreate, 1)
        XCTAssertEqual(rig.counters.letGo, 0); XCTAssertEqual(rig.counters.calmCount, 0)
    }

    // MARK: part 2, 1d: one build per device change

    /// What one unplug did (VM): the default output moved twice within 70 ms (macOS's own choice, then Soundmap's
    /// backup speaker) and each move rebuilt every route. Changes not made by hand are gathered for half a second.
    func testOutputChangesAreGatheredIntoOneBuild() {
        let rig = EngineRig()
        rig.engine.apply((1...4).map { rig.plan("app\($0)", [UInt32($0)], out: ["desk"]) }); rig.run(2)
        XCTAssertEqual(rig.journal.built.count, 4)
        let before = rig.counters
        // the desk speakers go away: macOS picks the TV, 70 ms later Soundmap's backup (the Mac's own speaker)
        rig.deadDevices = ["desk"]
        rig.engine.devicesChanged()
        rig.engine.apply((1...4).map { rig.plan("app\($0)", [UInt32($0)], out: ["tv"]) })
        XCTAssertEqual(rig.journal.events.filter { $0.hasPrefix("release") }.count, 4, "they stop playing into nothing at once")
        XCTAssertEqual(rig.journal.built.count, 4, "but nothing is built yet")
        rig.run(0.1)
        rig.engine.devicesChanged()
        rig.engine.apply((1...4).map { rig.plan("app\($0)", [UInt32($0)], out: ["mac"]) })
        rig.run(0.4)
        XCTAssertEqual(rig.journal.built.count, 4, "still gathering: half a second after the LAST change")
        rig.run(0.3)
        XCTAssertEqual(rig.journal.built.count, 8, "one build per app")
        XCTAssertTrue(rig.journal.built.suffix(4).allSatisfy { $0.plan.outputUIDs == ["mac"] })
        // and back: the desk speakers return
        rig.deadDevices = []
        rig.engine.devicesChanged()
        rig.engine.apply((1...4).map { rig.plan("app\($0)", [UInt32($0)], out: ["desk"]) })
        XCTAssertEqual(rig.journal.built.count, 8, "gathered")
        rig.run(2)
        XCTAssertEqual(rig.journal.built.count, 12)
        let after = rig.counters
        let ops = (after.tapCreate + after.tapDestroy + after.aggregateCreate + after.aggregateDestroy + after.retap + after.descriptionSet)
            - (before.tapCreate + before.tapDestroy + before.aggregateCreate + before.aggregateDestroy + before.retap + before.descriptionSet)
        XCTAssertEqual(ops, 32, "unplug + replug with 4 apps: 2 rebuilds each, 4 operations a rebuild")
        XCTAssertEqual(after.calmCount, 0)
        XCTAssertTrue(rig.live.filter(\.hasIO).count == 4 && rig.live.filter(\.hasIO).allSatisfy { $0.plan.outputUIDs == ["desk"] }, "every app back on its route")
    }

    /// Found in the VM (four apps, one unplug): for a quarter of a second the main output is unknown and the plans
    /// name no app at all (every route is parked), then they come back twice, 130 ms apart. Still one build per app.
    func testRoutesParkedByADeviceChangeAreBuiltOnce() {
        let rig = EngineRig()
        func plans(_ apps: ClosedRange<Int>, _ out: String) -> [RoutePlan] { apps.map { rig.plan("app\($0)", [UInt32($0)], out: [out]) } }
        rig.engine.apply(plans(1...4, "desk")); rig.run(2)
        rig.deadDevices = ["desk"]
        rig.engine.devicesChanged()
        rig.engine.apply([])
        XCTAssertEqual(rig.engine.parkedRouteIDs.count, 4)
        rig.run(0.25)
        // three of the four are back in the plans (the fourth app takes longer to play again)
        rig.engine.devicesChanged()
        rig.engine.apply(plans(1...3, "tv"))
        XCTAssertEqual(rig.journal.built.count, 4, "gathered: nothing built yet")
        rig.run(0.15)
        rig.engine.devicesChanged()
        rig.engine.apply(plans(1...3, "mac"))
        rig.run(0.4)
        XCTAssertEqual(rig.journal.built.count, 4, "half a second after the LAST change")
        rig.run(0.3)
        XCTAssertEqual(rig.journal.built.count, 7, "one build per app")
        XCTAssertTrue(rig.journal.built.suffix(3).allSatisfy { $0.plan.outputUIDs == ["mac"] })
        // the fourth comes back 0.8 s after the others: the gathering is over, it is built at once
        rig.run(0.2)
        rig.engine.apply(plans(1...4, "mac"))
        XCTAssertEqual(rig.journal.built.count, 8, "not kept waiting for a gather that is over")
        // an app that was simply paused and plays again (no device change) is built at once, as before
        rig.run(3)
        rig.engine.apply(plans(2...4, "mac"))
        rig.run(1)
        rig.engine.apply(plans(1...4, "mac"))
        XCTAssertEqual(rig.journal.built.count, 9)
    }

    /// A new main output is plugged in (the old speaker stays). The app itself moves to it a moment later, and a tap
    /// on its old device's stream hears nothing from then on. That route is not woken (it is about to go), and the
    /// build is made at once instead of after the rest of the half second: waiting would only be silence.
    func testASilentRouteWaitingForItsReplacementIsBuiltAtOnceAndNotWoken() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], out: ["tv"], gain: 0)])
        let old = rig.journal.built[0]
        old.feed = .tone
        rig.run(2)
        rig.engine.devicesChanged()
        rig.engine.apply([rig.plan("app", [1], out: ["headphones"], gain: 0)])
        XCTAssertEqual(rig.journal.built.count, 1, "gathered")
        // while it still carries sound it waits its half second
        rig.run(0.1)
        XCTAssertEqual(rig.journal.built.count, 1)
        // the app has moved: nothing comes through the old tap any more
        old.feed = .silence
        rig.run(0.25)
        XCTAssertEqual(rig.journal.built.count, 2, "built about 0.15 s after the sound stopped, not at 0.5 s")
        XCTAssertEqual(old.retaps, 0, "and the old route was not woken")
        rig.run(2)
        XCTAssertEqual(rig.journal.built.count, 2)
    }

    /// The watchdog sees the speaker go before the controller's new plan arrives: it stops the route's output at once
    /// and does not build onto the dead speaker; the one build is made when the plan names a live speaker.
    func testSpeakerGoneReleasesAtOnceAndBuildsOnce() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], out: ["desk"])]); rig.run(2)
        rig.deadDevices = ["desk"]
        rig.run(0.5)
        XCTAssertTrue(rig.journal.events.contains("release app#1"), "\(rig.journal.events)")
        XCTAssertEqual(rig.journal.built.count, 1, "no build onto a speaker that is gone")
        rig.engine.apply([rig.plan("app", [1], out: ["mac"])])
        rig.run(1)
        XCTAssertEqual(rig.journal.built.count, 2)
        rig.run(5)
        XCTAssertEqual(rig.journal.built.count, 2, "one build, not two")
        XCTAssertEqual(rig.journal.buildTimes.count, 2)
    }

    /// The speaker is gone and nobody names another one (the plan stays as it is). Round 3 (I1): the app is not kept
    /// muted for it: after a second its tap is let go and it plays on its own. Nothing is built onto a speaker that
    /// is not there; the app's row says what is wrong, and when the speaker is back the route is built.
    func testSpeakerGoneAndNoOtherPlanLetsTheAppGoAndSaysSo() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], out: ["desk"])]); rig.run(2)
        let r = rig.journal.built[0]
        r.feed = .tone
        rig.run(1)
        rig.deadDevices = ["desk"]
        rig.run(0.6)
        XCTAssertTrue(rig.journal.events.contains("release app#1"), "it stops playing into nothing at once")
        XCTAssertFalse(r.destroyed, "its muted tap stays for a moment (a new speaker is usually named at once)")
        rig.run(1.2)
        XCTAssertTrue(r.destroyed, "nobody named another speaker within a second: let go, the app plays on its own")
        rig.run(20)
        XCTAssertEqual(rig.journal.built.count, 1, "nothing is built onto a speaker that is not there")
        XCTAssertNotNil(rig.engine.errors["app"], "and the app's row says so")
        XCTAssertEqual(rig.counters.setAside, 0, "not the app's doing")
        rig.deadDevices = []
        rig.engine.devicesChanged()
        rig.run(1)
        XCTAssertEqual(rig.journal.built.count, 2, "the speaker is back: built")
        XCTAssertNil(rig.engine.errors["app"])
    }

    /// A change made by hand is not gathered, and neither is one that has nothing to do with the devices (an app that
    /// follows its window to another screen, a scene).
    func testOnlyDeviceChangesAreGathered() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], out: ["a"])]); rig.run(1)
        rig.engine.apply([rig.plan("app", [1], out: ["b"])], byUser: true)
        XCTAssertEqual(rig.journal.built.count, 2, "picked by hand")
        rig.run(3)
        rig.engine.apply([rig.plan("app", [1], out: ["c"])])
        XCTAssertEqual(rig.journal.built.count, 3, "its window moved to another screen: at once")
        rig.run(3)
        // by hand right after a device change: still at once
        rig.engine.devicesChanged()
        rig.engine.apply([rig.plan("app", [1], out: ["d"])], byUser: true)
        XCTAssertEqual(rig.journal.built.count, 4)
        // and the plan that follows the device change (the same output): nothing more to build
        rig.engine.apply([rig.plan("app", [1], out: ["d"])])
        rig.run(2)
        XCTAssertEqual(rig.journal.built.count, 4)
    }

    // MARK: part 2, 3: back from parked

    /// An app that was paused (its route parked: the muted tap stays, the rest goes) and plays again gets a new
    /// route. If that route is silent from its first moment, it is woken like a rebuilt one (in 2.0 and in part 1 it
    /// was not: a route that had not carried sound yet was never woken).
    func testARouteBackFromParkedThatStaysSilentIsWoken() {
        let rig = EngineRig()
        rig.engine.apply([rig.plan("app", [1], gain: 0)])
        let first = rig.journal.built[0]
        first.feed = .tone
        rig.run(3)
        // paused: the controller stops wanting the app after its grace time; the process lives on
        rig.engine.apply([])
        XCTAssertEqual(rig.engine.parkedRouteIDs, ["app"])
        XCTAssertFalse(first.destroyed, "parked: its muted tap stays")
        rig.run(20)
        // it plays again
        rig.engine.apply([rig.plan("app", [1], gain: 0)])
        XCTAssertEqual(rig.journal.built.count, 2)
        let back = rig.journal.built[1]
        back.feed = .silence
        rig.run(0.8)
        XCTAssertEqual(back.retaps, 0)
        rig.run(0.5)
        XCTAssertEqual(back.retaps, 1, "woken after a second of silence although this route never carried sound")
        back.feed = .tone
        rig.run(2)
        XCTAssertEqual(back.retaps, 1)
        // an app that was parked and has gone meanwhile is forgotten
        rig.engine.apply([]); rig.journal.built[1].alive = false
        rig.run(5)
        rig.engine.apply([rig.plan("app", [9], gain: 0)])
        let fresh = rig.journal.built.last!
        fresh.feed = .silence
        rig.run(5)
        XCTAssertEqual(fresh.retaps, 0, "a new start of the app: nobody knows yet that it makes sound")
    }

    // MARK: F: the privacy look

    func testPermissionIsAskedEveryTwoSecondsOnlyWhileMissing() {
        let rig = EngineRig()
        rig.permission = .notAsked
        rig.engine.apply([rig.plan("app", [1])])
        let l0 = rig.engine.permissionLooks
        rig.run(60)
        let missing = rig.engine.permissionLooks - l0
        XCTAssertEqual(missing, 30, accuracy: 2, "every 2 s while it is not known")
        rig.permission = .denied
        rig.run(4)
        XCTAssertEqual(rig.engine.state, .permissionMissing)
        let l1 = rig.engine.permissionLooks
        rig.run(60)
        XCTAssertEqual(rig.engine.permissionLooks - l1, 30, accuracy: 2, "every 2 s while it is missing")
        rig.permission = .granted
        rig.run(4)
        XCTAssertNotEqual(rig.engine.state, .permissionMissing, "noticed within 2 s")
        let l2 = rig.engine.permissionLooks
        rig.run(600)
        XCTAssertEqual(rig.engine.permissionLooks - l2, 20, accuracy: 1, "every 30 s once it is there (it was every 2 s: 300 looks)")
    }
}

private func XCTAssertEqual(_ a: Int, _ b: Int, accuracy: Int, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(abs(a - b) <= accuracy, "\(a) is not within \(accuracy) of \(b). \(message())", file: file, line: line)
}

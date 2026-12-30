import Foundation
@testable import SoundmapCore
import XCTest

/// TAKEN INTO THE SUITE IN FIX ROUND 3 (25 Dec) FROM review/fix24/tester/hosttests/Tests/TesterChecks/TesterChecks.swift,
/// UNCHANGED except: (1) `EngineRig()` is written `TesterRig()` (the tester's rig is the suite's own rig with ONE
/// change, plans at gain 0 by default; `TesterRig` below is exactly that), and (2) `testSparseSoundsByPeriod`, which
/// only printed, now also asserts what FIX-PLAN-3 E4 asks of it (marked ROUND 3). Nothing was weakened.
/// These are acceptance tests: 9 of their assertions failed against build t24.
final class TesterRig: EngineRig {
    override init() { super.init(); defaultGain = 0 }
}

/// Independent checks of the engine's limits. Each test prints what it measured and
/// asserts what the SPEC (R2) promises; a failing test here is a finding.
final class TesterChecks: XCTestCase {
    func say(_ s: String) { print("TESTER: " + s) }
    func ops(_ c: EngineCounters) -> Int { c.tapCreate + c.tapDestroy + c.aggregateCreate + c.aggregateDestroy + c.retap + c.descriptionSet }

    /// E1: after stopAll (engine switched off, quit, Repair now, sound service restarted) nothing may be built again
    /// until the controller hands plans over again.
    func testStopAllHolds() {
        let rig = TesterRig()
        rig.engine.apply([rig.plan("app", [1])])
        rig.run(2)
        XCTAssertEqual(rig.journal.built.count, 1)
        rig.engine.stopAll()
        XCTAssertEqual(rig.live.count, 0, "stopAll let go of the route")
        let before = rig.counters
        rig.run(5)
        let after = rig.counters
        say("stopAll then 5 s of ticks: routes built \(rig.journal.built.count - 1), live routes \(rig.live.count), tapCreate \(before.tapCreate) -> \(after.tapCreate), state \(rig.engine.state)")
        XCTAssertEqual(rig.journal.built.count, 1, "the engine built the route again by itself after stopAll")
        XCTAssertEqual(rig.live.count, 0, "a route is live after stopAll")
    }

    /// E2: changes "by hand" (the panel, the iPhone remote's setAppOutputs) while the budget is spent.
    func testByHandChangesPassTheBudgetWithoutLimit() {
        let rig = TesterRig()
        rig.engine.apply([rig.plan("app", [1], out: ["a"])])
        rig.run(2)
        var flips = 0
        // five changes a second for two minutes, as a paired remote could send them
        rig.run(120) { i in
            guard i % 4 == 0 else { return }
            flips += 1
            rig.engine.apply([rig.plan("app", [1], out: [flips % 2 == 0 ? "a" : "b"])], byUser: true)
        }
        let c = rig.counters
        say("by hand, 5 a second for 120 s: \(flips) changes, routes built \(rig.journal.built.count), operations \(ops(c)) (= \(ops(c) / 2) a minute; the budget is 90), calm entered \(c.calmCount)×, long calm \(c.longCalmCount)×, in the hour window \(c.inHour) (limit 600)")
        XCTAssertLessThanOrEqual(ops(c), 2 * 90 + 20, "by-hand changes are not held by the budget")
    }

    /// E7: SPEC R2 "Holding still never means silence". An app that was paused (its route parked: the muted tap stays)
    /// and plays again while the engine holds still.
    func testAParkedAppThatPlaysAgainDuringCalmIsNotLeftMuted() {
        let rig = TesterRig()
        let a = rig.plan("A", [1]), b = rig.plan("B", [2])
        rig.engine.apply([a, b])
        rig.run(3)
        for r in rig.journal.built { r.feed = .tone }
        rig.run(6)
        // A pauses: the controller drops its plan; its processes are still there -> parked (muted tap kept)
        rig.engine.apply([b])
        rig.run(1)
        say("events so far: \(rig.journal.events.joined(separator: ", "))")
        let parkedA = rig.journal.built.last { $0.plan.bundleID == "A" }!
        XCTAssertFalse(parkedA.destroyed, "A's tap is kept while it is paused")
        XCTAssertFalse(parkedA.hasIO, "A's route is parked (no IO, no aggregate)")
        // something else spends the budget: 40 forced wakes of B (as the watchdog or the test hook would)
        for _ in 0..<40 { rig.engine.debugBreak("B", how: "retap"); rig.tick() }
        let calm = rig.counters.calm
        say("after 40 retaps of B: calm=\(calm), operations in the window \(rig.counters.inWindow)")
        XCTAssertTrue(calm, "the test needs the engine to be calm here")
        // A plays again
        let builtBefore = rig.journal.built.count
        rig.engine.apply([a, b])
        var mutedFor = 0.0
        for _ in 0..<(75 * 20) {
            rig.tick()
            rig.engine.apply([a, b])   // the controller re-applies as often as it looks
            let aLive = rig.live.contains { $0.plan.bundleID == "A" && $0.hasIO }
            let aTapKept = !parkedA.destroyed
            if aLive { break }
            if aTapKept { mutedFor += 0.05 }
        }
        say("A played again during calm: its muted tap stayed and no route carried it for \(String(format: "%.1f", mutedFor)) s (routes built meanwhile: \(rig.journal.built.count - builtBefore))")
        XCTAssertLessThan(mutedFor, 2.0, "A was muted with no route for \(mutedFor) s while the engine held still")
    }

    /// E5: the calm is looked at once per step: how many builds can one step make when many apps start together?
    func testManyAppsStartingTogetherAreAllBuiltInOneStep() {
        let rig = TesterRig()
        let plans = (0..<100).map { rig.plan("pid:\($0)", [UInt32($0 + 10)]) }
        rig.engine.apply(plans)
        rig.run(1)
        let c = rig.counters
        say("100 apps start together: routes built \(rig.journal.built.count), operations in the window \(c.inWindow) (limit 90), calm \(c.calm)")
        // they all stop: teardown is never held
        rig.journal.built.forEach { $0.alive = false }
        rig.engine.apply([])
        rig.run(1)
        let c2 = rig.counters
        say("…and stop: operations in the window \(c2.inWindow), in the hour \(c2.inHour)")
        XCTAssertLessThanOrEqual(c.inWindow, 90 + 4, "one step went far past the budget")
    }

    /// E3: an old route waits for its successor to run for half a second. What if the successor's IO never runs?
    func testOldRoutesDoNotPileUpWhenTheNewRouteNeverRuns() {
        let rig = TesterRig()
        rig.engine.apply([rig.plan("app", [1], out: ["a"])])
        rig.run(2)
        rig.journal.built[0].feed = .tone
        rig.run(6)
        var flips = 0
        // the output changes every 2 s (a person, or a device that comes and goes); every new route's IO does not run
        rig.run(120) { i in
            for r in rig.journal.built.dropFirst() { r.ioRuns = false }
            guard i % 40 == 0 else { return }
            flips += 1
            rig.engine.apply([rig.plan("app", [1], out: [flips % 2 == 0 ? "a" : "b"])], byUser: true)
        }
        let c = rig.counters
        say("\(flips) output changes whose new route never ran: live routes \(rig.live.count), waiting to be destroyed \(c.waitingToGo), taps made \(c.tapCreate) destroyed \(c.tapDestroy)")
        XCTAssertLessThanOrEqual(rig.live.count, 3, "old routes pile up")
    }

    /// E6: a route that cannot be built, in an app whose helper processes come and go: is the back-off kept?
    func testBackOffSurvivesProcessChurn() {
        let rig = TesterRig()
        rig.journal.failBuilds = true
        var next: UInt32 = 1000
        rig.run(120) { i in
            if i % 4 == 0 { next += 1 }   // a helper comes or goes five times a second
            rig.engine.apply([rig.plan("com.apple.Terminal", [1, next], playing: [1])])
        }
        let tries = rig.journal.buildTimes.count
        let c = rig.counters
        say("a failing build with process churn, 120 s: \(tries) tries (the back-off alone would give about 10), operations \(ops(c)), calm entered \(c.calmCount)×")
        XCTAssertLessThanOrEqual(tries, 20, "process churn resets the back-off")
    }

    /// The incident itself once more, with playing helpers: 10 short-lived PLAYING processes a second for 30 minutes.
    func testThirtyMinutesOfPlayingHelpersBuildNothing() {
        let rig = TesterRig()
        let music: UInt32 = 100
        rig.engine.apply([rig.plan("com.apple.Terminal", [music])])
        rig.journal.built[0].feed = .tone
        rig.run(10)
        let start = rig.counters
        let builtAtStart = rig.journal.built.count   // (the rig's first route is replaced once in its first seconds, before any churn)
        var helpers: [UInt32] = []; var next: UInt32 = 1000
        rig.run(1800) { i in
            guard i % 2 == 0 else { return }
            helpers.append(next); next += 1
            if helpers.count > 3 { helpers.removeFirst() }
            rig.engine.apply([rig.plan("com.apple.Terminal", [music] + helpers, playing: [music] + helpers)])
        }
        let c = rig.counters
        say("30 min, 10 playing helpers a second: routes built \(rig.journal.built.count), taps \(start.tapCreate) -> \(c.tapCreate), aggregates \(start.aggregateCreate) -> \(c.aggregateCreate), lists sent \(c.descriptionSet) (= \(c.descriptionSet / 30) a minute), calm \(c.calmCount)×, long calm \(c.longCalmCount)×, most recent minute \(c.inWindow)")
        say("events: \(rig.journal.events.prefix(12).joined(separator: ", "))")
        XCTAssertEqual(rig.journal.built.count, builtAtStart, "a route was built during the churn")
        XCTAssertEqual(c.tapCreate, start.tapCreate); XCTAssertEqual(c.aggregateCreate, start.aggregateCreate)
        XCTAssertEqual(c.calmCount, 0, "process churn alone put the engine into calm")
    }

    // MARK: worst-case rates of things nobody clicks (measured, with the SPEC's limits as the assertion)

    /// E8: sound with gaps of its own while the IO keeps running (a metronome, a game's blips): 50 ms every 0.7 s.
    func testBlipsForAnHour() {
        let rig = TesterRig()
        rig.engine.apply([rig.plan("game", [1]), rig.plan("music", [2])])
        rig.run(1)
        var i = 0
        rig.run(3600) { _ in
            i += 1
            for r in rig.live {
                if r.plan.bundleID == "music" { r.feed = .tone } else { r.feed = i % 14 == 0 ? .tone : .silence }
            }
            if i % 20 == 0 { rig.engine.apply([rig.plan("game", [1]), rig.plan("music", [2])]) }
        }
        let c = rig.counters
        let letGos = rig.notices.filter { "\($0)".contains("letGo") }.count
        say("blips for an hour: taps made \(c.tapCreate), destroyed \(c.tapDestroy), aggregates made \(c.aggregateCreate), retaps \(c.retap), let go \(c.letGo) (notices \(letGos)), calm \(c.calmCount)×, long calm \(c.longCalmCount)×, in the hour \(c.inHour)")
        XCTAssertEqual(c.longCalmCount, 0, "one app with blips put the whole engine into a 10-minute calm")
        XCTAssertLessThan(c.tapCreate, 60, "more than a tap a minute for a sound that is simply bursty")
    }

    /// Scenario (ii): 10 short-lived players a second that are each an app of their own (no bundled parent), each
    /// playing 0.3 s, for 30 minutes, next to music that plays through a route.
    func testIndependentShortLivedPlayers() {
        let rig = TesterRig()
        let music = rig.plan("music", [1])
        rig.engine.apply([music])
        rig.run(2)
        var live: [(UInt32, Int)] = []; var next: UInt32 = 1000; var i = 0
        var worstMinute = 0
        rig.run(1800) { _ in
            i += 1
            for r in rig.live { r.feed = .tone }
            if i % 2 == 0 { live.append((next, i)); next += 1 }
            let gone = live.filter { i - $0.1 >= 6 }.map(\.0)
            for r in rig.journal.built where gone.contains(where: { "pid:\($0)" == r.plan.bundleID }) { r.alive = false }
            live.removeAll { i - $0.1 >= 6 }
            rig.engine.apply([music] + live.map { rig.plan("pid:\($0.0)", [$0.0]) })
            if i % 20 == 0 { worstMinute = max(worstMinute, rig.counters.inWindow) }
        }
        let c = rig.counters
        say("10 independent players a second for 30 min: taps made \(c.tapCreate), destroyed \(c.tapDestroy), aggregates made \(c.aggregateCreate), most in a minute \(worstMinute) (limit 90), calm \(c.calmCount)×, long calm \(c.longCalmCount)×, in the hour \(c.inHour) (limit 600), live routes at the end \(rig.live.count)")
        XCTAssertLessThanOrEqual(c.inHour, 600 + 60, "the hourly limit does not hold")
        XCTAssertLessThanOrEqual(worstMinute, 90 + 30, "the minute limit does not hold")
    }

    /// Scenario (iv): a speaker that comes and goes every 200 ms with four apps on it, for five minutes.
    func testFlappingSpeaker() {
        let rig = TesterRig()
        let plans = (1...4).map { rig.plan("app\($0)", [UInt32($0)], out: ["tv"]) }
        rig.engine.apply(plans)
        rig.run(2)
        var i = 0; var worst = 0
        rig.run(300) { _ in
            i += 1
            for r in rig.live { r.feed = .tone }
            if i % 4 == 0 {
                if rig.deadDevices.contains("tv") { rig.deadDevices.remove("tv") } else { rig.deadDevices.insert("tv") }
                rig.engine.devicesChanged()
                // the controller falls back to the Mac's own speaker while the TV is gone
                rig.engine.apply((1...4).map { rig.plan("app\($0)", [UInt32($0)], out: [rig.deadDevices.contains("tv") ? "mac" : "tv"]) })
            }
            if i % 20 == 0 { worst = max(worst, rig.counters.inWindow) }
        }
        let c = rig.counters
        say("flapping speaker, 4 apps, 5 min: routes built \(rig.journal.built.count), taps made \(c.tapCreate) destroyed \(c.tapDestroy), most in a minute \(worst), calm \(c.calmCount)×, let go \(c.letGo), live \(rig.live.count), waiting \(c.waitingToGo)")
        XCTAssertLessThanOrEqual(worst, 90 + 30)
    }

    /// E10: the engine's pacing uses the wall clock. The clock is set back an hour while the engine holds still.
    func testClockSetBackDuringCalm() {
        let rig = TesterRig()
        rig.engine.apply([rig.plan("A", [1]), rig.plan("B", [2])])
        rig.run(3)
        for r in rig.live { r.feed = .tone }
        rig.run(6)
        for _ in 0..<40 { rig.engine.debugBreak("B", how: "retap"); rig.tick() }
        XCTAssertTrue(rig.counters.calm)
        rig.now = rig.now.addingTimeInterval(-3600)   // NTP correction, or the person changing the date
        var stillCalm = 0.0
        for _ in 0..<(20 * 60 * 20) { rig.tick(); if rig.counters.calm { stillCalm += 0.05 } else { break } }
        say("clock set back one hour during a 60 s calm: the engine stayed calm for \(String(format: "%.0f", stillCalm)) s more")
        XCTAssertLessThan(stillCalm, 120, "a clock correction stretches the calm")
    }

    /// The sound service stops answering and answers again, every 20 s (a service in trouble), for 10 minutes.
    func testServiceThatComesAndGoes() {
        let rig = TesterRig()
        let plans = (1...4).map { rig.plan("app\($0)", [UInt32($0)]) }
        rig.engine.apply(plans)
        rig.run(2)
        var i = 0; var worst = 0
        rig.run(600) { _ in
            i += 1
            for r in rig.live { r.feed = rig.healthy ? .tone : .silence }
            if i % 200 == 0 { rig.healthy.toggle() }
            if i % 20 == 0 { rig.engine.apply(plans); worst = max(worst, rig.counters.inWindow) }
        }
        let c = rig.counters
        say("service in and out every 10 s for 10 min, 4 apps: routes built \(rig.journal.built.count), taps made \(c.tapCreate), retaps \(c.retap), most in a minute \(worst), calm \(c.calmCount)×, let go \(c.letGo)")
        XCTAssertLessThanOrEqual(worst, 90 + 30)
    }

    /// E8 again, by how far apart the sounds are: an app that keeps its IO open and makes a 50 ms sound every N seconds
    /// (digital silence in between), next to music, for two hours each.
    func testSparseSoundsByPeriod() {
        for period in [0.7, 2.0, 5.0, 10.0, 30.0, 60.0] {
            let rig = TesterRig()
            let plans = [rig.plan("game", [1]), rig.plan("music", [2])]
            rig.engine.apply(plans)
            rig.run(1)
            let every = Int(period / 0.05)
            var i = 0; var calmTicks = 0
            rig.run(7200) { _ in
                i += 1
                for r in rig.live { if r.plan.bundleID == "music" { r.feed = .tone } else { r.feed = i % every == 0 ? .tone : .silence } }
                if i % 20 == 0 { rig.engine.apply(plans) }
                if i % 20 == 0, rig.counters.calm { calmTicks += 1 }
            }
            let c = rig.counters
            say(String(format: "a 50 ms sound every %.1f s for 2 h: taps made %d (%d an hour), aggregates made %d, let go %d, calm %d×, long calm %d×, engine held still %d of 7200 s", period, c.tapCreate, c.tapCreate / 2, c.aggregateCreate, c.letGo, c.calmCount, c.longCalmCount, calmTicks))
            // ROUND 3 (FIX-PLAN-3 E4): "all periods: <= 10 taps an hour, 0 let-gos, 0 calms"
            XCTAssertLessThanOrEqual(c.tapCreate / 2, 10, "a sound every \(period) s: more than 10 taps an hour")
            XCTAssertEqual(c.letGo, 0, "a sound every \(period) s: the app was let go")
            XCTAssertEqual(c.calmCount, 0, "a sound every \(period) s: the engine went calm")
            XCTAssertEqual(c.longCalmCount, 0, "a sound every \(period) s: the engine went into its long calm")
            XCTAssertEqual(c.setAside, 0, "a sound every \(period) s: the app was set aside")
        }
    }

    /// The plainest case: an app plays for five seconds, then keeps its output open and sends digital silence (a call
    /// on hold, a game in its menu, a VM's sound card, a browser tab between sounds) for two hours. Music plays next to it.
    func testAnAppThatGoesQuietWithItsOutputOpen() {
        let rig = TesterRig()
        let plans = [rig.plan("quiet", [1]), rig.plan("music", [2])]
        rig.engine.apply(plans)
        rig.run(1)
        var i = 0; var calmSecs = 0; var onRoute = 0, total = 0
        var firstMinute: [String] = []
        rig.run(7200) { _ in
            i += 1
            for r in rig.live { if r.plan.bundleID == "music" { r.feed = .tone } else { r.feed = i < 100 ? .tone : .silence } }
            if i % 20 == 0 {
                rig.engine.apply(plans)
                if rig.counters.calm { calmSecs += 1 }
                total += 1
                if rig.live.contains(where: { $0.plan.bundleID == "quiet" && $0.hasIO }) { onRoute += 1 }
            }
            if i == 20 * 180 { firstMinute = Array(rig.journal.events.prefix(70)) }
        }
        let c = rig.counters
        say("an app that goes quiet with its output open, 2 h: taps made \(c.tapCreate) (\(c.tapCreate / 2) an hour), aggregates made \(c.aggregateCreate), retaps \(c.retap), let go \(c.letGo), calm \(c.calmCount)×, long calm \(c.longCalmCount)×, engine held still \(calmSecs) of 7200 s; the quiet app had a route \(onRoute) of \(total) s")
        say("its first three minutes: \(firstMinute.joined(separator: ", "))")
        XCTAssertEqual(c.longCalmCount, 0, "a quiet app with its output open spends the engine's whole budget")
    }

    /// E9: apps that only record (a dictation tool, a meter, a call app before anyone speaks). (a) ONE such app whose
    /// helper processes come and go ten times a second; (b) ten short-lived record-only apps a second. Five minutes each.
    func testRecordOnlyChurn() {
        do {
            let rig = TesterRig()
            var helpers: [UInt32] = [1]; var next: UInt32 = 1000
            rig.recordsOnly = [1]
            rig.engine.apply([rig.plan("recorder", helpers)])
            rig.run(2)
            let start = rig.counters, l0 = rig.listeners.count
            rig.run(300) { i in
                guard i % 2 == 0 else { return }
                helpers.append(next); rig.recordsOnly.insert(next); next += 1
                if helpers.count > 4 { helpers.remove(at: 1) }
                rig.engine.apply([rig.plan("recorder", helpers)])
            }
            let c = rig.counters
            say("one record-only app, 10 helpers a second, 5 min: listeners made \(rig.listeners.count - l0), lists set in place \(rig.listeners.reduce(0) { $0 + $1.sets }), taps \(start.tapCreate) -> \(c.tapCreate), calm \(c.calmCount)×")
            XCTAssertLessThanOrEqual(rig.listeners.count - l0, 2, "the listener is made again for process churn")
        }
        do {
            let rig = TesterRig()
            var live: [(UInt32, Int)] = []; var next: UInt32 = 1000; var i = 0; var worst = 0
            rig.run(300) { _ in
                i += 1
                if i % 2 == 0 { live.append((next, i)); rig.recordsOnly.insert(next); next += 1 }
                live.removeAll { i - $0.1 >= 6 }
                rig.engine.apply(live.map { rig.plan("pid:\($0.0)", [$0.0]) })
                if i % 20 == 0 { worst = max(worst, rig.counters.inWindow) }
            }
            let c = rig.counters
            say("ten short-lived record-only apps a second, 5 min: listeners made \(rig.listeners.count), taps made \(c.tapCreate), most in a minute \(worst) (limit 90), calm \(c.calmCount)×, long calm \(c.longCalmCount)×, in the hour \(c.inHour)")
            XCTAssertLessThanOrEqual(worst, 90 + 30, "the listener's churn passes the budget")
        }
    }
}

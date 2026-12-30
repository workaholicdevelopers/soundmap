@testable import SoundmapCore
import XCTest

/// Fix round 3 (25 Dec): what the controller owes the engine's rules. E1 at this level: after the engine was
/// stopped for a reason (the switch in Settings, quit, a repair under way) NOTHING the controller does by itself (its
/// timers, looks that come back, device and process changes) hands plans to the engine again. The fake engine
/// behaves like the real one here: it is halted by `stopAll` and counts every `apply` that arrives while halted.
@MainActor
final class Round3ControllerTests: XCTestCase {
    struct Rig { var c: SoundmapController; var audio: FakeAudioSystem; var engine: FakeEngine; var fx: DeskFixture; var repair: FakeRepairService }

    func rig(missingAudio: Bool = false) throws -> Rig {
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let audio = fx.makeAudioSystem(missingAudio: missingAudio)
        let engine = FakeEngine()
        let repair = FakeRepairService()
        let c = SoundmapController(audio: audio, displays: fx.makeDisplays(missingAudio: missingAudio), processInfo: fx.makeProcessInfo(),
                                   windows: FakeWindowList(), engine: engine, store: nil, repair: repair)
        var s = c.settings
        fx.applyNames(to: &s)
        c.settings = s
        c.repairSettleDelay = 0.2
        c.start(live: false)
        return Rig(c: c, audio: audio, engine: engine, fx: fx, repair: repair)
    }

    /// Everything that happens by itself in the app: the slow timer, a fresh look, apps starting and stopping,
    /// a speaker going and coming back.
    private func everythingThatHappensByItself(_ r: Rig) {
        let speaker = r.audio.deviceList.first { $0.isOutput }!
        for _ in 0..<3 {
            r.c.tickSlow()
            r.c.refresh()
            r.c.replan()
            let p = r.audio.processList
            if let last = p.last { r.audio.processList.removeLast(); r.audio.processList.append(last) }
            r.audio.unplug(speaker.uid)
            r.audio.plug(speaker)
            r.c.runDoctor()
        }
    }

    func testPerAppVolumeOffStaysOff() throws {
        let r = try rig()
        XCTAssertFalse(r.engine.plans.isEmpty)
        r.c.setEngineEnabled(false)
        XCTAssertEqual(r.engine.stopCount, 1)
        XCTAssertTrue(r.engine.halted)
        let applies = r.engine.applyCount
        everythingThatHappensByItself(r)
        XCTAssertEqual(r.engine.applyCount, applies, "nothing was handed to the engine while it is switched off")
        XCTAssertEqual(r.engine.appliesWhileHalted, 0)
        XCTAssertTrue(r.engine.plans.isEmpty)
        XCTAssertEqual(r.engine.stopCount, 1, "and it was stopped once, not again and again")
        // switched on again by the person: the routes come back, as for apps that start (not as wishes made by hand)
        r.c.setEngineEnabled(true)
        XCTAssertFalse(r.engine.plans.isEmpty)
        XCTAssertEqual(r.engine.userApplies, 0)
        XCTAssertEqual(r.engine.retryCount, 0)
    }

    func testAfterQuitNothingIsHandedToTheEngine() throws {
        let r = try rig()
        r.c.shutdown()
        XCTAssertEqual(r.c.engineHold, .quitting)
        XCTAssertTrue(r.engine.halted)
        let applies = r.engine.applyCount
        everythingThatHappensByItself(r)
        r.c.applyPlans(); r.c.applyPlans(byUser: true)
        XCTAssertEqual(r.engine.applyCount, applies, "nothing after 'releasing taps and quitting'")
    }

    func testWhileARepairRunsNothingIsHandedToTheEngine() throws {
        let r = try rig(missingAudio: true)
        r.c.runDoctor()
        XCTAssertTrue(r.c.doctor.needsRepair)
        r.c.repairNow()
        XCTAssertEqual(r.c.engineHold, .repairing)
        XCTAssertTrue(r.engine.halted)
        let applies = r.engine.applyCount
        everythingThatHappensByItself(r)
        XCTAssertEqual(r.engine.applyCount, applies, "no route is built while the sound service restarts")
        settle(3) { !r.c.repairing }
        XCTAssertNil(r.c.engineHold)
        XCTAssertGreaterThan(r.engine.applyCount, applies, "after the repair the routes are built again")
        XCTAssertFalse(r.engine.halted)
    }

    // MARK: E9: the AirPlay part could not be stopped or restarted

    /// The helper answers that nothing was restarted because the AirPlay part could not be stopped: the person reads
    /// the helper's plain line, Repair is not offered again, the helper is not asked again, and the screen the
    /// Repair was pressed for counts as "restarting did not help".
    func testAnAirPlayPartThatCouldNotBeStoppedEndsTheOfferOfRepair() throws {
        for (ok, line) in [(false, RestartSequence.nothingRestartedLine), (true, RestartSequence.airPlayStayedLine)] {
            let r = try rig(missingAudio: true)
            r.c.runDoctor()
            XCTAssertTrue(r.c.doctor.needsRepair)
            r.repair.scripted = (ok, line)
            r.c.repairNow()
            settle(3) { !r.c.repairing }
            XCTAssertEqual(r.c.lastRepairResult, line)
            XCTAssertEqual(r.c.airPlayStuckLine, line)
            XCTAssertEqual(r.c.repairBlockedText, line, "the button is off and says why")
            if ok {
                XCTAssertFalse(r.c.doctor.needsRepair, "no further Repair is offered for that screen")
                XCTAssertFalse(r.c.settings.restartDidNotHelp.isEmpty, "the sound service did restart: it counts as restarting did not help")
            } else {
                XCTAssertTrue(r.c.settings.restartDidNotHelp.isEmpty, "nothing was restarted: the screen is not marked as restart tried")
            }
            XCTAssertNil(r.c.engineHold); XCTAssertFalse(r.engine.halted, "the apps are carried again")
            let first = try XCTUnwrap(r.c.history.first?.text)
            XCTAssertTrue(first.contains("the AirPlay part of macOS"), first)
            XCTAssertFalse(first.lowercased().contains("coreaudiod"))
            // pressed again (a second window, a shortcut): the helper is not even asked
            let asked = r.repair.restarts + r.repair.refused
            r.repair.scripted = nil
            for _ in 0..<5 { r.c.repairNow() }
            settle(0.3)
            XCTAssertEqual(r.repair.restarts + r.repair.refused, asked)
            XCTAssertEqual(r.repair.restarts, ok ? 1 : 0)
        }
    }

    /// Someone else restarted the sound service: our object numbers are forgotten (not destroyed), then built again.
    func testAfterSomeoneElseRestartedTheSoundServiceTheEngineForgetsAndStartsAgain() throws {
        let r = try rig()
        let applies = r.engine.applyCount
        r.audio.onChange?(.serviceRestarted)
        settle(0.2)
        XCTAssertEqual(r.engine.serviceRestarts, 1)
        XCTAssertEqual(r.engine.stopCount, 0, "not stopAll: that would destroy by the old numbers")
        XCTAssertGreaterThan(r.engine.applyCount, applies)
        XCTAssertFalse(r.engine.halted)
        XCTAssertFalse(r.engine.plans.isEmpty)
    }

    /// While audio processes come and go all the time, Soundmap asks the sound service far less often (its own load
    /// was part of what tipped the service over); when they have settled, it looks as usual again.
    func testProcessChurnMakesSoundmapLookLessOften() throws {
        let r = try rig()
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        r.c.now = { clock }
        XCTAssertFalse(r.c.processChurn)
        XCTAssertEqual(r.c.gateway.processLookGap, 0.25)
        let template = try XCTUnwrap(r.audio.processList.first)
        // ten short-lived audio clients a second for three seconds
        for i in 0..<30 {
            clock = clock.addingTimeInterval(0.1)
            var p = template
            p.id = AudioObjectIDValue(9000 + i); p.pid = Int32(9000 + i); p.bundleID = "com.apple.Terminal"; p.isRunningOutput = false
            r.audio.processList.append(p)
            if i >= 3 { r.audio.processList.removeAll { $0.id == AudioObjectIDValue(9000 + i - 3) } }
        }
        XCTAssertTrue(r.c.processChurn, "seen as churn")
        XCTAssertEqual(r.c.gateway.processLookGap, 2, "one look every two seconds instead of four a second")
        // nothing changes for eleven seconds
        for _ in 0..<6 { clock = clock.addingTimeInterval(2); r.c.tickSlow() }
        XCTAssertFalse(r.c.processChurn)
        XCTAssertEqual(r.c.gateway.processLookGap, 0.25)
    }

    /// Round 3b (the edges tester's note): an app that only records showed under "Playing now". The engine says which
    /// apps it only listens to; they are not in that list, and they are back the moment they do play.
    func testAnAppThatOnlyRecordsIsNotUnderPlayingNow() throws {
        let r = try rig()
        let app = try XCTUnwrap(r.c.playingApps.first)
        let others = r.c.playingApps.count - 1
        r.engine.scriptedRecordingOnly = [app.bundleID]
        XCTAssertFalse(r.c.playingApps.contains { $0.bundleID == app.bundleID })
        XCTAssertEqual(r.c.playingApps.count, others)
        r.engine.scriptedRecordingOnly = []
        XCTAssertTrue(r.c.playingApps.contains { $0.bundleID == app.bundleID })
    }

    /// An app that is set aside: one plain line in History and for the app's row, with the time in the Mac's own
    /// format; gone again when Soundmap carries the app again.
    func testSetAsideIsSaidInPlainWords() throws {
        let r = try rig()
        let app = try XCTUnwrap(r.c.playingApps.first)
        let until = Date().addingTimeInterval(300)
        r.engine.onNotice?(.setAside(bundleID: app.bundleID, until: until, reason: .helpers))
        settle(0.2) { r.c.routeStatus[app.bundleID] != nil }
        XCTAssertEqual(r.c.routeStatus[app.bundleID]?.until, until)
        let line = try XCTUnwrap(r.c.setAsideLine(app.bundleID))
        XCTAssertTrue(line.hasPrefix("\(app.name) starts many short helper programs. Soundmap cannot hold its sound steadily, so it is leaving \(app.name) alone until "), line)
        XCTAssertEqual(r.c.setAsideApps().map(\.id), [app.bundleID])
        let first = try XCTUnwrap(r.c.history.first?.text)
        XCTAssertTrue(first.contains("starts many short helper programs") && first.contains("plays by itself until then"), first)
        XCTAssertFalse(first.lowercased().contains("coreaudiod")); XCTAssertFalse(first.lowercased().contains(" tap"))
        r.engine.onNotice?(.setAside(bundleID: "pid:1", until: until, reason: .unsteady))
        r.engine.onNotice?(.setAside(bundleID: "pid:2", until: until, reason: .cannotBuild))
        settle(0.2) { r.c.routeStatus.count == 3 }
        XCTAssertEqual(r.c.routeStatus.count, 3)
        r.engine.onNotice?(.backFromAside(bundleID: app.bundleID))
        settle(0.2) { r.c.routeStatus[app.bundleID] == nil }
        XCTAssertNil(r.c.routeStatus[app.bundleID])
        XCTAssertTrue(r.c.history.first?.text.contains("carrying") ?? false)
    }
}

import SoundmapCore
import XCTest

/// Controller behaviour on the demo-desk fixture with fakes (no audio hardware touched).
@MainActor
final class ControllerTests: XCTestCase {
    let desk = "22220234-0000-0000-0F20-010380341D78"     // Desk speakers (lower Samsung)
    let tv = "22220356-0000-0000-2722-0103805F3678"
    let headset = "AppleUSBAudioEngine:DEMO:USB Headset:DEMO0001:1"
    let macSpeaker = "BuiltInSpeakerDevice"

    struct Rig { var c: SoundmapController; var audio: FakeAudioSystem; var engine: FakeEngine; var windows: FakeWindowList; var fx: DeskFixture; var repair: FakeRepairService }

    func rig(missingAudio: Bool = false, configure: (inout SoundmapSettings) -> Void = { _ in }) throws -> Rig {
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let audio = fx.makeAudioSystem(missingAudio: missingAudio)
        let engine = FakeEngine()
        let win = FakeWindowList()
        let repair = FakeRepairService()
        let c = SoundmapController(audio: audio, displays: fx.makeDisplays(missingAudio: missingAudio), processInfo: fx.makeProcessInfo(),
                                   windows: win, engine: engine, store: nil, repair: repair)
        var s = c.settings
        fx.applyNames(to: &s)
        configure(&s)
        c.settings = s
        c.start(live: false)
        return Rig(c: c, audio: audio, engine: engine, windows: win, fx: fx, repair: repair)
    }

    func testPlayingAppsAndRoutes() throws {
        let r = try rig { $0.duckingEnabled = false }
        XCTAssertEqual(Set(r.c.playingApps.map(\.bundleID)).count, r.fx.apps.filter(\.playing).count)
        XCTAssertEqual(r.c.router.outputs(for: "com.apple.Safari").uids, [tv])
        XCTAssertEqual(r.c.router.outputs(for: "com.apple.Music").reason, .pinned)
        // engine got one plan per playing app, with the boost carried through
        XCTAssertEqual(r.engine.plans["com.apple.Safari"]?.outputUIDs, [tv])
        XCTAssertGreaterThan(r.engine.plans["com.apple.Safari"]?.gain ?? 0, 1.0)
    }

    /// Fix round 1: a route the engine watchdog finds silent turns the Doctor amber, and its repair is written down.
    func testWatchdogProblemsReachTheDoctorAndHistory() throws {
        let r = try rig { $0.duckingEnabled = false }
        XCTAssertTrue(r.c.doctor.ok)
        r.engine.problems["com.apple.Safari"] = "went silent although it was still playing"
        r.c.routeEvent(RouteEvent(bundleID: "com.apple.Safari", problem: "went silent although it was still playing", fixed: false))
        XCTAssertFalse(r.c.doctor.ok)
        let issue = r.c.doctor.issues.first { $0.kind == .appSound }
        XCTAssertTrue(issue?.title.hasSuffix("Safari has no sound right now") ?? false, issue?.title ?? "no issue")
        // fixed
        r.engine.problems = [:]
        r.c.routeEvent(RouteEvent(bundleID: "com.apple.Safari", problem: "went silent although it was still playing", fixed: true))
        XCTAssertTrue(r.c.doctor.ok)
        XCTAssertTrue(r.c.doctor.checks.contains { $0.id == "apps" && $0.detail.contains("Safari lost its sound") })
        XCTAssertTrue(r.c.history.first?.text.contains("set it up again") ?? false)
    }

    /// Fix round 2: 149 repairs left the Doctor green. Repeats within an hour are an issue with a count, and the
    /// history keeps one line per kind of loss with a count instead of filling up.
    func testRepeatedLossesAreAnIssueAndOneHistoryLine() throws {
        let r = try rig { $0.duckingEnabled = false }
        let before = r.c.history.count
        let problem = "went silent although it was still playing"
        r.c.routeEvent(RouteEvent(bundleID: "com.apple.Safari", problem: problem, fixed: true))
        r.c.routeEvent(RouteEvent(bundleID: "com.apple.Safari", problem: problem, fixed: true))
        XCTAssertTrue(r.c.doctor.ok, "two losses are a note, not an issue")
        XCTAssertTrue(r.c.doctor.checks.contains { $0.id == "apps" && $0.detail.contains("twice") })
        for _ in 0..<3 { r.c.routeEvent(RouteEvent(bundleID: "com.apple.Safari", problem: problem, fixed: true)) }
        XCTAssertFalse(r.c.doctor.ok)
        let issue = try XCTUnwrap(r.c.doctor.issues.first { $0.kind == .appSound })
        XCTAssertTrue(issue.title.hasSuffix("Safari lost its sound 5 times in the last hour"), issue.title)
        XCTAssertEqual(r.c.doctor.summary, issue.title)
        // one history line with a count
        XCTAssertEqual(r.c.history.count, before + 1)
        XCTAssertEqual(r.c.history.first?.count, 5)
        // a different app gets its own line
        r.c.routeEvent(RouteEvent(bundleID: "com.apple.Music", problem: problem, fixed: true))
        XCTAssertEqual(r.c.history.count, before + 2)
        XCTAssertNil(r.c.history.first?.count)
    }

    /// Fix round 3 (R3-2): three real losses repaired by rebuilding the route are three counted repairs, whether the
    /// sound is heard back on the new route or not, and Sound Doctor shows "3 times". In round 3 the third repair was
    /// never confirmed (the new route's counters wiped the claim) and the Doctor said "twice".
    func testEveryRebuildRepairIsCountedAndReachesTheDoctor() throws {
        let r = try rig { $0.duckingEnabled = false }
        var ledger = RepairLedger()
        let b = "com.apple.Safari", problem = "went silent when the Mac was briefly too busy"
        var t = Date().addingTimeInterval(-200)   // the Doctor only counts losses that already happened
        func send(_ e: RouteEvent?) { if let e { r.c.routeEvent(e) } }
        // 1: rebuilt, the new route has sound 0.7 s later
        send(ledger.begin(b, problem: problem, at: t)); ledger.routeBuilt(b)
        XCTAssertNil(ledger.observe(b, freshSound: false, at: t + 0.3))
        send(ledger.observe(b, freshSound: true, at: t + 0.7))
        // 2: sound arrives before the new route exists (the old one's last buffers): not a confirmation yet
        t += 35
        send(ledger.begin(b, problem: problem, at: t))
        XCTAssertNil(ledger.observe(b, freshSound: true, at: t + 0.1))
        ledger.routeBuilt(b)
        send(ledger.observe(b, freshSound: true, at: t + 0.8))
        XCTAssertTrue(r.c.doctor.ok, "two losses are a note")
        // 3: rebuilt, but the app is never heard back (it stopped): counted after the timeout
        t += 35
        send(ledger.begin(b, problem: problem, at: t)); ledger.routeBuilt(b)
        XCTAssertTrue(ledger.expire(now: t + 2, live: [b]).isEmpty)
        for e in ledger.expire(now: t + RepairLedger.confirmWithin, live: [b]) { r.c.routeEvent(e) }
        XCTAssertEqual(ledger.openCount, 0)
        let issue = try XCTUnwrap(r.c.doctor.issues.first { $0.kind == .appSound })
        XCTAssertTrue(issue.title.hasSuffix("lost its sound 3 times in the last hour"), issue.title)
        XCTAssertEqual(r.c.history.first?.count, 3)
        // a repair started while another is still open counts the open one at once
        var l2 = RepairLedger()
        XCTAssertNil(l2.begin(b, problem: problem, at: t))
        XCTAssertNotNil(l2.begin(b, problem: problem, at: t + 1))
        // an app that went away with a repair open is counted too
        XCTAssertEqual(l2.expire(now: t + 2, live: []).count, 1)
    }

    /// Round 4: the repaired losses of the last hour are saved, so the Doctor's "3 times in the last hour" survives a
    /// restart of Soundmap; losses older than an hour are dropped from the file.
    func testRepairCountSurvivesARestartWithinTheHour() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("soundmap-repairs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        func controller() -> SoundmapController {
            let c = SoundmapController(audio: fx.makeAudioSystem(missingAudio: false), displays: fx.makeDisplays(missingAudio: false),
                                       processInfo: fx.makeProcessInfo(), windows: FakeWindowList(), engine: FakeEngine(),
                                       store: SettingsStore(folder: dir), repair: FakeRepairService())
            var s = c.settings; s.duckingEnabled = false; s.onboardingDone = true; c.settings = s
            c.start(live: false)
            return c
        }
        let b = "com.apple.Safari", problem = "went silent when the Mac was briefly too busy"
        let first = controller()
        // one loss 2 hours ago (too old to count), then three in the last 20 minutes
        for ago in [7200.0, 1200, 900, 600] {
            first.routeEvent(RouteEvent(bundleID: b, problem: problem, fixed: true, date: Date().addingTimeInterval(-ago)))
        }
        XCTAssertTrue(first.doctor.issues.contains { $0.title.hasSuffix("lost its sound 3 times in the last hour") })
        XCTAssertEqual(SettingsStore(folder: dir).loadRepairs().count, 3, "only the last hour is kept on disk")

        // Soundmap restarts: the count is still there
        let second = controller()
        second.runDoctor()
        let issue = try XCTUnwrap(second.doctor.issues.first { $0.kind == .appSound }, "Doctor warning after a restart")
        XCTAssertTrue(issue.title.hasSuffix("lost its sound 3 times in the last hour"), issue.title)

        // an hour later the old losses are gone from the file
        XCTAssertTrue(SettingsStore(folder: dir).loadRepairs(now: Date().addingTimeInterval(3600)).isEmpty)
        second.resetEverything()
        XCTAssertTrue(SettingsStore(folder: dir).loadRepairs().isEmpty)
    }

    /// Fix round 2: a tap woken within a fraction of a second after the Mac stalled is a blip: one history line with a
    /// count, never a Doctor issue.
    func testQuickWakesAreHistoryNotIssues() throws {
        let r = try rig { $0.duckingEnabled = false }
        let before = r.c.history.count
        for _ in 0..<6 {
            r.c.routeEvent(RouteEvent(bundleID: "com.apple.Safari", problem: "went silent when the Mac was briefly too busy", fixed: true, quick: true))
        }
        XCTAssertTrue(r.c.doctor.ok)
        XCTAssertEqual(r.c.history.count, before + 1)
        XCTAssertEqual(r.c.history.first?.count, 6)
        XCTAssertTrue(r.c.history.first?.text.contains("brought it straight back") ?? false)
    }

    /// Fix round 2: a Multi-Output Device was labelled "Aggregate".
    func testMultiOutputDevicesAreCalledMultiOutput() {
        var d = AudioDevice(id: 77, uid: "multi-1", name: "Desk + Phones", transport: .aggregate, outputChannels: 2)
        XCTAssertEqual(d.typeLabel, "Aggregate")
        d.isMultiOutput = true
        XCTAssertEqual(d.typeLabel, "Multi-Output")
    }

    /// Fix round 1: picking a device in the output menu never reorders the list under the pointer.
    func testOutputOrderDoesNotChangeWhenAnAppMoves() throws {
        let r = try rig { $0.duckingEnabled = false }
        let before = r.c.outputRows.map(\.uid)
        r.c.setOutputs("com.apple.Safari", [before.last!])
        XCTAssertEqual(r.c.outputRows.map(\.uid), before)
        r.c.setOutputs("com.apple.Safari", [before.first!])
        XCTAssertEqual(r.c.outputRows.map(\.uid), before)
    }

    func testMuteAndSolo() throws {
        let r = try rig { $0.duckingEnabled = false }
        r.c.setMuted("com.apple.Safari", true)
        XCTAssertEqual(r.engine.plans["com.apple.Safari"]?.gain, 0)
        r.c.setMuted("com.apple.Safari", false)
        r.c.toggleSolo("com.apple.Music")
        XCTAssertEqual(r.engine.plans["com.apple.Safari"]?.gain, 0)
        XCTAssertGreaterThan(r.engine.plans["com.apple.Music"]?.gain ?? 0, 0)
    }

    func testDuckingDuringCall() throws {
        let r = try rig { $0.callApps = ["com.apple.FaceTime"] }   // FaceTime is playing in the fixture, so other apps are ducked
        XCTAssertTrue(r.c.ducked.contains("com.apple.Music"))
        XCTAssertFalse(r.c.ducked.contains("com.apple.FaceTime"))
        let music = r.c.router.effectiveGain(for: "com.apple.Music")
        XCTAssertEqual(music, 0.64 * 0.72 * 0.30, accuracy: 0.01)
        // call ends
        r.audio.processList.removeAll { $0.bundleID == "com.apple.FaceTime" }
        XCTAssertTrue(r.c.ducked.isEmpty)
        XCTAssertTrue(r.c.history.first?.text.contains("call ended") ?? false)
    }

    func testOutputDisappearsFallsBackAndComesBack() throws {
        let r = try rig { $0.preferredOutputOrder = [self.desk, self.macSpeaker] }
        let deskDevice = r.audio.deviceList.first { $0.uid == desk }!
        XCTAssertEqual(r.c.mainOutputUID, desk)
        XCTAssertEqual(r.engine.deviceChanges, 0)
        let appliesBefore = r.engine.applyCount
        r.audio.unplug(desk)
        XCTAssertGreaterThanOrEqual(r.engine.appliesAtDeviceChange, appliesBefore)
        XCTAssertEqual(r.audio.defaultOutputUID(), macSpeaker)
        XCTAssertTrue(r.c.history.prefix(3).contains { $0.text.contains("dropped out") }, r.c.history.first?.text ?? "")
        // part 2 (1d): the engine was told about the device change BEFORE the plans that follow from it, so it can
        // gather them into one build per app
        XCTAssertGreaterThan(r.engine.deviceChanges, 0)
        XCTAssertLessThan(r.engine.appliesAtDeviceChange, r.engine.applyCount, "told first, plans after")
        // Music was pinned to the desk speakers: it plays on the fallback meanwhile
        XCTAssertEqual(r.c.router.outputs(for: "com.apple.Music").uids, [macSpeaker])
        r.audio.plug(deskDevice)
        XCTAssertEqual(r.audio.defaultOutputUID(), desk)
        XCTAssertTrue(r.c.history.prefix(3).contains { $0.text.contains("came back") })
        XCTAssertEqual(r.c.router.outputs(for: "com.apple.Music").uids, [desk])
    }

    func testTimeWindowAndDeviceConnectTriggers() throws {
        var clock = Calendar.current.date(bySettingHour: 22, minute: 50, second: 0, of: Date())!
        let r = try rig {
            if let i = $0.scenes.firstIndex(where: { $0.id == "night" }) { $0.scenes[i].autoEnabled = true }
            if let i = $0.scenes.firstIndex(where: { $0.id == "movie" }) {
                $0.scenes[i].autoEnabled = true
                $0.scenes[i].triggers = [.deviceConnects(uid: self.tv)]
            }
        }
        r.c.now = { clock }
        r.c.checkTimeTriggers()
        XCTAssertNil(r.c.settings.activeSceneID, "22:50 is outside 23:00-07:00, and no scene is active on a first run")
        clock = clock.addingTimeInterval(15 * 60)          // 23:05
        r.c.checkTimeTriggers()
        XCTAssertEqual(r.c.settings.activeSceneID, "night")
        XCTAssertTrue(r.c.history.first?.text.contains("23:05") ?? false, r.c.history.first?.text ?? "")
        // the TV is unplugged and plugged back in -> Movie switches on by itself
        let tvDevice = r.audio.deviceList.first { $0.uid == tv }!
        r.audio.unplug(tv)
        r.audio.plug(tvDevice)
        XCTAssertEqual(r.c.settings.activeSceneID, "movie")
    }

    func testMovieSceneSendsEverythingToTV() throws {
        let r = try rig()
        r.c.activateScene("movie")
        XCTAssertEqual(r.c.settings.activeSceneID, "movie")
        for a in r.c.playingApps where !a.pinned { XCTAssertEqual(a.outputs, [tv], a.bundleID) }
        r.c.activateScene("work")
        XCTAssertEqual(r.c.settings.masterVolume, 0.72, accuracy: 0.001)
    }

    func testSaveCurrentAsScene() throws {
        let r = try rig()
        r.c.setVolume("com.apple.Chess", 0.2)
        let s = r.c.saveCurrentAsScene(name: "Quiet chess")
        r.c.setVolume("com.apple.Chess", 0.9)
        r.c.activateScene(s.id)
        XCTAssertEqual(r.c.settings.app("com.apple.Chess").volume, 0.2, accuracy: 0.001)
    }

    func testFollowWindowNeedsTwoSightingsAndSkipsPinned() throws {
        let r = try rig()
        r.c.setFollowWindow(true)
        let tvDisplay = r.fx.displays[3]
        let lower = r.fx.displays[1]
        // Chrome's window on the TV, Music's (pinned) window on the TV too
        let chromePID = r.fx.apps.first { $0.bundleID == "com.google.Chrome" }!.pid
        let musicPID = r.fx.apps.first { $0.bundleID == "com.apple.Music" }!.pid
        func win(_ pid: Int32, _ d: DisplayInfo) -> WindowInfo {
            WindowInfo(windowID: UInt32(pid), pid: pid, bounds: Rect(x: d.frame.x + 50, y: d.frame.y + 50, width: 800, height: 600), order: 0)
        }
        // first sighting is adopted quietly (Chrome's window starts on the lower Samsung)
        r.windows.list = [win(chromePID, lower), win(musicPID, tvDisplay)]
        r.c.runFollowPass()
        XCTAssertEqual(r.c.router.outputs(for: "com.google.Chrome").uids, [desk])
        // window moves to the TV: one sighting is not enough, two are
        r.windows.list = [win(chromePID, tvDisplay), win(musicPID, tvDisplay)]
        r.c.runFollowPass()
        XCTAssertEqual(r.c.router.outputs(for: "com.google.Chrome").uids, [desk], "one sighting is not enough")
        r.c.runFollowPass()
        XCTAssertEqual(r.c.router.outputs(for: "com.google.Chrome").uids, [tv])
        XCTAssertEqual(r.c.router.outputs(for: "com.google.Chrome").reason, .followsWindow)
        XCTAssertEqual(r.c.router.outputs(for: "com.apple.Music").uids, [desk], "pinned apps never follow")
        XCTAssertTrue(r.c.history.first?.text.contains("Chrome") ?? false, r.c.history.first?.text ?? "")
        // the window moves to the Lenovo: sound follows to the Lenovo's own speakers
        r.windows.list = [win(chromePID, r.fx.displays[0]), win(musicPID, tvDisplay)]
        r.c.runFollowPass(); r.c.runFollowPass()
        XCTAssertFalse(r.c.router.outputs(for: "com.google.Chrome").uids.isEmpty)
    }

    func testDoctorFindsMissingScreenAndRepairs() throws {
        let r = try rig(missingAudio: true)
        XCTAssertFalse(r.c.doctor.ok)
        XCTAssertEqual(r.c.doctor.screensWithSound, 3)
        XCTAssertEqual(r.c.doctor.screensExpected, 4)
        let issue = try XCTUnwrap(r.c.doctor.issues.first)
        XCTAssertTrue(issue.title.contains("Samsung (lower)"), issue.title)
        XCTAssertTrue(issue.detail.contains("same serial number"))
        XCTAssertTrue(issue.repairable)
        r.c.repairNow()
        XCTAssertEqual(r.repair.restarts, 1)
    }

    func testDoctorHealthyDesk() throws {
        let r = try rig()
        XCTAssertTrue(r.c.doctor.ok, r.c.doctor.issues.map(\.title).joined(separator: "; "))
        XCTAssertEqual(r.c.doctor.summary, "All 4 screens have sound")
    }

    func testFriendlyNamesAndSubtitles() throws {
        let r = try rig()
        XCTAssertEqual(r.c.deviceName(desk), "Desk speakers")
        XCTAssertEqual(r.c.deviceSubtitle(desk), "via Samsung (lower) · HDMI")
        XCTAssertEqual(r.c.deviceSubtitle(tv), "Smart TV · 5.1 · HDMI")
        XCTAssertEqual(r.c.externalScreens.count, 4)
    }
}

@MainActor
final class SceneTriggerTests: XCTestCase {
    func testAppStartTriggersMeetingAndNightLimiter() throws {
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let audio = fx.makeAudioSystem()
        let engine = FakeEngine()
        let c = SoundmapController(audio: audio, displays: fx.makeDisplays(), processInfo: fx.makeProcessInfo(), windows: FakeWindowList(),
                                   engine: engine, store: nil, repair: FakeRepairService())
        var s = c.settings; fx.applyNames(to: &s); c.settings = s
        c.start(live: false)
        XCTAssertNil(c.settings.activeSceneID, "no scene shows Active before one is applied")
        // Zoom starts playing -> Meeting switches on by itself, headset becomes the main output
        audio.processList.append(AudioProcess(id: 900, pid: 4242, bundleID: "us.zoom.xos", isRunningOutput: true))
        XCTAssertEqual(c.settings.activeSceneID, "meeting")
        XCTAssertEqual(audio.defaultOutputUID(), "AppleUSBAudioEngine:DEMO:USB Headset:DEMO0001:1")
        XCTAssertTrue(c.history.contains { $0.text.contains("Meeting") })
        // Night: quiet limiter on every route
        c.activateScene("night")
        XCTAssertTrue(engine.plans.values.allSatisfy { $0.limiterCeiling < 0.5 })
        XCTAssertEqual(c.settings.masterVolume, 0.4, accuracy: 0.001)
    }
}

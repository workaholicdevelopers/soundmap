import AppKit
@testable import SoundmapCore
@testable import SoundmapUI
import SwiftUI
import XCTest

/// The main thread never waits on the Mac's sound service.
///
/// 22 Dec: the main thread asked the sound service about every process 4 times a second (41–72 ms each).
/// 23 Dec: the sound service stopped answering and the main thread, still asking it for devices and defaults and
/// doing all engine work, hung with it. Fix round 24 Dec (section D): every look runs on the gateway's queue, the
/// engine on its own queue, and these tests keep it that way, with fakes only.
@MainActor
final class MainThreadTests: XCTestCase {
    let desk = "22220234-0000-0000-0F20-010380341D78"
    let macSpeaker = "BuiltInSpeakerDevice"
    let headset = "AppleUSBAudioEngine:DEMO:USB Headset:DEMO0001:1"

    struct Rig {
        var c: SoundmapController; var audio: SlowAudio; var engine: GatedEngine; var front: EngineFront
        var displays: FakeDisplays; var pulse: FakePulse; var fx: DeskFixture; var repair: FakeRepairService
    }

    /// The demo desk on a sound system that takes its time, the engine behind its front, everything live.
    func rig() throws -> Rig {
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let audio = SlowAudio(fx.makeAudioSystem())
        let engine = GatedEngine()
        let front = EngineFront(engine)
        let displays = fx.makeDisplays()
        let pulse = FakePulse()
        let repair = FakeRepairService()
        let c = SoundmapController(audio: audio, displays: displays, processInfo: fx.makeProcessInfo(), windows: FakeWindowList(),
                                   engine: front, store: nil, repair: repair, pulse: pulse)
        var s = c.settings
        fx.applyNames(to: &s)
        s.duckingEnabled = false
        c.settings = s
        c.shutdownWait = 0.2
        addTeardownBlock { audio.gate.open(); engine.gate.open() }
        return Rig(c: c, audio: audio, engine: engine, front: front, displays: displays, pulse: pulse, fx: fx, repair: repair)
    }

    /// A 50 ms heartbeat on the main run loop; `gaps` are the times between beats in ms.
    final class Heartbeat {
        var gaps: [Double] = []
        private var last = Date()
        private var timer: Timer?
        func start() {
            last = Date()
            let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                guard let self else { return }
                let n = Date(); self.gaps.append(n.timeIntervalSince(self.last) * 1000); self.last = n
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
        func stop() { timer?.invalidate() }
        var worst: Double { gaps.max() ?? 0 }
    }

    /// An offscreen panel: built, laid out and thrown away again (never shown).
    func openAndClosePanel(_ c: SoundmapController) {
        let host = NSHostingView(rootView: PanelView(controller: c).themed().environment(\.colorScheme, .dark))
        let win = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 400, height: 600), styleMask: [.borderless], backing: .buffered, defer: true)
        win.contentView = host
        host.layoutSubtreeIfNeeded()
        _ = host.fittingSize
        win.contentView = nil
    }

    // MARK: D3

    /// The proof for D3: a sound system AND an engine in which every call waits (up to 30 s), a 50 ms heartbeat on
    /// the main thread, and through it: the panel opened and closed, sliders moved, outputs picked, a device change,
    /// a display change, the microphone muted, a repair asked for, and quitting. No gap over 250 ms.
    func testMainThreadNeverWaitsWhenTheSoundServiceDoesNotAnswer() throws {
        let r = try rig()
        r.c.start(live: true)
        settle(5) { r.c.gateway.snapshot.loaded && r.engine.applies > 0 }
        XCTAssertTrue(r.c.gateway.snapshot.loaded, "the first look came back")
        XCTAssertFalse(r.c.playingApps.isEmpty)
        let app = try XCTUnwrap(r.c.playingApps.first?.bundleID)
        // SwiftUI's own first-time work (fonts, icons, layout caches) is not what is measured here
        openAndClosePanel(r.c); openAndClosePanel(r.c)
        settle(0.3)

        // from here on nothing answers: every call into the sound system and into the engine waits
        r.audio.gate.close()
        r.engine.gate.close()
        let beat = Heartbeat()
        beat.start()
        let appliesBefore = r.engine.applies
        var step = 0
        let end = Date().addingTimeInterval(6)
        while Date() < end {
            step += 1
            switch step % 12 {
            case 0: openAndClosePanel(r.c)
            case 1: r.c.setMaster(Double(step % 100) / 100)
            case 2: r.c.setVolume(app, Double(step % 40) / 10)
            case 3: r.audio.unplug(step % 24 == 3 ? headset : macSpeaker)                // a device change
            case 4: r.displays.list = Array(r.displays.list.reversed())                   // a display change
            case 5: r.c.setOutputs(app, [desk])
            case 6: r.c.setMainOutput(desk)
            case 7: r.c.setMicMuted(step % 24 == 7)
            case 8: r.c.refresh(); r.c.checkAgain(); r.c.runDoctor()
            case 9: r.c.toggleMute(app); r.c.setEngineEnabled(step % 24 == 9); r.c.retryEngine()
            case 10: r.audio.setProcesses([]); r.audio.fire(.serviceRestarted)
            default: _ = r.c.debugState(); _ = r.c.outputRows; _ = r.c.playingApps
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        beat.stop()
        // quitting while nothing answers is bounded too: it gives the engine `shutdownWait` (0.2 s here, 2 s in the
        // app) to let go, then leaves the rest to the guardian
        let q = Date()
        r.c.shutdown()
        let quit = Date().timeIntervalSince(q) * 1000

        let line = String(format: "D3 heartbeat: %d beats, worst gap %.0f ms, %d steps, quit %.0f ms, calls waiting: sound %d engine %d",
                          beat.gaps.count, beat.worst, step, quit, r.audio.gate.waiting, r.engine.gate.waiting)
        print(line)
        try? line.write(toFile: NSTemporaryDirectory() + "soundmap-fix24-d3.txt", atomically: true, encoding: .utf8)
        XCTAssertGreaterThan(beat.gaps.count, 80, line)
        XCTAssertLessThan(beat.worst, 250, line)
        XCTAssertLessThan(quit, 300, "quit does not wait for an engine that cannot let go: " + line)
        XCTAssertGreaterThan(r.audio.gate.waiting + r.engine.gate.waiting, 0, "calls really were held back: " + line)
        XCTAssertEqual(r.engine.applies, appliesBefore, "the engine really was stuck")
        XCTAssertEqual(r.audio.mainThreadCalls, 0, "no call into the sound system on the main thread")
        XCTAssertEqual(r.engine.mainThreadCalls, 0, "no call into the engine on the main thread")
    }

    // MARK: D1: nothing on the main thread, also when everything answers

    func testNoSoundSystemOrEngineCallOnTheMainThread() throws {
        let r = try rig()
        r.c.start(live: true)
        settle(5) { r.c.gateway.snapshot.loaded }
        let app = try XCTUnwrap(r.c.playingApps.first?.bundleID)
        for i in 0..<40 {
            r.c.setVolume(app, Double(i % 20) / 10); r.c.setMaster(Double(i % 10) / 10)
            if i == 5 { r.c.setMainOutput(desk) }
            if i == 10 { r.c.setMicMuted(true) }
            if i == 15 { r.audio.unplug(macSpeaker) }
            if i == 20 { r.c.setMicMuted(false); r.c.activateScene("movie") }
            if i == 25 { r.c.setOutputs(app, [desk]); r.c.runFollowPass() }
            if i == 30 { r.c.repairNow() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        settle(1)
        r.c.shutdown()
        XCTAssertGreaterThan(r.audio.calls, 30)
        XCTAssertGreaterThan(r.engine.applies, 3)
        XCTAssertGreaterThan(r.engine.ticks, 10, "the engine ticks itself on its own queue")
        XCTAssertEqual(r.audio.mainThreadCalls, 0)
        XCTAssertEqual(r.engine.mainThreadCalls, 0)
    }

    // MARK: the controller on a sound system that answers later

    func testDeviceLossAndReturnWithLateAnswers() throws {
        let r = try rig()
        r.c.settings.preferredOutputOrder = [desk, macSpeaker]
        r.c.start(live: true)
        settle(5) { r.c.gateway.snapshot.loaded }
        XCTAssertEqual(r.c.systemDefaultUID, desk)
        let deskDevice = try XCTUnwrap(r.fx.devices.first { $0.uid == desk })
        r.audio.unplug(desk)
        // the fake's own default moves to the first output left; Soundmap must move it to the backup speaker
        settle(5) { r.audio.currentDefaultOutput == self.macSpeaker && r.c.history.contains { $0.text.contains("dropped out") } }
        XCTAssertEqual(r.audio.currentDefaultOutput, macSpeaker)
        XCTAssertTrue(r.c.history.contains { $0.text.contains("dropped out") })
        XCTAssertFalse(r.c.outputDevices.contains { $0.uid == desk })
        r.audio.plug(deskDevice)
        settle(5) { r.audio.currentDefaultOutput == self.desk }
        XCTAssertEqual(r.audio.currentDefaultOutput, desk, "back on the preferred output")
        XCTAssertTrue(r.c.history.contains { $0.text.contains("came back") })
        settle(0.3)
        XCTAssertEqual(r.c.systemDefaultUID, desk)
        r.c.shutdown()
        XCTAssertEqual(r.audio.mainThreadCalls, 0)
    }

    func testMicMuteWithLateAnswers() throws {
        let r = try rig()
        r.c.start(live: true)
        settle(5) { r.c.gateway.snapshot.loaded }
        let mic = try XCTUnwrap(r.c.inputUID)
        var badge: [Bool] = []
        r.c.onMicMuteChange = { badge.append($0) }
        r.c.setMicMuted(true)
        XCTAssertFalse(r.c.micMuted, "the badge waits for the answer")
        settle(3) { r.c.micMuted }
        XCTAssertTrue(r.c.micMuted)
        XCTAssertTrue(r.audio.isMuted(mic))
        r.c.setMicMuted(false)
        settle(3) { !r.audio.isMuted(mic) }
        XCTAssertFalse(r.audio.isMuted(mic))
        XCTAssertEqual(badge, [true, false])
        r.c.shutdown()
    }

    /// Looks never pile up: while one is on its way, further requests are merged into the next.
    func testLooksDoNotPileUp() throws {
        let r = try rig()
        r.c.start(live: true)
        settle(5) { r.c.gateway.snapshot.loaded }
        r.audio.gate.close()
        let started = r.c.gateway.looksStarted
        for _ in 0..<500 { r.c.refresh(); r.audio.fire(.processes); r.audio.fire(.devices) }
        settle(0.5)
        XCTAssertLessThanOrEqual(r.c.gateway.looksStarted - started, 1, "one look waits; 1500 requests are merged behind it")
        XCTAssertLessThanOrEqual(r.audio.gate.waiting, 1)
        r.audio.gate.open()
        settle(3) { r.c.gateway.looksFinished == r.c.gateway.looksStarted }
        XCTAssertLessThanOrEqual(r.c.gateway.looksStarted - started, 3, "and they are answered by one or two looks afterwards")
        r.c.shutdown()
    }

    /// A look that waited on the sound service is thrown away and asked again (found in the VM: questions that were on
    /// their way when the service froze come back as "nothing there", which would read as every speaker unplugged).
    func testALookThatWaitedOnTheSoundServiceIsNotUsed() throws {
        let r = try rig()
        r.c.gateway.staleAfter = 0.3
        r.c.start(live: true)
        settle(5) { r.c.gateway.snapshot.loaded }
        let devices = r.c.outputDevices.count
        XCTAssertGreaterThan(devices, 3)
        let history = r.c.history.count
        // the service freezes; a look is on its way; while it waits every device "goes away" in the answers
        r.audio.gate.close()
        r.audio.fire(.devices)
        settle(0.2)
        r.audio.unplugEverythingQuietly()
        settle(0.5)
        r.audio.restoreQuietly()
        r.audio.gate.open()
        settle(3) { r.c.gateway.looksDiscarded >= 1 && r.c.gateway.looksFinished >= 2 }
        XCTAssertGreaterThanOrEqual(r.c.gateway.looksDiscarded, 1, "the look that waited was not used")
        settle(0.5)
        XCTAssertEqual(r.c.outputDevices.count, devices, "nothing was taken for unplugged")
        XCTAssertFalse(r.c.history.dropFirst(0).prefix(r.c.history.count - history).contains { $0.text.contains("dropped out") })
        XCTAssertEqual(r.audio.currentDefaultOutput, desk, "and the default output was not moved")
        r.c.shutdown()
    }

    // MARK: the engine front

    func testFrontNeverWaitsAndKeepsOrder() {
        let engine = GatedEngine()
        let front = EngineFront(engine, ticking: false)
        engine.gate.close()
        let t = Date()
        for i in 0..<200 { front.apply([RoutePlan(bundleID: "a", processObjectIDs: [1], outputUIDs: ["x"], gain: Double(i))], byUser: false) }
        front.stopAll()
        front.apply([RoutePlan(bundleID: "b", processObjectIDs: [2], outputUIDs: ["x"], gain: 1)], byUser: true)
        front.retry()
        _ = front.state; _ = front.errors; _ = front.takeLevels(); _ = front.tappedPIDs(); _ = front.counters(); _ = front.debugDescription()
        XCTAssertLessThan(Date().timeIntervalSince(t), 0.1, "commands and reads return at once")
        XCTAssertFalse(front.flush(timeout: 0.1), "the engine is stuck: flush gives up after its time")
        engine.gate.open()
        XCTAssertTrue(front.flush(timeout: 3))
        // plans handed over before a stopAll are never applied after it; the newest plans win
        // (the very first apply may already have been on its way when the gate closed)
        XCTAssertEqual(Array(engine.log.suffix(3)), ["stopAll", "apply(1,user)", "retry"], "\(engine.log)")
        XCTAssertLessThanOrEqual(engine.log.count, 4, "200 applies were merged: \(engine.log)")
        XCTAssertEqual(engine.plans.keys.sorted(), ["b"])
        XCTAssertEqual(engine.mainThreadCalls, 0)
    }

    /// Part 2 (1d): "the devices changed" reaches the engine on its queue, before the plans that follow it.
    func testFrontHandsDeviceChangesOverBeforeThePlans() {
        let engine = GatedEngine()
        let front = EngineFront(engine, ticking: false)
        engine.gate.close()
        let t = Date()
        front.devicesChanged()
        front.apply([RoutePlan(bundleID: "a", processObjectIDs: [1], outputUIDs: ["tv"], gain: 1)], byUser: false)
        XCTAssertLessThan(Date().timeIntervalSince(t), 0.1, "never waits")
        engine.gate.open()
        XCTAssertTrue(front.flush(timeout: 3))
        XCTAssertEqual(engine.log, ["devicesChanged", "apply(1)"])
        XCTAssertEqual(engine.mainThreadCalls, 0)
    }

    func testFrontTicksOnItsOwnQueueAndKeepsCopies() {
        let engine = FakeEngine()
        engine.scriptedLevels = ["a": (0.5, 0.25)]
        let front = EngineFront(engine)
        front.apply([RoutePlan(bundleID: "a", processObjectIDs: [1], outputUIDs: ["x"], gain: 1)], byUser: false)
        let end = Date().addingTimeInterval(2)
        while Date() < end && front.takeLevels()["a"]?.0 != 0.5 { usleep(10_000) }
        XCTAssertEqual(front.state, .running)
        usleep(200_000)
        XCTAssertEqual(front.takeLevels()["a"]?.0, 0.5, "levels arrive through the copy")
        XCTAssertEqual(front.takeLevels()["a"]?.0, 0, "and are taken once")
        XCTAssertGreaterThan(engine.tickCount, 3)
        XCTAssertLessThan(front.secondsSinceStep, 0.5)
        front.stopAll()
        XCTAssertTrue(front.flush(timeout: 2))
        XCTAssertEqual(front.state, .off)
    }

    /// A real `TapEngine` handed to the controller is put behind a front by the controller itself.
    func testControllerNeverRunsTheRealEngineOnTheMainThread() throws {
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let c = SoundmapController(audio: FakeAudioSystem(), displays: fx.makeDisplays(), processInfo: fx.makeProcessInfo(), windows: FakeWindowList(),
                                   engine: TapEngine(), store: nil, repair: FakeRepairService())
        XCTAssertTrue(c.engine is EngineFront)
    }

    // MARK: D2: the guard in code

    func testEverySoundServiceHelperChecksItsThread() {
        XCTAssertTrue(CA.assertsOffMain, "Debug builds and SOUNDMAP_ASSERT_OFF_MAIN: the whole suite runs with the guard on")
        var caught: [String] = []
        CA.onMainThreadViolation = { caught.append($0) }
        defer { CA.onMainThreadViolation = nil }
        CA.offMain()                                   // on the main thread: caught (it would stop the app)
        XCTAssertEqual(caught.count, 1)
        let done = expectation(description: "background")
        DispatchQueue.global().async { CA.offMain(); done.fulfill() }   // off the main thread: fine
        wait(for: [done], timeout: 2)
        XCTAssertEqual(caught.count, 1)
    }

    /// Every helper in `CA` that asks the sound service something starts with the check (read from the source, so a
    /// new helper cannot be added without it).
    func testEveryCAHelperStartsWithTheCheck() throws {
        let src = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SoundmapCore/Sources/SoundmapCore/Audio/CoreAudioHelpers.swift"), encoding: .utf8)
        let pure: Set<String> = ["address", "offMain", "mainThreadViolation", "transport", "fourCC"]
        var checked = 0
        let parts = src.components(separatedBy: "\n    static func ").dropFirst()
        for part in parts {
            let name = String(part.prefix { $0 != "(" && $0 != "<" })
            if pure.contains(name) { continue }
            let body = part.components(separatedBy: "\n    }\n").first ?? part
            let asks = body.contains("AudioObject") || body.contains("array(") || body.contains("get(") || body.contains("string(") || body.contains("deviceID(")
            guard asks else { continue }
            // either it checks itself, or its first call is another helper that does
            let first = body.components(separatedBy: "{\n").dropFirst().first ?? ""
            let ok = body.contains("offMain()") || first.contains("deviceID(") || first.contains("get(") || first.contains("array(")
            XCTAssertTrue(ok, "CA.\(name) asks the sound service without checking its thread")
            checked += 1
        }
        XCTAssertGreaterThanOrEqual(checked, 12, "helpers looked at: \(checked)")
    }

    // MARK: the real Mac, read only, on request

    /// The real sound system, read only: nothing here can change a device. Only with TEST_RUNNER_SOUNDMAP_PROBE=1.
    final class ReadOnlyAudio: AudioSystemProviding {
        let real = CoreAudioSystem()
        var onChange: ((AudioSystemChange) -> Void)? { get { real.onChange } set { real.onChange = newValue } }
        func devices() -> [AudioDevice] { real.devices() }
        func processes() -> [AudioProcess] { real.processes() }
        func playingObjects() -> Set<AudioObjectIDValue> { real.playingObjects() }
        func defaultOutputUID() -> String? { real.defaultOutputUID() }
        func defaultSystemOutputUID() -> String? { real.defaultSystemOutputUID() }
        func defaultInputUID() -> String? { real.defaultInputUID() }
        func setDefaultOutput(uid: String) -> Bool { false }
        func setDefaultSystemOutput(uid: String) -> Bool { false }
        func setDefaultInput(uid: String) -> Bool { false }
        func hardwareVolume(uid: String) -> Double? { real.hardwareVolume(uid: uid) }
        func setHardwareVolume(uid: String, _ v: Double) -> Bool { false }
        func hardwareMute(uid: String) -> Bool? { real.hardwareMute(uid: uid) }
        func setHardwareMute(uid: String, _ m: Bool) -> Bool { false }
        func inputMute(uid: String) -> Bool? { real.inputMute(uid: uid) }
        func setInputMute(uid: String, _ m: Bool) -> Bool { false }
        func startListening() { real.startListening() }
        func stopListening() { real.stopListening() }
        func syncListeners() { real.syncListeners() }
    }

    func testMainThreadStaysFreeOnThisMac() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SOUNDMAP_PROBE"] == "1")
        let audio = ReadOnlyAudio()
        let c = SoundmapController(audio: audio, displays: SystemDisplays(), processInfo: SystemProcessInfo(), windows: SystemWindowList(),
                                   engine: FakeEngine(), store: nil, repair: FakeRepairService())
        c.settings.hiFiGuard.enabled = false
        c.start(live: true)
        RunLoop.main.run(until: Date().addingTimeInterval(3))   // start-up settles
        var gaps: [Double] = [], last = Date()
        let beat = Timer(timeInterval: 0.002, repeats: true) { _ in let n = Date(); gaps.append(n.timeIntervalSince(last) * 1000); last = n }
        RunLoop.main.add(beat, forMode: .common)
        last = Date()
        RunLoop.main.run(until: Date().addingTimeInterval(20))
        beat.invalidate()
        let q = Date(); c.shutdown(); let quit = Date().timeIntervalSince(q) * 1000
        gaps.sort()
        let line = String(format: "MAIN processes=%d  mainGap p99=%.1f max=%.1f ms  over30ms=%d  quit=%.1f ms  looks=%d",
                          c.gateway.snapshot.processes.count, gaps[Int(Double(gaps.count) * 0.99)], gaps.last!, gaps.filter { $0 > 30 }.count, quit, c.gateway.looksFinished)
        try line.write(toFile: "/tmp/soundmap-main-thread.txt", atomically: true, encoding: .utf8)
        XCTAssertLessThan(gaps[Int(Double(gaps.count) * 0.99)], 20, line)
    }
}

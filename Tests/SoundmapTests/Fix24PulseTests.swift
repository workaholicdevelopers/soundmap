import Foundation
@testable import SoundmapCore
import XCTest

/// Fix round 24 Dec, section E: the stall guard.
@MainActor
final class Fix24PulseTests: XCTestCase {

    // MARK: the pulse itself (a question that a test can hold back)

    /// Scaled down 10×: a question every 0.2 s, slow over 0.05 s, stalled after 0.3 s, ok again after 3 quick answers.
    func fastTiming() -> HALPulse.Timing {
        var t = HALPulse.Timing()
        t.interval = 0.2; t.slowAfter = 0.05; t.stalledAfter = 0.3; t.beat = 0.01
        return t
    }

    func testDefaultsAreThePlansNumbers() {
        let t = HALPulse.Timing()
        XCTAssertEqual(t.interval, 2); XCTAssertEqual(t.slowAfter, 0.5); XCTAssertEqual(t.stalledAfter, 3)
        XCTAssertEqual(t.okReads, 3, "part 2: three quick answers in a row (about 6 s), not ten seconds")
    }

    func testPulseOkSlowStalledAndBack() {
        let gate = Gate()
        let slowness = Locked(0.0)
        let pulse = HALPulse(timing: fastTiming(), probe: { let s = slowness.value; if s > 0 { Thread.sleep(forTimeInterval: s) }; gate.pass() })
        let seen = Locked([SoundServiceHealth]())
        pulse.onChange = { h in seen.mutate { $0.append(h) } }
        pulse.start()
        defer { gate.open(); pulse.stop() }
        settle(0.6)
        XCTAssertEqual(pulse.health, .ok)
        XCTAssertGreaterThanOrEqual(pulse.probes, 2, "it asks again and again")
        XCTAssertTrue(seen.value.isEmpty)

        // answers that take 0.1 s (over the 0.05 s limit): slow
        slowness.value = 0.1
        settle(2) { pulse.health == .slow }
        XCTAssertEqual(pulse.health, .slow)
        // quick again: ok only after three quick answers in a row
        slowness.value = 0
        let readsAtQuick = pulse.probes
        settle(0.15)
        XCTAssertEqual(pulse.health, .slow, "not ok straight away")
        settle(3) { pulse.health == .ok }
        XCTAssertEqual(pulse.health, .ok)
        XCTAssertGreaterThanOrEqual(pulse.probes - readsAtQuick, 3, "three quick answers first")
        XCTAssertLessThanOrEqual(pulse.probes - readsAtQuick, 5, "and not many more")

        // no answer at all: stalled after 0.3 s, and it stays stalled while nothing answers
        gate.close()
        let from = Date()
        settle(3) { pulse.health == .stalled }
        XCTAssertEqual(pulse.health, .stalled)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(from), 0.25)
        settle(1.5)
        XCTAssertEqual(pulse.health, .stalled)
        // it answers again: ok after three quick answers in a row, not before (the stalled one does not count)
        let readsAtOpen = pulse.probes
        gate.open()
        settle(0.15)
        XCTAssertNotEqual(pulse.health, .ok)
        settle(3) { pulse.health == .ok }
        XCTAssertEqual(pulse.health, .ok)
        XCTAssertGreaterThanOrEqual(pulse.probes - readsAtOpen, 4, "the answer that had been waiting, then three quick ones")
        XCTAssertEqual(seen.value, [.slow, .ok, .slow, .stalled, .ok], "every change was reported once")
    }

    /// Only one question is ever in flight: a sound service that does not answer is not asked again and again.
    func testOnlyOneQuestionInFlight() {
        let gate = Gate()
        let asked = Locked(0)
        let pulse = HALPulse(timing: fastTiming(), probe: { asked.mutate { $0 += 1 }; gate.pass() })
        gate.close()
        pulse.start()
        settle(1.5)
        XCTAssertEqual(asked.value, 1)
        XCTAssertEqual(gate.waiting, 1)
        gate.open(); pulse.stop()
    }

    // MARK: the controller while the sound service does not answer

    struct Rig { var c: SoundmapController; var audio: FakeAudioSystem; var engine: FakeEngine; var pulse: FakePulse; var fx: DeskFixture; var repair: FakeRepairService }

    func rig(_ start: SoundServiceHealth = .ok) throws -> Rig {
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let audio = fx.makeAudioSystem()
        let engine = FakeEngine()
        let pulse = FakePulse(start)
        let repair = FakeRepairService()
        let c = SoundmapController(audio: audio, displays: fx.makeDisplays(), processInfo: fx.makeProcessInfo(), windows: FakeWindowList(),
                                   engine: engine, store: nil, repair: repair, pulse: pulse)
        var s = c.settings
        fx.applyNames(to: &s)
        c.settings = s
        c.start(live: false)
        return Rig(c: c, audio: audio, engine: engine, pulse: pulse, fx: fx, repair: repair)
    }

    func testWhileWaitingNothingIsAskedOrSentAndOneLineIsShown() throws {
        let r = try rig()
        XCTAssertFalse(r.c.soundServiceWaiting)
        XCTAssertTrue(r.engine.soundServiceOK())
        let desk = "22220234-0000-0000-0F20-010380341D78", tv = "22220356-0000-0000-2722-0103805F3678"
        XCTAssertEqual(r.audio.defaultOutputUID(), desk)

        r.pulse.set(.stalled)
        settle(1) { r.c.soundServiceWaiting }
        XCTAssertTrue(r.c.soundServiceWaiting)
        XCTAssertEqual(SoundmapController.waitingText, "The Mac's sound service is not answering. Soundmap is waiting and changing nothing.")
        XCTAssertEqual(r.c.debugState()["banner"] as? String, SoundmapController.waitingText, "the test CLI sees the banner")
        XCTAssertEqual(r.c.debugState()["soundService"] as? String, "stalled")
        XCTAssertFalse(r.engine.soundServiceOK(), "the engine is told")
        XCTAssertEqual(r.c.repairBlockedText, SoundmapController.waitingText, "no Repair while waiting")

        // nothing is looked at …
        let looks = r.c.gateway.looksStarted
        r.c.refresh(); r.c.checkAgain(); r.c.runFollowPass()
        r.audio.processList = []                 // a change arrives from the sound system
        XCTAssertEqual(r.c.gateway.looksStarted, looks, "no look while waiting")
        XCTAssertFalse(r.c.apps.isEmpty, "what was known stays on screen")
        // … and nothing is sent
        r.c.setMainOutput(tv)
        r.c.setAlertDevice(tv)
        r.c.setMicMuted(true)
        r.c.activateScene("movie")
        r.c.repairNow()
        XCTAssertEqual(r.audio.defaultOutputUID(), desk, "the default output was not changed")
        XCTAssertNotEqual(r.audio.defaultSystemOutputUID(), tv)
        XCTAssertFalse(r.c.micMuted)
        XCTAssertTrue(r.audio.inputMutes.values.allSatisfy { !$0 })
        XCTAssertEqual(r.c.gateway.writesRefused + 0, r.c.gateway.writesRefused)
        XCTAssertEqual(r.repair.restarts, 0, "and certainly no restart")

        // slow counts as not ok too
        r.pulse.set(.slow)
        settle(0.2)
        XCTAssertTrue(r.c.soundServiceWaiting)

        // it answers again (the pulse says ok only after ten seconds of quick answers): ONE look, then as usual
        r.pulse.set(.ok)
        settle(1) { !r.c.soundServiceWaiting }
        XCTAssertFalse(r.c.soundServiceWaiting)
        XCTAssertEqual(r.c.gateway.looksStarted, looks + 1, "one refresh")
        XCTAssertTrue(r.c.apps.isEmpty, "and it shows what changed meanwhile")
        XCTAssertEqual(r.c.history.filter { $0.text.contains("did not answer") && $0.text.contains("waited and changed nothing") }.count, 1)
        XCTAssertEqual(r.c.debugState()["banner"] as? String, "")
        r.c.setMainOutput(tv)
        XCTAssertEqual(r.audio.defaultOutputUID(), tv, "and changes go through again")
    }

    func testStartingWhileTheSoundServiceDoesNotAnswer() throws {
        let r = try rig(.stalled)
        XCTAssertTrue(r.c.soundServiceWaiting)
        XCTAssertEqual(r.c.gateway.looksStarted, 0, "not even the first look")
        XCTAssertTrue(r.c.devices.isEmpty)
        r.pulse.set(.ok)
        settle(1) { !r.c.devices.isEmpty }
        XCTAssertFalse(r.c.devices.isEmpty)
        XCTAssertEqual(r.c.gateway.looksStarted, 1)
        XCTAssertTrue(r.c.doctor.ok, r.c.doctor.issues.map(\.title).joined(separator: "; "))
    }

    /// The engine's own notice (C6) reaches History once, in plain words.
    func testCalmNoticeIsOneHistoryLine() throws {
        let r = try rig()
        r.engine.onNotice?(.calm(seconds: 60))
        settle(0.5) { r.c.history.first?.text.contains("holding still") ?? false }
        XCTAssertEqual(r.c.history.first?.text, "A lot changed at once (apps or speakers coming and going), so Soundmap is holding still for 1 minute to keep the Mac's sound steady. Sound that is already playing goes on.")
    }
}

/// A value behind a lock (tests read it on the main thread while a background thread writes it).
final class Locked<T>: @unchecked Sendable {
    private var v: T
    private let lock = NSLock()
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
    func mutate(_ f: (inout T) -> Void) { lock.lock(); f(&v); lock.unlock() }
}

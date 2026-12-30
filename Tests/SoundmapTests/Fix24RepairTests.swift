import Foundation
@testable import SoundmapCore
import XCTest

/// Fix round 24 Dec, section A: Soundmap never restarts the Mac's sound service on its own.
/// (On 23 Dec "repair automatically" restarted it 14 times for a screen a restart could not help.)
@MainActor
final class Fix24RepairTests: XCTestCase {
    struct Rig { var c: SoundmapController; var audio: FakeAudioSystem; var engine: FakeEngine; var fx: DeskFixture; var repair: FakeRepairService; var store: SettingsStore? }

    func rig(missingAudio: Bool = true, store: SettingsStore? = nil) throws -> Rig {
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let audio = fx.makeAudioSystem(missingAudio: missingAudio)
        let engine = FakeEngine()
        let repair = FakeRepairService()
        let c = SoundmapController(audio: audio, displays: fx.makeDisplays(missingAudio: missingAudio), processInfo: fx.makeProcessInfo(),
                                   windows: FakeWindowList(), engine: engine, store: store, repair: repair)
        var s = c.settings
        fx.applyNames(to: &s)
        c.settings = s
        c.repairSettleDelay = 0.02
        c.start(live: false)
        return Rig(c: c, audio: audio, engine: engine, fx: fx, repair: repair, store: store)
    }

    func tempFolder() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("soundmap-fix24-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: u) }
        return u
    }

    // MARK: A1 + A5: the old setting has no effect

    /// An old settings file that still says autoRepair = true, a screen without sound, and six simulated hours of
    /// Doctor runs (every minute, as the app does): nothing is restarted, and the key is gone at the next save.
    func testOldAutoRepairSettingLoadsAndRestartsNothing() throws {
        let folder = try tempFolder()
        // a 2.0.2 settings file: written by encoding today's settings and adding the old key by hand
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(SoundmapSettings())) as? [String: Any])
        obj["autoRepair"] = true
        obj["followWindow"] = true
        try JSONSerialization.data(withJSONObject: obj).write(to: folder.appendingPathComponent("settings.json"))
        let store = SettingsStore(folder: folder)
        let loaded = store.loadSettings()
        XCTAssertTrue(loaded.followWindow, "the old file loads (its other settings are kept)")

        let r = try rig(store: store)
        XCTAssertTrue(r.c.doctor.issues.contains { $0.kind == .screenWithoutSound }, "the screen without sound is found")
        var clock = Date()
        r.c.now = { clock }
        r.repair.now = { clock }
        for _ in 0..<(6 * 60) {
            clock = clock.addingTimeInterval(60)
            r.c.runDoctor()
        }
        settle(0.2)
        XCTAssertEqual(r.repair.restarts, 0, "no restart in six hours of Doctor runs")
        XCTAssertEqual(r.repair.refused, 0, "none was even asked for")
        XCTAssertEqual(r.engine.stopCount, 0, "and the engine was never stopped for one")
        XCTAssertFalse(r.c.history.contains { $0.text.lowercased().contains("on its own") })

        r.c.saveNow()
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.settingsURL)) as? [String: Any])
        XCTAssertNil(saved["autoRepair"], "the old key is not written again")
    }

    /// No code path is left that restarts without the person: a device change, a display change, the sound service
    /// restarting, the slow tick: none of them calls the helper.
    func testNothingButRepairNowCallsTheHelper() throws {
        let r = try rig()
        r.audio.onChange?(.devices)
        r.audio.onChange?(.serviceRestarted)
        r.c.refresh(); r.c.checkAgain(); r.c.tickForTests(); r.c.runDoctor()
        settle(0.1)
        XCTAssertEqual(r.repair.restarts, 0)
        r.c.repairNow()
        XCTAssertEqual(r.repair.restarts, 1, "only the person's own press does")
    }

    // MARK: A3: the limiter (the helper's own rule)

    func testLimiterTenMinutesApartThreeADay() {
        var l = RestartLimiter()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(l.verdict(now: t0), .allowed)
        l.record(now: t0)
        // 9 min 59 s later: refused until t0 + 10 min
        XCTAssertEqual(l.verdict(now: t0.addingTimeInterval(599)), .refused(until: t0.addingTimeInterval(600), tooSoon: true))
        XCTAssertEqual(l.verdict(now: t0.addingTimeInterval(600)), .allowed)
        l.record(now: t0.addingTimeInterval(600))
        l.record(now: t0.addingTimeInterval(1200))
        // three in the last 24 hours: the fourth waits until the first is a day old, however long ago the third was
        XCTAssertEqual(l.verdict(now: t0.addingTimeInterval(1800)), .refused(until: t0.addingTimeInterval(86_400), tooSoon: false))
        XCTAssertEqual(l.verdict(now: t0.addingTimeInterval(86_399)), .refused(until: t0.addingTimeInterval(86_400), tooSoon: false))
        XCTAssertEqual(l.verdict(now: t0.addingTimeInterval(86_400)), .allowed)
        l.record(now: t0.addingTimeInterval(86_400))
        XCTAssertEqual(l.restarts.count, 3, "restarts older than a day are dropped")
        // right after that one: both rules hold, the later time is given
        guard case .refused(let until, _) = l.verdict(now: t0.addingTimeInterval(86_460)) else { return XCTFail("allowed a minute after a restart") }
        XCTAssertEqual(until, t0.addingTimeInterval(600 + 86_400))
    }

    func testLimiterNeverMoreThanThreeInAnyDayHoweverOftenAsked() {
        // asked every minute for three days, the way a looping app would
        var l = RestartLimiter()
        var done: [Date] = []
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        for m in 0..<(3 * 24 * 60) {
            let t = t0.addingTimeInterval(Double(m) * 60)
            if l.verdict(now: t) == .allowed { l.record(now: t); done.append(t) }
        }
        XCTAssertEqual(done.count, 9, "3 a day for 3 days")
        for (i, d) in done.enumerated() {
            XCTAssertLessThanOrEqual(done.filter { $0 > d.addingTimeInterval(-86_400) && $0 <= d }.count, 3)
            if i > 0 { XCTAssertGreaterThanOrEqual(d.timeIntervalSince(done[i - 1]), 600) }
        }
    }

    func testLimiterClockSetBackStillCounts() {
        var l = RestartLimiter()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        l.record(now: t0)
        // the clock went back an hour: the restart is in "the future"; it counts as just now, not as never
        guard case .refused(_, let tooSoon) = l.verdict(now: t0.addingTimeInterval(-3600)) else { return XCTFail("allowed after the clock went back") }
        XCTAssertTrue(tooSoon)
    }

    func testLimiterReasonIsPlainWords() {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 14, minute: 26))!
        let soon = RestartLimiter.reason(until: now.addingTimeInterval(360), tooSoon: true, now: now, calendar: cal)
        XCTAssertEqual(soon, "The sound service was restarted 4 minutes ago. Soundmap waits 10 minutes between restarts; it is free again at 14:32.")
        XCTAssertEqual(RestartLimiter.reason(until: now.addingTimeInterval(594), tooSoon: true, now: now, calendar: cal),
                       "The sound service was restarted less than a minute ago. Soundmap waits 10 minutes between restarts; it is free again at 14:35.")
        let day = RestartLimiter.reason(until: now.addingTimeInterval(19 * 3600), tooSoon: false, now: now, calendar: cal)
        XCTAssertEqual(day, "The sound service has been restarted 3 times in the last 24 hours, the most Soundmap allows. It is free again at 09:26 tomorrow.")
        for s in [soon, day] { XCTAssertFalse(s.lowercased().contains("coreaudiod")) }
    }

    func testLimiterFileRoundTripAndPermissions() throws {
        let url = try tempFolder().appendingPathComponent("Soundmap Helper/restarts.json")
        var l = RestartLimiter()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        l.record(now: t0); l.record(now: t0.addingTimeInterval(700))
        XCTAssertTrue(l.save(to: url))
        XCTAssertEqual(RestartLimiter.load(from: url), l)
        let perms = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(perms.intValue & 0o022, 0, "nobody but the owner may write the file")
        // a missing or broken file is an empty record, not a crash
        XCTAssertEqual(RestartLimiter.load(from: url.appendingPathExtension("none")), RestartLimiter())
        try Data("not json".utf8).write(to: url)
        XCTAssertEqual(RestartLimiter.load(from: url), RestartLimiter())
    }

    /// The app shows the helper's limit: after a repair the button is off, with the reason and the time; pressing it
    /// anyway restarts nothing; ten minutes later it is on again.
    func testAppShowsTheLimitAndCannotGetRoundIt() throws {
        let r = try rig()
        var clock = Date()
        r.c.now = { clock }; r.repair.now = { clock }
        XCTAssertNil(r.c.repairBlockedText)
        r.c.repairNow()
        settle(1) { !r.c.repairing }
        XCTAssertEqual(r.repair.restarts, 1)
        let why = try XCTUnwrap(r.c.repairBlockedText, "the button is off after a restart")
        XCTAssertTrue(why.contains("10 minutes") && why.contains("free again at"), why)
        XCTAssertEqual(r.c.repairAllowance?.until.map { Int($0.timeIntervalSince(clock).rounded()) }, 600)
        // pressed anyway (or called by a bug): nothing is restarted, by the app or by the helper
        for _ in 0..<50 { r.c.repairNow(); clock = clock.addingTimeInterval(5) }
        settle(0.2)
        XCTAssertEqual(r.repair.restarts, 1)
        // and if the app forgot what it was told, the helper itself refuses
        var refused = ""
        r.repair.restartSoundService { ok, msg in XCTAssertFalse(ok); refused = msg }
        XCTAssertTrue(refused.contains("10 minutes"), refused)
        XCTAssertEqual(r.repair.restarts, 1)
        clock = clock.addingTimeInterval(600)
        r.c.refreshRepairAllowance()
        XCTAssertNil(r.c.repairBlockedText, "free again after ten minutes")
    }

    /// After an update the OLD helper process can still be the one that answers (launchd keeps it until the Mac
    /// restarts; 2.0.2's helper was still running as root after the app had been
    /// uninstalled). It has no limit and leaves the AirPlay helper alone, so the app never asks it to restart anything.
    func testAnOlderHelperIsNeverAskedToRestart() throws {
        let r = try rig()
        r.repair.oldHelper = true
        r.c.refreshRepairAllowance()
        for _ in 0..<5 { r.c.repairNow(); settle(0.1) }
        XCTAssertEqual(r.repair.restarts, 0, "nothing restarted through a helper that cannot state the limit")
        XCTAssertFalse(r.c.repairing)
        XCTAssertEqual(r.c.lastRepairResult, SoundmapController.oldHelperText)
        XCTAssertTrue(r.c.settings.restartDidNotHelp.isEmpty)
        XCTAssertEqual(r.engine.stopCount, 0, "and the apps were not let go for a restart that did not happen")
        // part 2 (4): the app knows it, says it, and one button replaces the helper
        XCTAssertTrue(r.c.helperOutdated)
        XCTAssertEqual(r.c.repairBlockedText, SoundmapController.oldHelperText, "the Repair button is off, with the reason")
        XCTAssertTrue(SoundmapController.oldHelperText.contains("Update helper"))
        // macOS wants the approval again: said in plain words, still not used
        r.repair.replaceSucceeds = false
        r.c.replaceHelper()
        XCTAssertEqual(r.repair.replacements, 1)
        XCTAssertTrue(r.c.lastRepairResult?.contains("Login Items") ?? false, r.c.lastRepairResult ?? "nil")
        XCTAssertEqual(r.repair.restarts, 0)
        XCTAssertTrue(r.c.history.first?.text.contains("updated Soundmap's repair helper") ?? false)
        XCTAssertFalse(r.c.helperOutdated, "the old helper is gone; the new one waits for the approval")
        XCTAssertFalse(r.repair.isReady)
        // approved in Login Items: the new helper answers, nothing else to press
        r.repair.isReady = true
        r.c.refreshRepairAllowance()
        XCTAssertFalse(r.c.helperOutdated)
        XCTAssertNil(r.c.repairBlockedText)
        // the new helper answers: Repair works
        r.c.repairNow()
        settle(1) { !r.c.repairing }
        XCTAssertEqual(r.repair.restarts, 1)
    }

    /// "Update helper" when macOS needs no new approval: one press and Repair works.
    func testUpdateHelperInOnePress() throws {
        let r = try rig()
        r.repair.oldHelper = true
        r.c.refreshRepairAllowance()
        XCTAssertTrue(r.c.helperOutdated)
        r.c.replaceHelper()
        XCTAssertEqual(r.repair.replacements, 1)
        XCTAssertFalse(r.c.helperOutdated)
        XCTAssertNil(r.c.repairBlockedText)
        XCTAssertEqual(r.c.lastRepairResult, "The repair helper was updated.")
        r.c.repairNow()
        settle(1) { !r.c.repairing }
        XCTAssertEqual(r.repair.restarts, 1)
    }

    /// macOS does not start the new helper after "Update helper" (seen in the VM): the app says the one step to do,
    /// still restarts nothing, keeps asking, and notices by itself when the helper answers.
    func testUpdateHelperStuckSaysTheOneStepAndNoticesByItself() throws {
        let r = try rig()
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        r.c.now = { clock }
        r.repair.now = { clock }
        r.repair.oldHelper = true
        r.repair.replaceStuck = true
        r.c.refreshRepairAllowance()
        r.c.replaceHelper()
        XCTAssertTrue(r.c.helperUpdateStuck)
        XCTAssertTrue(r.c.helperOutdated)
        XCTAssertEqual(r.c.lastRepairResult, FakeRepairService.stuckText)
        XCTAssertEqual(r.c.repairBlockedText, FakeRepairService.stuckText, "the Repair button stays off, with the step to do")
        XCTAssertFalse(FakeRepairService.stuckText.lowercased().contains("restart the mac"))
        r.c.repairNow(); settle(0.1)
        XCTAssertEqual(r.repair.restarts, 0)
        // the person switches Soundmap off and on in System Settings: the new helper answers
        r.repair.oldHelper = false
        clock = clock.addingTimeInterval(6)
        r.c.tickSlow()
        XCTAssertFalse(r.c.helperUpdateStuck, "noticed without a press")
        XCTAssertFalse(r.c.helperOutdated)
        XCTAssertEqual(r.c.lastRepairResult, "The repair helper was updated.")
        XCTAssertNil(r.c.repairBlockedText)
    }

    /// The older helper is noticed when Soundmap starts, before anyone presses Repair.
    func testAnOlderHelperIsNoticedAtStart() throws {
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let repair = FakeRepairService()
        repair.oldHelper = true
        let c = SoundmapController(audio: fx.makeAudioSystem(), displays: fx.makeDisplays(), processInfo: fx.makeProcessInfo(),
                                   windows: FakeWindowList(), engine: FakeEngine(), store: nil, repair: repair)
        c.start(live: false)
        XCTAssertTrue(c.helperOutdated)
        XCTAssertEqual(repair.restarts, 0)
    }

    // MARK: A4: a restart that did not help is remembered

    func testRestartThatDidNotHelpBecomesANoteWithoutRepair() throws {
        let r = try rig()
        let issue = try XCTUnwrap(r.c.doctor.issues.first { $0.kind == .screenWithoutSound })
        XCTAssertTrue(issue.repairable)
        XCTAssertTrue(r.c.doctor.needsRepair)
        r.c.repairNow()
        settle(1) { !r.c.repairing }
        XCTAssertEqual(r.repair.restarts, 1)
        // the screen still has no sound: remembered per screen, shown as a note, no Repair for it
        XCTAssertEqual(r.c.settings.restartDidNotHelp.count, 1)
        XCTAssertFalse(r.c.doctor.issues.contains { $0.kind == .screenWithoutSound })
        XCTAssertFalse(r.c.doctor.needsRepair, "nothing left that offers Repair")
        let note = try XCTUnwrap(r.c.doctor.notes.first)
        XCTAssertEqual(note.title, issue.title)
        XCTAssertEqual(note.detail, "Restarting did not help. The screen is probably asleep, on another input, or its sound is switched off.")
        XCTAssertEqual(r.c.doctor.summary, "3 of 4 screens have sound")
        XCTAssertTrue(r.c.lastRepairResult?.contains("Restarting did not help") ?? false, r.c.lastRepairResult ?? "nil")
        XCTAssertTrue(r.c.history.first?.text.contains("did not bring the sound back") ?? false, r.c.history.first?.text ?? "")
        // it stays a note across Doctor runs and across a relaunch (it is in the settings)
        r.c.runDoctor(); r.c.runDoctor()
        XCTAssertEqual(r.c.doctor.notes.count, 1)
        let store = SettingsStore(folder: try tempFolder())
        XCTAssertTrue(store.save(r.c.settings))
        XCTAssertEqual(store.loadSettings().restartDidNotHelp, r.c.settings.restartDidNotHelp.mapValues { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) },
                       "written to and read back from settings.json (to the second)")

        // its sound device appears again: the note goes away by itself
        let gone = try XCTUnwrap(r.fx.missingAudioCase?.first)
        let dev = try XCTUnwrap(r.fx.devices.first { $0.uid == gone })
        r.audio.plug(dev)
        XCTAssertTrue(r.c.settings.restartDidNotHelp.isEmpty)
        XCTAssertTrue(r.c.doctor.notes.isEmpty)
        XCTAssertTrue(r.c.doctor.ok, r.c.doctor.issues.map(\.title).joined(separator: "; "))
        XCTAssertEqual(r.c.doctor.summary, "All 4 screens have sound")
    }

    func testRestartThatHelpedLeavesNoNote() throws {
        let r = try rig()
        let gone = try XCTUnwrap(r.fx.missingAudioCase?.first)
        let dev = try XCTUnwrap(r.fx.devices.first { $0.uid == gone })
        // the restart brings the device back (as it did on 18 Dec)
        r.c.repairNow()
        r.audio.plug(dev)
        settle(1) { !r.c.repairing }
        XCTAssertTrue(r.c.settings.restartDidNotHelp.isEmpty)
        XCTAssertTrue(r.c.doctor.notes.isEmpty)
        XCTAssertTrue(r.c.lastRepairResult?.hasPrefix("Repaired in") ?? false, r.c.lastRepairResult ?? "nil")
    }

    /// Nothing a person reads names the system process.
    func testNoUserTextSaysCoreaudiod() throws {
        let r = try rig()
        r.c.serviceStartProvider = { nil }   // "sound service not running"
        r.c.runDoctor()
        r.c.repairNow()
        settle(1) { !r.c.repairing }
        var texts = r.c.history.map(\.text) + r.c.doctor.issues.flatMap { [$0.title, $0.detail] } + r.c.doctor.checks.flatMap { [$0.title, $0.detail] }
            + r.c.doctor.notes.flatMap { [$0.title, $0.detail] }
        texts += [r.c.lastRepairResult ?? "", r.c.repairBlockedText ?? "", SoundmapController.waitingText, SoundDoctor.repairExplained, SoundmapController.oldHelperText,
                  SoundDoctor.restartDidNotHelpText, r.c.doctor.summary, r.c.doctor.headline]
        for t in texts { XCTAssertFalse(t.lowercased().contains("coreaudiod"), t) }
        XCTAssertEqual(SoundDoctor.repairExplained, "Restarts the Mac's sound service. All sound stops for a few seconds.")
    }
}

import AppKit
import SoundmapCore
@testable import SoundmapUI
import SwiftUI
import XCTest

/// Fix round 24 Dec: the screens that changed, Dark and Light, into review/fix24/mac/.
/// Offscreen only. Run with SOUNDMAP_SCREENSHOTS=1.
@MainActor
extension ScreenshotTests {
    static let fix24Dir = ScreenshotTests.outDir.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("fix24/mac")

    /// A screen without sound: "Repair now" by hand only, with what it does in plain words (A2).
    func testFix24DoctorRepairByHand() throws {
        outDir = Self.fix24Dir
        try render(studio(try makeController(missingAudio: true), .doctor), "f1-doctor-repair-by-hand")
    }

    /// The helper's limit: a restart 4 minutes ago, so the button is off, with the reason and the time (A3).
    func testFix24DoctorRepairLimit() throws {
        outDir = Self.fix24Dir
        let repair = FakeRepairService()
        let now = Calendar.current.date(bySettingHour: 14, minute: 26, second: 0, of: Date())!
        repair.now = { now }
        repair.limiter.record(now: now.addingTimeInterval(-240))
        let c = try makeController(missingAudio: true, repair: repair)
        c.now = { now }
        c.refreshRepairAllowance(); c.runDoctor()
        try render(studio(c, .doctor), "f2-doctor-repair-limit")
    }

    /// A restart did not bring the screen's sound back: a note, no Repair button (A4).
    func testFix24DoctorNote() throws {
        outDir = Self.fix24Dir
        let c = try makeController(missingAudio: true)
        let key = try XCTUnwrap(c.doctor.issues.first { $0.kind == .screenWithoutSound }.map { String($0.id.dropFirst("screen-".count)) })
        c.settings.restartDidNotHelp[key] = Calendar.current.date(bySettingHour: 19, minute: 28, second: 0, of: Date())!
        c.runDoctor()
        try render(studio(c, .doctor), "f3-doctor-note")
        try render(Stage { PanelChrome { PanelView(controller: c) } }, "f3b-panel-with-note")
    }

    /// The sound service is not answering: one calm line on the panel and in Sound Doctor (E1).
    func testFix24Waiting() throws {
        outDir = Self.fix24Dir
        let pulse = FakePulse()
        let c = try makeController(pulse: pulse)
        pulse.set(.stalled)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(c.soundServiceWaiting)
        try render(Stage { PanelChrome { PanelView(controller: c) } }, "f4-panel-waiting")
        try render(studio(c, .doctor), "f5-doctor-waiting")
    }

    /// Part 2 (4): the helper of an older Soundmap is still registered: it is not used, and one button replaces it.
    func testFix24DoctorOldHelper() throws {
        outDir = Self.fix24Dir
        let repair = FakeRepairService()
        repair.oldHelper = true
        let c = try makeController(missingAudio: true, repair: repair)
        c.refreshRepairAllowance(); c.runDoctor()
        XCTAssertTrue(c.helperOutdated)
        try render(studio(c, .doctor), "f8-doctor-old-helper")
        // macOS does not start the new helper: the one step to do
        repair.replaceStuck = true
        c.replaceHelper()
        try render(studio(c, .doctor), "f8c-doctor-old-helper-one-more-step")
        // macOS wants the approval again
        repair.replaceStuck = false
        repair.replaceSucceeds = false
        c.replaceHelper()
        try render(studio(c, .doctor), "f8b-doctor-old-helper-approve")
    }

    /// Part 2 (1b, 1c): what History says when the engine holds still for ten minutes and when one app was let go.
    func testFix24HistoryLines() throws {
        outDir = Self.fix24Dir
        let c = try makeController()
        let app = try XCTUnwrap(c.apps.first).bundleID
        c.engine.onNotice?(.calm(seconds: 60))
        c.engine.onNotice?(.letGo(bundleID: app, speakerGone: true))
        c.engine.onNotice?(.longCalm(minutes: 10))
        c.engine.onNotice?(.letGo(bundleID: app, speakerGone: false))
        try render(Stage { WindowChrome { DeskMapPage(c: c, sideOpen: true).frame(width: 716, height: 640) } }, "f9-history-calm-and-let-go")
    }

    /// Settings without "Repair sound automatically" (A1).
    func testFix24Settings() throws {
        outDir = Self.fix24Dir
        try render(studio(try makeController(), .settings), "f6-settings")
        // the end of the page: Privacy, with "Uninstall Soundmap" (part 2)
        let whole = try makeController()
        try render(Stage { WindowChrome { SettingsPage(c: whole).frame(width: 980, height: 1500) } }, "f6b-settings-whole-page")
        let c = try makeController()
        try render(Stage { WindowChrome { OnboardingView(controller: c, status: PermissionStatus(audioCapture: true, helper: false)) } }, "f7-onboarding")
    }
}

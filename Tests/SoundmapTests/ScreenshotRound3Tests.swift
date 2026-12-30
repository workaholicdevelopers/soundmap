import AppKit
import SoundmapCore
@testable import SoundmapUI
import SwiftUI
import XCTest

/// Fix round 3 (25 Dec), builder B: the screens that changed, Dark and Light, into review/fix24/round3/screens-b/.
/// Offscreen only. Run with SOUNDMAP_SCREENSHOTS=1.
@MainActor
extension ScreenshotTests {
    static let round3Dir = ScreenshotTests.outDir.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("fix24/round3/screens-b")

    private func terminal() -> DeskFixture.FixtureApp {
        DeskFixture.FixtureApp(bundleID: "com.apple.Terminal", name: "Terminal", pid: 4242, playing: true, volume: 0, level: 0.3)
    }

    /// B6 / E3: an app Soundmap has set aside: the panel row and Sound Doctor say it in plain words, no Repair button.
    func testRound3SetAside() throws {
        outDir = Self.round3Dir
        PlainTime.locale = Locale(identifier: "en_GB")
        defer { PlainTime.locale = nil }
        let c = try makeController(extraApps: [terminal()])
        let until = Date().addingTimeInterval(5 * 60)
        c.routeStatus["com.apple.Terminal"] = .setAside(until: until, reason: SetAsideReason.manyHelpers("Terminal"))
        XCTAssertEqual(c.setAsideApps().map(\.name), ["Terminal"])
        try render(Stage { PanelChrome { PanelView(controller: c) } }, "r1-panel-set-aside")
        try render(studio(c, .doctor), "r2-doctor-set-aside")
        // the other reason, on a Mac that shows am/pm
        PlainTime.locale = Locale(identifier: "en_US")
        c.routeStatus["com.apple.Terminal"] = .setAside(until: until, reason: SetAsideReason.cannotTakeOver("Terminal"))
        try render(studio(c, .doctor), "r2b-doctor-set-aside-am-pm")
    }

    /// B6: "FOUND" with a time that cannot be misread, on a 24-hour Mac and on an am/pm Mac.
    func testRound3DoctorTimes() throws {
        outDir = Self.round3Dir
        defer { PlainTime.locale = nil }
        for (id, name) in [("en_GB", "r3-doctor-found-24-hour"), ("en_US", "r3b-doctor-found-am-pm")] {
            PlainTime.locale = Locale(identifier: id)
            let c = try makeController(missingAudio: true)
            let evening = Calendar.current.date(bySettingHour: 17, minute: 41, second: 0, of: Date())!
            c.now = { evening }
            c.runDoctor()
            try render(studio(c, .doctor), name)
        }
    }

    /// B6: while the sound service is not answering, its check says so (it used to say "Running since …, no errors").
    func testRound3DoctorWaiting() throws {
        outDir = Self.round3Dir
        let pulse = FakePulse()
        let c = try makeController(pulse: pulse)
        pulse.set(.stalled)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(c.soundServiceWaiting)
        try render(studio(c, .doctor), "r4-doctor-waiting-service-check")
    }

    /// B2: the settings file could not be read at this start: one line, in the panel and in Sound Doctor.
    func testRound3SettingsFileLine() throws {
        outDir = Self.round3Dir
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("soundmap-shot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(#"{"apps": {"com.spotify.client": {"volume": 0.3"#.utf8).write(to: folder.appendingPathComponent("settings.json"))
        let store = SettingsStore(folder: folder)
        store.now = { Calendar.current.date(bySettingHour: 14, minute: 15, second: 2, of: Date())! }
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let c = SoundmapController(audio: fx.makeAudioSystem(), displays: fx.makeDisplays(), processInfo: fx.makeProcessInfo(),
                                   windows: FakeWindowList(), engine: FakeEngine(), store: store, repair: FakeRepairService())
        var s = c.settings; fx.applyNames(to: &s); s.onboardingDone = true; c.settings = s
        c.start(live: false)
        c.runDoctor()
        XCTAssertNotNil(c.store?.settingsLine)
        try render(Stage { PanelChrome { PanelView(controller: c) } }, "r7-panel-settings-file-kept")
        try render(studio(c, .doctor), "r8-doctor-settings-file-kept")
    }
}

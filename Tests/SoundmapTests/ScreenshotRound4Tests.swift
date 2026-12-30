import AppKit
import SoundmapCore
@testable import SoundmapUI
import SwiftUI
import XCTest

/// Fix round 4 (26 Dec), builder B: the screens that changed, Dark and Light, into review/fix24/round4/screens-b/.
/// Offscreen only. Run with SOUNDMAP_SCREENSHOTS=1.
@MainActor
extension ScreenshotTests {
    static let round4Dir = ScreenshotTests.outDir.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("fix24/round4/screens-b")

    /// F2: the remote is on and no phone is paired: Soundmap is not on the network, and says so; pairing starts here.
    func testRound4SettingsRemoteNotOnTheNetwork() throws {
        outDir = Self.round4Dir
        let c = try makeController()
        c.settings.pairedPhones = [:]
        c.remote.running = false; c.remote.connected = []
        try render(Stage { WindowChrome { SettingsPage(remoteAvailable: true, c: c).frame(width: 980, height: 1060) } }, "s1-settings-remote-not-on-the-network")
    }

    /// F2: a phone is paired: the port is open, and the owner is told plainly that the link is not encrypted.
    /// F4: the Uninstall row says what the button does.
    func testRound4SettingsRemoteWithAPhone() throws {
        outDir = Self.round4Dir
        let c = try makeController()
        try render(Stage { WindowChrome { SettingsPage(remoteAvailable: true, c: c).frame(width: 980, height: 1240) } }, "s2-settings-remote-paired-not-encrypted")
    }

    /// F2: the pairing window with its code, and after five wrong codes were typed.
    func testRound4PairingWindow() throws {
        outDir = Self.round4Dir
        let c = try makeController()
        c.remote.pairingCode = "480213"
        c.remote.pairingExpires = Date().addingTimeInterval(96)
        try render(Stage { WindowChrome { PairingView(controller: c) } }, "s3-pairing-window-code")
        c.remote.pairingCode = nil; c.remote.pairingExpires = nil
        try render(Stage { WindowChrome { PairingView(controller: c, tooManyWrongCodes: true) } }, "s4-pairing-window-five-wrong-codes")
    }

    /// F3: Sound Doctor after a Repair whose helper was ended in the middle: what happened, in plain words.
    func testRound4DoctorHelperEndedMidRepair() throws {
        outDir = Self.round4Dir
        let repair = FakeRepairService()
        repair.scripted = (false, UnfinishedRepair.line(helperBack: true, airPlayStopped: false, service: .starting))
        let c = try makeController(missingAudio: true, repair: repair)
        c.repairSettleDelay = 0.01
        c.repairNow()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertEqual(c.lastRepairResult, "The repair helper stopped in the middle of the restart. Soundmap started it again and it cleaned up after itself. The sound service was stopped, and macOS is starting it again.")
        XCTAssertEqual(c.history.first?.text, c.lastRepairResult, "History says the same, without \"Repair was not run\"")
        try render(studio(c, .doctor), "s5-doctor-helper-ended-mid-repair")
    }

    /// F5: "Update helper" when macOS still refuses the new helper: restart the Mac.
    func testRound4DoctorUpdateHelperRestartTheMac() throws {
        outDir = Self.round4Dir
        /// A helper left by an older Soundmap that macOS will not replace until the Mac restarts.
        final class Refused: RepairService {
            var isReady = true
            var statusText = "Repair helper installed"
            func install() -> Bool { true }
            func restartSoundService(completion: @escaping (Bool, String) -> Void) { completion(false, "") }
            func allowance(completion: @escaping (RepairAllowance?) -> Void) { completion(nil) }
            func replaceHelper(completion: @escaping (Bool, String) -> Void) { completion(false, HelperWords.restartTheMac) }
        }
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let c = SoundmapController(audio: fx.makeAudioSystem(missingAudio: true), displays: fx.makeDisplays(missingAudio: true), processInfo: fx.makeProcessInfo(),
                                   windows: FakeWindowList(), engine: FakeEngine(), store: nil, repair: Refused())
        var st = c.settings; fx.applyNames(to: &st); st.onboardingDone = true; c.settings = st
        c.start(live: false)
        c.refreshRepairAllowance(); c.runDoctor()
        XCTAssertTrue(c.helperOutdated)
        c.replaceHelper()
        XCTAssertEqual(c.lastRepairResult, HelperWords.restartTheMac)
        try render(studio(c, .doctor), "s6-doctor-update-helper-restart-the-mac")
    }
}

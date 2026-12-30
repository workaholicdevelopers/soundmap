import AppKit
import SoundmapCore
@testable import SoundmapUI
import SwiftUI
import XCTest

/// Fix round 3 (25 Dec), builder A: the screens of E9, Dark and Light, into review/fix24/round3/screens-a/.
/// Offscreen only. Run with SOUNDMAP_SCREENSHOTS=1.
@MainActor
extension ScreenshotTests {
    static let round3EngineDir = ScreenshotTests.outDir.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("fix24/round3/screens-a")

    /// E9: the person pressed Repair and the helper answered that the AirPlay part of macOS could not be stopped
    /// (nothing was restarted), or could not be restarted with the sound service. Sound Doctor shows the helper's
    /// line and offers no further Repair.
    func testRound3AirPlayPartStuck() throws {
        outDir = Self.round3EngineDir
        for (ok, line, name) in [(false, RestartSequence.nothingRestartedLine, "a1-doctor-airplay-nothing-restarted"),
                                 (true, RestartSequence.airPlayStayedLine, "a2-doctor-airplay-not-restarted")] {
            let repair = FakeRepairService()
            let c = try makeController(missingAudio: true, repair: repair)
            c.repairSettleDelay = 0.05
            c.runDoctor()
            XCTAssertTrue(c.doctor.needsRepair)
            repair.scripted = (ok, line)
            c.repairNow()
            let until = Date().addingTimeInterval(3)
            while c.repairing && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            XCTAssertEqual(c.airPlayStuckLine, line)
            XCTAssertEqual(c.repairBlockedText, line)
            try render(studio(c, .doctor), name)
        }
    }
}

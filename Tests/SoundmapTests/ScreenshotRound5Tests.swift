import AppKit
import SoundmapCore
@testable import SoundmapUI
import SwiftUI
import XCTest

/// Fix round 5 (26 Dec), builder B: the iPhone remote is switched off in this version. The screens that changed, Dark
/// and Light, into review/fix24/round5/screens-b/. Offscreen only. Run with SOUNDMAP_SCREENSHOTS=1.
@MainActor
extension ScreenshotTests {
    static let round5Dir = ScreenshotTests.outDir.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("fix24/round5/screens-b")

    /// Settings as the app that ships shows it: ONE line in place of the switch, the button and the list of phones,
    /// also when the settings file says the remote is on and holds paired phones.
    func testRound5SettingsTheRemoteIsSwitchedOff() throws {
        outDir = Self.round5Dir
        let c = try makeController()
        c.settings.remoteEnabled = true
        XCTAssertFalse(c.settings.pairedPhones.isEmpty, "the fixture has a paired phone: it is not shown")
        try render(Stage { WindowChrome { SettingsPage(c: c).frame(width: 980, height: 900) } }, "t1-settings-remote-switched-off")
    }

    /// The first-run window: two steps, nothing about an iPhone or the Local Network.
    func testRound5OnboardingWithoutTheRemote() throws {
        outDir = Self.round5Dir
        let c = try makeController()
        try render(Stage { WindowChrome { OnboardingView(controller: c, status: PermissionStatus(audioCapture: true, helper: false, localNetwork: true, remoteOn: true)) } },
                   "t2-onboarding-without-the-remote")
    }
}

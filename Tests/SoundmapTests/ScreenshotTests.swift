import AppKit
import SoundmapCore
@testable import SoundmapUI
import SwiftUI
import XCTest

/// Renders every screen from the demo-desk fixture, Dark and Light, into review/r1/mac/.
/// Offscreen only: the window is never shown. Run with SOUNDMAP_SCREENSHOTS=1.
@MainActor
final class ScreenshotTests: XCTestCase {
    static let outDir: URL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("review/r1/mac")

    /// v1 screens go to review/r1/mac, v2 screens to review/v2/mac
    var outDir: URL = ScreenshotTests.outDir

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SOUNDMAP_SCREENSHOTS"] == "1",
                          "screenshots only on request")
        try FileManager.default.createDirectory(at: Self.outDir, withIntermediateDirectories: true)
    }

    // MARK: fixture controller

    func makeController(missingAudio: Bool = false, nothingPlaying: Bool = false, permissionMissing: Bool = false,
                        extraApps: [DeskFixture.FixtureApp] = [], configure: (inout DeskFixture) -> Void = { _ in },
                        battery: HeadphoneBatteryProviding? = nil, repair: FakeRepairService = FakeRepairService(), pulse: SoundServicePulse? = nil,
                        v2: (FakeAudioSystem, inout SoundmapSettings) -> Void = { _, _ in }) throws -> SoundmapController {
        var fx = try DeskFixture.load(fixtureURL("demo-desk"))
        fx.apps += extraApps
        configure(&fx)
        let audio = fx.makeAudioSystem(missingAudio: missingAudio)
        if nothingPlaying { audio.processList = [] }
        let engine = FakeEngine()
        let c = SoundmapController(audio: audio, displays: fx.makeDisplays(missingAudio: missingAudio), processInfo: fx.makeProcessInfo(),
                                   windows: FakeWindowList(), engine: engine, store: nil, repair: repair, pulse: pulse)
        var s = c.settings
        fx.applyNames(to: &s)
        s.onboardingDone = true
        s.activeSceneID = "work"   // the demo desk after picking Work
        s.remoteEnabled = true
        s.pairedPhones = ["tok-demo": "iPhone 17 Pro"]
        v2(audio, &s)
        c.battery = battery
        c.settings = s
        c.start(live: false)
        if permissionMissing { c.debugSetEngineState(.permissionMissing) }
        var lv: [String: [Float]] = [:]
        var win: [String: UInt32] = [:]
        for a in fx.apps where a.playing {
            let l = Float(a.level ?? 0.5)
            lv[a.bundleID] = [l, l * 0.86]
            if let i = a.windowOnDisplay, i < fx.displays.count { win[a.bundleID] = fx.displays[i].id }
        }
        c.setLevels(lv)
        c.levels.mic = 0.42
        c.remote.running = true
        c.remote.port = 7655
        c.remote.macName = "Mac Studio"
        c.remote.connected = ["iPhone 17 Pro"]
        c.setWindowDisplays(win)
        let base = Calendar.current.date(bySettingHour: 21, minute: 14, second: 0, of: Date())!
        c.setHistory((fx.history ?? []).enumerated().map { i, t in HistoryEvent(date: base.addingTimeInterval(Double(-i * 7 * 60 - i * i * 60)), text: t, kind: .route) })
        c.runDoctor()
        return c
    }

    // MARK: rendering

    func render<V: View>(_ view: V, _ name: String, size: CGSize? = nil) throws {
        for dark in [true, false] {
            let root = view.themed().environment(\.colorScheme, dark ? .dark : .light)
            let host = NSHostingView(rootView: root)
            let win = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 100, height: 100), styleMask: [.borderless], backing: .buffered, defer: true)
            win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            win.contentView = host
            let sz = size ?? host.fittingSize
            win.setContentSize(sz)
            host.frame = CGRect(origin: .zero, size: sz)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            host.layoutSubtreeIfNeeded()
            let scale = 2
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(sz.width) * scale, pixelsHigh: Int(sz.height) * scale,
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw XCTSkip("no rep") }
            rep.size = sz
            host.cacheDisplay(in: host.bounds, to: rep)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let url = outDir.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png")
            try rep.representation(using: .png, properties: [:])!.write(to: url)
            win.contentView = nil
        }
    }

    /// Backdrop like the design board: aurora + a soft desktop.
    struct Stage<Content: View>: View {
        @Environment(\.palette) var p
        var content: Content
        init(@ViewBuilder _ c: () -> Content) { content = c() }
        var body: some View {
            ZStack { AuroraBackground(); content.padding(40) }
                .environment(\.liveAnimations, false)
        }
    }

    struct PanelChrome<Content: View>: View {
        @Environment(\.palette) var p
        var content: Content
        init(@ViewBuilder _ c: () -> Content) { content = c() }
        var body: some View {
            content
                .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(p.isDark ? Color(hex: 0x141925, alpha: 0.94) : Color(hex: 0xFBFCFE, alpha: 0.96)))
                .glass(22, strong: true)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
    }

    struct WindowChrome<Content: View>: View {
        @Environment(\.palette) var p
        var content: Content
        init(@ViewBuilder _ c: () -> Content) { content = c() }
        var body: some View {
            content
                .background(AuroraBackground(intensity: 0.7))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(p.line2))
                .shadow(color: .black.opacity(p.isDark ? 0.6 : 0.18), radius: 30, y: 18)
        }
    }

    func studioSmall(_ c: SoundmapController, _ page: StudioPage) -> some View {
        Stage { WindowChrome { StudioView(controller: c, page: .constant(page), drawTrafficLights: true).frame(width: 940, height: 640) } }
    }

    func studio(_ c: SoundmapController, _ page: StudioPage) -> some View {
        Stage { WindowChrome { StudioView(controller: c, page: .constant(page), drawTrafficLights: true).frame(width: 1240, height: 760) } }
    }

    // MARK: tests

    func testPanel() throws {
        let c = try makeController()
        try render(Stage { PanelChrome { PanelView(controller: c) } }, "01-panel")
        try render(Stage { MainOutputPicker(c: c).background(AuroraBackground(intensity: 0.4)) }, "01d-main-output-picker")
    }

    func testPanelEmptyAndPermission() throws {
        let c = try makeController(nothingPlaying: true, permissionMissing: true)
        try render(Stage { PanelChrome { PanelView(controller: c) } }, "01b-panel-empty-permission")
    }

    func testMixer() throws { try render(studio(try makeController(), .mixer), "02-studio-mixer") }
    func testDeskMap() throws {
        let c = try makeController()
        c.setFollowWindow(true)
        try render(studio(c, .deskMap), "03-desk-map")
    }
    func testDoctorMissing() throws { try render(studio(try makeController(missingAudio: true), .doctor), "04-doctor-missing") }
    func testDoctorOK() throws { try render(studio(try makeController(), .doctor), "04b-doctor-ok") }
    func testScenes() throws { try render(studio(try makeController(), .scenes), "05-scenes") }
    func testOutputs() throws { try render(studio(try makeController(), .outputs), "06-outputs") }
    func testMicrophone() throws { try render(studio(try makeController(), .microphone), "07-microphone") }
    func testSettings() throws { try render(studio(try makeController(), .settings), "08-settings") }
    func testEQ() throws {
        let c = try makeController()
        try render(Stage { WindowChrome { EQSheet(c: c, bundleID: "com.apple.Music") } }, "09-eq")
    }
    func testOnboarding() throws {
        let c = try makeController()
        try render(Stage { WindowChrome { OnboardingView(controller: c, status: PermissionStatus(audioCapture: nil, helper: false)) } }, "11-onboarding")
        try render(Stage { WindowChrome { OnboardingView(controller: c, status: PermissionStatus(audioCapture: true, helper: true,
                                                                                                  localNetwork: true, remoteOn: true)) } }, "11b-onboarding-all-allowed")
    }
    func testHUDAndBadge() throws {
        try render(Stage { MicMutedBadge() }, "12-mic-badge")
    }
    func testPairing() throws {
        let c = try makeController()
        c.remote.pairingCode = "630617"
        c.remote.pairingExpires = Date().addingTimeInterval(102)
        try render(Stage { WindowChrome { PairingView(controller: c) } }, "13-pairing-code")
        try render(Stage { WindowChrome { PairingView(controller: c, pairedName: "iPhone 17 Pro") } }, "13b-pairing-done")
    }
    /// Fix round 1: Studio at its new minimum size (fits a 1024 × 768 screen).
    func testStudioSmallScreen() throws {
        let c = try makeController()
        for (page, name) in [(StudioPage.mixer, "mixer"), (.deskMap, "desk-map"), (.scenes, "scenes"), (.outputs, "outputs"),
                             (.microphone, "microphone"), (.doctor, "doctor"), (.settings, "settings")] {
            try render(studioSmall(c, page), "16-studio-940-\(name)")
        }
    }

    /// Fix round 2: Safari lost its sound five times in an hour. The Doctor shows it as an issue with a count, the
    /// history keeps one line for it with "×5", and the Desk Map's History opens over the map on a 1024-wide screen.
    func testRepeatedLossesAndNarrowHistory() throws {
        let c = try makeController()
        for i in 0..<5 {
            c.routeEvent(RouteEvent(bundleID: "com.apple.Safari", problem: "went silent although it was still playing", fixed: true,
                                    date: Date().addingTimeInterval(Double(i - 5) * 240)))
        }
        try render(studio(c, .doctor), "04d-doctor-repeated-losses")
        try render(Stage { WindowChrome { DeskMapPage(c: c, sideOpen: true).frame(width: 716, height: 640) } }, "17-desk-map-940-history-open")
        try render(Stage { WindowChrome { DeskMapPage(c: c).frame(width: 716, height: 640) } }, "17b-desk-map-940-history-button")
    }

    /// Fix round 2: a Mac with no screen speakers showed "0/0 screens have sound".
    func testDoctorWithoutScreenSpeakers() throws {
        let c = try makeController { fx in
            fx.displays = [fx.displays[0]]
            fx.displays[0].isBuiltin = true
            fx.displays[0].supportsAudio = false
        }
        try render(studioSmall(c, .doctor), "04c-doctor-no-screen-speakers")
    }

    /// Fix round 3: one screen without speakers and nine apps with no window (the tester's VM): their orbs sit in a row
    /// under the screen's caption, near the outputs they play on, none hidden and none on the caption.
    func testDeskMapWindowlessApps() throws {
        let c = try makeController { fx in
            fx.displays = [fx.displays[0]]
            fx.displays[0].supportsAudio = false
            let other = fx.devices.first { $0.uid != fx.defaultOutput && $0.outputChannels > 0 && !$0.isHidden }?.uid ?? fx.defaultOutput
            fx.apps = fx.apps.map { var a = $0; a.windowOnDisplay = nil; a.playing = false; return a }
            for i in 0..<9 {
                fx.apps.append(.init(bundleID: "pid:\(7300 + i)", name: "afplay · \(7300 + i)", pid: 7300 + Int32(i), playing: true,
                                     volume: 1, outputs: [i % 3 == 0 ? other : fx.defaultOutput], level: 0.3 + Double(i % 4) * 0.12))
            }
        }
        try render(studioSmall(c, .deskMap), "03c-desk-map-windowless-apps")
    }

    /// Fix round 2: two copies of one app are told apart on the Mixer strips; onboarding fits above the Dock at 768.
    func testMixerTwinsAndCompactOnboarding() throws {
        let c = try makeController(extraApps: [
            .init(bundleID: "pid:7103", name: "afplay · 7103", pid: 7103, playing: true, volume: 1, level: 0.6),
            .init(bundleID: "pid:7104", name: "afplay · 7104", pid: 7104, playing: true, volume: 0.5, level: 0.4),
        ]) { fx in fx.apps = fx.apps.filter { ["com.apple.Music", "com.apple.Safari"].contains($0.bundleID) || $0.bundleID.hasPrefix("pid:") } }
        try render(studioSmall(c, .mixer), "02b-studio-mixer-twins")
        try render(Stage { WindowChrome { OnboardingView(controller: c, status: PermissionStatus(audioCapture: nil, helper: false), compact: true) } },
                   "11c-onboarding-compact")
    }

    /// Fix round 1: nine apps on a 768-px screen — the panel stops at the screen edge and "Playing now" scrolls;
    /// two afplay processes are told apart.
    func testPanelManyApps() throws {
        let extra: [DeskFixture.FixtureApp] = [
            .init(bundleID: "com.spotify.client", name: "Spotify", pid: 7101, playing: true, volume: 0.8, level: 0.5),
            .init(bundleID: "com.apple.podcasts", name: "Podcasts", pid: 7102, playing: true, volume: 1, level: 0.3),
            .init(bundleID: "pid:7103", name: "afplay · 7103", pid: 7103, playing: true, volume: 1, level: 0.6),
            .init(bundleID: "pid:7104", name: "afplay · 7104", pid: 7104, playing: true, volume: 0.5, level: 0.4),
        ]
        let c = try makeController(extraApps: extra)
        try render(Stage { PanelChrome { PanelView(controller: c).environment(\.panelMaxHeight, 768 - 24 - 16) } }, "01c-panel-many-apps")
    }

    /// Writes the app icon PNGs into Mac/Resources/Assets.xcassets (run when the art changes).
    func testAppIcon() throws {
        let set = Self.outDir.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Mac/Resources/Assets.xcassets/AppIcon.appiconset")
        try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
        var images: [[String: String]] = []
        for pt in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let px = pt * scale
                let host = NSHostingView(rootView: AppIconArt(canvas: CGFloat(px)).environment(\.palette, Palette.dark))
                let win = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: px, height: px), styleMask: [.borderless], backing: .buffered, defer: true)
                win.contentView = host
                host.frame = CGRect(x: 0, y: 0, width: px, height: px)
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                           isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                rep.size = CGSize(width: px, height: px)
                host.cacheDisplay(in: host.bounds, to: rep)
                let name = "icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"
                try rep.representation(using: .png, properties: [:])!.write(to: set.appendingPathComponent(name))
                images.append(["idiom": "mac", "size": "\(pt)x\(pt)", "scale": "\(scale)x", "filename": name])
                win.contentView = nil
            }
        }
        let json: [String: Any] = ["images": images, "info": ["version": 1, "author": "xcode"]]
        try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]).write(to: set.appendingPathComponent("Contents.json"))
        try #"{"info":{"version":1,"author":"xcode"}}"#.write(to: set.deletingLastPathComponent().appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
        // a preview for the review folder
        try render(Stage { AppIconArt(canvas: 256) }, "15-app-icon")
    }

    func testOutputPicker() throws {
        let c = try makeController()
        try render(Stage { PanelChrome { OutputPicker(c: c, bundleID: "com.apple.Safari") } }, "10-output-picker")
    }
}

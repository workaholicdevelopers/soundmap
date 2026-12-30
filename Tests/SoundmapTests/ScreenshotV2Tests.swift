import AppKit
import SoundmapCore
@testable import SoundmapUI
import SwiftUI
import XCTest

/// v2 screens (Space, Headphones, Hi-Fi Guard, device sound), Dark and Light, into review/v2/mac/.
/// Stand-in AirPods with a made-up name and address. Offscreen only. Run with SOUNDMAP_SCREENSHOTS=1.
@MainActor
extension ScreenshotTests {
    static let v2Dir = ScreenshotTests.outDir.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("v2/mac")
    static let podsOut = "02-00-00-AA-BB-02:output", podsIn = "02-00-00-AA-BB-02:input"

    /// The demo desk with AirPods 2 as the main output, Music + Safari playing on them.
    func v2Controller(callMode: Bool = false, space: Bool = true, battery: (Int, Int, Int?) = (82, 79, 64), tracking: HeadTrackingStatus.Source = .camera,
                      configure: (inout SoundmapSettings) -> Void = { _ in }) throws -> SoundmapController {
        outDir = Self.v2Dir
        let pods = FakeHeadphoneBattery([HeadphoneInfo(name: "Studio AirPods", address: "02:00:00:aa:bb:02", productID: 0x200F,
                                                       left: battery.0, right: battery.1, caseLevel: battery.2, firmware: "6F21")])
        let c = try makeController(battery: pods) { audio, s in
            audio.deviceList += [
                AudioDevice(id: 90, uid: Self.podsOut, name: "Studio AirPods", manufacturer: "Apple Inc.", transport: .bluetooth, outputChannels: 2,
                            sampleRate: callMode ? 24_000 : 48_000, hasHardwareVolume: true),
                AudioDevice(id: 91, uid: Self.podsIn, name: "Studio AirPods", manufacturer: "Apple Inc.", transport: .bluetooth, outputChannels: 0, inputChannels: 1, sampleRate: 24_000)]
            audio.defaultOutput = Self.podsOut
            if callMode {
                audio.processList.append(AudioProcess(id: 700, pid: 1103, bundleID: "com.apple.FaceTime", isRunningOutput: true, isRunningInput: true, inputDeviceIDs: [91]))
            }
            s.mainOutputUID = Self.podsOut
            s.space.enabled = space
            s.space.room = .livingRoom
            s.space.headTracking = tracking != .none
            s.space.cameraAllowed = tracking == .camera
            for b in ["com.apple.Music", "com.apple.Safari"] { s.apps[b, default: AppSettings()].outputs = [Self.podsOut]; s.apps[b]?.pinned = true }
            s.apps["com.apple.Safari"]?.room = .cinema
            s.devices[Self.podsOut, default: DeviceSettings()].eq = DeviceEQ(preset: .airPods2)
            s.devices[Self.podsOut]?.loudness = true
            configure(&s)
        }
        c.readBattery()
        c.refresh()
        (c.engine as? FakeEngine)?.scriptedPersonalizedHRTF = false
        c.tickForTests()
        var h = HeadTrackingStatus()
        h.source = space ? tracking : .none
        h.cameraOn = space && tracking == .camera
        h.faceSeen = true
        h.yaw = 24
        c.headTracking = h
        return c
    }

    func testV2Space() throws {
        try render(studio(try v2Controller(), .space), "20-space")
        try render(studio(try v2Controller(space: false, tracking: .none), .space), "20b-space-off")
        try render(studioSmall(try v2Controller { $0.space.layout = .surround51; $0.space.room = .off }, .space), "20c-space-940-5.1")
    }

    func testV2Headphones() throws {
        try render(studio(try v2Controller(), .headphones), "21-headphones")
        try render(studio(try v2Controller(callMode: true, battery: (18, 9, nil)), .headphones), "21b-headphones-call-mode-low-battery")
        // no AirPods: the USB headset is the headphones (no battery to show)
        let usb = try makeController()
        outDir = Self.v2Dir
        try render(studioSmall(usb, .headphones), "21c-headphones-940-usb-headset")
        try render(studioSmall(try v2Controller(), .headphones), "21d-headphones-940-airpods")
    }

    func testV2Panel() throws {
        try render(Stage { PanelChrome { PanelView(controller: try! v2Controller()) } }, "22-panel-airpods")
        try render(Stage { PanelChrome { PanelView(controller: try! v2Controller(callMode: true)) } }, "22b-panel-call-mode")
    }

    func testV2OutputsAndSheet() throws {
        let c = try v2Controller { s in
            s.devices["22220356-0000-0000-2722-0103805F3678", default: DeviceSettings()].surround = true
        }
        try render(Stage { WindowChrome { OutputsPage(c: c, initiallyOpen: Self.podsOut).frame(width: 1028, height: 1560) } }, "23-outputs-airpods")
        try render(Stage { WindowChrome { HeadTrackingSheet(c: c) {} } }, "24-head-tracking-sheet")
    }

    func testV2TVSurround() throws {
        // the Outputs page with the 6-channel TV opened
        let c = try v2Controller { s in s.devices["22220356-0000-0000-2722-0103805F3678", default: DeviceSettings()].surround = true }
        try render(Stage { WindowChrome { OutputsPage(c: c, initiallyOpen: "22220356-0000-0000-2722-0103805F3678").frame(width: 1028, height: 760) } }, "23b-outputs-tv-surround")
    }

    /// Fix round v2-1: no camera (M4), the Bluetooth mic not metered (H1), 7.1.4 diagram in the sheet (L1)
    func testV2FixRound1() throws {
        func noCamera() throws -> SoundmapController {
            let c = try v2Controller { $0.mainOutputUID = "22220234-0000-0000-0F20-010380341D78" }
            var h = HeadTrackingStatus()
            h.source = .none
            h.cameraOn = false
            h.problem = "No camera found. Head tracking needs a camera or AirPods with motion sensors."
            h.problemShort = "No camera found"
            c.headTracking = h
            return c
        }
        try render(studio(try noCamera(), .space), "20d-space-no-camera")
        // fix round v2-2: while macOS asks for the camera, the page says so (not "Looking for your face")
        let waiting = try noCamera()
        var w = waiting.headTracking
        w.problem = "macOS is asking whether Soundmap may use the camera. Head tracking starts when you allow it."
        w.problemShort = "Waiting for camera permission"
        waiting.headTracking = w
        try render(studio(waiting, .space), "20e-space-camera-permission-pending")
        try render(Stage { WindowChrome { HeadTrackingSheet(c: try! noCamera()) {} } }, "24b-head-tracking-sheet-no-camera-714")
        let m = try v2Controller { $0.hiFiGuard.allowHeadsetMic = true }
        (m.audio as? FakeAudioSystem)?.defaultInput = Self.podsIn
        m.refresh()
        m.startMicMeter()
        try render(studio(m, .microphone), "25-microphone-bluetooth-not-metered")
    }
}

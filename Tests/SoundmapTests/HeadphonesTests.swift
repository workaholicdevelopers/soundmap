import SoundmapCore
import XCTest

/// v2 Hi-Fi Guard, AirPods card, Space routing and device sound, on the demo-desk fixture plus stand-in AirPods
/// (made-up address; fakes only, no audio hardware).
@MainActor
final class HeadphonesTests: XCTestCase {
    let desk = "22220234-0000-0000-0F20-010380341D78"
    let tv = "22220356-0000-0000-2722-0103805F3678"
    let usb = "AppleUSBAudioEngine:DEMO:USB Headset:DEMO0001:1"
    let podsOut = "02-00-00-AA-BB-02:output"
    let podsIn = "02-00-00-AA-BB-02:input"

    func airPods(rate: Double = 48_000) -> [AudioDevice] {
        [AudioDevice(id: 90, uid: podsOut, name: "Studio AirPods", manufacturer: "Apple Inc.", transport: .bluetooth, outputChannels: 2, sampleRate: rate, hasHardwareVolume: true),
         AudioDevice(id: 91, uid: podsIn, name: "Studio AirPods", manufacturer: "Apple Inc.", transport: .bluetooth, outputChannels: 0, inputChannels: 1, sampleRate: 24_000)]
    }

    struct Rig { var c: SoundmapController; var audio: FakeAudioSystem; var engine: FakeEngine; var battery: FakeHeadphoneBattery }

    func rig(podsMain: Bool = true, inputOnPods: Bool = true, configure: (inout SoundmapSettings) -> Void = { _ in }) throws -> Rig {
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let audio = fx.makeAudioSystem()
        audio.deviceList += airPods()
        if podsMain { audio.defaultOutput = podsOut }
        audio.defaultInput = inputOnPods ? podsIn : usb
        let engine = FakeEngine()
        let battery = FakeHeadphoneBattery([HeadphoneInfo(name: "Studio AirPods", address: "02:00:00:aa:bb:02", productID: 0x200F, left: 96, right: 97, caseLevel: nil)])
        let c = SoundmapController(audio: audio, displays: fx.makeDisplays(), processInfo: fx.makeProcessInfo(), windows: FakeWindowList(),
                                   engine: engine, store: nil, repair: FakeRepairService())
        c.battery = battery
        var s = c.settings
        fx.applyNames(to: &s)
        configure(&s)
        c.settings = s
        c.start(live: false)
        return Rig(c: c, audio: audio, engine: engine, battery: battery)
    }

    // MARK: Hi-Fi Guard

    func testGuardMovesTheInputOffTheAirPodsMic() throws {
        let r = try rig()
        XCTAssertEqual(r.audio.defaultInput, usb, "the first non-Bluetooth mic (DEMO) took over")
        XCTAssertEqual(r.c.headset?.outputUID, podsOut)
        XCTAssertEqual(r.c.headset?.qualityLabel, "Hi-Fi · 48 kHz")
        XCTAssertTrue(r.c.history.contains { $0.text.contains("kept the microphone on") })
        // the user (or an app) puts the AirPods mic back as default: moved again
        r.audio.defaultInput = podsIn
        r.c.refresh()
        XCTAssertEqual(r.audio.defaultInput, usb)
    }

    func testGuardPrefersTheChosenMicAndLeavesSpeakersAlone() throws {
        let r = try rig { $0.hiFiGuard.preferredMics = ["BlackHole2ch_UID", "missing-mic"] }
        XCTAssertEqual(r.audio.defaultInput, "BlackHole2ch_UID", "a preferred mic wins, even a virtual one")
        let s = try rig(podsMain: false)
        XCTAssertEqual(s.audio.defaultInput, podsIn, "AirPods are not the output: nothing to guard")
        XCTAssertNil(s.c.headset)
        let off = try rig { $0.hiFiGuard.enabled = false }
        XCTAssertEqual(off.audio.defaultInput, podsIn)
    }

    func testAllowingTheHeadsetMicOnPurposeAndResetOnDisconnect() throws {
        let r = try rig()
        r.c.setAllowHeadsetMic(true)
        XCTAssertEqual(r.audio.defaultInput, podsIn, "allowed: the AirPods mic is used")
        r.c.refresh()
        XCTAssertEqual(r.audio.defaultInput, podsIn, "and stays")
        r.audio.unplug(podsOut); r.audio.unplug(podsIn)
        r.c.refresh()
        XCTAssertFalse(r.c.settings.hiFiGuard.allowHeadsetMic, "switches itself off when the headset goes")
    }

    func testCallModeNamesTheAppAndSwitchBackAdvice() throws {
        let r = try rig(inputOnPods: false)
        // Zoom opens the AirPods mic: Bluetooth drops to 24 kHz
        r.audio.processList.append(AudioProcess(id: 700, pid: 4242, bundleID: "us.zoom.xos", isRunningOutput: false, isRunningInput: true, inputDeviceIDs: [91]))
        r.audio.deviceList = r.audio.deviceList.map { d in var d = d; if d.uid == podsOut { d.sampleRate = 24_000 }; return d }
        r.c.refresh()
        let hs = try XCTUnwrap(r.c.headset)
        XCTAssertTrue(hs.callMode)
        XCTAssertEqual(hs.micHolders, ["us.zoom.xos"])
        XCTAssertEqual(hs.qualityLabel, "Call mode · 24 kHz")
        XCTAssertTrue(r.c.history.contains { $0.text.contains("opened the") && $0.text.contains("call quality") }, "\(r.c.history.map(\.text))")
        // one click; Zoom keeps the AirPods mic itself, so after 2 s the banner says what to do in Zoom
        var t = Date()
        r.c.now = { t }
        r.c.switchBackToHiFi()
        XCTAssertNil(r.c.hiFiAdvice)
        t = t.addingTimeInterval(3)
        let advice = try XCTUnwrap(r.c.hiFiAdvice)
        r.c.tickForTests()
        XCTAssertEqual(r.c.shownHiFiAdvice, advice, "published by the slow tick so the banner redraws (VM finding)")
        XCTAssertTrue(advice.contains("picked the") && advice.contains("DEMO"), advice)
        // Zoom lets go: hi-fi again, no advice
        r.audio.processList.removeAll { $0.bundleID == "us.zoom.xos" }
        r.audio.deviceList = r.audio.deviceList.map { d in var d = d; if d.uid == podsOut { d.sampleRate = 48_000 }; return d }
        r.c.refresh()
        XCTAssertEqual(r.c.headset?.callMode, false)
        XCTAssertNil(r.c.hiFiAdvice)
    }

    /// VM finding: Soundmap's own route to a device with a mic showed Soundmap as the app "using the mic".
    func testSoundmapItselfNeverHoldsTheMic() {
        let devs = airPods()
        let me = AudioProcess(id: 1, pid: getpid(), bundleID: "com.workaholicdevelopers.soundmap", isRunningOutput: true, isRunningInput: true, inputDeviceIDs: [91])
        let d = HiFiGuard.decide(devices: devs, processes: [me], mainOutputUID: podsOut, defaultInputUID: usb, settings: HiFiGuardSettings())
        XCTAssertEqual(d.status?.micHolders, [])
        XCTAssertEqual(d.status?.callMode, false)
    }

    func testBluetoothAddressAndHeadphoneGuess() {
        let d = airPods()[0]
        XCTAssertEqual(d.bluetoothAddress, "02:00:00:aa:bb:02")
        XCTAssertTrue(d.looksLikeHeadphones)
        XCTAssertFalse(AudioDevice(id: 1, uid: "x", name: "JBL Speaker", transport: .bluetooth, outputChannels: 2).looksLikeHeadphones)
        var jack = AudioDevice(id: 2, uid: "BuiltInHeadphoneOutputDevice", name: "External Headphones", transport: .builtIn, outputChannels: 2)
        XCTAssertTrue(jack.looksLikeHeadphones)
        jack.name = "Mac Studio Speakers"; jack.headphoneJack = false
        XCTAssertFalse(jack.looksLikeHeadphones)
        XCTAssertTrue(AudioDevice(id: 3, uid: "u", name: "DEMO USB Headset", transport: .usb, outputChannels: 2).looksLikeHeadphones)
    }

    // MARK: AirPods card

    func testBatteryParserWithSystemProfilerJSON() throws {
        // the shape of `system_profiler SPBluetoothDataType -json` on macOS 27 (made-up name, address and serials)
        let json = """
        {"SPBluetoothDataType":[{"controller_properties":{"controller_state":"attrib_on"},
         "device_connected":[{"Studio AirPods":{"device_address":"02:00:00:AA:BB:02","device_batteryLevelLeft":"18%",
           "device_batteryLevelRight":"100%","device_batteryLevelCase":"64%","device_firmwareVersion":"6F21","device_minorType":"Headphones",
           "device_productID":"0x200F","device_serialNumber":"DEMO0000001","device_vendorID":"0x004C"}},
          {"Desk Keyboard":{"device_address":"02:00:00:AA:BB:05","device_minorType":"Keyboard","device_productID":"0x029C"}}],
         "device_not_connected":[{"Old Buds":{"device_address":"02:00:00:AA:BB:06","device_minorType":"Headphones"}}]}]}
        """
        // every connected device with a battery or a class comes back (the class tells speakers from headphones);
        // only headphones are headphones (a keyboard is not shown on the AirPods card)
        let all = HeadphoneBatteryParser.parse(Data(json.utf8))
        XCTAssertEqual(all.map(\.minorType), ["Headphones", "Keyboard"])
        let list = all.filter(\.isHeadphones)
        XCTAssertEqual(list.count, 1)
        let h = list[0]
        XCTAssertEqual(h.address, "02:00:00:aa:bb:02")
        XCTAssertEqual([h.left, h.right, h.caseLevel], [18, 100, 64])
        XCTAssertEqual(h.model?.name, "AirPods (2nd generation)")
        XCTAssertEqual(h.model?.hasMotion, false, "AirPods 2 have no head-motion sensors")
        XCTAssertNil(h.inEar, "macOS does not report in-ear state for these")
        XCTAssertEqual(h.lowest, 18)
    }

    func testLowBatteryAlertsOncePerCrossing() {
        var a = BatteryAlerts()
        func pods(_ l: Int, _ r: Int) -> [HeadphoneInfo] { [HeadphoneInfo(name: "Studio AirPods", address: "a", left: l, right: r)] }
        XCTAssertEqual(a.update(pods(50, 60)), [])
        XCTAssertEqual(a.update(pods(20, 60)).map(\.threshold), [20])
        XCTAssertEqual(a.update(pods(19, 60)), [], "once")
        XCTAssertEqual(a.update(pods(10, 21)).map { "\($0.part)\($0.threshold)" }, ["Left10"])
        XCTAssertEqual(a.update(pods(9, 8)).map { "\($0.part)\($0.threshold)" }, ["Right10"], "a jump past both thresholds gives one alert")
        XCTAssertEqual(a.update(pods(80, 80)), [], "charged: re-armed")
        XCTAssertEqual(a.update(pods(15, 80)).map(\.threshold), [20])
    }

    func testControllerReadsBatteryAndAlerts() throws {
        let r = try rig()
        XCTAssertEqual(r.c.cardHeadphones?.info?.left, 96)
        XCTAssertEqual(r.c.cardHeadphones?.outputUID, podsOut)
        var alerts: [BatteryAlerts.Alert] = []
        r.c.onLowBattery = { alerts.append($0) }
        r.battery.list[0].left = 9
        r.c.readBattery()
        XCTAssertEqual(alerts.map(\.threshold), [10])
        XCTAssertTrue(r.c.history.contains { $0.text.contains("left AirPod") && $0.text.contains("9 %") })
    }

    // MARK: Space routing

    func testSpaceOnlyBinauralOnHeadphonesWideOnSpeakersSurroundOnTV() throws {
        let r = try rig { s in
            s.space.enabled = true
            s.space.speakers = .wide
            s.devices[self.tv, default: DeviceSettings()].surround = true
            s.apps["com.apple.Music"]?.outputs = [self.podsOut, self.desk]
        }
        let music = try XCTUnwrap(r.engine.plans["com.apple.Music"])
        XCTAssertEqual(music.outputs.map(\.mode), [.binaural, .wide], "AirPods get Space, the desk speakers get Wide")
        XCTAssertEqual(music.space?.layout, .surround714)
        XCTAssertEqual(r.engine.plans["com.apple.Safari"]?.outputs.map(\.mode), [.surround51], "the 6-channel TV plays the 5.1 upmix")
        // a USB headset is headphones too; the user can say otherwise
        XCTAssertEqual(r.engine.plans["com.apple.FaceTime"]?.outputs.map(\.mode), [.binaural])
        r.c.setDeviceHeadphones(usb, false)
        XCTAssertEqual(r.engine.plans["com.apple.FaceTime"]?.outputs.map(\.mode), [.wide])
        // per app off; A/B compare sends mix 0 without rebuilding anything
        r.c.setAppSpace("com.apple.Music", .off)
        XCTAssertEqual(r.engine.plans["com.apple.Music"]?.outputs.map(\.mode), [.stereo, .stereo])
        r.c.setAppSpace("com.apple.Music", nil)
        r.c.updateSpace { $0.compareOff = true }
        XCTAssertEqual(r.engine.plans["com.apple.Music"]?.space?.mix, 0)
        XCTAssertEqual(r.engine.plans["com.apple.Music"]?.outputs.first?.mode, .binaural)
        // a 2-channel output never gets surround
        r.c.setDeviceSurround(desk, true)
        XCTAssertEqual(r.c.router.outputMode("com.apple.Music", desk), .wide)
        // room per app over the global one
        r.c.updateSpace { $0.room = .studio }
        r.c.setAppRoom("com.apple.Music", .cinema)
        XCTAssertEqual(r.engine.plans["com.apple.Music"]?.space?.room, .cinema)
        // device EQ + loudness reach the plan of that output only
        r.c.setDeviceEQ(podsOut, DeviceEQ(preset: .airPods2))
        r.c.setDeviceLoudness(podsOut, true)
        let m2 = try XCTUnwrap(r.engine.plans["com.apple.Music"])
        XCTAssertEqual(m2.outputs[0].eqGains, DeviceEQPreset.airPods2.gains)
        XCTAssertTrue(m2.outputs[0].loudness)
        XCTAssertEqual(m2.outputs[1].eqGains, [])
        // headphone motion: the mixer tracks the head itself only when head tracking is on
        r.c.headphoneMotion = true
        XCTAssertEqual(r.engine.plans["com.apple.Music"]?.space?.headphoneTracking, false)
        r.c.updateSpace { $0.headTracking = true }
        XCTAssertEqual(r.engine.plans["com.apple.Music"]?.space?.headphoneTracking, true)
    }

    func testSpaceOffByDefaultAndV1SettingsStillLoad() throws {
        let r = try rig()
        XCTAssertTrue(r.engine.plans.values.allSatisfy { $0.outputs.allSatisfy { $0.mode == .stereo } && $0.space == nil })
        // a v1 settings file (no v2 keys) keeps every app and device setting
        let v1 = #"{"schema":1,"masterVolume":0.5,"apps":{"com.apple.Music":{"volume":0.7,"muted":false,"outputs":[],"eq":{"preset":"bass","gains":[6,5,4,2,0,0,0,0,0,0]},"pinned":true}},"devices":{"x":{"volume":0.8,"balance":0,"delayMs":20}}}"#
        let s = try JSONDecoder().decode(SoundmapSettings.self, from: Data(v1.utf8))
        XCTAssertEqual(s.apps["com.apple.Music"]?.volume, 0.7)
        XCTAssertEqual(s.devices["x"]?.delayMs, 20)
        XCTAssertFalse(s.space.enabled)
        XCTAssertTrue(s.hiFiGuard.enabled, "Hi-Fi Guard on by default")
        // and v2 settings round-trip
        var t = s
        t.space.enabled = true; t.space.layout = .surround51; t.space.room = .livingRoom
        t.devices["x"]?.eq = DeviceEQ(preset: .warm); t.apps["com.apple.Music"]?.space = .off
        let back = try JSONDecoder().decode(SoundmapSettings.self, from: JSONEncoder().encode(t))
        XCTAssertEqual(back, t)
    }

    func testEarProfileAnswerReachesTheUI() throws {
        let r = try rig { $0.space.enabled = true }
        r.engine.scriptedPersonalizedHRTF = false
        r.c.tickForTests()
        XCTAssertEqual(r.c.spatial.personalizedHRTF, false)
        XCTAssertGreaterThan(r.c.spatial.binauralRoutes, 0)
        r.c.setHeadPose(yaw: 30, pitch: 0, roll: 0)
        XCTAssertEqual(r.engine.headPose.0, 30)
    }
}

import XCTest
@testable import SoundmapCore
import SoundmapProtocol

func fixtureURL(_ name: String) -> URL {
    let b = Bundle(for: FixtureAnchor.self)
    if let u = b.url(forResource: name, withExtension: "json", subdirectory: "Fixtures") { return u }
    return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/\(name).json")
}
final class FixtureAnchor {}
func demoDesk() throws -> DeskFixture { try DeskFixture.load(fixtureURL("demo-desk")) }

final class ProtocolTests: XCTestCase {
    func json(_ d: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:] }

    func testClientMessagesDecodeSpecExamples() throws {
        XCTAssertEqual(try RemoteCodec.decodeClient(Data(#"{"t":"hello","v":1,"token":"abc"}"#.utf8)), .hello(v: 1, token: "abc"))
        XCTAssertEqual(try RemoteCodec.decodeClient(Data(#"{"t":"pair","code":"123456","device":"My iPhone"}"#.utf8)),
                       .pair(code: "123456", device: "My iPhone"))
        XCTAssertEqual(try RemoteCodec.decodeClient(Data(#"{"t":"setMaster","volume":0.5}"#.utf8)), .setMaster(volume: 0.5))
        XCTAssertEqual(try RemoteCodec.decodeClient(Data(#"{"t":"setMasterMute","muted":true}"#.utf8)), .setMasterMute(muted: true))
        XCTAssertEqual(try RemoteCodec.decodeClient(Data(#"{"t":"setAppVolume","bundleId":"com.spotify.client","volume":1.4}"#.utf8)),
                       .setAppVolume(bundleId: "com.spotify.client", volume: 1.4))
        XCTAssertEqual(try RemoteCodec.decodeClient(Data(#"{"t":"setAppMute","bundleId":"a","muted":false}"#.utf8)), .setAppMute(bundleId: "a", muted: false))
        XCTAssertEqual(try RemoteCodec.decodeClient(Data(#"{"t":"setAppOutputs","bundleId":"a","outputs":["u1","u2"]}"#.utf8)),
                       .setAppOutputs(bundleId: "a", outputs: ["u1", "u2"]))
        XCTAssertEqual(try RemoteCodec.decodeClient(Data(#"{"t":"activateScene","id":"movie"}"#.utf8)), .activateScene(id: "movie"))
        XCTAssertThrowsError(try RemoteCodec.decodeClient(Data(#"{"t":"nope"}"#.utf8)))
        XCTAssertThrowsError(try RemoteCodec.decodeClient(Data(#"{"volume":1}"#.utf8)))
    }

    func testServerMessagesHaveSpecShape() throws {
        let state = RemoteState(mac: "Mac Studio",
            master: RemoteMaster(volume: 0.72, muted: false, deviceUID: "u", deviceName: "Desk speakers", via: "Samsung (lower) · HDMI"),
            devices: [RemoteDevice(uid: "u", name: "Desk speakers", kind: "screen", active: true)],
            apps: [RemoteApp(bundleId: "com.spotify.client", name: "Spotify", icon: nil, volume: 0.64, muted: false, outputs: ["u"], playing: true)],
            scenes: [RemoteScene(id: "work", name: "Work", subtitle: "speakers + headset")], activeScene: "work",
            doctor: RemoteDoctor(ok: true, summary: "All 4 screens have sound"))
        let d = try RemoteCodec.encode(ServerMessage.state(state))
        let o = json(d)
        XCTAssertEqual(o["t"] as? String, "state")
        XCTAssertEqual(o["mac"] as? String, "Mac Studio")
        XCTAssertEqual((o["master"] as? [String: Any])?["via"] as? String, "Samsung (lower) · HDMI")
        let app = (o["apps"] as? [[String: Any]])?.first
        XCTAssertNil(app?["icon"], "icon must be absent after the first send")
        XCTAssertEqual(app?["bundleId"] as? String, "com.spotify.client")
        XCTAssertEqual(o["activeScene"] as? String, "work")
        XCTAssertEqual((o["doctor"] as? [String: Any])?["ok"] as? Bool, true)
        XCTAssertEqual(try RemoteCodec.decodeServer(d), .state(state))

        let lv = try RemoteCodec.encode(ServerMessage.levels(RemoteLevels(apps: ["a": [0.1, 0.2]], master: [0.3, 0.4])))
        XCTAssertEqual(json(lv)["t"] as? String, "levels")
        XCTAssertEqual((json(lv)["apps"] as? [String: [Double]])?["a"], [0.1, 0.2])
        XCTAssertEqual(json(try RemoteCodec.encode(ServerMessage.paired(token: "x")))["token"] as? String, "x")
        XCTAssertEqual(json(try RemoteCodec.encode(ServerMessage.denied(reason: "Wrong code")))["reason"] as? String, "Wrong code")
        // nil activeScene is sent as JSON null and decodes back
        var s2 = state; s2.activeScene = nil
        XCTAssertEqual(try RemoteCodec.decodeServer(try RemoteCodec.encode(.state(s2))), .state(s2))
    }
}

final class SettingsStoreTests: XCTestCase {
    var dir: URL!
    override func setUp() { dir = FileManager.default.temporaryDirectory.appendingPathComponent("smtest-\(UUID().uuidString)") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testRoundTripKeyedByBundleAndUID() {
        let store = SettingsStore(folder: dir)
        var s = SoundmapSettings()
        s.appearance = .light
        s.apps["com.spotify.client"] = AppSettings(volume: 1.6, muted: true, outputs: ["dev-1", "dev-2"], eq: EQSettings(preset: .bass), pinned: true)
        s.devices["dev-1"] = { var d = DeviceSettings(); d.friendlyName = "Desk speakers"; d.delayMs = 120; d.balance = -0.25; return d }()
        s.scenes.append(SoundScene(id: "gaming", name: "Gaming", subtitle: "TV loud", symbol: "custom", triggers: [.deviceConnects(uid: "tv")]))
        XCTAssertTrue(store.save(s))
        let back = SettingsStore(folder: dir).loadSettings()
        XCTAssertEqual(back, s)
        XCTAssertEqual(back.app("com.spotify.client").eq.preset, .bass)
        XCTAssertEqual(back.device("dev-1").friendlyName, "Desk speakers")
        XCTAssertEqual(back.device("unknown").volume, 1.0)
    }

    func testTolerantDecodingAndReset() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"followWindow":true,"duckingLevel":0.2,"someFutureKey":1}"#.utf8).write(to: dir.appendingPathComponent("settings.json"))
        let store = SettingsStore(folder: dir)
        let s = store.loadSettings()
        XCTAssertTrue(s.followWindow)
        XCTAssertEqual(s.duckingLevel, 0.2)
        XCTAssertEqual(s.scenes.map(\.id), ["work", "meeting", "movie", "night"])
        XCTAssertEqual(s.panelShortcut.display, "⌥⌘S")
        XCTAssertEqual(s.micMuteShortcut.display, "⌥⌘M")
        store.reset()
        XCTAssertEqual(store.loadSettings(), SoundmapSettings())
    }

    func testHistoryKeepsLast50() {
        let store = SettingsStore(folder: dir)
        let events = (0..<80).map { HistoryEvent(text: "event \($0)") }
        store.save(history: events)
        XCTAssertEqual(store.loadHistory().count, 50)
        XCTAssertEqual(store.loadHistory().first?.text, "event 0")
    }
}

final class GrouperTests: XCTestCase {
    func testHelpersGroupUnderTheirApp() {
        let info = FakeProcessInfo(names: ["com.google.Chrome": "Google Chrome", "com.apple.Safari": "Safari"],
                                   running: ["com.google.Chrome", "com.apple.Safari", "com.spotify.client"])
        info.responsible[301] = 300          // Safari web content -> Safari
        info.bundles[300] = "com.apple.Safari"
        let g = AppGrouper(info: info, ownPID: 999)
        let apps = g.group([
            AudioProcess(id: 1, pid: 200, bundleID: "com.google.Chrome.helper.renderer", isRunningOutput: true),
            AudioProcess(id: 2, pid: 201, bundleID: "com.google.Chrome", isRunningOutput: false),
            AudioProcess(id: 3, pid: 301, bundleID: "com.apple.WebKit.WebContent", isRunningOutput: true),
            AudioProcess(id: 4, pid: 400, bundleID: "com.spotify.client", isRunningOutput: false),
            AudioProcess(id: 5, pid: 999, bundleID: "com.workaholicdevelopers.soundmap", isRunningOutput: true),
            AudioProcess(id: 6, pid: 500, bundleID: "com.apple.audio.coreaudiod", isRunningOutput: true),
        ])
        XCTAssertEqual(apps.map(\.bundleID), ["com.google.Chrome", "com.apple.Safari", "com.spotify.client"])
        XCTAssertEqual(apps[0].processObjectIDs, [1, 2])
        XCTAssertTrue(apps[0].isPlaying)
        XCTAssertEqual(apps[0].name, "Google Chrome")
        XCTAssertTrue(apps[1].isPlaying)
        XCTAssertFalse(apps[2].isPlaying)
        XCTAssertEqual(apps[2].name, "Client")
    }

    /// Fix round 1: another Soundmap process (a second copy, a test helper) is never tapped, and same-named apps are told apart.
    /// Round 3 (E7): a helper that exited between the sound service's list and the look belongs to no app. (It used
    /// to become an app of its own, under its own bundle or as "pid:NNN", and a route was tried for a dead process.)
    func testAProcessThatHasExitedBelongsToNoApp() {
        let info = FakeProcessInfo(names: ["com.apple.Terminal": "Terminal"], running: ["com.apple.Terminal"])
        info.responsible = [501: 400]; info.bundles = [400: "com.apple.Terminal"]
        info.gone = [502, 503]
        let g = AppGrouper(info: info, ownPID: 1)
        func proc(_ pid: Int32, _ bundle: String) -> AudioProcess {
            AudioProcess(id: AudioObjectIDValue(pid), pid: pid, bundleID: bundle, isRunningOutput: true, isRunningInput: false, outputDeviceIDs: [])
        }
        let apps = g.group([proc(501, "com.wdtester.spawner"), proc(502, "com.wdtester.spawner"), proc(503, ""), proc(504, "")])
        XCTAssertEqual(apps.map(\.bundleID), ["com.apple.Terminal", "pid:504"], "the living child is Terminal's; the two dead ones are nobody's; a living process without an app is its own")
        XCTAssertEqual(apps.first?.pids, [501])
    }

    func testOtherSoundmapCopiesAreNotTappedAndTwinsAreNamedApart() {
        let info = FakeProcessInfo(running: [])
        let g = AppGrouper(info: info, ownPID: 1)
        let apps = g.group([
            AudioProcess(id: 1, pid: 1629, bundleID: "com.workaholicdevelopers.soundmap", isRunningOutput: true),
            AudioProcess(id: 2, pid: 862, bundleID: "", isRunningOutput: true),
            AudioProcess(id: 3, pid: 863, bundleID: "", isRunningOutput: true),
        ])
        XCTAssertEqual(apps.map(\.bundleID), ["pid:862", "pid:863"])
        XCTAssertNotEqual(apps[0].name, apps[1].name)
        // two processes with the same name
        final class SameName: ProcessInfoProviding {
            func responsiblePID(for pid: Int32) -> Int32? { nil }
            func bundleID(forPID pid: Int32) -> String? { nil }
            func appName(forBundleID bundleID: String) -> String? { nil }
            func processName(forPID pid: Int32) -> String? { "afplay" }
            func runningAppBundleIDs() -> [String] { [] }
        }
        let twins = AppGrouper(info: SameName(), ownPID: 1).group([
            AudioProcess(id: 2, pid: 862, bundleID: "", isRunningOutput: true),
            AudioProcess(id: 3, pid: 863, bundleID: "", isRunningOutput: true),
        ])
        XCTAssertEqual(twins.map(\.name), ["afplay · 862", "afplay · 863"])
    }

    func testWebKitFallsBackToSafari() {
        let info = FakeProcessInfo(running: ["com.apple.Safari"])
        let g = AppGrouper(info: info, ownPID: 1)
        XCTAssertEqual(g.group([AudioProcess(id: 1, pid: 50, bundleID: "com.apple.WebKit.GPU", isRunningOutput: true)]).first?.bundleID, "com.apple.Safari")
    }
}

final class DisplayMatchTests: XCTestCase {
    func testEDIDUUIDMatchesMacOSFormat() {
        // Synthetic IORegistry display attributes and the corresponding Core Audio device UIDs.
        XCTAssertEqual(EDIDUUID.make(vendor: 8738, product: 13314, week: 15, year: 2022, hSizeCm: 52, vSizeCm: 29, gamma: 2.2),
                       "22220234-0000-0000-0F20-010380341D78")
        XCTAssertEqual(EDIDUUID.make(vendor: 4369, product: 4609, week: 11, year: 2021, hSizeCm: 70, vSizeCm: 39, gamma: 144179.0 / 65536),
                       "11110112-0000-0000-0B1F-010380462778")
        XCTAssertEqual(EDIDUUID.make(vendor: 8738, product: 22019, week: 39, year: 2024, hSizeCm: 95, vSizeCm: 54, gamma: 2.2),
                       "22220356-0000-0000-2722-0103805F3678")
        let p = EDIDUUID.parse("22220234-0000-0000-1C20-010380341D78")
        XCTAssertEqual(p, EDIDUUID.Parts(vendor: 8738, product: 13314, week: 28, year: 2022))
        XCTAssertTrue(EDIDUUID.looselyEqual("22220234-0000-0000-0F20-010380341D78", "22220234-0000-0000-0F20-0104A5341D78"))
        XCTAssertFalse(EDIDUUID.looselyEqual("22220234-0000-0000-0F20-010380341D78", "22220234-0000-0000-1C20-010380341D78"))
    }

    func testDemoDeskScreensMatchTheirAudio() throws {
        let f = try demoDesk()
        let m = ScreenAudioMatcher.match(displays: f.displays, devices: f.devices)
        XCTAssertEqual(m.count, 4)
        XCTAssertEqual(m[2], "22220234-0000-0000-0F20-010380341D78")   // Samsung (lower)
        XCTAssertEqual(m[3], "22220234-0000-0000-1C20-010380341D78")   // Samsung (upper)
        XCTAssertEqual(m[4], "22220356-0000-0000-2722-0103805F3678")   // TV
        // 18 Dec: the lower Samsung lost its audio device
        let missing = f.makeAudioSystem(missingAudio: true).devices()
        let m2 = ScreenAudioMatcher.match(displays: f.displays, devices: missing)
        XCTAssertNil(m2[2])
        XCTAssertEqual(m2.count, 3)
    }

    func testFixtureHasNoRealSerials() throws {
        let f = try demoDesk()
        for d in f.displays { XCTAssertTrue(d.alphanumericSerial?.hasPrefix("DEMO") ?? true) }
    }
}

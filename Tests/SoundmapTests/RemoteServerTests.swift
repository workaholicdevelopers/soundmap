import SoundmapCore
import SoundmapProtocol
import XCTest

/// End-to-end tests of the remote server over a real WebSocket on 127.0.0.1 (loopback only, no Bonjour,
/// fake audio): pairing, hello, commands, levels, ping/pong and the state rate limit.
@MainActor
final class RemoteServerTests: XCTestCase {
    var c: SoundmapController!
    var server: RemoteServer!
    var session: URLSession!

    override func setUp() async throws {
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        c = SoundmapController(audio: fx.makeAudioSystem(), displays: fx.makeDisplays(), processInfo: fx.makeProcessInfo(),
                               windows: FakeWindowList(), engine: FakeEngine(), store: nil, repair: FakeRepairService())
        var s = c.settings; fx.applyNames(to: &s); s.duckingEnabled = false; c.settings = s
        c.start(live: false)
        server = RemoteServer(controller: c, macName: "Test Mac", available: true)
        server.advertise = false
        server.loopbackOnly = true
        server.iconProvider = { "ICON-\($0)" }
        server.start(port: 0)
        let deadline = Date().addingTimeInterval(5)
        while !c.remote.running && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(c.remote.running, "listener did not become ready")
        session = URLSession(configuration: .ephemeral)
    }

    override func tearDown() async throws {
        server.stop()
        session.invalidateAndCancel()
    }

    func connect() -> URLSessionWebSocketTask {
        let ws = session.webSocketTask(with: URL(string: "ws://127.0.0.1:\(server.boundPort!)")!)
        ws.resume()
        startReader(ws)
        return ws
    }

    func send(_ ws: URLSessionWebSocketTask, _ m: ClientMessage) async throws {
        try await ws.send(.string(String(decoding: try RemoteCodec.encode(m), as: UTF8.self)))
    }

    struct Timeout: Error {}

    /// Messages received per socket, filled by a reader loop (so a missing message can never hang a test).
    var inbox: [ObjectIdentifier: [ServerMessage]] = [:]
    var readers: Set<ObjectIdentifier> = []

    func startReader(_ ws: URLSessionWebSocketTask) {
        let id = ObjectIdentifier(ws)
        guard !readers.contains(id) else { return }
        readers.insert(id)
        Task { @MainActor [weak self] in
            while true {
                guard let msg = try? await ws.receive() else { return }
                let data: Data
                switch msg {
                case .string(let s): data = Data(s.utf8)
                case .data(let d): data = d
                @unknown default: continue
                }
                if let m = try? RemoteCodec.decodeServer(data) { self?.inbox[id, default: []].append(m) }
            }
        }
    }

    func recv(_ ws: URLSessionWebSocketTask, skipLevels: Bool = true, timeout: TimeInterval = 3) async throws -> ServerMessage {
        startReader(ws)
        let id = ObjectIdentifier(ws)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            while var q = inbox[id], !q.isEmpty {
                let m = q.removeFirst()
                inbox[id] = q
                if skipLevels, case .levels = m { continue }
                return m
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw Timeout()
    }

    func pair(_ ws: URLSessionWebSocketTask) async throws -> String {
        let code = server.startPairing()
        try await send(ws, .pair(code: code, device: "Test iPhone"))
        guard case .paired(let token) = try await recv(ws) else { XCTFail("expected paired"); return "" }
        return token
    }

    func testPairingWrongCodeThenRightCode() async throws {
        // no code is showing yet (fix round 4, F2: pairing starts at the Mac; the one fixed answer, then closed)
        let early = connect()
        try await send(early, .pair(code: "123456", device: "Test iPhone"))
        guard case .denied(let r1) = try await recv(early) else { return XCTFail("expected denied") }
        XCTAssertEqual(r1, RemoteServer.pairAtTheMacLine)
        XCTAssertNil(c.remote.pairingCode, "and no code appears")
        let ws = connect()
        // wrong code
        let code = server.startPairing()
        let wrong = code == "000000" ? "000001" : "000000"
        try await send(ws, .pair(code: wrong, device: "Test iPhone"))
        guard case .denied(let r2) = try await recv(ws) else { return XCTFail("expected denied") }
        XCTAssertTrue(r2.contains("doesn't match"))
        // commands are refused before pairing
        try await send(ws, .setMaster(volume: 0.1))
        guard case .denied = try await recv(ws) else { return XCTFail("expected denied") }
        XCTAssertNotEqual(c.settings.masterVolume, 0.1, accuracy: 0.0001)
        // right code
        try await send(ws, .pair(code: code, device: "Test iPhone"))
        guard case .paired(let token) = try await recv(ws) else { return XCTFail("expected paired") }
        XCTAssertEqual(token.count, 48)
        XCTAssertEqual(c.settings.pairedPhones[token], "Test iPhone")
        XCTAssertNil(c.remote.pairingCode, "code is single-use")
        guard case .state(let st) = try await recv(ws) else { return XCTFail("expected state") }
        XCTAssertEqual(st.mac, "Test Mac")
        XCTAssertFalse(st.apps.isEmpty)
        XCTAssertTrue(st.apps.allSatisfy { $0.icon == "ICON-\($0.bundleId)" }, "icons go out with the first state")
        XCTAssertEqual(st.scenes.map(\.id), ["work", "meeting", "movie", "night"])
        XCTAssertNil(st.activeScene, "no scene active on a first run")
        XCTAssertEqual(Set(st.devices.map(\.kind)).isSubset(of: ["screen", "tv", "usb", "bluetooth", "builtin", "virtual", "airplay"]), true)
        XCTAssertEqual(c.remote.connected, ["Test iPhone"])
        ws.cancel(with: .normalClosure, reason: nil)
    }

    func testFiveWrongCodesClosePairing() async throws {
        let ws = connect()
        let code = server.startPairing()
        for i in 0..<5 {
            let wrong = String(format: "%06d", (Int(code)! + 1 + i) % 1_000_000)
            try await send(ws, .pair(code: wrong, device: "x"))
            _ = try await recv(ws)
        }
        XCTAssertNil(c.remote.pairingCode)
        // five wrong codes withdraw the code and close that connection; the right code from a new one comes too late
        let again = connect()
        try await send(again, .pair(code: code, device: "x"))
        guard case .denied = try await recv(again) else { return XCTFail("expected denied after 5 wrong codes") }
        XCTAssertTrue(c.settings.pairedPhones.isEmpty)
    }

    func testHelloWithTokenAndCommands() async throws {
        let token: String
        do {
            let ws = connect()
            token = try await pair(ws)
            ws.cancel(with: .normalClosure, reason: nil)
        }
        // unknown token
        let bad = connect()
        try await send(bad, .hello(v: 1, token: "nope"))
        guard case .denied = try await recv(bad) else { return XCTFail("expected denied") }
        bad.cancel(with: .normalClosure, reason: nil)

        let ws = connect()
        try await send(ws, .hello(v: 1, token: token))
        guard case .state(let s0) = try await recv(ws) else { return XCTFail("expected state") }
        XCTAssertNotNil(s0.apps.first?.icon, "new connection gets icons again")

        let app = s0.apps.first { $0.bundleId == "com.apple.Safari" } ?? s0.apps[0]
        try await send(ws, .setAppVolume(bundleId: app.bundleId, volume: 1.5))
        guard case .state(let s1) = try await recv(ws) else { return XCTFail("expected state") }
        XCTAssertEqual(c.settings.app(app.bundleId).volume, 1.5, accuracy: 0.001)
        XCTAssertEqual(s1.apps.first { $0.bundleId == app.bundleId }?.volume ?? 0, 1.5, accuracy: 0.001)
        XCTAssertNil(s1.apps.first?.icon, "icons are sent once per connection")

        let headset = s0.devices.first { $0.kind == "usb" }!.uid
        try await send(ws, .setAppOutputs(bundleId: app.bundleId, outputs: [headset, "not-a-device"]))
        _ = try await recv(ws)
        XCTAssertEqual(c.settings.app(app.bundleId).outputs, [headset])

        try await send(ws, .setAppMute(bundleId: app.bundleId, muted: true))
        _ = try await recv(ws)
        XCTAssertTrue(c.settings.app(app.bundleId).muted)

        try await send(ws, .setMaster(volume: 0.33))
        _ = try await recv(ws)
        XCTAssertEqual(c.settings.masterVolume, 0.33, accuracy: 0.001)

        try await send(ws, .setMasterMute(muted: true))
        _ = try await recv(ws)
        XCTAssertTrue(c.settings.masterMuted)

        try await send(ws, .activateScene(id: "night"))
        guard case .state(let s2) = try await recv(ws) else { return XCTFail("expected state") }
        XCTAssertEqual(c.settings.activeSceneID, "night")
        XCTAssertEqual(s2.activeScene, "night")
        ws.cancel(with: .normalClosure, reason: nil)
    }

    func testLevelsPingAndRateLimit() async throws {
        let ws = connect()
        _ = try await pair(ws)
        _ = try await recv(ws)   // first state

        // ping -> pong (autoReplyPing)
        let pong: Bool = await withCheckedContinuation { cont in ws.sendPing { err in cont.resume(returning: err == nil) } }
        XCTAssertTrue(pong)

        // levels arrive while something plays. A single all-zero message may already be on its way from before
        // the levels were set (the server sends one when things go quiet), so wait for the first one with Safari.
        c.levels.apps = ["com.apple.Safari": [0.5, 0.4]]
        c.levels.master = [0.5, 0.4]
        var safari: Double?
        let levelsDeadline = Date().addingTimeInterval(3)
        while safari == nil && Date() < levelsDeadline {
            if case .levels(let l) = try await recv(ws, skipLevels: false), let v = l.apps["com.apple.Safari"]?.first, v > 0 { safari = Double(v) }
        }
        XCTAssertEqual(safari ?? 0, 0.5, accuracy: 0.001, "levels carry the app's level")

        // 40 commands in a burst -> at most ~10 states per second
        let start = Date()
        for i in 0..<40 { try await send(ws, .setMaster(volume: Double(i) / 40)) }
        var states = 0
        var levels = 0
        while Date().timeIntervalSince(start) < 1.0 {
            guard let m = try? await recv(ws, skipLevels: false, timeout: max(0.05, 1.0 - Date().timeIntervalSince(start))) else { break }
            if case .state = m { states += 1 }
            if case .levels = m { levels += 1 }
        }
        XCTAssertGreaterThan(states, 0)
        XCTAssertLessThanOrEqual(states, 12, "state is throttled to 10/s")
        XCTAssertLessThanOrEqual(levels, 17, "levels at most 15 Hz")
        ws.cancel(with: .normalClosure, reason: nil)
    }

    /// Fix round 4 (F2): a phone that asks to pair does NOT make the Mac show a code any more (round 1's SPEC line
    /// "the Mac shows the code by itself" let anyone on the network pop a window up). The person presses
    /// "Pair an iPhone" on the Mac; a phone that is connected by then pairs with that code.
    func testAPhoneThatAsksDoesNotMakeTheMacShowACode() async throws {
        let old = connect()
        try await send(old, .hello(v: 1, token: "forgotten"))
        guard case .denied(let why) = try await recv(old) else { return XCTFail("expected denied") }
        XCTAssertEqual(why, RemoteServer.notPairedLine)
        XCTAssertNil(c.remote.pairingCode, "no code appears for a phone the Mac does not know")
        // the person presses Pair an iPhone; the phone connects and types the code
        let code = server.startPairing()
        let ws = connect()
        try await send(ws, .pair(code: code, device: "Test iPhone"))
        guard case .paired = try await recv(ws) else { return XCTFail("expected paired") }
        ws.cancel(with: .normalClosure, reason: nil); old.cancel(with: .normalClosure, reason: nil)
    }

    func testRemovedPhoneIsDisconnected() async throws {
        let ws = connect()
        let token = try await pair(ws)
        _ = try await recv(ws)
        c.settings.pairedPhones[token] = nil
        var denied = false
        for _ in 0..<10 {
            if case .denied(let r) = try await recv(ws) { denied = r.contains("removed"); break }
        }
        XCTAssertTrue(denied)
    }
}

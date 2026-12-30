import Foundation
@testable import SoundmapCore
import SoundmapProtocol
import XCTest

/// Fix round 3 (25 Dec), B1: the iPhone remote under attack. The tester's two attacks (`host/remote_attack.py guess`
/// and `flip`) as tests against the REAL server on a loopback port (no Bonjour, fake audio), plus the rules behind
/// them on a clock the test moves.
/// Fix round 4: what is left here is the paired phone's side (the `flip` attack, the command gate, floods); pairing,
/// strangers and the port are in `Round4RemoteTests`.
@MainActor
final class Round3RemoteTests: XCTestCase {
    var c: SoundmapController!
    var engine: FakeEngine!
    var server: RemoteServer!
    var session: URLSession!
    var clock = Date(timeIntervalSince1970: 1_798_200_000)
    var up: TimeInterval = 1000
    var applied: [(t: TimeInterval, m: ClientMessage)] = []

    func makeController(store: SettingsStore? = nil) throws -> SoundmapController {
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        engine = FakeEngine()
        let c = SoundmapController(audio: fx.makeAudioSystem(), displays: fx.makeDisplays(), processInfo: fx.makeProcessInfo(),
                                   windows: FakeWindowList(), engine: engine, store: store, repair: FakeRepairService())
        var s = c.settings; fx.applyNames(to: &s); s.duckingEnabled = false; c.settings = s
        c.now = { [unowned self] in self.clock }
        c.start(live: false)
        return c
    }

    func startServer(_ c: SoundmapController) async throws -> RemoteServer {
        let server = RemoteServer(controller: c, macName: "Test Mac", available: true)
        server.advertise = false
        server.loopbackOnly = true
        server.onApply = { [unowned self] m in self.applied.append((self.server.uptime(), m)) }
        server.start(port: 0)
        let deadline = Date().addingTimeInterval(5)
        while !c.remote.running && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(c.remote.running, "listener did not become ready")
        return server
    }

    override func setUp() async throws {
        c = try makeController()
        server = try await startServer(c)
        session = URLSession(configuration: .ephemeral)
        applied = []
    }

    override func tearDown() async throws {
        server.stop()
        session.invalidateAndCancel()
    }

    // MARK: a small client

    var inbox: [ObjectIdentifier: [ServerMessage]] = [:]
    /// everything a socket was ever sent (`recv` takes from `inbox`, not from here)
    var everything: [ObjectIdentifier: [ServerMessage]] = [:]
    var ended: Set<ObjectIdentifier> = []

    func connect(to s: RemoteServer? = nil) -> URLSessionWebSocketTask {
        let ws = session.webSocketTask(with: URL(string: "ws://127.0.0.1:\((s ?? server).boundPort!)")!)
        ws.maximumMessageSize = 1 << 20
        ws.resume()
        let id = ObjectIdentifier(ws)
        Task { @MainActor [weak self] in
            while true {
                guard let msg = try? await ws.receive() else { self?.ended.insert(id); return }
                let data: Data
                switch msg {
                case .string(let s): data = Data(s.utf8)
                case .data(let d): data = d
                @unknown default: continue
                }
                if let m = try? RemoteCodec.decodeServer(data) { self?.inbox[id, default: []].append(m); self?.everything[id, default: []].append(m) }
            }
        }
        return ws
    }

    func text(_ m: ClientMessage) -> String { String(decoding: try! RemoteCodec.encode(m), as: UTF8.self) }
    func send(_ ws: URLSessionWebSocketTask, _ m: ClientMessage) async throws { try await ws.send(.string(text(m))) }
    /// Sends without waiting for anything (an attacker does not wait).
    func fire(_ ws: URLSessionWebSocketTask, _ m: ClientMessage) { ws.send(.string(text(m))) { _ in } }

    struct Timeout: Error {}
    func recv(_ ws: URLSessionWebSocketTask, timeout: TimeInterval = 3) async throws -> ServerMessage {
        let id = ObjectIdentifier(ws)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            while var q = inbox[id], !q.isEmpty {
                let m = q.removeFirst(); inbox[id] = q
                if case .levels = m { continue }
                return m
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw Timeout()
    }
    func denials(_ ws: URLSessionWebSocketTask) -> [String] {
        (everything[ObjectIdentifier(ws)] ?? []).compactMap { if case .denied(let r) = $0 { return r } else { return nil } }
    }

    func wait(_ timeout: TimeInterval = 3, _ what: String = "", until done: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !done() && Date() < deadline { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(done(), "timed out waiting: \(what)")
    }
    var closedTotal: Int { server.closedFor.values.reduce(0, +) }

    func pairedSocket() async throws -> (URLSessionWebSocketTask, String) {
        let ws = connect()
        let code = server.startPairing()
        try await send(ws, .pair(code: code, device: "Test iPhone"))
        guard case .paired(let token) = try await recv(ws) else { XCTFail("expected paired"); return (ws, "") }
        _ = try await recv(ws)          // the first state
        return (ws, token)
    }

    func wrongCodeNotShowing() -> String {
        let shown = c.remote.pairingCode ?? "x"
        return shown == "000000" ? "000001" : "000000"
    }

    // (Sections 1 and 2 of round 3, the pairing lock and the windows the network could open, are gone with fix
    // round 4, F2: pairing starts at the Mac only. Their place is taken by `Round4RemoteTests`.)

    // MARK: 3. the tester's "flip" attack

    /// `remote_attack.py flip`: a paired peer sends `setAppOutputs` A, B, A, B … 600 times in 120 s. Before: 594 taps
    /// and 594 aggregates made and destroyed. Now, before anything reaches the controller: at most 5 commands a
    /// second, route changes at most 6 in 30 s and then one every 5 s, and the last wish is what stays.
    func testFlipAttackReachesTheControllerSlowlyAndEndsOnTheLastWish() async throws {
        let (ws, _) = try await pairedSocket()
        let state = server.buildState()
        let app = try XCTUnwrap(state.apps.first { $0.bundleId == "com.apple.Safari" } ?? state.apps.first).bundleId
        let outs = state.devices.map(\.uid)
        XCTAssertGreaterThanOrEqual(outs.count, 2)
        let a = outs[0], b = outs[1]
        server.uptime = { [unowned self] in self.up }      // the test's clock from here on
        applied = []
        let userAppliesBefore = engine.userApplies
        var last = ""
        for i in 0..<600 {
            last = i % 2 == 0 ? a : b
            let n = server.messagesReceived
            fire(ws, .setAppOutputs(bundleId: app, outputs: [last]))
            try await wait(3, "message \(i) arrived") { self.server.messagesReceived > n }
            up += 0.2                                       // 5 a second, 120 s in all
            server.pump()
        }
        let attackEnd = up
        // the attack is over; what was still waiting goes through within the next 5 s
        for _ in 0..<30 { up += 0.2; server.pump() }

        let routeChanges = applied.filter { if case .setAppOutputs = $0.m { return true } else { return false } }
        XCTAssertEqual(routeChanges.count, applied.count)
        print("flip attack: 600 setAppOutputs in 120 s; reached the controller: \(applied.count) (by-hand engine applies: \(engine.userApplies - userAppliesBefore))")
        XCTAssertLessThanOrEqual(applied.count, 6 + Int(120 / 5) + 2, "6 at once, then one every 5 s")
        XCTAssertGreaterThanOrEqual(applied.count, 20, "and it does keep serving the phone")
        XCTAssertLessThanOrEqual(engine.userApplies - userAppliesBefore, applied.count, "nothing reached the engine by another way")
        // never more than 5 a second, never more than 6 in 30 s plus the one-every-5-s
        for x in applied {
            XCTAssertLessThanOrEqual(applied.filter { $0.t >= x.t && $0.t < x.t + 1 }.count, 5)
            XCTAssertLessThanOrEqual(applied.filter { $0.t >= x.t && $0.t < x.t + 30 }.count, 6 + 6)
        }
        let after6 = applied.dropFirst(6).map(\.t)
        for (p, q) in zip(after6, after6.dropFirst()) { XCTAssertGreaterThanOrEqual(q - p, 5 - 0.001, "after the first six: one every 5 s") }
        // the last wish wins
        XCTAssertEqual(c.settings.app(app).outputs, [last], "the final state is the last wish")
        XCTAssertLessThanOrEqual((applied.last?.t ?? 0) - attackEnd, 5.001)
        ws.cancel(with: .normalClosure, reason: nil)
    }

    /// The same numbers on the gate alone (no network): 600 route changes in 120 s from one connection, and from
    /// four connections at once.
    func testTheGateAloneHoldsTheLimits() {
        for connections in [1, 4] {
            var gates = Array(repeating: CommandGate(), count: connections)
            var shared = ServerGate()
            var passed: [(TimeInterval, ClientMessage)] = []
            var t: TimeInterval = 50
            for i in 0..<600 {
                for g in gates.indices {
                    XCTAssertTrue(gates[g].count(at: t))
                    gates[g].add(.setAppOutputs(bundleId: "app\(g)", outputs: [i % 2 == 0 ? "A" : "B"]))
                    gates[g].add(.setAppVolume(bundleId: "app\(g)", volume: Double(i % 40) / 10))
                    passed += gates[g].take(at: t, server: &shared).map { (t, $0) }
                }
                t += 0.2
            }
            for _ in 0..<200 { for g in gates.indices { passed += gates[g].take(at: t, server: &shared).map { (t, $0) } }; t += 0.2 }
            let routes = passed.filter { CommandKind.changesRoutes($0.1) }
            XCTAssertLessThanOrEqual(routes.count, 6 + Int(160 / 5) + 1, "\(connections) connection(s): route changes")
            for x in passed {
                XCTAssertLessThanOrEqual(passed.filter { $0.0 >= x.0 && $0.0 < x.0 + 1 }.count, connections == 1 ? 5 : 10,
                                         "\(connections) connection(s): commands in one second")
            }
            XCTAssertTrue(gates.allSatisfy { !$0.hasWaiting }, "everything that waited got its turn")
            // each app's last wish came through last
            for g in gates.indices {
                let mine = routes.last { if case .setAppOutputs("app\(g)", _) = $0.1 { return true } else { return false } }
                XCTAssertEqual(mine?.1, .setAppOutputs(bundleId: "app\(g)", outputs: ["B"]))
            }
        }
    }

    /// Commands of one kind for one app are merged while they wait: the latest wins, nothing is replayed.
    func testCommandsOfTheSameKindAreMergedTheLatestWins() async throws {
        let (ws, _) = try await pairedSocket()
        let app = try XCTUnwrap(server.buildState().apps.first).bundleId
        server.uptime = { [unowned self] in self.up }
        applied = []
        let n = server.messagesReceived
        for i in 1...40 {
            fire(ws, .setAppVolume(bundleId: app, volume: Double(i) / 20))
            fire(ws, .setMaster(volume: Double(i) / 40))
        }
        try await wait(3, "80 messages arrived") { self.server.messagesReceived >= n + 80 }
        XCTAssertEqual(applied.count, 5, "five went through at once, the other 75 wait as two wishes")
        up += 1.0
        server.pump()
        XCTAssertEqual(applied.count, 7, "one second later: the two that waited, not 75")
        XCTAssertEqual(c.settings.app(app).volume, 2.0, accuracy: 0.0001)
        XCTAssertEqual(c.settings.masterVolume, 1.0, accuracy: 0.0001)
        up += 5; server.pump()
        XCTAssertEqual(applied.count, 7)
        ws.cancel(with: .normalClosure, reason: nil)
    }

    /// Over 50 messages a second for 2 seconds: the connection is closed.
    func testAFloodFromAPairedPhoneClosesTheConnection() async throws {
        let (ws, _) = try await pairedSocket()
        server.uptime = { [unowned self] in self.up }
        up = 2000.0
        applied = []
        var n = server.messagesReceived
        for i in 0..<60 { fire(ws, .setMaster(volume: Double(i) / 60)) }
        try await wait(3, "first second arrived") { self.server.messagesReceived >= n + 60 }
        XCTAssertEqual(closedTotal, 0, "one busy second alone closes nothing")
        up = 2001.0
        n = server.messagesReceived
        for i in 0..<60 { fire(ws, .setMaster(volume: Double(i) / 60)) }
        try await wait(3, "closed in the second second") { self.server.closedFor["flood from a paired connection"] == 1 }
        try await wait(2, "the phone sees it") { self.ended.contains(ObjectIdentifier(ws)) }
        XCTAssertEqual(server.messagesReceived, n + 51, "the 51st message of the second busy second closed it; the rest was never read")
        XCTAssertLessThanOrEqual(applied.count, 10, "and at most 5 a second reached the controller meanwhile")
        XCTAssertEqual(c.remote.connected, [])
    }

    func testFloodCountsWholeSeconds() {
        var g = CommandGate()
        // 50 a second for a minute is allowed (merged, 5 a second go through)
        for s in 0..<60 { for i in 0..<50 { XCTAssertTrue(g.count(at: 10 + Double(s) + Double(i) / 50)) } }
        // one second of 500, then quiet: allowed
        g = CommandGate()
        for i in 0..<500 { XCTAssertTrue(g.count(at: 10 + Double(i) / 500)) }
        for i in 0..<50 { XCTAssertTrue(g.count(at: 11 + Double(i) / 50)) }
        // 51 a second, two seconds in a row: closed at the 51st of the second one
        g = CommandGate()
        for i in 0..<51 { XCTAssertTrue(g.count(at: 20 + Double(i) / 51)) }
        for i in 0..<50 { XCTAssertTrue(g.count(at: 21 + Double(i) / 51)) }
        XCTAssertFalse(g.count(at: 21.99))
    }

    // (Sections 4 and 5, strangers and unpaired connections: `Round4RemoteTests`, with the caps of fix round 4.)
}

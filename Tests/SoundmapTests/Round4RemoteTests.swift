import Darwin
import Foundation
@testable import SoundmapCore
import SoundmapProtocol
import XCTest

/// Fix round 4 (26 Dec), F2: pairing can only be started at the Mac, and the port is closed when it is not needed.
/// (The re-tester: ten `pair` messages a day kept pairing locked for good, a pairing window popped up at every lock
/// end, and 500 connections a second from a stranger kept a paired phone out.)
/// The REAL server on loopback, fake audio. None of these tests depends on how fast anything happens: each waits
/// for the thing itself (a message received, a connection closed), never for a time.
@MainActor
final class Round4RemoteTests: XCTestCase {
    var c: SoundmapController!
    var server: RemoteServer!
    var session: URLSession!
    var applied: [ClientMessage] = []
    var ends: [RemoteServer.PairingEnd] = []
    var clock = Date(timeIntervalSince1970: 1_798_300_000)
    let token = String(repeating: "c4", count: 24)

    override func setUp() async throws {
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        c = SoundmapController(audio: fx.makeAudioSystem(), displays: fx.makeDisplays(), processInfo: fx.makeProcessInfo(),
                               windows: FakeWindowList(), engine: FakeEngine(), store: nil, repair: FakeRepairService())
        var s = c.settings; fx.applyNames(to: &s); s.duckingEnabled = false; c.settings = s
        c.now = { [unowned self] in self.clock }
        c.start(live: false)
        server = RemoteServer(controller: c, macName: "Test Mac", available: true)
        server.advertise = false; server.loopbackOnly = true
        server.onApply = { [unowned self] in self.applied.append($0) }
        server.onPairingEnded = { [unowned self] in self.ends.append($0) }
        session = URLSession(configuration: .ephemeral)
    }

    override func tearDown() async throws {
        server.stop()
        session.invalidateAndCancel()
    }

    /// One phone is paired and the remote is on: the port is open (rule a).
    func open(paired: Bool = true) async throws {
        if paired { c.settings.pairedPhones[token] = "Test iPhone" }
        c.settings.remoteEnabled = true
        server.portOverride = 0
        server.sync()
        if paired { try await wait("the port is open") { self.c.remote.running } }
    }

    // MARK: a small client

    var got: [ObjectIdentifier: [ServerMessage]] = [:]
    var ended: Set<ObjectIdentifier> = []

    func connect(port: UInt16? = nil) -> URLSessionWebSocketTask {
        let ws = session.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port ?? server.boundPort ?? 1)")!)
        ws.resume()
        let id = ObjectIdentifier(ws)
        Task { @MainActor [weak self] in
            while true {
                guard let msg = try? await ws.receive() else { self?.ended.insert(id); return }
                let data: Data
                switch msg { case .string(let s): data = Data(s.utf8); case .data(let d): data = d; @unknown default: continue }
                if let m = try? RemoteCodec.decodeServer(data) { if case .levels = m { continue }; self?.got[id, default: []].append(m) }
            }
        }
        return ws
    }
    func fire(_ ws: URLSessionWebSocketTask, _ m: ClientMessage) { ws.send(.string(String(decoding: try! RemoteCodec.encode(m), as: UTF8.self))) { _ in } }
    func answers(_ ws: URLSessionWebSocketTask) -> [ServerMessage] { got[ObjectIdentifier(ws)] ?? [] }
    func denials(_ ws: URLSessionWebSocketTask) -> [String] { answers(ws).compactMap { if case .denied(let r) = $0 { return r } else { return nil } } }
    func hasState(_ ws: URLSessionWebSocketTask) -> Bool { answers(ws).contains { if case .state = $0 { return true } else { return false } } }
    func isOver(_ ws: URLSessionWebSocketTask) -> Bool { ended.contains(ObjectIdentifier(ws)) }
    func wait(_ what: String, _ timeout: TimeInterval = 10, until done: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !done() && Date() < deadline { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(done(), "timed out waiting: \(what)")
    }
    /// A bare TCP connection attempt to 127.0.0.1:port: does anything listen there?
    /// (Asked at most 25 times a second and closed with a reset, so that waiting on it leaves no closed connections
    /// behind on this Mac: these tests must never use up its outgoing ports, however often they are run.)
    var lastListenLook: (at: Date, port: UInt16, answer: Bool)?
    var listenLooks = 0
    func somethingListens(on port: UInt16) -> Bool {
        if let l = lastListenLook, l.port == port, Date().timeIntervalSince(l.at) < 0.04 { return l.answer }
        let answer = reallyListens(on: port)
        lastListenLook = (Date(), port, answer); listenLooks += 1
        return answer
    }
    private func reallyListens(on port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var lg = linger(l_onoff: 1, l_linger: 0)
        setsockopt(fd, SOL_SOCKET, SO_LINGER, &lg, socklen_t(MemoryLayout<linger>.size))
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
    }
    func freePort() -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0); defer { close(fd) }
        var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        return UInt16(bigEndian: a.sin_port)
    }

    // MARK: 1. the port is closed unless it is needed

    func testTheRule() {
        XCTAssertFalse(RemoteServer.shouldListen(remoteOn: false, pairedPhones: 0, pairingOpen: false))
        XCTAssertFalse(RemoteServer.shouldListen(remoteOn: true, pairedPhones: 0, pairingOpen: false), "remote on, no phone paired")
        XCTAssertFalse(RemoteServer.shouldListen(remoteOn: false, pairedPhones: 3, pairingOpen: false), "phones paired, remote switched off")
        XCTAssertTrue(RemoteServer.shouldListen(remoteOn: true, pairedPhones: 1, pairingOpen: false))
        XCTAssertTrue(RemoteServer.shouldListen(remoteOn: true, pairedPhones: 0, pairingOpen: true), "a code is showing")
        XCTAssertTrue(RemoteServer.shouldListen(remoteOn: false, pairedPhones: 0, pairingOpen: true))
    }

    /// Every state, with a real connection attempt to the port each time, and again with a new server ("the app
    /// was started again").
    func testThePortIsClosedUnlessAPhoneIsPairedOrACodeIsShowing() async throws {
        let port = freePort()
        server.portOverride = port
        func assertClosed(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            try await wait("\(what): the port is closed") { !self.server.isRunning && !self.somethingListens(on: port) }
            XCTAssertFalse(c.remote.running, what, file: file, line: line)
        }
        func assertOpen(_ what: String) async throws {
            try await wait("\(what): the port is open") { self.c.remote.running && self.somethingListens(on: port) }
        }
        // the remote is on, no phone is paired
        c.settings.remoteEnabled = true
        server.sync()
        try await assertClosed("remote on, no phone")
        XCTAssertNil(c.remote.lastError)
        // the person presses Pair an iPhone: open while the code shows
        let code = server.startPairing()
        try await assertOpen("a code is showing")
        // the person closes the window without pairing: closed again
        server.cancelPairing()
        try await assertClosed("the window was closed")
        XCTAssertEqual(ends, [.cancelled])
        // a code that runs out: closed again
        _ = server.startPairing()
        try await assertOpen("a second code")
        clock = clock.addingTimeInterval(121)
        try await assertClosed("the code ran out")
        XCTAssertEqual(ends, [.cancelled, .expired])
        XCTAssertNotEqual(code, "")
        // a phone is paired with a code: stays open afterwards
        let shown = server.startPairing()
        try await assertOpen("a third code")
        let ws = connect(port: port)
        fire(ws, .pair(code: shown, device: "Test iPhone"))
        try await wait("paired") { self.c.settings.pairedPhones.count == 1 }
        XCTAssertNil(c.remote.pairingCode)
        try await assertOpen("a phone is paired")
        try await wait("the phone got its state") { self.hasState(ws) }
        // the remote is switched off: closed, the phone is disconnected
        c.settings.remoteEnabled = false
        server.sync()
        try await assertClosed("remote switched off")
        try await wait("the phone was disconnected") { self.isOver(ws) }
        // "Soundmap is started again" with the remote on and the phone still paired: open
        c.settings.remoteEnabled = true
        let second = RemoteServer(controller: c, macName: "Test Mac", available: true)
        second.advertise = false; second.loopbackOnly = true; second.portOverride = port
        second.sync()
        try await wait("open after a restart with a paired phone") { second.isRunning && self.somethingListens(on: port) }
        // the last phone is removed in Settings: the server closes the port by itself (nobody has to tell it)
        c.settings.pairedPhones = [:]
        try await wait("closed once the last phone is removed") { !second.isRunning && !self.somethingListens(on: port) }
        // "started again" with the remote on and no phone: stays closed
        let third = RemoteServer(controller: c, macName: "Test Mac", available: true)
        third.advertise = false; third.loopbackOnly = true; third.portOverride = port
        third.sync()
        XCTAssertFalse(third.isRunning)
        XCTAssertFalse(somethingListens(on: port))
        second.stop(); third.stop()
    }

    // MARK: 2. pairing starts at the Mac

    /// The tester's `guess` and `relock`, 10,000 `pair` messages over 100 connections while no code is showing.
    /// Before: pairing locked (and a window at every lock end). Now each connection gets the one fixed answer and is
    /// closed; no code appears, nothing is counted, and pairing at the Mac works the moment the person wants it.
    func testTenThousandPairMessagesWithNoCodeShowingChangeNothing() async throws {
        try await open()
        let before = c.settings
        let historyBefore = c.history.count
        var sent = 0
        for n in 0..<100 {
            let ws = connect()
            for i in 0..<100 { fire(ws, .pair(code: String(format: "%06d", (n * 100 + i) * 7919 % 1_000_000), device: "tester")); sent += 1 }
            try await wait("connection \(n) closed by the Mac") { self.isOver(ws) }
            XCTAssertEqual(answers(ws), [.denied(reason: RemoteServer.pairAtTheMacLine)], "connection \(n): the one fixed answer, nothing else")
            XCTAssertNil(c.remote.pairingCode, "no code appears")
        }
        XCTAssertEqual(sent, 10_000)
        XCTAssertEqual(ends, [], "no pairing was started or ended")
        XCTAssertEqual(c.settings, before, "nothing was stored")
        XCTAssertEqual(c.history.count, historyBefore, "nothing was written into History")
        XCTAssertEqual(server.closedFor["pair while no code is showing"], 100)
        XCTAssertTrue(server.isRunning)
        // nothing is locked: the person presses Pair an iPhone and the right code pairs at once
        let code = server.startPairing()
        let phone = connect()
        fire(phone, .pair(code: code, device: "Real iPhone"))
        try await wait("the right code pairs") { self.c.settings.pairedPhones.values.contains("Real iPhone") }
        print("guess attack: \(sent) pair messages over 100 connections with no code showing; codes shown 0, locks 0; closed: \(server.closedFor)")
    }

    /// Nothing that arrives over the network makes a code show: not a silent connection, not a hello with a token
    /// the Mac does not know, not commands, not pairs.
    func testNothingFromTheNetworkOpensAPairing() async throws {
        try await open()
        // a hello with a token the Mac does not know: told so, closed
        let unknown = connect()
        fire(unknown, .hello(v: 1, token: String(repeating: "f", count: 48)))
        try await wait("unknown token: closed") { self.isOver(unknown) }
        XCTAssertEqual(answers(unknown), [.denied(reason: RemoteServer.notPairedLine)])
        // commands from a connection that is not paired
        let stranger = connect()
        let n = server.messagesReceived
        fire(stranger, .setMaster(volume: 0.11)); fire(stranger, .activateScene(id: "night"))
        try await wait("two commands arrived") { self.server.messagesReceived >= n + 2 }
        try await wait("both answered") { self.denials(stranger).count == 2 }
        XCTAssertEqual(Set(denials(stranger)), ["Pair this iPhone first."])
        // a connection that says nothing at all
        let silent = connect()
        try await wait("the silent one is connected") { self.server.connectionCount >= 2 }
        XCTAssertNil(c.remote.pairingCode)
        XCTAssertEqual(ends, [])
        XCTAssertEqual(applied, [])
        XCTAssertNotEqual(c.settings.masterVolume, 0.11)
        // the lines say where pairing starts
        XCTAssertTrue(RemoteServer.pairAtTheMacLine.hasPrefix("Pairing starts on the Mac"))
        XCTAssertTrue(RemoteServer.notPairedLine.contains("press Pair an iPhone"))
        silent.cancel(with: .goingAway, reason: nil); stranger.cancel(with: .goingAway, reason: nil)
        // and the server has no way left to ask the app for a window (round 3's `onPairingRequested` is gone)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for f in ["SoundmapCore/Sources/SoundmapCore/Remote/RemoteServer.swift", "Mac/App/AppDelegate.swift"] {
            let src = try String(contentsOf: root.appendingPathComponent(f), encoding: .utf8)
            let code = src.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
            XCTAssertFalse(code.contains("onPairingRequested"), f)
            XCTAssertFalse(code.contains("pairing.json"), "\(f): the lock's file is not read or written any more")
        }
    }

    /// A code takes five wrong codes; then it is withdrawn and the person can press again. A right code within the
    /// five pairs.
    func testACodeTakesFiveWrongCodesThenThePersonPressesAgain() async throws {
        try await open(paired: false)                       // nothing to listen for yet
        XCTAssertFalse(server.isRunning)
        let code = server.startPairing()
        try await wait("open while the code shows") { self.c.remote.running }
        func wrong(_ i: Int) -> String { String(format: "%06d", (Int(code)! + 1 + i) % 1_000_000) }
        // four wrong ones, then the right one: pairs
        let a = connect()
        for i in 0..<4 {
            fire(a, .pair(code: wrong(i), device: "x"))
            try await wait("answer \(i)") { self.denials(a).count == i + 1 }
        }
        XCTAssertEqual(Set(denials(a)), ["That code doesn't match. Check the code on the Mac."])
        fire(a, .pair(code: code, device: "First iPhone"))
        try await wait("paired after four wrong codes") { self.c.settings.pairedPhones.values.contains("First iPhone") }
        XCTAssertEqual(ends, [], "a pairing that worked is not an ending")
        // a new code; five wrong ones (from two connections): withdrawn
        let code2 = server.startPairing()
        func wrong2(_ i: Int) -> String { String(format: "%06d", (Int(code2)! + 1 + i) % 1_000_000) }
        let b = connect(), d = connect()
        for i in 0..<5 {
            let ws = i % 2 == 0 ? b : d
            let had = denials(ws).count
            fire(ws, .pair(code: wrong2(i), device: "x"))
            try await wait("wrong code \(i) answered") { self.denials(ws).count == had + 1 }
        }
        XCTAssertNil(c.remote.pairingCode, "the code is withdrawn after its fifth wrong code")
        XCTAssertEqual(ends, [.wrongCodes])
        XCTAssertEqual(denials(b).last, "Too many wrong codes. Press Pair an iPhone on the Mac again for a new code.")
        try await wait("the connection that sent the fifth is closed") { self.isOver(b) }
        // the right code of the withdrawn code no longer works
        let late = connect()
        fire(late, .pair(code: code2, device: "Too late"))
        try await wait("too late: closed") { self.isOver(late) }
        XCTAssertEqual(answers(late), [.denied(reason: RemoteServer.pairAtTheMacLine)])
        XCTAssertEqual(c.settings.pairedPhones.count, 1)
        // the person presses again: a fresh code with five fresh tries
        let code3 = server.startPairing()
        let e = connect()
        fire(e, .pair(code: code3, device: "Second iPhone"))
        try await wait("pairs with the new code") { self.c.settings.pairedPhones.values.contains("Second iPhone") }
    }

    /// A `pairing.json` left by build 6 that says "locked until next year" is neither read nor touched.
    func testAnOldPairingFileIsIgnored() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("soundmap-round4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let old = Data(#"{"lockedUntil":"2027-12-31T00:00:00Z","locks":9,"wrong":9}"#.utf8)
        try old.write(to: dir.appendingPathComponent("pairing.json"))
        let store = SettingsStore(folder: dir)
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let c2 = SoundmapController(audio: fx.makeAudioSystem(), displays: fx.makeDisplays(), processInfo: fx.makeProcessInfo(),
                                    windows: FakeWindowList(), engine: FakeEngine(), store: store, repair: FakeRepairService())
        c2.start(live: false)
        let s2 = RemoteServer(controller: c2, macName: "Test Mac", available: true)
        s2.advertise = false; s2.loopbackOnly = true; s2.portOverride = 0
        let code = s2.startPairing()
        XCTAssertEqual(code.count, 6, "a code is shown: nothing is locked")
        s2.sync()
        try await wait("open") { c2.remote.running }
        let ws = connect(port: s2.boundPort)
        fire(ws, .pair(code: code, device: "Test iPhone"))
        try await wait("paired") { c2.settings.pairedPhones.count == 1 }
        c2.saveNow()
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("pairing.json")), old, "the old file is not touched")
        XCTAssertTrue(store.problems.isEmpty)
        s2.stop()
    }

    // MARK: 3. connections that are not paired

    /// At most three unpaired connections from one address: a fourth closes the oldest. A connection with a valid
    /// token is never one of them and always gets in.
    func testAtMostThreeUnpairedConnectionsFromOneAddressAndAPairedPhoneAlwaysGetsIn() async throws {
        try await open()
        var tick: TimeInterval = 900                         // a clock that moves a thousandth of a second each time it is
        server.uptime = { tick += 0.001; return tick }       // read: nobody is closed for being slow, and "oldest" is clear
        var strangers: [URLSessionWebSocketTask] = []
        for i in 0..<3 {
            strangers.append(connect())
            try await wait("stranger \(i) connected") { self.server.unpairedCount == i + 1 }
        }
        XCTAssertEqual(server.closedFor.values.reduce(0, +), 0)
        // the paired phone, while three strangers hold their places: it gets its state
        let phone = connect()
        fire(phone, .hello(v: 1, token: token))
        try await wait("the paired phone got its state") { self.hasState(phone) }
        XCTAssertEqual(c.remote.connected, ["Test iPhone"])
        // (when its hello is read after its greeting, its connection is the fourth unpaired one for a moment and the
        // OLDEST stranger goes for it; when both arrive together, nobody has to go. Either way the phone is in.)
        let wentForIt = server.closedFor["more than 3 unpaired connections from one address"] ?? 0
        XCTAssertLessThanOrEqual(wentForIt, 1)
        if wentForIt == 1 { try await wait("it was the oldest stranger that went") { self.isOver(strangers[0]) } }
        XCTAssertFalse(isOver(strangers[1])); XCTAssertFalse(isOver(strangers[2]))
        XCTAssertEqual(server.unpairedCount, 3 - wentForIt)
        // more strangers: the third place is filled again, then each new one takes the oldest one's place; never more
        // than three at a time, and the phone stays
        if wentForIt == 1 {
            strangers.append(connect())
            try await wait("three unpaired again") { self.server.unpairedCount == 3 }
        }
        for i in 0..<9 {
            let before = server.closedFor["more than 3 unpaired connections from one address"] ?? 0
            strangers.append(connect())
            try await wait("stranger \(i + 4) took the oldest one's place") { (self.server.closedFor["more than 3 unpaired connections from one address"] ?? 0) == before + 1 }
            XCTAssertLessThanOrEqual(server.unpairedCount, 3)
        }
        XCTAssertEqual(server.unpairedCount, 3)
        XCTAssertFalse(isOver(phone))
        XCTAssertEqual(c.remote.connected, ["Test iPhone"])
        XCTAssertEqual(RemoteServer.mostUnpairedPerAddress, 3); XCTAssertEqual(RemoteServer.mostUnpaired, 12)
        XCTAssertEqual(RemoteServer.address(of: .hostPort(host: "192.0.2.1", port: 51000)), "192.0.2.1")
        XCTAssertEqual(RemoteServer.address(of: .hostPort(host: "fe80::1%en0", port: 51000)), "fe80::1")
    }

    /// The tester's `evict`: a stranger opens bare connections as fast as it can (from the phone's own address)
    /// while the paired phone connects 20 times. Before: the phone got in 2 of 9 times at 500 a second.
    func testAFloodOfConnectionsDoesNotKeepAPairedPhoneOut() async throws {
        try await open()
        let port = try XCTUnwrap(server.boundPort)
        // the stranger: its own thread, plain sockets, never a greeting; it holds 50 and closes the oldest
        final class Flood: @unchecked Sendable { var stop = false; var opened = 0; let lock = NSLock() }
        let flood = Flood()
        let t = Thread {
            var held: [Int32] = []
            var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
            a.sin_port = port.bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
            while true {
                flood.lock.lock(); let stop = flood.stop; flood.lock.unlock()
                if stop { break }
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                if fd >= 0 {
                    // (closed with a reset, so that no closed connection lingers on this Mac: the first form of this
                    // test left thousands of them waiting and used up the Mac's outgoing ports when run 20 times)
                    var lg = linger(l_onoff: 1, l_linger: 0)
                    setsockopt(fd, SOL_SOCKET, SO_LINGER, &lg, socklen_t(MemoryLayout<linger>.size))
                    _ = fcntl(fd, F_SETFL, O_NONBLOCK)
                    _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
                    held.append(fd)
                    flood.lock.lock(); flood.opened += 1; flood.lock.unlock()
                    if held.count > 50 { close(held.removeFirst()) }
                }
                usleep(2000)            // 500 a second, as in the tester's run
            }
            for fd in held { close(fd) }
        }
        t.start()
        try await wait("the flood is running") { flood.lock.lock(); defer { flood.lock.unlock() }; return flood.opened > 40 }
        var ok = 0
        for i in 0..<20 {
            // (each try with at least 10 more of the stranger's connections on their way: about 300 in all. The long
            // form, 500 a second for two minutes, is run against a VM; a unit test must not use up this Mac's ports.)
            let seen = { () -> Int in flood.lock.lock(); defer { flood.lock.unlock() }; return flood.opened }()
            try await wait("the flood goes on") { flood.lock.lock(); defer { flood.lock.unlock() }; return flood.opened >= seen + 10 }
            let phone = connect()
            fire(phone, .hello(v: 1, token: token))
            try await wait("try \(i): the paired phone got its state", 10) { self.hasState(phone) || self.isOver(phone) }
            if hasState(phone) { ok += 1 }
            phone.cancel(with: .goingAway, reason: nil)
        }
        flood.lock.lock(); flood.stop = true; let opened = flood.opened; flood.lock.unlock()
        XCTAssertEqual(ok, 20, "the paired phone got its state \(ok) of 20 times while a stranger opened \(opened) connections")
        XCTAssertLessThanOrEqual(server.connectionCount, RemoteServer.mostHalfOpen + RemoteServer.mostUnpaired + RemoteServer.mostPaired)
        print("flood: the paired phone got its state \(ok) of 20 times; the stranger opened \(opened) connections; closed: \(server.closedFor)")
    }

    /// Not paired: a valid hello or pair within 5 s, or the connection is closed. A paired one stays.
    func testAnUnpairedConnectionIsClosedAfterFiveSeconds() async throws {
        XCTAssertEqual(RemoteServer(controller: c, available: true).unpairedLifetime, 5)
        XCTAssertEqual(RemoteServer(controller: c, available: true).halfOpenLifetime, 2)
        try await open()
        var up: TimeInterval = 700
        server.uptime = { up }
        let stranger = connect()
        try await wait("connected") { self.server.unpairedCount == 1 }
        let phone = connect()
        fire(phone, .hello(v: 1, token: token))
        try await wait("the phone is in") { self.hasState(phone) }
        up += 4.9
        try await Task.sleep(nanoseconds: 200_000_000)      // a few ticks
        XCTAssertFalse(isOver(stranger), "not before its 5 s are over")
        up += 0.2
        try await wait("closed after 5 s") { self.isOver(stranger) }
        XCTAssertEqual(server.closedFor["not paired in time"], 1)
        up += 600
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(isOver(phone), "a paired connection has no such limit")
        // while the person's own code is showing, a phone waits for its person to type it: as long as the code lasts
        let code = server.startPairing()
        let waiting = connect()
        try await wait("connected") { self.server.unpairedCount == 1 }
        up += 60
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(isOver(waiting), "one minute into the code: still there")
        fire(waiting, .pair(code: code, device: "Slow typist"))
        try await wait("pairs after a minute") { self.c.settings.pairedPhones.values.contains("Slow typist") }
        // and when a code goes unused, what only waited for it is closed
        _ = server.startPairing()
        let idle = connect()
        try await wait("connected") { self.server.unpairedCount == 1 }
        up += 6
        server.cancelPairing()
        try await wait("closed when the code is gone") { self.isOver(idle) }
    }

    /// Not paired: at most 10 messages a second and 64 KB a message (as in round 3).
    func testAnUnpairedConnectionIsHeldToTenMessagesASecondAndSixtyFourKilobytes() async throws {
        try await open()
        let ws = connect()
        for _ in 0..<30 { fire(ws, .setMaster(volume: 0.5)) }
        try await wait("closed for sending too fast") { self.server.closedFor["over 10 messages a second, not paired"] == 1 }
        try await wait("the peer sees it") { self.isOver(ws) }
        XCTAssertLessThanOrEqual(denials(ws).count, 10)
        let big = connect()
        try await wait("connected") { self.server.unpairedCount == 1 }
        big.send(.string(#"{"t":"pair","code":"123456","device":""# + String(repeating: "A", count: 100_000) + #""}"#)) { _ in }
        try await wait("a message over 64 KB ends the connection") { self.isOver(big) }
        XCTAssertEqual(answers(big), [], "it was not even looked at")
        XCTAssertEqual(applied, [])
    }

    /// A stranger's commands go nowhere, with a paired phone connected next to it (as in round 3).
    func testAStrangerCannotSendCommands() async throws {
        try await open()
        let phone = connect()
        fire(phone, .hello(v: 1, token: token))
        try await wait("the phone is in") { self.hasState(phone) }
        let before = c.settings
        let state = server.buildState()
        let app = try XCTUnwrap(state.apps.first).bundleId
        let commands: [ClientMessage] = [.setMaster(volume: 0.11), .setMasterMute(muted: true), .setAppVolume(bundleId: app, volume: 3.3),
                                         .setAppMute(bundleId: app, muted: true), .setAppOutputs(bundleId: app, outputs: [state.devices[0].uid]),
                                         .activateScene(id: "night")]
        let ws = connect()
        for (i, m) in commands.enumerated() {
            fire(ws, m)
            try await wait("command \(i) answered") { self.denials(ws).count == i + 1 }
        }
        XCTAssertEqual(Set(denials(ws)), ["Pair this iPhone first."])
        // a token nobody has, no token, and a short one that a damaged settings file names
        c.settings.pairedPhones["short"] = "nobody"
        for bad in [String(repeating: "0", count: 48), "", "short", String(repeating: "x", count: 200)] {
            let s2 = connect()
            fire(s2, .hello(v: 1, token: bad))
            try await wait("token '\(bad.prefix(8))': closed") { self.isOver(s2) }
            XCTAssertEqual(answers(s2), [.denied(reason: RemoteServer.notPairedLine)])
        }
        XCTAssertEqual(applied, [], "nothing reached the controller")
        XCTAssertEqual(c.settings.masterVolume, before.masterVolume)
        XCTAssertEqual(c.settings.apps, before.apps)
        XCTAssertEqual(c.settings.activeSceneID, before.activeSceneID)
        XCTAssertEqual(c.remote.connected, ["Test iPhone"])
        XCTAssertFalse(answers(ws).contains { if case .state = $0 { return true } else { return false } }, "a stranger is told nothing about the Mac")
    }

    // MARK: 4. the words

    func testWhatSettingsSaysAboutTheRemote() {
        let closed = RemoteWords.status(running: false, port: 7655, error: nil, phones: 0, codeShowing: false, macName: "Mac Studio")
        XCTAssertEqual(closed.title, "Not on the network")
        XCTAssertEqual(closed.detail, "No iPhone is paired, so Soundmap is not listening and cannot be found on this Wi-Fi. Press Pair an iPhone to pair one.")
        XCTAssertEqual(RemoteWords.status(running: true, port: 7655, error: nil, phones: 1, codeShowing: false, macName: "Mac Studio").title, "Ready on port 7655")
        XCTAssertEqual(RemoteWords.status(running: true, port: 7655, error: nil, phones: 0, codeShowing: true, macName: "").detail,
                       "Shown to iPhones on this Wi-Fi as \"this Mac\" while the pairing code is on screen.")
        XCTAssertEqual(RemoteWords.status(running: false, port: 7655, error: "Port 7655 is used by another app.", phones: 1, codeShowing: false, macName: "").detail, "Port 7655 is used by another app.")
        XCTAssertEqual(RemoteWords.status(running: false, port: 7655, error: nil, phones: 1, codeShowing: false, macName: "").detail, "Starting…")
        XCTAssertTrue(RemoteWords.pairDetail.contains("Pairing can only be started here"))
        // the owner is told plainly that the link is not encrypted, what a copied key allows, and how to take it away
        let n = RemoteWords.notEncryptedDetail
        XCTAssertTrue(n.contains("not") || RemoteWords.notEncryptedTitle.contains("not encrypted"))
        for must in ["copy that key", "change volumes", "cannot do anything else on this Mac", "Remove takes an iPhone's key away at once"] { XCTAssertTrue(n.contains(must), must) }
    }
}

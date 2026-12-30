import Darwin
import Foundation
@testable import SoundmapCore
import SoundmapProtocol
import XCTest

/// Fix round 5 (26 Dec): the iPhone remote is switched off in 2.1.0, and nothing can turn it on (`RemoteFeature`).
/// These tests make their server the way the APP does, with `RemoteFeature.available`, in every state of round 4's
/// port table. (The remote's own tests make theirs with `available: true`, so its code stays tested.)
@MainActor
final class Round5RemoteOffTests: XCTestCase {
    var c: SoundmapController!
    var ends: [RemoteServer.PairingEnd] = []
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    override func setUp() async throws {
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        c = SoundmapController(audio: fx.makeAudioSystem(), displays: fx.makeDisplays(), processInfo: fx.makeProcessInfo(),
                               windows: FakeWindowList(), engine: FakeEngine(), store: nil, repair: FakeRepairService())
        var s = c.settings; fx.applyNames(to: &s); s.duckingEnabled = false; c.settings = s
        c.start(live: false)
    }

    func tenPhones() -> [String: String] {
        var p: [String: String] = [:]
        for i in 0..<10 { p[String(format: "%02x", 0x30 + i) + String(repeating: "9c", count: 23)] = "iPhone \(i)" }
        return p
    }
    /// A port nobody uses right now (asked from the kernel, then let go).
    func freePort() -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0); defer { close(fd) }
        var addr = sockaddr_in(); addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET); addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        return UInt16(bigEndian: addr.sin_port)
    }
    /// One real connection attempt on loopback, closed with a reset (nothing is left waiting on this Mac).
    func somethingListens(on port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var lg = linger(l_onoff: 1, l_linger: 0)
        setsockopt(fd, SOL_SOCKET, SO_LINGER, &lg, socklen_t(MemoryLayout<linger>.size))
        var addr = sockaddr_in(); addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian; addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
    }
    /// The server as the app would make it (if it made one at all): with the constant.
    func appServer(port: UInt16) -> RemoteServer {
        let s = RemoteServer(controller: c, macName: "Test Mac", available: RemoteFeature.available)
        s.loopbackOnly = true           // (if this test ever fails, what opens is on loopback only)
        s.portOverride = port
        s.onPairingEnded = { [unowned self] in self.ends.append($0) }
        return s
    }
    func assertNothing(_ s: RemoteServer, port: UInt16, _ state: String) async throws {
        s.sync()
        try await Task.sleep(nanoseconds: 150_000_000)      // (a listener would be ready by now)
        XCTAssertFalse(s.isRunning, "\(state): no listener")
        XCTAssertNil(s.boundPort, "\(state): no port")
        XCTAssertFalse(s.isAdvertising, "\(state): no service on the network")
        XCTAssertFalse(c.remote.running, "\(state): the status says not running")
        XCTAssertNil(c.remote.pairingCode, "\(state): no code")
        XCTAssertFalse(somethingListens(on: port), "\(state): a real connection to port \(port) is refused")
        XCTAssertEqual(s.connectionCount, 0)
    }

    func testTheConstantAsShipped() throws {
        XCTAssertFalse(RemoteFeature.available, "the iPhone remote is switched off in this version")
        XCTAssertEqual(RemoteFeature.offLine, "The iPhone remote is switched off in this version of Soundmap.")
        // it is a constant in the code: nothing at run time has a say
        let feature = try String(contentsOf: repo.appendingPathComponent("SoundmapCore/Sources/SoundmapCore/Remote/RemoteFeature.swift"), encoding: .utf8)
        let code = feature.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        XCTAssertTrue(code.contains("public static let available = false"))
        for word in ["ProcessInfo", "environment", "UserDefaults", "CommandLine", "arguments", "FileManager", "contentsOf", "TestSwitch", " var "] {
            XCTAssertFalse(code.contains(word), "RemoteFeature reads nothing at run time (found \(word))")
        }
        // the app: no server object unless the constant says so; pairing does nothing; one line in Settings
        let app = try String(contentsOf: repo.appendingPathComponent("Mac/App/AppDelegate.swift"), encoding: .utf8)
        XCTAssertEqual(app.components(separatedBy: "RemoteServer(").count - 1, 1, "the app makes the server in ONE place")
        let made = try XCTUnwrap(app.range(of: "RemoteServer(controller: controller, available: RemoteFeature.available)"))
        let gate = try XCTUnwrap(app.range(of: "if RemoteFeature.available {"))
        XCTAssertLessThan(gate.lowerBound, made.lowerBound)
        XCTAssertLessThan(app.distance(from: gate.upperBound, to: made.lowerBound), 80, "and that place is inside the check")
        XCTAssertTrue(app.contains("guard RemoteFeature.available, let remoteServer else { return }"), "Pair an iPhone does nothing")
        let pages = try String(contentsOf: repo.appendingPathComponent("Mac/UI/Pages.swift"), encoding: .utf8)
        XCTAssertTrue(pages.contains("row(RemoteFeature.offLine, detail: nil)"))
        let switchRow = try XCTUnwrap(pages.range(of: "row(\"Allow the iPhone remote\""))
        let check = try XCTUnwrap(pages.range(of: "if remoteAvailable {\n                    row(\"Allow the iPhone remote\""))
        XCTAssertLessThan(check.lowerBound, switchRow.lowerBound, "the switch is only there when the remote is")
        XCTAssertTrue(pages.contains("if remoteAvailable, c.settings.remoteEnabled {"), "and so are the button and the list of phones")
        let onboarding = try String(contentsOf: repo.appendingPathComponent("Mac/UI/Onboarding.swift"), encoding: .utf8)
        XCTAssertTrue(onboarding.contains("if remoteAvailable {\n                step(3,"), "onboarding does not offer pairing")
    }

    /// Every state of round 4's port table, with the server made the way the app makes it.
    func testWithTheRemoteSwitchedOffNothingListensInAnyState() async throws {
        let port = freePort()
        XCTAssertFalse(somethingListens(on: port))
        c.settings.remoteEnabled = true

        c.settings.pairedPhones = [:]
        var s = appServer(port: port)
        try await assertNothing(s, port: port, "the remote on, no phone paired")

        c.settings.pairedPhones = [String(repeating: "c4", count: 24): "Test iPhone"]
        try await assertNothing(s, port: port, "one phone paired")

        c.settings.pairedPhones = tenPhones()
        try await assertNothing(s, port: port, "ten phones in the settings")

        // "Pair an iPhone" asked for: nothing happens
        XCTAssertEqual(s.startPairing(), "", "no code is made")
        XCTAssertNil(c.remote.pairingCode); XCTAssertNil(c.remote.pairingExpires)
        XCTAssertFalse(s.pairingOpen)
        try await assertNothing(s, port: port, "a pairing code asked for")
        s.cancelPairing()
        XCTAssertEqual(ends, [], "and nothing ended, because nothing began")

        // asked to listen directly
        s.start(port: port)
        try await assertNothing(s, port: port, "start(port:) called")

        // "after a restart": a new server on the same settings
        s.stop()
        s = appServer(port: port)
        try await assertNothing(s, port: port, "after a restart, ten phones, the remote on")
        XCTAssertEqual(c.settings.pairedPhones, tenPhones(), "the phones in the settings are as they were")
        XCTAssertTrue(c.settings.remoteEnabled)

        // the same states with `available: true` DO listen (the remote's code is still there and tested)
        let on = RemoteServer(controller: c, macName: "Test Mac", available: true)
        on.advertise = false; on.loopbackOnly = true; on.portOverride = port
        on.sync()
        let deadline = Date().addingTimeInterval(5)
        while !(c.remote.running) && Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(on.isRunning && somethingListens(on: port), "with the remote available the port opens for ten phones")
        on.stop()
    }

    /// What settings.json says about the remote is read, kept and written back as it is, and never used.
    func testTheRemotesSettingsAreKeptOnDiskAsTheyAre() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("soundmap-round5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        var s = SoundmapSettings()
        s.remoteEnabled = true; s.remotePort = 7700; s.pairedPhones = tenPhones()
        let store = SettingsStore(folder: dir)
        XCTAssertTrue(store.save(s)); store.flush()
        func onDisk() throws -> (Bool, Int, [String: String]) {
            let o = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("settings.json"))) as? [String: Any])
            return (o["remoteEnabled"] as? Bool ?? false, o["remotePort"] as? Int ?? 0, o["pairedPhones"] as? [String: String] ?? [:])
        }
        let before = try onDisk()
        XCTAssertEqual(before.2.count, 10)
        // "Soundmap is started": the file is loaded into a controller, the (switched-off) remote is asked to follow
        // the settings, something else changes and is saved
        let again = SettingsStore(folder: dir)
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let c2 = SoundmapController(audio: fx.makeAudioSystem(), displays: fx.makeDisplays(), processInfo: fx.makeProcessInfo(),
                                    windows: FakeWindowList(), engine: FakeEngine(), store: again, repair: FakeRepairService())
        c2.start(live: false)
        let server = RemoteServer(controller: c2, macName: "Test Mac", available: RemoteFeature.available)
        server.loopbackOnly = true
        server.sync(); _ = server.startPairing(); server.sync()
        XCTAssertFalse(server.isRunning)
        c2.setMaster(0.42)
        c2.saveNow(); again.flush()
        let after = try onDisk()
        XCTAssertTrue(after.0, "the switch in the file is as it was")
        XCTAssertEqual(after.1, 7700)
        XCTAssertEqual(after.2, before.2, "the same ten phones, with their keys")
        XCTAssertTrue(again.problems.isEmpty, "\(again.problems)")
        let third = SettingsStore(folder: dir).loadSettings()
        XCTAssertEqual(third.pairedPhones, tenPhones()); XCTAssertTrue(third.remoteEnabled); XCTAssertEqual(third.masterVolume, 0.42, accuracy: 0.001)
    }

    /// THE RELEASE CHECK. The remote may only be available in a version that is named in
    /// `RemoteFeature.versionsReleasedWithTheRemote`. Setting `available = true` alone makes this fail.
    func testTheRemoteCannotShipSwitchedOnByAccident() throws {
        let yml = try String(contentsOf: repo.appendingPathComponent("project.yml"), encoding: .utf8)
        let line = try XCTUnwrap(yml.split(separator: "\n").first { $0.contains("MARKETING_VERSION:") }, "project.yml names the version")
        let version = line.split(separator: ":")[1].trimmingCharacters(in: CharacterSet(charactersIn: " \""))
        XCTAssertEqual(version.split(separator: ".").count, 3, "a version like 2.1.0: \(version)")
        XCTAssertEqual(RemoteFeature.available, RemoteFeature.versionsReleasedWithTheRemote.contains(version),
                       "Soundmap \(version): the remote is available exactly when this version is listed as released with it")
        XCTAssertFalse(RemoteFeature.versionsReleasedWithTheRemote.contains("2.1.0"), "2.1.0 goes out without the iPhone remote")
        XCTAssertFalse(Self.availableAsCompiled, "and the app that these tests were built with has it off")
    }
    static let availableAsCompiled = RemoteFeature.available
}

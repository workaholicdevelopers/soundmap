import Foundation
@testable import SoundmapCore
import SoundmapProtocol
import XCTest

/// Fix round 4 (26 Dec), F1: what a phone sends can never grow Soundmap's files or memory, and the settings have
/// hard caps whoever writes them. (The re-tester, with a paired phone's token: settings.json 9 KB → 81.7 MB and
/// memory 114 MB → 2.9 GB in five minutes; at the next start Soundmap "started fresh". And a valid 50 MB file came
/// back as 113 MB.)
@MainActor
final class Round4BloatTests: XCTestCase {
    var c: SoundmapController!
    var server: RemoteServer!
    var session: URLSession!
    var folder: URL!
    var store: SettingsStore!
    let token = String(repeating: "ab", count: 24)
    var applied: [ClientMessage] = []

    func tempFolder() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("soundmap-round4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: u) }
        return u
    }

    override func setUp() async throws {
        folder = try tempFolder()
        store = SettingsStore(folder: folder)
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        c = SoundmapController(audio: fx.makeAudioSystem(), displays: fx.makeDisplays(), processInfo: fx.makeProcessInfo(),
                               windows: FakeWindowList(), engine: FakeEngine(), store: store, repair: FakeRepairService())
        var s = c.settings; fx.applyNames(to: &s); s.duckingEnabled = false
        s.pairedPhones[token] = "Test iPhone"; s.remoteEnabled = true
        c.settings = s
        c.start(live: false)
        c.saveNow()
        server = RemoteServer(controller: c, macName: "Test Mac", available: true)
        server.advertise = false; server.loopbackOnly = true
        server.onApply = { [unowned self] in self.applied.append($0) }
        server.start(port: 0)
        let deadline = Date().addingTimeInterval(5)
        while !c.remote.running && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(c.remote.running)
        session = URLSession(configuration: .ephemeral)
        applied = []
    }

    override func tearDown() async throws {
        server.stop()
        session.invalidateAndCancel()
    }

    // MARK: a small client

    var got: [ObjectIdentifier: [ServerMessage]] = [:]
    var ended: Set<ObjectIdentifier> = []

    func phone() async throws -> URLSessionWebSocketTask {
        let ws = session.webSocketTask(with: URL(string: "ws://127.0.0.1:\(server.boundPort!)")!)
        ws.maximumMessageSize = 4 << 20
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
        try await ws.send(.string(String(decoding: try RemoteCodec.encode(.hello(v: 1, token: token)), as: UTF8.self)))
        try await wait("the first state") { self.states(ws) >= 1 }
        return ws
    }
    func states(_ ws: URLSessionWebSocketTask) -> Int { (got[ObjectIdentifier(ws)] ?? []).filter { if case .state = $0 { return true } else { return false } }.count }
    func refusals(_ ws: URLSessionWebSocketTask) -> [String] { (got[ObjectIdentifier(ws)] ?? []).compactMap { if case .refused(let r) = $0 { return r } else { return nil } } }
    func denials(_ ws: URLSessionWebSocketTask) -> [String] { (got[ObjectIdentifier(ws)] ?? []).compactMap { if case .denied(let r) = $0 { return r } else { return nil } } }
    func fire(_ ws: URLSessionWebSocketTask, _ m: ClientMessage) { ws.send(.string(String(decoding: try! RemoteCodec.encode(m), as: UTF8.self))) { _ in } }
    func wait(_ what: String, _ timeout: TimeInterval = 5, until done: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !done() && Date() < deadline { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(done(), "timed out waiting: \(what)")
    }
    var settingsBytes: Int { ((try? FileManager.default.attributesOfItem(atPath: store.settingsURL.path))?[.size] as? NSNumber)?.intValue ?? -1 }

    // MARK: 1. the tester's "bloat" attack

    /// `remote_e.py bloat` in its three forms (2,000-byte and 60,000-byte made-up app names), and the same through
    /// mute and outputs. Before: every message became an entry. Now: nothing is stored, the file does not grow, the
    /// connection that keeps at it is closed, and the phone's token still works afterwards.
    func testMadeUpAppsFromAPairedPhoneStoreNothing() async throws {
        let before = c.settings
        let bytesBefore = settingsBytes
        XCTAssertGreaterThan(bytesBefore, 1000)
        let writesBefore = store.writes["settings.json"] ?? 0
        let out = try XCTUnwrap(c.outputDevices.first?.uid)
        var sent = 0, connections = 0
        for size in [2000, 60_000, 60_000] {
            for form in 0..<3 {
                let ws = try await phone(); connections += 1
                let refusedBefore = server.commandsRefused
                for n in 0..<60 {
                    let name = String(format: "x%06d.", sent) + String(repeating: "a", count: size)
                    switch form {
                    case 0: fire(ws, .setAppVolume(bundleId: name, volume: 0.5))
                    case 1: fire(ws, .setAppMute(bundleId: name, muted: n % 2 == 0))
                    default: fire(ws, .setAppOutputs(bundleId: name, outputs: [out]))
                    }
                    sent += 1
                }
                try await wait("connection \(connections) closed by the Mac") { self.ended.contains(ObjectIdentifier(ws)) }
                XCTAssertEqual(server.commandsRefused - refusedBefore, 31, "30 are refused, the 31st closes the connection, the rest is never read")
                XCTAssertEqual(Set(refusals(ws)), [RemoteServer.refusedTooLong])
                XCTAssertLessThanOrEqual(refusals(ws).count, 2, "one plain answer a second, not one per message")
                XCTAssertEqual(denials(ws), [], "never `denied`: the iPhone app would forget its token")
            }
        }
        // short made-up names too (the first form of the attack is about count, not size)
        let ws = try await phone()
        for n in 0..<25 { fire(ws, .setAppVolume(bundleId: "com.example.made-up-\(n)", volume: 0.5)) }
        try await wait("25 short ones refused") { self.server.commandsRefused >= 9 * 31 + 25 }
        XCTAssertEqual(Set(refusals(ws)), [RemoteServer.refusedUnknownApp])
        XCTAssertFalse(ended.contains(ObjectIdentifier(ws)), "25 in a row do not close it (a phone with an old list)")

        c.saveNow(); store.flush()
        XCTAssertEqual(applied, [], "nothing reached the controller")
        XCTAssertEqual(c.settings.apps, before.apps, "no entry was made")
        XCTAssertEqual(c.settings, before)
        XCTAssertEqual(settingsBytes, bytesBefore, "the file is byte for byte as big as before \(sent) messages")
        XCTAssertLessThan(settingsBytes, 200_000)
        XCTAssertEqual(store.writes["settings.json"] ?? 0, writesBefore, "and it was not even written again")
        XCTAssertEqual(server.closedFor["too many commands for things this Mac does not know"], 9)
        print("bloat attack: \(sent) messages for made-up apps over \(connections) connections; settings.json \(bytesBefore) → \(settingsBytes) bytes; entries made: \(c.settings.apps.count - before.apps.count)")
        // the real phone is not locked out: its token still gets it the state, and a real command still works
        let real = try await phone()
        fire(real, .setAppVolume(bundleId: "com.apple.Safari", volume: 0.25))
        try await wait("a real command still works") { self.c.settings.app("com.apple.Safari").volume == 0.25 }
    }

    /// What a phone may and may not name.
    func testAPhoneCanOnlyChangeWhatTheMacKnows() throws {
        let out = try XCTUnwrap(c.outputDevices.first?.uid)
        let long = String(repeating: "é", count: 65)            // 130 bytes
        XCTAssertNil(server.refusal(for: .setAppVolume(bundleId: "com.apple.Safari", volume: 1)), "an app that runs")
        c.settings.apps["com.example.quit-yesterday"] = AppSettings(volume: 0.5)
        XCTAssertNil(server.refusal(for: .setAppMute(bundleId: "com.example.quit-yesterday", muted: true)), "an app that is in the settings")
        XCTAssertEqual(server.refusal(for: .setAppVolume(bundleId: "com.example.never-seen", volume: 1)), RemoteServer.refusedUnknownApp)
        XCTAssertEqual(server.refusal(for: .setAppMute(bundleId: "", muted: true)), RemoteServer.refusedTooLong)
        XCTAssertEqual(server.refusal(for: .setAppVolume(bundleId: long, volume: 1)), RemoteServer.refusedTooLong, "130 bytes: refused, not cut")
        XCTAssertNil(server.refusal(for: .setAppOutputs(bundleId: "com.apple.Safari", outputs: [])), "back to the main output")
        XCTAssertNil(server.refusal(for: .setAppOutputs(bundleId: "com.apple.Safari", outputs: [out, "gone-a-moment-ago"])))
        XCTAssertEqual(server.refusal(for: .setAppOutputs(bundleId: "com.apple.Safari", outputs: ["made-up"])), RemoteServer.refusedUnknownOutput)
        XCTAssertEqual(server.refusal(for: .setAppOutputs(bundleId: "com.apple.Safari", outputs: [out, long])), RemoteServer.refusedTooLong)
        XCTAssertEqual(server.refusal(for: .setAppOutputs(bundleId: "com.apple.Safari", outputs: Array(repeating: out, count: 17))), RemoteServer.refusedTooManyOutputs)
        XCTAssertEqual(server.refusal(for: .setAppOutputs(bundleId: "com.example.never-seen", outputs: [out])), RemoteServer.refusedUnknownApp)
        XCTAssertNil(server.refusal(for: .activateScene(id: "night")))
        XCTAssertEqual(server.refusal(for: .activateScene(id: "made-up")), RemoteServer.refusedUnknownScene)
        XCTAssertEqual(server.refusal(for: .activateScene(id: long)), RemoteServer.refusedTooLong)
        XCTAssertNil(server.refusal(for: .setMaster(volume: 0.3)))
        for l in [RemoteServer.refusedUnknownApp, RemoteServer.refusedUnknownOutput, RemoteServer.refusedUnknownScene, RemoteServer.refusedTooLong, RemoteServer.refusedTooManyOutputs] {
            XCTAssertTrue(l.hasSuffix("so nothing was changed."), l)
        }
        // the new answer travels as its own type, which an older iPhone app ignores
        let wire = String(decoding: try RemoteCodec.encode(ServerMessage.refused(reason: "x")), as: UTF8.self)
        XCTAssertEqual(wire, #"{"reason":"x","t":"refused"}"#)
        XCTAssertEqual(try RemoteCodec.decodeServer(Data(wire.utf8)), .refused(reason: "x"))
    }

    /// A phone's own name: at most 128 bytes, taken whole or not at all; and there is room for ten phones.
    func testPairingTakesAShortNameAndAtMostTenPhones() async throws {
        func tryPair(_ device: String) async throws -> (URLSessionWebSocketTask, ServerMessage?) {
            let ws = session.webSocketTask(with: URL(string: "ws://127.0.0.1:\(server.boundPort!)")!)
            ws.resume()
            let id = ObjectIdentifier(ws)
            Task { @MainActor [weak self] in
                while let msg = try? await ws.receive() {
                    if case .string(let s) = msg, let m = try? RemoteCodec.decodeServer(Data(s.utf8)) { self?.got[id, default: []].append(m) }
                }
            }
            let code = server.startPairing()
            fire(ws, .pair(code: code, device: device))
            try await wait("an answer to pair") { !(self.got[id] ?? []).isEmpty }
            return (ws, got[id]?.first)
        }
        let (_, long) = try await tryPair(String(repeating: "N", count: 129))
        guard case .denied(let why) = long else { return XCTFail("a 129-byte name must be refused: \(String(describing: long))") }
        XCTAssertTrue(why.hasPrefix("This iPhone's name is too long"), why)
        XCTAssertEqual(c.settings.pairedPhones.count, 1)
        let (_, ok) = try await tryPair(String(repeating: "N", count: 128))
        guard case .paired = ok else { return XCTFail("128 bytes is fine") }
        XCTAssertTrue(c.settings.pairedPhones.values.contains(String(repeating: "N", count: 128)), "taken whole, not cut")
        for i in 0..<8 { c.settings.pairedPhones[String(format: "%048d", i)] = "Phone \(i)" }
        XCTAssertEqual(c.settings.pairedPhones.count, 10)
        let (_, eleventh) = try await tryPair("One too many")
        guard case .denied(let full) = eleventh else { return XCTFail("the eleventh phone must be refused") }
        XCTAssertEqual(full, "Ten iPhones are already paired with this Mac. Remove one in Soundmap's Settings on the Mac first.")
        XCTAssertEqual(c.settings.pairedPhones.count, 10)
    }

    // MARK: 2. the caps of the model

    func bigSettings(apps: Int = 0, scenes: Int = 0, phones: Int = 0, devices: Int = 0) -> SoundmapSettings {
        var s = SoundmapSettings()
        for i in 0..<apps { s.apps[String(format: "com.example.app%06d", i)] = AppSettings(volume: i % 7 == 0 ? 0.5 : 1) }
        for i in 0..<scenes { s.scenes.append(SoundScene(id: "s\(i)", name: "Scene \(i)", subtitle: "", symbol: "custom")) }
        for i in 0..<phones { s.pairedPhones[String(format: "%048d", i)] = "Phone \(i)" }
        for i in 0..<devices { s.devices["dev-\(i)"] = DeviceSettings() }
        return s
    }

    func assertInsideCaps(_ s: SoundmapSettings, _ what: String = "", file: StaticString = #filePath, line: UInt = #line) {
        typealias L = SettingsLimits
        XCTAssertLessThanOrEqual(s.apps.count, L.apps, what, file: file, line: line)
        XCTAssertLessThanOrEqual(s.scenes.count, L.scenes, what, file: file, line: line)
        XCTAssertLessThanOrEqual(s.pairedPhones.count, L.pairedPhones, what, file: file, line: line)
        XCTAssertLessThanOrEqual(s.devices.count, L.devices, what, file: file, line: line)
        var texts: [String] = Array(s.apps.keys) + Array(s.devices.keys) + Array(s.pairedPhones.keys) + Array(s.pairedPhones.values)
        for a in s.apps.values { XCTAssertLessThanOrEqual(a.outputs.count, L.outputsPerApp, what, file: file, line: line); texts += a.outputs; texts += [a.lastName ?? ""] }
        for d in s.devices.values { texts += [d.friendlyName ?? "", d.lastSeenName ?? ""] }
        for sc in s.scenes {
            texts += [sc.id, sc.name, sc.subtitle, sc.symbol, sc.defaultOutputUID ?? ""] + Array(sc.apps.keys)
            XCTAssertLessThanOrEqual(sc.apps.count, L.apps, what, file: file, line: line)
            for a in sc.apps.values { XCTAssertLessThanOrEqual(a.outputs?.count ?? 0, L.outputsPerApp, what, file: file, line: line); texts += a.outputs ?? [] }
        }
        texts += s.preferredOutputOrder + s.callApps + s.screensWithAudio + s.screensWithoutSpeakers + Array(s.screenNames.keys) + Array(s.screenNames.values)
        texts += [s.mainOutputUID ?? "", s.alertDeviceUID ?? "", s.inputDeviceUID ?? "", s.activeSceneID ?? ""]
        XCTAssertLessThanOrEqual(texts.map(\.utf8.count).max() ?? 0, L.stringBytes, "longest text \(what)", file: file, line: line)
    }

    func testTheCapsOfTheModel() {
        var s = bigSettings(apps: 700, scenes: 150, phones: 25, devices: 600)
        let long = String(repeating: "ü", count: 400)           // 800 bytes
        s.apps["com.example.app000001"]!.outputs = (0..<40).map { "out-\($0)" }
        s.apps["com.example.app000002"]!.lastName = long
        s.apps[long] = AppSettings(volume: 0.2)
        s.devices["dev-1"]!.friendlyName = long
        s.scenes[5].name = long
        s.scenes[5].apps = Dictionary(uniqueKeysWithValues: (0..<600).map { ("a\($0)", SceneAppState(volume: 1, outputs: (0..<30).map { "o\($0)" })) })
        s.pairedPhones[String(repeating: "t", count: 48)] = long
        s.screenNames["scr"] = long
        s.mainOutputUID = long
        s.preferredOutputOrder = (0..<200).map { "p\($0)" }
        XCTAssertTrue(s.overCounts)
        let dropped = s.enforceLimits(keepFirst: { $0 == "com.example.app000699" })
        assertInsideCaps(s)
        XCTAssertFalse(s.overCounts)
        XCTAssertEqual(s.apps.count, 500); XCTAssertEqual(s.scenes.count, 100); XCTAssertEqual(s.pairedPhones.count, 10); XCTAssertEqual(s.devices.count, 500)
        XCTAssertTrue(dropped.contains("apps: 201 of 701 entries"), "\(dropped)")
        XCTAssertNil(s.apps[long], "an identifier that long is nobody's")
        XCTAssertNotNil(s.apps["com.example.app000699"], "what runs now is kept first")
        XCTAssertEqual(s.apps.values.filter { !$0.isDefault }.count, 101, "then what the person changed (all 101 of them)")
        XCTAssertEqual(s.apps["com.example.app000001"]!.outputs.count, 16)
        XCTAssertEqual(s.apps["com.example.app000002"]!.lastName?.utf8.count, 256, "a name is shortened at a whole character")
        XCTAssertEqual(Array(s.scenes.prefix(4).map(\.id)), ["work", "meeting", "movie", "night"], "the built-in scenes stay")
        XCTAssertNil(s.mainOutputUID)
        // inside the caps nothing is touched
        var ok = bigSettings(apps: 500, scenes: 96, phones: 10)
        let same = ok
        XCTAssertEqual(ok.enforceLimits(), [])
        XCTAssertEqual(ok, same)
    }

    /// Whoever writes the controller's settings (panel, Studio, remote, anything): the counts hold at once.
    func testTheControllerNeverHoldsMoreThanTheCaps() {
        var s = c.settings
        for i in 0..<2000 { s.apps["com.example.flood\(i)"] = AppSettings(volume: 0.3) }
        for i in 0..<50 { s.pairedPhones[String(format: "%048d", i)] = "P\(i)" }
        c.settings = s
        XCTAssertEqual(c.settings.apps.count, 500)
        XCTAssertEqual(c.settings.pairedPhones.count, 10)
        for a in c.apps { XCTAssertTrue(c.settings.apps[a.bundleID] != nil || !s.apps.keys.contains(a.bundleID), "apps that run keep their entries") }
        // one at a time, as a setter would
        for i in 0..<600 { c.setVolume("com.example.one-by-one\(i)", 0.4) }
        XCTAssertLessThanOrEqual(c.settings.apps.count, 500)
        c.saveNow(); store.flush()
        XCTAssertLessThan(settingsBytes, 400_000, "500 apps, the most there can be, are about 200 KB")
    }

    // MARK: 3. the file

    /// The tester's e10 (a VALID file with far too many apps; 330,000 there, 60,000 here to keep the test quick):
    /// it loads, a copy of it is kept, what is written back is smaller than what came in, and it reads back the same.
    func testAValidHugeFileDoesNotComeBackBigger() throws {
        let dir = try tempFolder()
        let url = dir.appendingPathComponent("settings.json")
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(SoundmapSettings())) as? [String: Any])
        var apps: [String: Any] = [:]
        for i in 0..<60_000 { apps[String(format: "com.example.app%06d", i)] = ["volume": i % 150 == 0 ? 0.5 : 1, "muted": false, "outputs": [String](), "pinned": false, "eq": ["gains": Array(repeating: 0, count: 10), "preset": "flat"]] }
        apps["com.spotify.client"] = ["volume": 0.3, "muted": false, "outputs": ["BlackHole2ch_UID"], "pinned": false, "eq": ["gains": Array(repeating: 0, count: 10), "preset": "flat"]]
        obj["apps"] = apps
        try JSONSerialization.data(withJSONObject: obj).write(to: url)
        let sizeIn = try Data(contentsOf: url).count
        XCTAssertGreaterThan(sizeIn, 6_000_000)

        let st = SettingsStore(folder: dir)
        let s = st.loadSettings()
        XCTAssertEqual(s.apps.count, 500)
        XCTAssertEqual(s.app("com.spotify.client").volume, 0.3, "what the person changed is kept before the rest")
        XCTAssertEqual(s.apps.values.filter { !$0.isDefault }.count, 401, "all 401 entries with something in them")
        let p = try XCTUnwrap(st.problems.first)
        XCTAssertTrue(p.partial); XCTAssertEqual(p.skipped, ["apps: 59501 of 60001 entries"])
        let kept = try XCTUnwrap(p.keptAs)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(kept)).count, sizeIn, "the file as it came in is kept")
        XCTAssertTrue(st.save(s))
        let sizeOut = try Data(contentsOf: url).count
        XCTAssertLessThan(sizeOut, sizeIn, "it does not come back bigger")
        XCTAssertLessThan(sizeOut, SettingsStore.maxWriteBytes)
        let again = SettingsStore(folder: dir)
        XCTAssertEqual(again.loadSettings(), s)
        XCTAssertTrue(again.problems.isEmpty, "\(again.problems)")
        print("huge file: \(sizeIn) bytes with 60,001 apps in; \(sizeOut) bytes with 500 apps out")
    }

    /// Soundmap never writes a file it could not read back: a save over 2 MB is refused, the file on disk stays as
    /// it was, and one plain line says so.
    func testASaveOverTwoMegabytesIsRefusedAndTheOldFileStays() throws {
        let dir = try tempFolder()
        let st = SettingsStore(folder: dir)
        var small = SoundmapSettings(); small.masterVolume = 0.4
        XCTAssertTrue(st.save(small))
        let bytes = try Data(contentsOf: st.settingsURL)
        // inside every cap, and still too much: 500 apps on 16 outputs with the longest names there can be
        var big = small
        for i in 0..<500 { big.apps[String(format: "app%03d", i) + String(repeating: "k", count: 250)] = AppSettings(volume: 0.5, outputs: (0..<16).map { "\($0)" + String(repeating: "o", count: 250) }) }
        var limited = big; XCTAssertEqual(limited.enforceLimits(), [], "this is inside the caps")
        XCTAssertFalse(st.save(big), "refused")
        XCTAssertEqual(try Data(contentsOf: st.settingsURL), bytes, "the file on disk is untouched")
        let line = try XCTUnwrap(st.settingsLine)
        XCTAssertTrue(line.hasPrefix("Soundmap's settings have grown too large to save ("), line)
        XCTAssertTrue(line.hasSuffix("so the file on disk was kept as it was. Changes made since then are lost when Soundmap quits."), line)
        XCTAssertFalse(st.save(big)); XCTAssertEqual(st.problems.count, 1, "said once")
        XCTAssertEqual(((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".tmp") }, [], "nothing half-written is left")
        small.masterVolume = 0.6
        XCTAssertTrue(st.save(small), "smaller again: saved")
        XCTAssertEqual(SettingsStore(folder: dir).loadSettings().masterVolume, 0.6)
        XCTAssertLessThan(SettingsStore.maxWriteBytes, SettingsStore.maxFileBytes / 8, "the write limit is well under the read limit")
    }

    /// Whatever is saved reads back the same, without loss, however full the settings are.
    func testWhatIsWrittenAlwaysReadsBack() throws {
        var rng = SystemRandomNumberGenerator()
        for i in 0..<120 {
            let dir = try tempFolder()
            var s = bigSettings(apps: Int.random(in: 0...900, using: &rng), scenes: Int.random(in: 0...160, using: &rng),
                                phones: Int.random(in: 0...20, using: &rng), devices: Int.random(in: 0...40, using: &rng))
            for k in s.apps.keys.shuffled(using: &rng).prefix(20) {
                s.apps[k]!.outputs = (0..<Int.random(in: 0...40, using: &rng)).map { "o\($0)" + String(repeating: "x", count: Int.random(in: 0...300, using: &rng)) }
                s.apps[k]!.lastName = String(repeating: "名", count: Int.random(in: 0...200, using: &rng))
            }
            let st = SettingsStore(folder: dir)
            let saved = st.save(s)
            var expect = s; expect.enforceLimits()
            let back = SettingsStore(folder: dir)
            let got = back.loadSettings()
            if saved {
                XCTAssertEqual(got, expect, "run \(i)")
                XCTAssertTrue(back.problems.isEmpty, "run \(i): \(back.problems)")
                assertInsideCaps(got, "run \(i)")
                XCTAssertLessThanOrEqual(try Data(contentsOf: st.settingsURL).count, SettingsStore.maxWriteBytes)
            } else {
                XCTAssertFalse(FileManager.default.fileExists(atPath: st.settingsURL.path), "run \(i): refused means nothing was written")
            }
        }
    }

    /// An entry for an app that is not running, has only the usual values and was not touched for 30 days is
    /// dropped at save; everything else stays.
    func testUnusedEntriesAreDroppedAfterThirtyDays() throws {
        let dir = try tempFolder()
        var clock = Date(timeIntervalSince1970: 1_798_300_000)
        let st = SettingsStore(folder: dir); st.now = { clock }
        st.isRunning = { $0 == "com.example.running" }
        var s = SoundmapSettings()
        s.apps["com.example.plain"] = AppSettings()                         // nothing in it
        var named = AppSettings(); named.lastName = "Named"
        s.apps["com.example.named"] = named                                 // only a remembered name
        s.apps["com.example.running"] = AppSettings()                       // nothing in it, but it runs
        s.apps["com.example.changed"] = AppSettings(volume: 0.3)            // the person set something
        s.apps["pid:4242"] = AppSettings()
        XCTAssertTrue(st.save(s))
        XCTAssertEqual(SettingsStore(folder: dir).loadSettings().apps.count, 5, "nothing goes on the first day")
        clock = clock.addingTimeInterval(29 * 86_400)
        XCTAssertTrue(st.save(s))
        XCTAssertEqual(SettingsStore(folder: dir).loadSettings().apps.count, 5, "nor after 29 days")
        // on day 29 the person touches one of them (and puts it back): its 30 days start again
        var touchedOne = s; touchedOne.apps["com.example.named"]!.muted = true
        XCTAssertTrue(st.save(touchedOne)); XCTAssertTrue(st.save(s))
        clock = clock.addingTimeInterval(2 * 86_400)
        XCTAssertTrue(st.save(s))
        var left = SettingsStore(folder: dir).loadSettings().apps
        XCTAssertEqual(left.keys.sorted(), ["com.example.changed", "com.example.named", "com.example.running"], "after 31 days")
        // the controller still holds the entries in memory: they do not come back into the file
        XCTAssertTrue(st.save(s))
        XCTAssertEqual(SettingsStore(folder: dir).loadSettings().apps.count, 3)
        // …until the person sets something there
        s.apps["com.example.plain"]!.volume = 0.8
        XCTAssertTrue(st.save(s))
        XCTAssertEqual(SettingsStore(folder: dir).loadSettings().app("com.example.plain").volume, 0.8)
        // the dates live in the same file and survive a restart of Soundmap: a fresh store drops "named" 30 days on
        let st2 = SettingsStore(folder: dir); st2.now = { clock }
        var loaded = st2.loadSettings()
        XCTAssertTrue(st2.problems.isEmpty, "the extra key is not a loss: \(st2.problems)")
        XCTAssertEqual(st2.touched.keys.sorted(), ["com.example.changed", "com.example.named", "com.example.plain", "com.example.running"])
        clock = clock.addingTimeInterval(31 * 86_400)
        loaded.masterVolume = 0.9
        XCTAssertTrue(st2.save(loaded))
        left = SettingsStore(folder: dir).loadSettings().apps
        XCTAssertEqual(left.keys.sorted(), ["com.example.changed", "com.example.plain"], "running is not asked of the second store, so that one goes too")
    }

    /// At most one write in two seconds, the latest wins, the same bytes are not written twice.
    func testSavesAreGatheredAndTheSameBytesAreNotWrittenAgain() throws {
        let dir = try tempFolder()
        let st = SettingsStore(folder: dir)
        var up: TimeInterval = 500
        st.uptime = { up }
        st.minWriteGap = 2
        var s = SoundmapSettings()
        XCTAssertTrue(st.save(s))
        XCTAssertEqual(st.writes["settings.json"], 1, "the first save is written at once")
        for i in 1...300 { s.masterVolume = Double(i) / 600; up += 0.003; XCTAssertTrue(st.save(s)) }      // 300 changes in 0.9 s
        XCTAssertEqual(st.writes["settings.json"], 1, "inside the gap nothing more is written")
        XCTAssertEqual(st.waiting, ["settings.json"])
        XCTAssertEqual(SettingsStore(folder: dir).loadSettings().masterVolume, 1.0, "the file still holds the first save")
        st.flush()                                                                                      // quit
        XCTAssertEqual(st.writes["settings.json"], 2)
        XCTAssertEqual(st.waiting, [])
        XCTAssertEqual(SettingsStore(folder: dir).loadSettings().masterVolume, 0.5)
        var lastSaved = SettingsStore(folder: dir).loadSettings()
        XCTAssertEqual(lastSaved, s, "the latest one won")
        // after the gap a save goes out at once again; the timer does it by itself when nobody flushes
        up += 2.1; s.masterVolume = 0.75
        XCTAssertTrue(st.save(s)); XCTAssertEqual(st.writes["settings.json"], 3)
        s.masterVolume = 0.25; up += 0.1
        XCTAssertTrue(st.save(s))
        XCTAssertEqual(st.writes["settings.json"], 3)
        let deadline = Date().addingTimeInterval(4)
        while st.writes["settings.json"] == 3 && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertEqual(st.writes["settings.json"], 4, "the waiting save is written when the 2 s are over")
        lastSaved = SettingsStore(folder: dir).loadSettings()
        XCTAssertEqual(lastSaved.masterVolume, 0.25)
        // the same settings again, as often as you like: no write at all
        for _ in 0..<50 { up += 3; XCTAssertTrue(st.save(s)) }
        XCTAssertEqual(st.writes["settings.json"], 4)
        // history and the repairs list are gathered the same way
        up += 3
        XCTAssertTrue(st.save(history: [HistoryEvent(text: "one")])); up += 0.1
        XCTAssertTrue(st.save(history: [HistoryEvent(text: String(repeating: "h", count: 5000))]))
        XCTAssertEqual(st.writes["history.json"], 1)
        st.flush()
        XCTAssertEqual(st.writes["history.json"], 2)
        XCTAssertEqual(SettingsStore(folder: dir).loadHistory().first?.text.count, 2000, "a history line is at most 2,000 characters")
    }

    // MARK: 4. F5: a file changed by someone else while Soundmap runs

    func testAFileChangedBySomethingElseIsKeptBeforeItIsWrittenOver() throws {
        func copies(_ dir: URL) -> [URL] {
            ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("settings.changed-") }.sorted().map { dir.appendingPathComponent($0) }
        }
        // a good file put in place (a backup put back), and a broken one
        for other in [try JSONEncoder().encode(bigSettings(apps: 3)), Data("{trunc".utf8)] {
            let dir = try tempFolder()
            let st = SettingsStore(folder: dir)
            var s = SoundmapSettings(); s.masterVolume = 0.4
            XCTAssertTrue(st.save(s))
            _ = st.loadSettings()
            try other.write(to: st.settingsURL)                       // somebody else
            s.masterVolume = 0.7
            XCTAssertTrue(st.save(s))
            let kept = copies(dir)
            XCTAssertEqual(kept.count, 1)
            XCTAssertEqual(try Data(contentsOf: kept[0]), other, "their version, byte for byte")
            XCTAssertEqual(SettingsStore(folder: dir).loadSettings().masterVolume, 0.7, "Soundmap's own settings are saved")
            let line = try XCTUnwrap(st.settingsLine)
            XCTAssertEqual(line, "Something else changed settings.json while Soundmap was running. That version was kept as \(kept[0].lastPathComponent); Soundmap saved its own settings over it.")
            // Soundmap's own later saves are not "somebody else"
            s.masterVolume = 0.8; XCTAssertTrue(st.save(s)); s.masterVolume = 0.9; XCTAssertTrue(st.save(s))
            XCTAssertEqual(copies(dir).count, 1)
        }
        // a file that appears where Soundmap found none at its start
        do {
            let dir = try tempFolder()
            let st = SettingsStore(folder: dir)
            XCTAssertEqual(st.loadSettings(), SoundmapSettings())
            try Data(#"{"masterVolume":0.1}"#.utf8).write(to: st.settingsURL)
            XCTAssertTrue(st.save(SoundmapSettings()))
            XCTAssertEqual(copies(dir).count, 1)
        }
        // only touched (the same bytes, a new date): nothing to keep; deleted: nothing to keep
        do {
            let dir = try tempFolder()
            let st = SettingsStore(folder: dir)
            var s = SoundmapSettings(); XCTAssertTrue(st.save(s))
            let bytes = try Data(contentsOf: st.settingsURL)
            try bytes.write(to: st.settingsURL)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-500)], ofItemAtPath: st.settingsURL.path)
            s.masterVolume = 0.3; XCTAssertTrue(st.save(s))
            try FileManager.default.removeItem(at: st.settingsURL)
            s.masterVolume = 0.2; XCTAssertTrue(st.save(s))
            XCTAssertEqual(copies(dir), [])
            XCTAssertNil(st.settingsLine)
            XCTAssertEqual(SettingsStore(folder: dir).loadSettings().masterVolume, 0.2)
        }
    }
}

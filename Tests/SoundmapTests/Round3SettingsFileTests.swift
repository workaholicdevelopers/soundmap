import Foundation
@testable import SoundmapCore
import XCTest

private enum TestOutput {
    static let stereo = "BlackHole2ch_UID"
}

/// Fix round 3 (25 Dec), B2: settings that cannot crash Soundmap or vanish.
/// (The tester: `"delayMs": 1e300` crashed the app at every start; a damaged settings file was replaced by
/// defaults half a second later, without a copy.)
@MainActor
final class Round3SettingsFileTests: XCTestCase {
    func tempFolder() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("soundmap-round3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        addTeardownBlock {
            _ = chmod(u.path, 0o755)
            try? FileManager.default.removeItem(at: u)
        }
        return u
    }

    /// A full settings file as the app writes it, as a JSON object that tests can poison.
    func fullSettingsObject() throws -> [String: Any] {
        var s = SoundmapSettings()
        s.apps["com.spotify.client"] = AppSettings(volume: 0.3, outputs: [TestOutput.stereo], eq: EQSettings(preset: .bass))
        s.apps["com.apple.Terminal"] = AppSettings(volume: 0, muted: false)
        s.apps["com.apple.Safari"] = AppSettings(volume: 1.2, pinned: true)
        var d = DeviceSettings(); d.friendlyName = "Desk speakers"; d.volume = 0.8; d.balance = -0.1; d.delayMs = 40; d.eq = DeviceEQ(preset: .warm)
        s.devices[TestOutput.stereo] = d
        s.devices["BuiltInSpeakerDevice"] = DeviceSettings()
        s.pairedPhones[String(repeating: "ab", count: 24)] = "Test iPhone"
        s.screenNames["2222-1"] = "Samsung (lower)"
        s.restartDidNotHelp["2222-1"] = Date(timeIntervalSince1970: 1_798_000_000)
        s.preferredOutputOrder = [TestOutput.stereo, "BuiltInSpeakerDevice"]
        s.remoteEnabled = true
        s.space.enabled = true
        s.onboardingDone = true
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        return try XCTUnwrap(JSONSerialization.jsonObject(with: enc.encode(s)) as? [String: Any])
    }

    func write(_ obj: Any, to folder: URL, _ name: String = "settings.json") throws {
        try JSONSerialization.data(withJSONObject: obj).write(to: folder.appendingPathComponent(name))
    }

    func damagedCopies(in folder: URL, of stem: String = "settings") -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("\(stem).damaged-") }.sorted()
            .map { folder.appendingPathComponent($0) }
    }

    /// Every number in the settings is a real number inside its range.
    func assertSafe(_ s: SoundmapSettings, _ what: String = "", file: StaticString = #filePath, line: UInt = #line) {
        func ok(_ v: Double, _ r: ClosedRange<Double>, _ name: String) {
            XCTAssertTrue(v.isFinite && r.contains(v), "\(name) = \(v) \(what)", file: file, line: line)
        }
        ok(s.masterVolume, 0...1, "masterVolume"); ok(s.duckingLevel, 0...1, "duckingLevel")
        ok(s.space.strength, 0...1, "space.strength"); ok(s.space.width, 0...1.5, "space.width"); ok(s.space.wideAmount, 0...1, "space.wideAmount")
        XCTAssertGreaterThanOrEqual(s.remotePort, 1024, what, file: file, line: line)
        for (k, a) in s.apps {
            ok(a.volume, 0...4, "apps.\(k).volume")
            XCTAssertEqual(a.eq.gains.count, 10, "apps.\(k).eq.gains \(what)", file: file, line: line)
            a.eq.gains.forEach { ok($0, -24...24, "apps.\(k).eq.gains") }
            XCTAssertLessThanOrEqual(a.outputs.count, 32, what, file: file, line: line)
        }
        for (k, d) in s.devices {
            ok(d.volume, 0...1, "devices.\(k).volume"); ok(d.balance, -1...1, "devices.\(k).balance"); ok(d.delayMs, 0...2000, "devices.\(k).delayMs")
            if let e = d.eq {
                XCTAssertEqual(e.gains.count, 10, what, file: file, line: line)
                e.gains.forEach { ok($0, -24...24, "devices.\(k).eq.gains") }
            }
            // the line that crashed (RouteSpace.swift:33), at the highest sample rate there is
            XCTAssertLessThanOrEqual(Int(d.delayMs / 1000 * 768_000), 2 * 768_000, what, file: file, line: line)
        }
        for sc in s.scenes {
            XCTAssertFalse(sc.id.isEmpty, what, file: file, line: line)
            if let m = sc.masterVolume { ok(m, 0...1, "scene \(sc.id).masterVolume") }
            for (k, a) in sc.apps { ok(a.volume, 0...4, "scene \(sc.id).apps.\(k).volume") }
            for t in sc.triggers { if case let .timeWindow(a, b) = t { XCTAssertTrue((0...1439).contains(a) && (0...1439).contains(b), what, file: file, line: line) } }
        }
        XCTAssertEqual(Set(s.scenes.map(\.id)).count, s.scenes.count, "scene ids are unique \(what)", file: file, line: line)
        for (token, _) in s.pairedPhones { XCTAssertGreaterThanOrEqual(token.count, SoundmapSettings.minTokenLength, what, file: file, line: line) }
    }

    // MARK: numbers

    /// The tester's crash: `"delayMs": 1e300` on a device in use. And every other number the tester poisoned.
    func testPoisonedNumbersAreMadeSafeAtLoad() throws {
        let folder = try tempFolder()
        var obj = try fullSettingsObject()
        var devices = obj["devices"] as! [String: Any]
        var bh = devices[TestOutput.stereo] as! [String: Any]
        bh["delayMs"] = 1e300; bh["volume"] = -3; bh["balance"] = 1e30
        bh["eq"] = ["preset": "custom", "gains": [1e300, -1e300, 5]]
        devices[TestOutput.stereo] = bh
        var built = devices["BuiltInSpeakerDevice"] as! [String: Any]
        built["delayMs"] = -1e12
        devices["BuiltInSpeakerDevice"] = built
        obj["devices"] = devices
        obj["masterVolume"] = -5; obj["duckingLevel"] = 1e200
        var apps = obj["apps"] as! [String: Any]
        var sp = apps["com.spotify.client"] as! [String: Any]
        sp["volume"] = 1e300; sp["eq"] = ["gains": [1e300, 1e300, 1e300], "preset": "flat"]
        apps["com.spotify.client"] = sp
        obj["apps"] = apps
        var space = obj["space"] as! [String: Any]
        space["strength"] = 1e100; space["width"] = -1e100; space["wideAmount"] = 77
        obj["space"] = space
        var scenes = obj["scenes"] as! [[String: Any]]
        scenes[0]["masterVolume"] = 1e300
        scenes[3]["triggers"] = [["timeWindow": ["startMinute": -5, "endMinute": 999_999]]]
        obj["scenes"] = scenes
        obj["remotePort"] = 80
        try write(obj, to: folder)

        let store = SettingsStore(folder: folder)
        let s = store.loadSettings()
        assertSafe(s)
        XCTAssertEqual(s.device(TestOutput.stereo).delayMs, 2000, "a huge delay becomes the longest one allowed")
        XCTAssertEqual(s.device("BuiltInSpeakerDevice").delayMs, 0)
        XCTAssertEqual(s.device(TestOutput.stereo).volume, 0)
        XCTAssertEqual(s.device(TestOutput.stereo).balance, 1)
        XCTAssertEqual(s.device(TestOutput.stereo).eq?.gains, [24, -24, 5, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(s.masterVolume, 0); XCTAssertEqual(s.duckingLevel, 1)
        XCTAssertEqual(s.app("com.spotify.client").volume, 4)
        XCTAssertEqual(s.app("com.spotify.client").eq.gains, [24, 24, 24, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(s.space.strength, 1); XCTAssertEqual(s.space.width, 0); XCTAssertEqual(s.space.wideAmount, 1)
        XCTAssertEqual(s.scenes[0].masterVolume, 1)
        XCTAssertEqual(s.scenes[3].triggers, [.timeWindow(startMinute: 0, endMinute: 1439)])
        XCTAssertEqual(s.remotePort, 7655)
        // numbers out of range are put right quietly: the file is readable, nothing was lost, no copy is needed
        XCTAssertTrue(store.problems.isEmpty, "\(store.problems)")
        XCTAssertTrue(damagedCopies(in: folder).isEmpty)
        XCTAssertEqual(s.app("com.apple.Safari").volume, 1.2, "the other settings are kept")
        XCTAssertEqual(s.device(TestOutput.stereo).friendlyName, "Desk speakers")

        // and through the real controller: the plans the engine gets carry safe numbers
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let engine = FakeEngine()
        let c = SoundmapController(audio: fx.makeAudioSystem(), displays: fx.makeDisplays(), processInfo: fx.makeProcessInfo(),
                                   windows: FakeWindowList(), engine: engine, store: SettingsStore(folder: folder), repair: FakeRepairService())
        var poisoned = c.settings
        for d in fx.makeAudioSystem().devices() { poisoned.devices[d.uid] = s.device(TestOutput.stereo) }
        c.settings = poisoned
        c.start(live: false)
        XCTAssertFalse(engine.plans.isEmpty)
        for p in engine.plans.values {
            XCTAssertTrue(p.gain.isFinite && p.gain >= 0)
            for o in p.outputs {
                XCTAssertTrue((0...2000).contains(o.delayMs), "delay \(o.delayMs)")
                XCTAssertLessThanOrEqual(Int(o.delayMs / 1000 * 768_000), 2 * 768_000)
                XCTAssertTrue(o.gain.isFinite && o.balance.isFinite)
            }
        }
    }

    func testSafeNumberAndSafeInt() {
        XCTAssertEqual(Safe.number(.nan, in: 0...1, or: 0.5), 0.5)
        XCTAssertEqual(Safe.number(.infinity, in: 0...1, or: 0.5), 0.5)
        XCTAssertEqual(Safe.number(-.infinity, in: 0...1, or: 0.5), 0.5)
        XCTAssertEqual(Safe.number(1e300, in: 0...2000, or: 0), 2000)
        XCTAssertEqual(Safe.number(-1e300, in: 0...2000, or: 0), 0)
        XCTAssertEqual(Safe.number(35, in: 0...2000, or: 0), 35)
        XCTAssertEqual(Safe.int(.nan), 0); XCTAssertEqual(Safe.int(.infinity, or: 7), 7)
        XCTAssertEqual(Safe.int(1e300), 1_000_000_000_000); XCTAssertEqual(Safe.int(-1e300), -1_000_000_000_000)
        XCTAssertEqual(Safe.int(35.9), 35); XCTAssertEqual(Safe.int(-35.9), -35)
        XCTAssertEqual(Safe.gains([.nan, 1e9]), [0, 24, 0, 0, 0, 0, 0, 0, 0, 0])
    }

    // MARK: one bad entry

    /// One entry of the wrong shape used to empty the whole list (all apps, all devices, all scenes).
    func testOneBadEntryIsSkippedTheOthersAreKeptAndTheFileIsCopied() throws {
        let folder = try tempFolder()
        var obj = try fullSettingsObject()
        var apps = obj["apps"] as! [String: Any]
        apps["com.broken.app"] = 17
        apps["com.partial.app"] = ["volume": 0.5]                 // only one key: fine, the rest are the usual values
        obj["apps"] = apps
        var devices = obj["devices"] as! [String: Any]
        devices["Broken_UID"] = "x"
        obj["devices"] = devices
        var scenes = obj["scenes"] as! [[String: Any]]
        scenes.append(["name": "No id"])
        scenes.append(["id": "mine", "name": "Mine"])
        scenes.append(["id": "mine", "name": "Mine again"])
        obj["scenes"] = scenes
        obj["appearance"] = "purple"
        var phones = obj["pairedPhones"] as! [String: Any]
        phones[""] = ""; phones["short"] = "x"
        obj["pairedPhones"] = phones
        try write(obj, to: folder)
        let original = try Data(contentsOf: folder.appendingPathComponent("settings.json"))

        let store = SettingsStore(folder: folder)
        let s = store.loadSettings()
        assertSafe(s)
        XCTAssertEqual(s.apps.keys.sorted(), ["com.apple.Safari", "com.apple.Terminal", "com.partial.app", "com.spotify.client"])
        XCTAssertEqual(s.app("com.spotify.client").volume, 0.3)
        XCTAssertEqual(s.app("com.partial.app").volume, 0.5)
        XCTAssertEqual(s.devices.keys.sorted(), [TestOutput.stereo, "BuiltInSpeakerDevice"])
        XCTAssertEqual(s.scenes.map(\.id), ["work", "meeting", "movie", "night", "mine"])
        XCTAssertEqual(s.appearance, .system)
        XCTAssertEqual(s.pairedPhones.count, 1, "an empty or short token is never a paired phone")
        XCTAssertTrue(s.onboardingDone)

        let p = try XCTUnwrap(store.problems.first)
        XCTAssertTrue(p.partial)
        XCTAssertEqual(Set(p.skipped), ["apps.com.broken.app", "devices.Broken_UID", "scenes.Index 4", "appearance"])
        let kept = try XCTUnwrap(p.keptAs)
        XCTAssertTrue(p.line.hasPrefix("Soundmap could not read part of its settings (4 entries) and used the usual values there. The old file was kept as settings.damaged-"), p.line)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(kept)), original, "the copy is the file as it was")
        XCTAssertTrue(store.save(s))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(kept)), original)
    }

    // MARK: a file that cannot be read

    func testADamagedSettingsFileIsKeptBeforeAnythingIsWritten() throws {
        let full = try JSONSerialization.data(withJSONObject: try fullSettingsObject())
        let cases: [(String, Data)] = [
            ("truncated", full.prefix(full.count / 2)),
            ("empty", Data()),
            ("array root", Data("[]".utf8)),
            ("a number", Data("17".utf8)),
            ("not JSON", Data("{not json".utf8)),
            ("binary", Data((0..<400).map { _ in UInt8.random(in: 0...255) })),
            ("NaN", Data(#"{"masterVolume": NaN}"#.utf8)),
        ]
        for (name, bytes) in cases {
            let folder = try tempFolder()
            let url = folder.appendingPathComponent("settings.json")
            try bytes.write(to: url)
            let store = SettingsStore(folder: folder)
            let s = store.loadSettings()
            XCTAssertEqual(s, SoundmapSettings(), "\(name): starts with the usual settings")
            let copies = damagedCopies(in: folder)
            XCTAssertEqual(copies.count, 1, name)
            XCTAssertEqual(try Data(contentsOf: copies[0]), bytes, "\(name): the copy holds the old file, byte for byte")
            XCTAssertEqual(try Data(contentsOf: url), bytes, "\(name): reading changes nothing")
            let line = try XCTUnwrap(store.settingsLine, name)
            XCTAssertEqual(line, "Soundmap could not read its settings and started fresh. The old file was kept as \(copies[0].lastPathComponent).", name)
            XCTAssertTrue(copies[0].lastPathComponent.range(of: #"^settings\.damaged-\d{4}-\d{2}-\d{2}-\d{6}\.json$"#, options: .regularExpression) != nil, copies[0].lastPathComponent)
            // the app saves half a second after it starts: the new file is written, the copy stays
            XCTAssertTrue(store.save(s), name)
            XCTAssertEqual(try Data(contentsOf: copies[0]), bytes, name)
            XCTAssertEqual(SettingsStore(folder: folder).loadSettings(), SoundmapSettings(), name)
            XCTAssertEqual(damagedCopies(in: folder).count, 1, "\(name): the new file is fine; no second copy")
        }
    }

    func testAFileThatCannotBeOpenedAndAFolderInItsPlaceAreMovedAside() throws {
        // a file nobody may read
        do {
            let folder = try tempFolder()
            let url = folder.appendingPathComponent("settings.json")
            let bytes = try JSONSerialization.data(withJSONObject: try fullSettingsObject())
            try bytes.write(to: url)
            XCTAssertEqual(chmod(url.path, 0), 0)
            let store = SettingsStore(folder: folder)
            XCTAssertEqual(store.loadSettings(), SoundmapSettings())
            let copies = damagedCopies(in: folder)
            XCTAssertEqual(copies.count, 1)
            _ = chmod(copies[0].path, 0o600)
            XCTAssertEqual(try Data(contentsOf: copies[0]), bytes, "the unreadable file itself was kept")
            XCTAssertNotNil(store.settingsLine)
            XCTAssertTrue(store.save(SoundmapSettings()))
            XCTAssertTrue(FileManager.default.isReadableFile(atPath: url.path))
        }
        // a folder where the file should be
        do {
            let folder = try tempFolder()
            let url = folder.appendingPathComponent("settings.json")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("inside".utf8).write(to: url.appendingPathComponent("note.txt"))
            let store = SettingsStore(folder: folder)
            XCTAssertEqual(store.loadSettings(), SoundmapSettings())
            let copies = damagedCopies(in: folder)
            XCTAssertEqual(copies.count, 1)
            XCTAssertEqual(try Data(contentsOf: copies[0].appendingPathComponent("note.txt")), Data("inside".utf8), "the folder and what is in it were kept")
            XCTAssertTrue(store.save(SoundmapSettings()), "and settings can be saved again")
        }
    }

    /// When not even a copy can be kept (the folder cannot be written), nothing is written over the file, ever.
    func testWithoutACopyNothingIsWritten() throws {
        let folder = try tempFolder()
        let url = folder.appendingPathComponent("settings.json")
        let bytes = Data("{broken".utf8)
        try bytes.write(to: url)
        XCTAssertEqual(chmod(folder.path, 0o555), 0)
        let store = SettingsStore(folder: folder)
        XCTAssertEqual(store.loadSettings(), SoundmapSettings())
        XCTAssertFalse(store.save(SoundmapSettings()), "not saved")
        _ = chmod(folder.path, 0o755)
        XCTAssertFalse(store.save(SoundmapSettings()), "still not saved in this run, even when the folder can be written again")
        XCTAssertEqual(try Data(contentsOf: url), bytes, "the file is untouched")
        XCTAssertEqual(store.settingsLine, "Soundmap could not read its settings and started fresh. It could not keep a copy of the old file, so it is not saving settings until settings.json is moved out of Soundmap's folder.")
        XCTAssertEqual(store.notWritten, ["settings.json"])
    }

    /// The same damaged file at three starts in a row (nothing was saved in between): one copy, not three.
    func testTheSameDamagedFileIsKeptOnce() throws {
        let folder = try tempFolder()
        try Data("{broken".utf8).write(to: folder.appendingPathComponent("settings.json"))
        for _ in 0..<3 { _ = SettingsStore(folder: folder).loadSettings() }
        XCTAssertEqual(damagedCopies(in: folder).count, 1)
    }

    /// No path may write over a damaged file: a store that is asked to save without having read first looks first.
    func testSavingWithoutLoadingStillKeepsADamagedFile() throws {
        let folder = try tempFolder()
        for name in ["settings", "history", "repairs"] { try Data("{broken \(name)".utf8).write(to: folder.appendingPathComponent("\(name).json")) }
        let store = SettingsStore(folder: folder)
        XCTAssertTrue(store.save(SoundmapSettings()))
        XCTAssertTrue(store.save(history: []))
        XCTAssertTrue(store.save(repairs: []))
        for name in ["settings", "history", "repairs"] {
            let copies = damagedCopies(in: folder, of: name)
            XCTAssertEqual(copies.count, 1, name)
            XCTAssertEqual(try Data(contentsOf: copies[0]), Data("{broken \(name)".utf8))
        }
    }

    // MARK: old files

    func testOldSettingsWithAutoRepairLoadWithoutLossAndWithoutACopy() throws {
        let folder = try tempFolder()
        var obj = try fullSettingsObject()
        obj["autoRepair"] = true                      // 2.0.2
        obj["someFutureKey"] = ["a": 1]
        (obj["apps"] as? [String: Any]).map { var a = $0; a["com.old.app"] = ["volume": 0.7, "muted": true, "outputs": [], "pinned": false, "eq": ["gains": Array(repeating: 0, count: 10), "preset": "flat"]]; obj["apps"] = a }
        try write(obj, to: folder)
        let store = SettingsStore(folder: folder)
        let s = store.loadSettings()
        XCTAssertTrue(store.problems.isEmpty, "\(store.problems)")
        XCTAssertNil(store.settingsLine)
        XCTAssertTrue(damagedCopies(in: folder).isEmpty)
        XCTAssertEqual(s.app("com.old.app").volume, 0.7)
        XCTAssertTrue(s.app("com.old.app").muted)
        XCTAssertEqual(s.app("com.spotify.client").eq.preset, .bass)
        XCTAssertEqual(s.restartDidNotHelp["2222-1"], Date(timeIntervalSince1970: 1_798_000_000))
        // what the app writes, it reads back the same
        XCTAssertTrue(store.save(s))
        let again = SettingsStore(folder: folder)
        XCTAssertEqual(again.loadSettings(), s)
        XCTAssertTrue(again.problems.isEmpty)
    }

    /// Optional local migration fixtures. Only use a directory of disposable test JSON files.
    /// SOUNDMAP_REAL_SETTINGS is only read when explicitly set in the test process.
    func testRealSettingsFilesLoadWithoutLoss() throws {
        guard let dir = ProcessInfo.processInfo.environment["SOUNDMAP_REAL_SETTINGS"] else { throw XCTSkip("no folder named") }
        let files = try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.hasSuffix(".json") }
        XCTAssertFalse(files.isEmpty)
        for f in files {
            let folder = try tempFolder()
            try FileManager.default.copyItem(atPath: dir + "/" + f, toPath: folder.appendingPathComponent("settings.json").path)
            let store = SettingsStore(folder: folder)
            let s = store.loadSettings()
            XCTAssertTrue(store.problems.isEmpty, "\(f): \(store.problems)")
            assertSafe(s, f)
            XCTAssertNotEqual(s, SoundmapSettings(), f)
        }
    }

    // MARK: the other files

    func testDamagedHistoryAndRepairsAreKeptAndTheirGoodLinesSurvive() throws {
        let folder = try tempFolder()
        try Data("{not json".utf8).write(to: folder.appendingPathComponent("history.json"))
        try Data("[[[[".utf8).write(to: folder.appendingPathComponent("repairs.json"))
        let store = SettingsStore(folder: folder)
        let h = store.loadHistory()
        XCTAssertEqual(h.count, 1)
        XCTAssertTrue(h[0].text.hasPrefix("Soundmap could not read its history and started a new one. The old file was kept as history.damaged-"), h[0].text)
        XCTAssertEqual(store.loadRepairs(), [])
        XCTAssertEqual(damagedCopies(in: folder, of: "history").count, 1)
        XCTAssertEqual(damagedCopies(in: folder, of: "repairs").count, 1)
        XCTAssertTrue(store.save(history: h))
        XCTAssertEqual(try Data(contentsOf: damagedCopies(in: folder, of: "history")[0]), Data("{not json".utf8))

        // one line of the wrong shape among good ones, and a count that makes no sense
        let folder2 = try tempFolder()
        let good = HistoryEvent(date: Date(timeIntervalSince1970: 1_798_000_000), text: "**Spotify** now plays on Desk speakers.", kind: .route)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        var arr = try XCTUnwrap(JSONSerialization.jsonObject(with: enc.encode([good, good])) as? [Any])
        arr.insert(["text": 5], at: 1)
        var third = arr[2] as! [String: Any]; third["count"] = -40; third["kind"] = "nonsense"; arr[2] = third
        try JSONSerialization.data(withJSONObject: arr).write(to: folder2.appendingPathComponent("history.json"))
        let h2 = SettingsStore(folder: folder2).loadHistory()
        XCTAssertEqual(h2.count, 2)
        XCTAssertEqual(h2[0].text, good.text)
        XCTAssertEqual(h2[1].count, 1); XCTAssertEqual(h2[1].kind, .info)
    }

    /// taps.json (the guardian's list): numbers made safe, a damaged file kept before the next one is written.
    func testTheGuardiansListIsReadSafelyAndKeptWhenDamaged() throws {
        let folder = try tempFolder()
        let url = folder.appendingPathComponent("taps.json")
        let store = SettingsStore(folder: folder)
        XCTAssertNil(TapsFile.read(url), "no file")
        XCTAssertNil(TapsFile.keepIfDamaged(url, store: store), "nothing to keep")
        // the tester's file
        try Data(#"{"clean": "maybe", "pids": "x"}"#.utf8).write(to: url)
        XCTAssertNil(TapsFile.read(url))
        let kept = try XCTUnwrap(TapsFile.keepIfDamaged(url, store: store))
        XCTAssertTrue(kept.lastPathComponent.hasPrefix("taps.damaged-"))
        XCTAssertEqual(try Data(contentsOf: kept), Data(#"{"clean": "maybe", "pids": "x"}"#.utf8))
        // a readable file with numbers that make no sense: only real process numbers, never more than a thousand
        let wild: [String: Any] = ["parent": 4242, "clean": false, "pids": [-5, 0, 1, 77, 88] + Array(100...5000)]
        try JSONSerialization.data(withJSONObject: wild).write(to: url)
        let s = try XCTUnwrap(TapsFile.read(url))
        XCTAssertEqual(s.parent, 4242); XCTAssertFalse(s.clean)
        XCTAssertEqual(s.pids.count, TapsFile.mostPids)
        XCTAssertEqual(Array(s.pids.prefix(3)), [77, 88, 100])
        XCTAssertTrue(s.pids.allSatisfy { $0 > 1 })
        XCTAssertNil(TapsFile.keepIfDamaged(url, store: store), "a readable file is not kept")
        // numbers that do not fit, and a file far too big, read as "cannot be read"
        try Data(#"{"parent": 1e300, "clean": false, "pids": []}"#.utf8).write(to: url)
        XCTAssertNil(TapsFile.read(url))
        try Data(count: TapsFile.mostBytes + 1).write(to: url)
        XCTAssertNil(TapsFile.read(url))
    }

    /// Through the real controller, the way the app starts: the line reaches History, the file is kept, and the save
    /// that follows does not touch the copy.
    func testTheControllerStartsFreshKeepsTheFileAndTellsThePerson() throws {
        let folder = try tempFolder()
        let bytes = try JSONSerialization.data(withJSONObject: try fullSettingsObject()).prefix(300)
        try bytes.write(to: folder.appendingPathComponent("settings.json"))
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let store = SettingsStore(folder: folder)
        let c = SoundmapController(audio: fx.makeAudioSystem(), displays: fx.makeDisplays(), processInfo: fx.makeProcessInfo(),
                                   windows: FakeWindowList(), engine: FakeEngine(), store: store, repair: FakeRepairService())
        c.start(live: false)
        XCTAssertEqual(c.settings.apps, [:])
        let line = try XCTUnwrap(c.store?.settingsLine)
        XCTAssertEqual(c.history.filter { $0.text == line }.count, 1, "History says it, once")
        c.settings.masterVolume = 0.5
        c.saveNow()
        let copies = damagedCopies(in: folder)
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(try Data(contentsOf: copies[0]), bytes)
        XCTAssertEqual(SettingsStore(folder: folder).loadSettings().masterVolume, 0.5)
    }

    // MARK: fuzz

    static let poison: [Any] = [1e300, -1e300, 1e-320, 1.7976931348623157e308, -0.0, 4_294_967_296, -1, 0, 9_007_199_254_740_993, 65_536, 70_000,
                                "", "x", "NaN", "Infinity", String(repeating: "A", count: 5000), "💥\u{0}\u{202E}", true, false, NSNull(),
                                [Any](), [String: Any](), [1, "a", NSNull()], ["a": ["b": ["c": 1e300]]], [[[[[[1]]]]]]]

    /// Changes one random thing somewhere in a JSON value.
    func mutate(_ v: Any, _ rng: inout SystemRandomNumberGenerator, depth: Int = 0) -> Any {
        let roll = Int.random(in: 0..<100, using: &rng)
        if var d = v as? [String: Any], !d.isEmpty, roll < 80 || depth == 0 {
            let k = d.keys.sorted().randomElement(using: &rng)!
            switch Int.random(in: 0..<10, using: &rng) {
            case 0: d[k] = nil
            case 1: d[k] = Self.poison.randomElement(using: &rng)!
            case 2: d[["", "pid:1", "x", k + k].randomElement(using: &rng)!] = d[k]
            default: d[k] = mutate(d[k]!, &rng, depth: depth + 1)
            }
            return d
        }
        if var a = v as? [Any], !a.isEmpty, roll < 80 {
            let i = Int.random(in: 0..<a.count, using: &rng)
            switch Int.random(in: 0..<10, using: &rng) {
            case 0: a.remove(at: i)
            case 1: a[i] = Self.poison.randomElement(using: &rng)!
            case 2: a.append(a[i])
            case 3: a = Array(repeating: a[i], count: 300)
            default: a[i] = mutate(a[i], &rng, depth: depth + 1)
            }
            return a
        }
        return Self.poison.randomElement(using: &rng)!
    }

    /// 2,000 random and poisoned settings files: every one loads without a trap, every number that comes out is
    /// safe, a file that was not read whole has its copy, and the controller runs on what was read.
    func testTwoThousandPoisonedSettingsFilesLoadWithoutATrap() throws {
        var rng = SystemRandomNumberGenerator()
        let base = try fullSettingsObject()
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let folder = try tempFolder()
        let url = folder.appendingPathComponent("settings.json")
        var unreadable = 0, partial = 0, clean = 0
        for i in 0..<2000 {
            var obj: Any = base
            for _ in 0..<Int.random(in: 1...8, using: &rng) { obj = mutate(obj, &rng) }
            var data = (try? JSONSerialization.data(withJSONObject: obj, options: [.fragmentsAllowed])) ?? Data("{}".utf8)
            switch Int.random(in: 0..<20, using: &rng) {
            case 0: data = data.prefix(Int.random(in: 0...data.count, using: &rng))                 // cut off
            case 1: for _ in 0..<5 where !data.isEmpty { data[Int.random(in: 0..<data.count, using: &rng)] = UInt8.random(in: 0...255, using: &rng) }
            case 2: data = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "0.3", with: "1e999").utf8)   // too big for a number
            case 3: data = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "1", with: "-1e309").utf8)
            default: break
            }
            // fresh folder contents for every file
            for f in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] { try? FileManager.default.removeItem(at: folder.appendingPathComponent(f)) }
            try data.write(to: url)

            let store = SettingsStore(folder: folder)
            let s = store.loadSettings()
            assertSafe(s, "(file \(i))")
            if let p = store.problems.first {
                if p.partial { partial += 1 } else { unreadable += 1; XCTAssertEqual(s, SoundmapSettings(), "file \(i)") }
                let copies = damagedCopies(in: folder)
                XCTAssertEqual(copies.count, 1, "file \(i)")
                XCTAssertEqual(try Data(contentsOf: copies[0]), data, "file \(i): the copy is the file")
            } else {
                clean += 1
                XCTAssertTrue(damagedCopies(in: folder).isEmpty, "file \(i)")
            }
            XCTAssertTrue(store.save(s), "file \(i): what was read can be written")
            let back = SettingsStore(folder: folder)
            XCTAssertEqual(back.loadSettings(), s, "file \(i): and reads back the same")
            XCTAssertTrue(back.problems.isEmpty, "file \(i): \(back.problems)")
            // every 20th: the whole app model on top of it (router, plans, doctor, the remote's state)
            if i % 20 == 0 {
                let engine = FakeEngine()
                let c = SoundmapController(audio: fx.makeAudioSystem(), displays: fx.makeDisplays(), processInfo: fx.makeProcessInfo(),
                                           windows: FakeWindowList(), engine: engine, store: SettingsStore(folder: folder), repair: FakeRepairService())
                c.start(live: false)
                c.runDoctor()
                for p in engine.plans.values {
                    XCTAssertTrue(p.gain.isFinite, "file \(i)")
                    for o in p.outputs { XCTAssertTrue((0...2000).contains(o.delayMs) && o.gain.isFinite && o.balance.isFinite, "file \(i)") }
                }
                _ = c.playingApps; _ = c.outputDevices
                c.shutdown()
            }
        }
        // the generator really made all three kinds
        XCTAssertGreaterThan(unreadable, 20); XCTAssertGreaterThan(partial, 200); XCTAssertGreaterThan(clean, 30)
        print("fuzz: 2000 files: \(clean) read whole, \(partial) read in part, \(unreadable) not readable")
    }
}

import Foundation
@testable import SoundmapCore
import XCTest

/// Fix round 3 (25 Dec), B4 and B6: hidden commands behind the test switch, and the small screen things
/// (times in the person's own format, the sound-service check, the set-aside and pairing-lock lines).
@MainActor
final class Round3EdgesTests: XCTestCase {
    override func tearDown() async throws { PlainTime.locale = nil; PlainTime.timeZone = nil }

    // MARK: B4 — the test switch

    let root = TestSwitch.FileFacts(owner: 0, kind: S_IFREG, mode: 0o644)
    let rootFolder = TestSwitch.FileFacts(owner: 0, kind: S_IFDIR, mode: 0o755)
    func world(_ file: TestSwitch.FileFacts?, _ folder: TestSwitch.FileFacts?) -> (String) -> TestSwitch.FileFacts? {
        { $0 == TestSwitch.path ? file : $0 == "/Library/Application Support/Soundmap Helper" ? folder : nil }
    }

    func testTheSwitchIsAFileOnlyRootCanMake() {
        XCTAssertEqual(TestSwitch.path, "/Library/Application Support/Soundmap Helper/testing")
        XCTAssertTrue(TestSwitch.fileSaysOn(facts: world(root, rootFolder)), "root's file in root's folder: on")
        XCTAssertFalse(TestSwitch.fileSaysOn(facts: world(nil, rootFolder)), "no file: off")
        XCTAssertFalse(TestSwitch.fileSaysOn(facts: world(.init(owner: 501, kind: S_IFREG, mode: 0o644), rootFolder)), "a file the person made: off")
        XCTAssertFalse(TestSwitch.fileSaysOn(facts: world(.init(owner: 0, kind: S_IFREG, mode: 0o666), rootFolder)), "a file anyone can write: off")
        XCTAssertFalse(TestSwitch.fileSaysOn(facts: world(.init(owner: 0, kind: S_IFREG, mode: 0o664), rootFolder)), "a file the group can write: off")
        XCTAssertFalse(TestSwitch.fileSaysOn(facts: world(.init(owner: 0, kind: S_IFLNK, mode: 0o755), rootFolder)), "a link: off")
        XCTAssertFalse(TestSwitch.fileSaysOn(facts: world(.init(owner: 0, kind: S_IFDIR, mode: 0o755), rootFolder)), "a folder of that name: off")
        XCTAssertFalse(TestSwitch.fileSaysOn(facts: world(root, .init(owner: 501, kind: S_IFDIR, mode: 0o755))), "in a folder the person owns: off")
        XCTAssertFalse(TestSwitch.fileSaysOn(facts: world(root, .init(owner: 0, kind: S_IFDIR, mode: 0o777))), "in a folder anyone can write: off")
        XCTAssertFalse(TestSwitch.fileSaysOn(facts: world(root, nil)))
        // a release build needs the file; a debug build never leaves the developer's Mac
        XCTAssertFalse(TestSwitch.decide(debugBuild: false, facts: world(nil, nil)))
        XCTAssertTrue(TestSwitch.decide(debugBuild: false, facts: world(root, rootFolder)))
        XCTAssertTrue(TestSwitch.decide(debugBuild: true, facts: world(nil, nil)))
        // the real thing, on this Mac, with a file this test can make: never on (it is not root's)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("soundmap-switch-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let mine = tmp.appendingPathComponent("testing").path
        FileManager.default.createFile(atPath: mine, contents: Data())
        XCTAssertEqual(TestSwitch.facts(mine)?.isRegularFile, true)
        XCTAssertFalse(TestSwitch.fileSaysOn(path: mine), "a file made without root does not turn the switch on")
    }

    /// Every hidden command, with the switch off: refused with one plain line. With it on: runs.
    func testEveryTestCommandIsRefusedWithoutTheSwitch() {
        let exe = "/Applications/Soundmap.app/Contents/MacOS/Soundmap"
        var lines: [[String]] = TestSwitch.testOnly.sorted().map { [exe, $0, "a", "b", "c", "d"] }
        lines += TestSwitch.helperCommands.sorted().map { [exe, "--helper", $0] }
        lines += [[exe, "--helper"], [exe, "--guardian", "123"], [exe, "-NSSomething", "YES", "--set-default", "uid"]]
        for l in lines {
            guard case .refuse(let flag, let line) = TestSwitch.verdict(arguments: l, on: false, startedBySoundmap: false) else {
                XCTFail("\(l.dropFirst().joined(separator: " ")) was not refused"); continue
            }
            XCTAssertEqual(line, "Soundmap: \(flag) is a test command. It is switched off on this Mac.")
            XCTAssertEqual(TestSwitch.verdict(arguments: l, on: true, startedBySoundmap: false), .run, "with the switch on it runs")
        }
        // the ones the tester named, by name
        for named in ["--helper repair", "--helper install", "--helper replace", "--helper uninstall", "--helper login", "--set-default x",
                      "--set-rate x 48000", "--test-output 5", "--post-cmd-key q", "--test-query", "--test-route a b", "--monitor 1 o u f"] {
            let v = TestSwitch.verdict(arguments: [exe] + named.split(separator: " ").map(String.init), on: false, startedBySoundmap: false)
            if case .refuse = v {} else { XCTFail("\(named): \(v)") }
        }
        // a plain start, and the things macOS itself adds to a command line
        XCTAssertEqual(TestSwitch.verdict(arguments: [exe], on: false, startedBySoundmap: false), .run)
        XCTAssertEqual(TestSwitch.verdict(arguments: [exe, "-AppleLanguages", "(en)"], on: false, startedBySoundmap: false), .run)
    }

    /// What stays in a release build, and why.
    func testWhatStaysWithoutTheSwitch() {
        let exe = "/Applications/Soundmap.app/Contents/MacOS/Soundmap"
        // `--uninstall`: asks the person first (the Settings button does the same with its own question)
        XCTAssertEqual(TestSwitch.verdict(arguments: [exe, "--uninstall"], on: false, startedBySoundmap: false), .ask(flag: "--uninstall"))
        XCTAssertEqual(TestSwitch.verdict(arguments: [exe, "--uninstall"], on: true, startedBySoundmap: false), .run, "a test Mac: no question")
        // the two commands Soundmap starts itself run only when Soundmap started them
        XCTAssertEqual(TestSwitch.verdict(arguments: [exe, "--helper", "replace"], on: false, startedBySoundmap: true), .run, "the Update helper button")
        XCTAssertEqual(TestSwitch.verdict(arguments: [exe, "--guardian", "4242"], on: false, startedBySoundmap: true), .run, "the crash guard")
        if case .refuse = TestSwitch.verdict(arguments: [exe, "--helper", "repair"], on: false, startedBySoundmap: true) {} else {
            XCTFail("only `replace` is Soundmap's own; `repair` stays a test command even then")
        }
        // ("started by Soundmap" is no longer a comparison of program paths: fix round 4, `Round4EdgesTests`)
    }

    func testTheTestVariablesAreTakenOutOfTheEnvironment() {
        let env = ["SOUNDMAP_TEST_HOOKS": "1", "SOUNDMAP_NO_ENGINE": "1", "SOUNDMAP_WATCHDOG": "off", "SOUNDMAP_WAKE": "toggle", "SOUNDMAP_LETGO_AFTER": "0",
                   "SOUNDMAP_HELPER_GAPS": "3,35", "SOUNDMAP_TEST_HEADSET": "x", "SOUNDMAP_PAIR": "1", "SOUNDMAP_TRACE": "/tmp/x", "SOUNDMAP_ASSERT_OFF_MAIN": "1",
                   "SOUNDMAP_VERBOSE": "1", "SOUNDMAP_OPEN_STUDIO": "doctor", "SOUNDMAP_OPEN_PANEL": "1", "SOUNDMAP_ONBOARDING": "1", "HOME": "/Users/demo", "PATH": "/bin"]
        XCTAssertEqual(TestSwitch.variablesToRemove(from: env, on: false),
                       ["SOUNDMAP_ASSERT_OFF_MAIN", "SOUNDMAP_HELPER_GAPS", "SOUNDMAP_LETGO_AFTER", "SOUNDMAP_NO_ENGINE", "SOUNDMAP_PAIR", "SOUNDMAP_TEST_HEADSET",
                        "SOUNDMAP_TEST_HOOKS", "SOUNDMAP_TRACE", "SOUNDMAP_WAKE", "SOUNDMAP_WATCHDOG"])
        XCTAssertEqual(TestSwitch.variablesToRemove(from: env, on: true), [], "a test Mac keeps them all")
        // and really out of the process
        setenv("SOUNDMAP_ROUND3_PROBE", "1", 1); setenv("SOUNDMAP_VERBOSE_ROUND3", "1", 1)
        let gone = TestSwitch.scrubEnvironment(on: false)
        XCTAssertTrue(gone.contains("SOUNDMAP_ROUND3_PROBE"))
        XCTAssertNil(ProcessInfo.processInfo.environment["SOUNDMAP_ROUND3_PROBE"])
        XCTAssertNil(getenv("SOUNDMAP_ROUND3_PROBE"))
    }

    /// main.swift cannot grow a hidden command that nobody classified, and it decides before it does anything.
    func testMainKnowsNoCommandTheSwitchDoesNotKnow() throws {
        let rootDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let main = try String(contentsOf: rootDir.appendingPathComponent("Mac/App/main.swift"), encoding: .utf8)
        let code = main.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        var flags = Set<String>()
        let re = try NSRegularExpression(pattern: #""(--[a-z0-9-]+)""#)
        for m in re.matches(in: code, range: NSRange(code.startIndex..., in: code)) { flags.insert(String(code[Range(m.range(at: 1), in: code)!])) }
        XCTAssertGreaterThan(flags.count, 15)
        XCTAssertEqual(flags.subtracting(TestSwitch.known), [], "main.swift knows commands that TestSwitch does not classify")
        XCTAssertEqual(TestSwitch.testOnly.union(TestSwitch.ownOnly).union(TestSwitch.asksFirst).subtracting(flags), [], "TestSwitch lists commands main.swift no longer has")
        // the verdict comes before the first command is looked at
        let verdictAt = try XCTUnwrap(code.range(of: "TestSwitch.verdict("))
        let firstCommand = try XCTUnwrap(code.range(of: "args.firstIndex(of:"))
        XCTAssertLessThan(verdictAt.lowerBound, firstCommand.lowerBound)
        XCTAssertLessThan(try XCTUnwrap(code.range(of: "TestSwitch.scrubEnvironment(")).lowerBound, firstCommand.lowerBound)
        // the helper commands in HelperCLI are all known too
        let cli = try String(contentsOf: rootDir.appendingPathComponent("Mac/App/HelperCLI.swift"), encoding: .utf8)
        let caseRe = try NSRegularExpression(pattern: #"case "([a-z-]+)":"#)
        var helper = Set<String>()
        for m in caseRe.matches(in: cli, range: NSRange(cli.startIndex..., in: cli)) { helper.insert(String(cli[Range(m.range(at: 1), in: cli)!])) }
        XCTAssertEqual(helper, TestSwitch.helperCommands)
        // the app's own test hooks hang on the switch as well
        let app = try String(contentsOf: rootDir.appendingPathComponent("Mac/App/AppDelegate.swift"), encoding: .utf8)
        XCTAssertTrue(app.contains(#"return TestSwitch.on && ProcessInfo.processInfo.environment["SOUNDMAP_TEST_HOOKS"] == "1""#))
    }

    // MARK: B6 — times the way the person's Mac shows them

    func at(_ h: Int, _ m: Int, day: Int = 25) -> Date {
        var c = DateComponents(); c.year = 2026; c.month = 12; c.day = day; c.hour = h; c.minute = m
        c.timeZone = TimeZone(identifier: "Asia/Kolkata")
        return Calendar(identifier: .gregorian).date(from: c)!
    }

    func testTimesFollowTheMacsOwnFormat() {
        PlainTime.timeZone = TimeZone(identifier: "Asia/Kolkata")
        let evening = at(17, 41), now = at(18, 0)
        PlainTime.locale = Locale(identifier: "en_GB")
        XCTAssertEqual(PlainTime.clock(evening), "17:41")
        XCTAssertEqual(PlainTime.stamp(evening, now: now), "17:41")
        XCTAssertEqual(PlainTime.until(at(9, 26, day: 26), now: now), "09:26 tomorrow")
        XCTAssertEqual(PlainTime.stamp(at(19, 28, day: 24), now: now), "24 Dec, 19:28")
        PlainTime.locale = Locale(identifier: "en_US")
        XCTAssertEqual(PlainTime.clock(evening), "5:41 PM", "am/pm is said: the tester saw \"FOUND 05:41\" for this moment")
        XCTAssertEqual(PlainTime.clock(at(5, 41)), "5:41 AM")
        XCTAssertEqual(PlainTime.until(at(9, 26, day: 26), now: now), "9:26 AM tomorrow")
        XCTAssertEqual(PlainTime.stamp(at(19, 28, day: 24), now: now), "Dec 24, 7:28 PM")
        XCTAssertEqual(PlainTime.until(at(9, 26, day: 28), now: now), "Dec 28, 9:26 AM")
        // a Mac whose region says am/pm but which is switched to 24-hour time, and the other way round
        PlainTime.locale = Locale(identifier: "en_US@hours=h23")
        XCTAssertEqual(PlainTime.clock(evening), "17:41")
        PlainTime.locale = Locale(identifier: "en_GB@hours=h12")
        XCTAssertTrue(["5:41 pm", "5:41 PM"].contains(PlainTime.clock(evening)), PlainTime.clock(evening))
    }

    func testSoundDoctorWritesItsTimesThatWay() throws {
        PlainTime.timeZone = TimeZone(identifier: "Asia/Kolkata")
        let now = at(18, 0)
        func report() throws -> DoctorReport {
            let fx = try DeskFixture.load(fixtureURL("demo-desk"))
            let audio = fx.makeAudioSystem()
            return SoundDoctor.run(DoctorInput(displays: [], outputs: audio.devices(), settings: SoundmapSettings(), screenAudio: [:],
                                               systemAlertUID: nil, systemDefaultUID: nil, usedTogether: [], serviceStart: at(17, 41), now: now,
                                               firstSeenMissing: [:], nameOfDevice: { $0 }, nameOfScreen: { $0.name },
                                               recentFixes: [AppSoundProblem(id: "a", name: "Spotify", problem: "its sound stopped", date: at(17, 50))]))
        }
        PlainTime.locale = Locale(identifier: "en_US")
        var r = try report()
        XCTAssertEqual(r.checks.first { $0.id == "service" }?.detail, "Running since 5:41 PM, no errors")
        XCTAssertEqual(r.checks.first { $0.id == "apps" }?.detail, "Spotify lost its sound at 5:50 PM (its sound stopped); Soundmap set it up again")
        PlainTime.locale = Locale(identifier: "en_GB")
        r = try report()
        XCTAssertEqual(r.checks.first { $0.id == "service" }?.detail, "Running since 17:41, no errors")
        // the helper's refusal, written by root in 24-hour time, in the person's format
        PlainTime.locale = Locale(identifier: "en_US")
        let until = at(18, 6)
        let fromHelper = RestartLimiter.reason(until: until, tooSoon: true, now: now, calendar: {
            var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Kolkata")!; return c }())
        XCTAssertTrue(fromHelper.hasSuffix("it is free again at 18:06."), fromHelper)
        XCTAssertTrue(RestartLimiter.inPersonTime(fromHelper, until: until, now: now).hasSuffix("it is free again at 6:06 PM."))
        let tomorrow = "The sound service has been restarted 3 times in the last 24 hours, the most Soundmap allows. It is free again at 09:26 tomorrow."
        XCTAssertEqual(RestartLimiter.inPersonTime(tomorrow, until: at(9, 26, day: 26), now: now),
                       "The sound service has been restarted 3 times in the last 24 hours, the most Soundmap allows. It is free again at 9:26 AM tomorrow.")
        XCTAssertEqual(RestartLimiter.inPersonTime("Something else.", until: until, now: now), "Something else.")
    }

    /// "Sound service: Running since …, no errors" must not show while the same page says it is not answering.
    func testTheServiceCheckDoesNotSayRunningWhileThePageSaysNotAnswering() {
        let running = DoctorCheck(id: "service", title: "Sound service", detail: "Running since 20:07, no errors", ok: true)
        let other = DoctorCheck(id: "rate", title: "No crackle risk", detail: "All outputs run at 48 kHz", ok: true)
        let r = DoctorReport(screensWithSound: 1, screensExpected: 1, issues: [], checks: [other, running], date: Date())
        XCTAssertEqual(r.checksShown(soundServiceWaiting: false), [other, running])
        let shown = r.checksShown(soundServiceWaiting: true)
        XCTAssertFalse(shown.contains { $0.detail.contains("Running since") || $0.detail.contains("no errors") })
        XCTAssertEqual(shown.first { $0.id == "service" }, SoundDoctor.serviceNotAnsweringCheck)
        XCTAssertEqual(SoundDoctor.serviceNotAnsweringCheck.detail, "Not answering right now. Soundmap is waiting.")
        XCTAssertFalse(SoundDoctor.serviceNotAnsweringCheck.ok)
        XCTAssertEqual(shown.count, 2)
    }

    // MARK: B6 — the set-aside line and the pairing-lock line

    func testTheSetAsideLine() throws {
        PlainTime.timeZone = TimeZone(identifier: "Asia/Kolkata"); PlainTime.locale = Locale(identifier: "en_GB")
        let now = at(14, 27), until = at(14, 32)
        let st = RouteStatus.setAside(until: until, reason: SetAsideReason.manyHelpers("Terminal"))
        XCTAssertEqual(st.line(app: "Terminal", now: now),
                       "Terminal starts many short helper programs. Soundmap cannot hold its sound steadily, so it is leaving Terminal alone until 14:32.")
        XCTAssertEqual(RouteStatus.setAside(until: until, reason: SetAsideReason.cannotTakeOver("Terminal") + ".").line(app: "Terminal", now: now),
                       "Soundmap could not take over Terminal's sound after several tries, so it is leaving Terminal alone until 14:32.")
        XCTAssertEqual(st.short(now: now), "left alone until 14:32")
        XCTAssertTrue(st.isSetAside(now: now))
        XCTAssertNil(st.line(app: "Terminal", now: until), "over: no line")
        XCTAssertFalse(st.isSetAside(now: until))
        XCTAssertNil(RouteStatus.normal.line(app: "Terminal", now: now))
        PlainTime.locale = Locale(identifier: "en_US")
        XCTAssertTrue(st.line(app: "Terminal", now: now)!.hasSuffix("alone until 2:32 PM."))
        XCTAssertEqual(RouteStatus.meanwhile(app: "Terminal"), "Terminal plays by itself until then, at its own volume and on the Mac's own output.")

        // the controller's field the engine side fills in, and what the screens read from it
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let c = SoundmapController(audio: fx.makeAudioSystem(), displays: fx.makeDisplays(), processInfo: fx.makeProcessInfo(),
                                   windows: FakeWindowList(), engine: FakeEngine(), store: nil, repair: FakeRepairService())
        c.start(live: false)
        let app = try XCTUnwrap(c.apps.first)
        XCTAssertTrue(c.setAsideApps(now: now).isEmpty)
        c.routeStatus[app.bundleID] = .setAside(until: until, reason: SetAsideReason.manyHelpers(app.name))
        c.routeStatus["com.example.gone"] = .setAside(until: now.addingTimeInterval(-1), reason: "x")
        XCTAssertEqual(c.setAsideApps(now: now).map(\.id), [app.bundleID], "only what is set aside now")
        XCTAssertEqual(c.setAsideLine(app.bundleID, now: now), st.line(app: app.name, now: now)?.replacingOccurrences(of: "Terminal", with: app.name))
        // plain words: none of these lines names the system's own process
        for s in [st.line(app: "Terminal", now: now)!, RouteStatus.meanwhile(app: "Terminal"), SetAsideReason.keepsBreaking("Terminal"),
                  RemoteServer.pairAtTheMacLine, RemoteServer.notPairedLine, RemoteWords.notEncryptedDetail,
                  SoundDoctor.serviceNotAnsweringCheck.detail, UninstallWords.detail, TestSwitch.refusedLine("--x")] {
            XCTAssertFalse(s.lowercased().contains("coreaudiod"), s)
        }
    }

}

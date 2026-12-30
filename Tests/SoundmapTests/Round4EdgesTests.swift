import Darwin
import Foundation
@testable import SoundmapCore
import XCTest

/// Fix round 4 (26 Dec), F4 and F5: uninstall leaves nothing that can come back, only one copy runs, a second process
/// runs only when the app itself vouches for it, and the small things.
final class Round4EdgesTests: XCTestCase {

    // MARK: F4: the helper looks at where it is before anything else

    func testAHelperInTheTrashOrOutsideARealSoundmapServesNothing() {
        let good = "/Applications/Soundmap.app/Contents/MacOS/SoundmapHelper"
        XCTAssertEqual(HelperPlace.verdict(path: good) { _ in true }, .fine)
        // what the re-tester saw run as root after "drag to the Trash" and a restart of the Mac
        for trash in ["/Users/demo/.Trash/Soundmap.app/Contents/MacOS/SoundmapHelper",
                      "/Users/demo/.Trash/Soundmap 12.34.56.app/Contents/MacOS/SoundmapHelper",
                      "/Volumes/Backup/.Trashes/501/Soundmap.app/Contents/MacOS/SoundmapHelper",
                      "/private/var/root/.Trash/Soundmap.app/Contents/MacOS/SoundmapHelper"] {
            XCTAssertEqual(HelperPlace.verdict(path: trash) { _ in true }, .inTrash, trash)
            XCTAssertTrue(HelperPlace.inTrash(trash))
        }
        XCTAssertFalse(HelperPlace.inTrash("/Applications/Trash.app/Contents/MacOS/SoundmapHelper"), "only a folder called exactly .Trash or .Trashes")
        // not inside an app at all, or not where a helper belongs
        for loose in ["/tmp/SoundmapHelper", "/Applications/Soundmap.app/SoundmapHelper", "/Applications/Soundmap.app/Contents/Resources/SoundmapHelper",
                      "/Applications/Soundmap/Contents/MacOS/SoundmapHelper", "/Applications/Soundmap.app/Contents/MacOS/Other", ""] {
            XCTAssertEqual(HelperPlace.verdict(path: loose) { _ in true }, .notInAnApp, loose)
        }
        // inside an app that is not a signed Soundmap (a look-alike bundle, an app whose main program was swapped)
        XCTAssertEqual(HelperPlace.verdict(path: good) { _ in false }, .notSoundmap)
        XCTAssertEqual(HelperPlace.bundle(of: good)?.path, "/Applications/Soundmap.app")
        XCTAssertEqual(HelperPlace.bundle(of: "/Users/demo/My Apps/Soundmap.app/Contents/MacOS/SoundmapHelper")?.path, "/Users/demo/My Apps/Soundmap.app")
        for v in [HelperPlace.Verdict.inTrash, .notInAnApp, .notSoundmap] { XCTAssertFalse(v.why.isEmpty) }
        // the real signing check, on things that are on this Mac: Finder is a real app and not Soundmap; a made-up
        // bundle with a program called Soundmap in it is not signed at all
        XCTAssertFalse(HelperPlace.isSignedSoundmap(URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")))
        let fake = FileManager.default.temporaryDirectory.appendingPathComponent("soundmap-fake-\(UUID().uuidString)/Soundmap.app")
        defer { try? FileManager.default.removeItem(at: fake.deletingLastPathComponent()) }
        try? FileManager.default.createDirectory(at: fake.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: fake.appendingPathComponent("Contents/MacOS/Soundmap").path, contents: Data("#!/bin/sh\n".utf8))
        XCTAssertFalse(HelperPlace.isSignedSoundmap(fake))
        XCTAssertEqual(HelperPlace.verdict(path: fake.appendingPathComponent("Contents/MacOS/SoundmapHelper").path), .notSoundmap)
        // and the helper really does it first: before its listener, before the note of frozen processes, before anything
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let src = (try? String(contentsOf: root.appendingPathComponent("Helper/main.swift"), encoding: .utf8)) ?? ""
        let code = src.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        let check = code.range(of: "\nLeave.ifMisplaced()")
        XCTAssertNotNil(check)
        for later in ["NSXPCListener(", "Frozen.startWatching()", "signal(SIGTERM", "ownBinaryWatch.resume()"] {
            guard let c = check, let l = code.range(of: later) else { XCTFail("\(later) not found"); continue }
            XCTAssertLessThan(c.lowerBound, l.lowerBound, "the look at its own place comes before \(later)")
        }
        XCTAssertTrue(code.contains("HelperPlace.inTrash(now)"), "and the running helper notices the move to the Trash itself")
    }

    // MARK: F4: started by Soundmap itself

    /// The app's side and the child's side of the proof, with the real socket and the real kernel answer.
    func testAChildTakesTheAnswerOnlyFromItsOwnParent() throws {
        var asked: [pid_t] = []
        // 1. the real thing, both ends in this process ("the parent" is this process): passes
        let channel = try XCTUnwrap(ParentProof.makeChannel(purpose: "guardian"))
        XCTAssertTrue(ParentProof.parentVouches(purpose: "guardian", fd: channel.fileDescriptor, parent: getpid()) { asked.append($0); return true })
        XCTAssertEqual(asked, [getpid()], "the parent's signature is looked at")
        // 2. the answer is for ONE purpose: a channel made for the guardian does not start a helper update
        let other = try XCTUnwrap(ParentProof.makeChannel(purpose: "guardian"))
        XCTAssertFalse(ParentProof.parentVouches(purpose: "helper-replace", fd: other.fileDescriptor, parent: getpid()) { _ in true })
        // 3. a parent that is not signed Soundmap: refused, and no question is even sent
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        XCTAssertFalse(ParentProof.parentVouches(purpose: "guardian", fd: fds[1], parent: getpid()) { _ in false })
        var byte: UInt8 = 0
        XCTAssertEqual(recv(fds[0], &byte, 1, MSG_DONTWAIT | MSG_PEEK), -1, "nothing was sent to a parent that is not Soundmap")
        // 4. nobody answers: refused after the wait (here: the other end is closed, so at once)
        close(fds[0])
        XCTAssertFalse(ParentProof.parentVouches(purpose: "guardian", fd: fds[1], parent: getpid()) { _ in true })
        close(fds[1])
        // 5. standard input that is no socket (a pipe, a file, a terminal): refused
        let pipe = Pipe()
        XCTAssertFalse(ParentProof.parentVouches(purpose: "guardian", fd: pipe.fileHandleForReading.fileDescriptor, parent: getpid()) { _ in true })
        XCTAssertNil(ParentProof.peer(of: pipe.fileHandleForReading.fileDescriptor))
        // 6. launchd is nobody's Soundmap
        let c6 = try XCTUnwrap(ParentProof.makeChannel(purpose: "guardian"))
        XCTAssertFalse(ParentProof.parentVouches(purpose: "guardian", fd: c6.fileDescriptor, parent: 1) { _ in true })
        // 7. this test process is not a signed Soundmap, and neither is launchd
        XCTAssertFalse(ParentProof.isSignedSoundmap(getpid()))
        XCTAssertFalse(ParentProof.isSignedSoundmap(1))
    }

    /// The re-tester's trick and its cousins: a STRANGER holds the other end of the socket and writes the right
    /// answer. The answer is right, but the kernel names the stranger as the one who wrote it, not the parent.
    func testARightAnswerWrittenByAnotherProcessIsNotTaken() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[1]) }
        // the stranger: another program (perl) that got the other end, reads the question and answers it correctly
        let script = #"use Digest::SHA qw(sha256); binmode(STDIN); binmode(STDOUT); read(STDIN, my $n, 32) == 32 or exit 1; syswrite(STDOUT, sha256($n . "soundmap-started-this:guardian:0")); sleep 2;"#
        let stranger = Process()
        stranger.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        stranger.arguments = ["-e", script]
        let theirEnd = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
        stranger.standardInput = theirEnd; stranger.standardOutput = theirEnd
        try stranger.run()
        defer { stranger.terminate() }
        // (the parent is taken to be signed Soundmap: the worst case, the stranger made its parent become Soundmap)
        let ok = ParentProof.parentVouches(purpose: "guardian", fd: fds[1], parent: getpid()) { _ in true }
        XCTAssertFalse(ok, "the answer was right, but it was not the parent that wrote it")
        XCTAssertEqual(ParentProof.peer(of: fds[1]), stranger.processIdentifier, "the kernel names the stranger")
        XCTAssertNotEqual(stranger.processIdentifier, getpid())
    }

    func testTheGateAsksTheAppNotThePath() throws {
        let exe = "/Applications/Soundmap.app/Contents/MacOS/Soundmap"
        var asked: [String] = []
        func verdict(_ words: [String], yes: Bool) -> TestSwitch.Verdict {
            TestSwitch.verdict(arguments: [exe] + words, on: false, vouched: { asked.append($0); return yes })
        }
        XCTAssertEqual(verdict(["--guardian", "4242"], yes: true), .run)
        XCTAssertEqual(verdict(["--helper", "replace"], yes: true), .run)
        XCTAssertEqual(asked, ["guardian", "helper-replace"], "each for its own purpose")
        if case .refuse = verdict(["--guardian", "4242"], yes: false) {} else { XCTFail() }
        if case .refuse = verdict(["--helper", "replace"], yes: false) {} else { XCTFail() }
        // everything else is never even asked about: a test command stays a test command
        asked = []
        for words in [["--helper", "repair"], ["--helper", "install"], ["--set-default", "x"], ["--test-query"]] {
            if case .refuse = verdict(words, yes: true) {} else { XCTFail("\(words)") }
        }
        XCTAssertEqual(asked, [])
        // with the switch on nothing is asked either (a test Mac)
        XCTAssertEqual(TestSwitch.verdict(arguments: [exe, "--guardian", "1"], on: true, vouched: { _ in XCTFail("not asked"); return false }), .run)
        // the path comparison is gone from the code, and both spawns hand the channel over
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func code(_ f: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(f), encoding: .utf8).split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        }
        XCTAssertFalse(try code("SoundmapCore/Sources/SoundmapCore/Support/TestSwitch.swift").contains("startedBySameProgram"))
        XCTAssertTrue(try code("Mac/App/main.swift").contains("vouched: { ParentProof.parentVouches(purpose: $0) }"))
        XCTAssertTrue(try code("Mac/App/Guardian.swift").contains(#"ParentProof.makeChannel(purpose: "guardian")"#))
        XCTAssertTrue(try code("Mac/App/StatusPanel.swift").contains(#"ParentProof.makeChannel(purpose: "helper-replace")"#))
    }

    // MARK: F4: nothing unknown starts anything; one copy

    /// The re-tester's `--Helper repair`, `-helper repair`, `--helper=repair`: each started a second full copy.
    func testACommandLineWithAnythingUnknownStartsNothing() {
        let exe = "/Applications/Soundmap.app/Contents/MacOS/Soundmap"
        for (words, bad) in [(["--Helper", "repair"], "--Helper"), (["-helper", "repair"], "-helper"), (["--helper=repair"], "--helper=repair"),
                             (["repair"], "repair"), (["--guardian=1"], "--guardian=1"), (["--uninstall", "--now"], "--now"),
                             (["-NSQuitAlwaysKeepsWindows", "NO", "--bogus"], "--bogus"), (["--helper", "repair", "--also"], "--also"), ([""], "")] {
            XCTAssertEqual(TestSwitch.unknownArgument([exe] + words), bad, "\(words)")
            for on in [true, false] {
                guard case .refuse(let flag, let line) = TestSwitch.verdict(arguments: [exe] + words, on: on, vouched: { _ in true }) else { XCTFail("\(words) was not refused (switch \(on))"); continue }
                XCTAssertEqual(flag, bad)
                XCTAssertEqual(line, "Soundmap: \(bad) is not something Soundmap understands. Nothing was started.")
            }
        }
        // what Soundmap does know, and what macOS itself may add
        for words in [[], ["--helper", "repair"], ["--guardian", "4242"], ["--uninstall"], ["--monitor", "10", "/tmp/o.txt", "uid1,uid2", "440,880", "50"],
                      ["--test-route", "com.apple.Music", "BlackHole2ch_UID"], ["-NSDocumentRevisionsDebugMode", "YES"], ["-AppleLanguages", "(en)"],
                      ["-psn_0_12345"], ["-AppleLanguages", "(en)", "--helper", "status"]] {
            XCTAssertNil(TestSwitch.unknownArgument([exe] + words), "\(words)")
        }
        XCTAssertEqual(TestSwitch.unknownLine(String(repeating: "x", count: 500)).count, "Soundmap:  is not something Soundmap understands. Nothing was started.".count + 60, "a long word is not echoed whole")
        // main.swift looks before it does anything, and takes the single-copy lock before it makes the app
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let main = (try? String(contentsOf: root.appendingPathComponent("Mac/App/main.swift"), encoding: .utf8)) ?? ""
        let code = main.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        let lock = code.range(of: "SingleInstance.acquire()"), app = code.range(of: "NSApplication.shared\nlet delegate")
        XCTAssertNotNil(lock); XCTAssertNotNil(app)
        if let lock, let app { XCTAssertLessThan(lock.lowerBound, app.lowerBound, "the lock is taken before the app (and its engine) is made") }
    }

    func testOnlyOneCopyHoldsTheLock() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("soundmap-lock-\(UUID().uuidString)", isDirectory: true)
        defer { SingleInstance.release(); try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(".running.lock")
        XCTAssertFalse(SingleInstance.isHeld(at: url), "nobody runs")
        XCTAssertTrue(SingleInstance.acquire(at: url), "the first copy starts")
        XCTAssertTrue(SingleInstance.acquire(at: url), "asking twice is the same copy")
        XCTAssertTrue(SingleInstance.isHeld(at: url))
        XCTAssertEqual(try Data(contentsOf: url).count, 0, "round 5: nothing is ever written to the lock file (the lock is the kernel's)")
        // "a second copy": another process tries the same lock (a child that reports through its exit code)
        func secondCopyGetsIt() throws -> Bool {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            p.arguments = ["-e", #"use Fcntl qw(:flock); open(my $f, "+<", $ARGV[0]) or exit 3; exit(flock($f, LOCK_EX | LOCK_NB) ? 0 : 1);"#, url.path]
            try p.run(); p.waitUntilExit()
            return p.terminationStatus == 0
        }
        XCTAssertFalse(try secondCopyGetsIt(), "a second copy cannot take it")
        SingleInstance.release()                         // the first copy ends (the kernel lets go of the lock with the process)
        XCTAssertFalse(SingleInstance.isHeld(at: url))
        XCTAssertTrue(try secondCopyGetsIt(), "now another copy may start")
    }

    func testTheOtherProcessesOfSoundmapAreFoundByTheirProgram() {
        XCTAssertTrue(SoundmapProcesses.isAppProgram("/Applications/Soundmap.app/Contents/MacOS/Soundmap"))
        XCTAssertTrue(SoundmapProcesses.isAppProgram("/Users/demo/.Trash/Soundmap.app/Contents/MacOS/Soundmap"), "also one that runs from the Trash")
        XCTAssertFalse(SoundmapProcesses.isAppProgram("/Applications/Soundmap.app/Contents/MacOS/SoundmapHelper"))
        XCTAssertFalse(SoundmapProcesses.isAppProgram("/usr/local/bin/Soundmap"))
        XCTAssertEqual(SoundmapProcesses.One(pid: 5, parent: 1, path: "", argc: 1).isApp, true)
        XCTAssertEqual(SoundmapProcesses.One(pid: 5, parent: 1, path: "", argc: 3).isApp, false, "`Soundmap --guardian 123` is not the app")
        // the real lookups, on this very process
        XCTAssertGreaterThanOrEqual(SoundmapProcesses.argc(of: getpid()) ?? 0, 1)
        XCTAssertEqual(HelperPlace.currentPath(), HelperPlace.currentPath(of: getpid()))
        XCTAssertTrue(HelperPlace.currentPath()?.hasPrefix("/") ?? false)
        XCTAssertFalse(SoundmapProcesses.others().contains { $0.pid == getpid() })
        XCTAssertNil(SoundmapProcesses.argc(of: 1), "another person's process (root's) is not looked into")
    }

    // MARK: F4 / F5: the words

    func testTheUninstallQuestionSaysWhatStays() {
        XCTAssertTrue(UninstallWords.detail.contains("Soundmap quits"))
        XCTAssertTrue(UninstallWords.detail.hasSuffix(UninstallWords.keptFolder))
        XCTAssertEqual(UninstallWords.keptFolder, "One small folder stays on purpose, /Library/Application Support/Soundmap Helper: it holds the record of sound-service restarts, so that removing Soundmap and installing it again cannot be used to get round the limit of three restarts a day.")
        XCTAssertFalse(UninstallWords.detail.lowercased().contains("coreaudiod"))
    }

    /// "Update helper" in a registration macOS will not replace: the screen says exactly what to do, and "restart
    /// the Mac" when that is what it takes (the re-tester's mixed-up state: nothing on screen said so).
    /// F4, found in the VM on the final build: with a copy of the same Soundmap in the Trash, macOS started the
    /// helper from the Trash; that helper goes and gives the registration back, and "Install" seemed to do nothing.
    /// The app reads the end of the helper's log and says what is in the way.
    func testACopyInTheTrashThatIsInTheWayIsNamed() {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let now = f.date(from: "2026-12-26 02:02:30.000")!
        let log = """
        2026-12-26 01:02:08.748 restart done in 0.09 s: Sound service restarted.
        2026-12-26 02:02:23.115 started from /Users/demo/.Trash/Soundmap.app/Contents/MacOS/SoundmapHelper: \(HelperPlace.Verdict.inTrash.why). Serving nothing; giving the registration back to macOS, taking the job out of launchd, and going.
        2026-12-26 02:02:23.125 still here after that: macOS took the registration back

        """
        XCTAssertEqual(HelperWords.trashMark, HelperPlace.Verdict.inTrash.why, "the app looks for the helper's own words")
        XCTAssertTrue(HelperWords.startedFromTrash(log: log, now: now))
        XCTAssertFalse(HelperWords.startedFromTrash(log: log, now: now.addingTimeInterval(3600)), "an old line says nothing about now")
        XCTAssertFalse(HelperWords.startedFromTrash(log: "2026-12-26 02:02:23.115 restart done in 0.09 s: Sound service restarted.\n", now: now))
        XCTAssertFalse(HelperWords.startedFromTrash(log: "", now: now))
        XCTAssertFalse(HelperWords.startedFromTrash(log: "no time here: \(HelperWords.trashMark)\n", now: now))
        XCTAssertTrue(HelperWords.copyInTrash.contains("Empty the Trash"))
        XCTAssertFalse(HelperWords.copyInTrash.lowercased().contains("coreaudiod"))
    }

    /// F3, found in the VM on the final build: the new helper's file started under the old registration's terms
    /// (no start at load, no restart after a kill, 5 s to finish). The app reads the build launchd names.
    func testAJobHeldUnderAnotherBuildsTermsCountsAsAnOlderHelper() {
        let old = """
        system/com.workaholicdevelopers.soundmap.helper = {
        \tpath = (submitted by smd.92)
        \tstate = running
        \tprogram identifier = Contents/MacOS/SoundmapHelper (mode: 2)
        \tparent bundle identifier = com.workaholicdevelopers.soundmap
        \tparent bundle version = 6
        \texit timeout = 5
        \tproperties = partial import | resolve program | has LWCR
        }
        """
        let new = old.replacingOccurrences(of: "version = 6", with: "version = 7")
        XCTAssertEqual(HelperWords.jobBuild(old), "6")
        XCTAssertTrue(HelperWords.jobIsFromAnotherBuild(old, mine: "7"))
        XCTAssertFalse(HelperWords.jobIsFromAnotherBuild(new, mine: "7"))
        XCTAssertFalse(HelperWords.jobIsFromAnotherBuild("Could not find service", mine: "7"), "launchd says nothing: nothing is held against the helper")
        XCTAssertFalse(HelperWords.jobIsFromAnotherBuild(old, mine: ""))
    }

    func testWhatUpdateHelperSaysWhenMacOSWillNotStartTheNewHelper() {
        // launchd's own words in the tester's run (data/upgrade-while-running.txt)
        let refused = "state = spawn scheduled\n\tparent bundle version = 6\n\tlast exit code = 78: EX_CONFIG\n\tstate = active"
        let refused2 = "state = spawn scheduled parent bundle version = 6 last exit reason = OS_REASON_CODESIGNING"
        let refused3 = "job state = spawn failed\n\tproperties = partial import | resolve program | needs LWCR update | has LWCR"
        let running = "state = running\n\tparent bundle version = 6\n\tpid = 465\n\tlast exit code = (never exited)"
        for r in [refused, refused2, refused3] { XCTAssertTrue(HelperWords.refusedBySigning(r), r) }
        XCTAssertFalse(HelperWords.refusedBySigning(running))
        XCTAssertFalse(HelperWords.refusedBySigning(""))
        XCTAssertFalse(HelperWords.refusedBySigning("state = not running\n\tlast exit code = 78: EX_CONFIG"), "an old exit code alone is not a refusal now")
        // the first time: the one step in Login Items (it worked every time on a clean upgrade)
        XCTAssertEqual(HelperWords.stuck(launchctlPrint: refused, triedBefore: false), HelperWords.switchOffAndOn)
        // the person did that and pressed again, and macOS still refuses: restart the Mac
        XCTAssertEqual(HelperWords.stuck(launchctlPrint: refused, triedBefore: true), HelperWords.restartTheMac)
        XCTAssertEqual(HelperWords.stuck(launchctlPrint: running, triedBefore: true), HelperWords.switchOffAndOn)
        XCTAssertTrue(HelperWords.restartTheMac.contains("Restart the Mac"))
        XCTAssertTrue(HelperWords.restartTheMac.contains("the old helper is not used"))
        XCTAssertTrue(HelperWords.switchOffAndOn.contains("switch Soundmap off and then on again"))
    }
}

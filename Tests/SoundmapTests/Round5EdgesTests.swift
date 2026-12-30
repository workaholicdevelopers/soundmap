import Darwin
import Foundation
@testable import SoundmapCore
import XCTest

/// Fix round 5 (26 Dec): three of the second re-tester's LOW items that have nothing to do with the iPhone remote:
/// the helper started by hand (G4), the parent proof (G3), the lock file and linked files (LOW 8).
final class Round5EdgesTests: XCTestCase {
    func tempFolder() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("soundmap-round5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: u) }
        return u
    }

    // MARK: G4. the helper's program only works as the job launchd started

    func testTheHelpersProgramDoesNothingUnlessLaunchdStartedItAsRootUnderItsLabel() throws {
        let label = HelperIdentity.machService
        XCTAssertTrue(HelperStart.isTheJob(uid: 0, parent: 1, serviceName: label, label: label), "the job")
        XCTAssertFalse(HelperStart.isTheJob(uid: 501, parent: 1, serviceName: label, label: label), "as the person")
        XCTAssertFalse(HelperStart.isTheJob(uid: 501, parent: 4711, serviceName: "0", label: label), "by hand in Terminal")
        XCTAssertFalse(HelperStart.isTheJob(uid: 0, parent: 4711, serviceName: label, label: label), "with sudo: its parent is not launchd")
        XCTAssertFalse(HelperStart.isTheJob(uid: 0, parent: 1, serviceName: "com.example.other", label: label), "another job's process")
        XCTAssertFalse(HelperStart.isTheJob(uid: 0, parent: 1, serviceName: nil, label: label))
        XCTAssertFalse(HelperStart.isTheJob(), "this test process is not the job")
        XCTAssertEqual(HelperStart.exitCode, 64)
        // and the helper asks this before it looks at where it is, before it touches the registration, before it listens
        let code = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Helper/main.swift"), encoding: .utf8)
        let gate = try XCTUnwrap(code.range(of: "guard HelperStart.isTheJob() else {"))
        let place = try XCTUnwrap(code.range(of: "let v = HelperPlace.verdict(path: path)"))
        let giveBack = try XCTUnwrap(code.range(of: "let said = unregister()"))
        let call = try XCTUnwrap(code.range(of: "\nLeave.ifMisplaced()\n"))
        let listen = try XCTUnwrap(code.range(of: "NSXPCListener(machServiceName:"))
        XCTAssertLessThan(gate.lowerBound, place.lowerBound)
        XCTAssertLessThan(gate.lowerBound, giveBack.lowerBound)
        XCTAssertLessThan(call.lowerBound, listen.lowerBound, "nothing listens before the gate")
        XCTAssertTrue(code[gate.upperBound...].prefix(260).contains("exit(HelperStart.exitCode)"))
    }

    // MARK: G3. the parent proof

    func testASocketSomebodyElseMadeGetsNoQuestionAtAll() throws {
        XCTAssertEqual(ParentProof.rounds, 3)
        // the socket was made by THIS process; the "parent" that is to vouch is another one (launchd's child that
        // started the tests): the kernel names this process as the other end, so nothing is even asked
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[0]); close(fds[1]) }
        XCTAssertEqual(ParentProof.peer(of: fds[1]), getpid())
        XCTAssertFalse(ParentProof.parentVouches(purpose: "guardian", fd: fds[1], parent: getppid()) { _ in true })
        var byte: UInt8 = 0
        XCTAssertEqual(recv(fds[0], &byte, 1, MSG_DONTWAIT | MSG_PEEK), -1, "no question was sent")
        // by audit token: this process is at the other end, and it is not a signed Soundmap
        let token = try XCTUnwrap(ParentProof.peerToken(of: fds[1]))
        XCTAssertEqual(pid_t(token.val.5), getpid())
        XCTAssertFalse(ParentProof.peerIsSignedSoundmap(fd: fds[1], parent: getpid()), "the test runner is not Soundmap")
        XCTAssertFalse(ParentProof.peerIsSignedSoundmap(fd: fds[1], parent: getppid()), "and the token is not the parent's")
    }

    /// The second re-tester's way round (`vm/ppbypass.c`), with its luck handed to it: a stranger answers the first
    /// question right but for the last byte, and the PARENT's own output supplies that byte (one time in 256 it
    /// fits). That used to pass. Now the question is asked three times, and what follows in the parent's output is
    /// read as the next answer.
    func testALuckyByteFromTheParentsOwnOutputNoLongerPasses() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[1]) }
        let script = #"use Digest::SHA qw(sha256); binmode(STDIN); read(STDIN, my $n, 32) == 32 or exit 1; my $a = sha256($n . "soundmap-started-this:guardian:0"); syswrite(STDOUT, substr($a, 0, 31)); syswrite(STDERR, substr($a, 31, 1)); sleep 4;"#
        let stranger = Process()
        stranger.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        stranger.arguments = ["-e", script]
        let theirEnd = FileHandle(fileDescriptor: dup(fds[0]), closeOnDealloc: true)
        let luck = Pipe()
        stranger.standardInput = theirEnd; stranger.standardOutput = theirEnd; stranger.standardError = luck
        try stranger.run()
        defer { stranger.terminate() }
        let lock = NSLock()
        var result: Bool?
        let child = Thread {
            let r = ParentProof.parentVouches(purpose: "guardian", fd: fds[1], parent: getpid()) { _ in true }
            lock.lock(); result = r; lock.unlock()
        }
        child.start()
        let last = luck.fileHandleForReading.readData(ofLength: 1)       // the stranger has written its 31 bytes
        XCTAssertEqual(last.count, 1)
        usleep(100_000)
        // "the parent" (this process) prints its own line onto the socket; its first byte happens to be the missing one
        let line = last + Data("oundmap: --helper status is a test command. It is switched off on this Mac.\n".utf8)
        _ = line.withUnsafeBytes { write(fds[0], $0.baseAddress!, line.count) }
        let deadline = Date().addingTimeInterval(8)
        var r: Bool?
        while Date() < deadline { lock.lock(); r = result; lock.unlock(); if r != nil { break }; usleep(20_000) }
        close(fds[0])
        XCTAssertEqual(r, false, "one lucky byte is not a proof any more")
    }

    func testTheGuardianOnlyGuardsItsOwnParent() throws {
        let code = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Mac/App/main.swift"), encoding: .utf8)
        XCTAssertTrue(code.contains("guard TestSwitch.on || watched == getppid() else {"))
    }

    // MARK: LOW 8. the lock file and linked files

    func testTheLockFileIsNeverWrittenAndALinkInItsPlaceIsNotFollowed() throws {
        let dir = try tempFolder()
        defer { SingleInstance.release() }
        let lock = dir.appendingPathComponent(".running.lock")
        let settings = dir.appendingPathComponent("settings.json")
        let owner = Data(#"{"masterVolume": 0.4, "note": "the owner's settings"}"#.utf8)
        // 1. the lock is a symbolic link to settings.json (the re-tester's s10: the settings were written over)
        try owner.write(to: settings)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: settings)
        XCTAssertTrue(SingleInstance.acquire(at: lock))
        XCTAssertEqual(try Data(contentsOf: settings), owner, "the file the link pointed to is as it was")
        var st = stat()
        XCTAssertEqual(lstat(lock.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFREG, "the link is gone; a plain file of Soundmap's own is in its place")
        XCTAssertTrue(SingleInstance.isHeld(at: lock))
        SingleInstance.release()
        // 2. the lock is a HARD link to settings.json: nothing is written to it either
        try FileManager.default.removeItem(at: lock)
        XCTAssertEqual(link(settings.path, lock.path), 0)
        XCTAssertTrue(SingleInstance.acquire(at: lock))
        XCTAssertEqual(try Data(contentsOf: settings), owner)
        XCTAssertEqual(try Data(contentsOf: lock), owner, "not truncated, not written")
        SingleInstance.release()
        // 3. a plain lock file stays empty
        try FileManager.default.removeItem(at: lock)
        XCTAssertTrue(SingleInstance.acquire(at: lock))
        XCTAssertEqual(try Data(contentsOf: lock).count, 0)
    }

    /// A settings.json that is a symbolic link (the builder's own open point O8: it was replaced by a plain file at
    /// the first save): refused. Nothing is read through the link, nothing is written through it, the link stays.
    func testASettingsFileThatIsALinkIsRefusedAndNothingIsOverwritten() throws {
        let dir = try tempFolder()
        let elsewhere = try tempFolder().appendingPathComponent("my-settings.json")
        var s = SoundmapSettings(); s.masterVolume = 0.4
        try JSONEncoder().encode(s).write(to: elsewhere)
        let before = try Data(contentsOf: elsewhere)
        let url = dir.appendingPathComponent("settings.json")
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: elsewhere)
        let store = SettingsStore(folder: dir)
        var loaded = store.loadSettings()
        XCTAssertEqual(loaded.masterVolume, SoundmapSettings().masterVolume, "nothing is read through the link: the usual settings")
        let line = try XCTUnwrap(store.problems.last?.line)
        XCTAssertEqual(line, "settings.json is a link to another file. Soundmap does not read or write through a link: nothing was read from it and nothing is saved to it. Put the real file in its place.")
        XCTAssertEqual(store.problems.count, 1, "one plain line")
        loaded.masterVolume = 0.9
        XCTAssertFalse(store.save(loaded), "saving is refused"); store.flush()
        XCTAssertFalse(store.save(loaded)); store.flush()
        XCTAssertEqual(store.problems.count, 1, "and the line is said once")
        XCTAssertEqual(try Data(contentsOf: elsewhere), before, "nothing was written through the link")
        var st = stat()
        XCTAssertEqual(lstat(url.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFLNK, "and the link is still a link")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), ["settings.json"], "no copies, no temporary files")
        store.reset()
        XCTAssertEqual(try Data(contentsOf: elsewhere), before, "Reset Soundmap leaves the link and what it points to alone")
        XCTAssertEqual(lstat(url.path, &st), 0)
        // history.json as a link: the same, on its own (the settings beside it are read and saved as ever)
        let dir2 = try tempFolder()
        let other = try tempFolder().appendingPathComponent("somebody-elses-file.txt")
        try Data("not Soundmap's".utf8).write(to: other)
        try FileManager.default.createSymbolicLink(at: dir2.appendingPathComponent("history.json"), withDestinationURL: other)
        let store2 = SettingsStore(folder: dir2)
        XCTAssertEqual(store2.loadHistory().map(\.text), ["history.json is a link to another file. Soundmap does not read or write through a link: nothing was read from it and nothing is saved to it. Put the real file in its place."],
                       "nothing is read through it; the one line is what History shows")
        store2.save(history: [HistoryEvent(text: "a line")]); store2.flush()
        XCTAssertEqual(try String(contentsOf: other, encoding: .utf8), "not Soundmap's")
        XCTAssertTrue(store2.save(loaded)); store2.flush()
        XCTAssertEqual(SettingsStore(folder: dir2).loadSettings().masterVolume, 0.9, accuracy: 0.001)
    }

    /// The settings FOLDER as a symbolic link: nothing is read, made, written or locked behind it.
    func testASettingsFolderThatIsALinkIsRefusedAndNothingBehindItIsTouched() throws {
        let real = try tempFolder()
        var s = SoundmapSettings(); s.masterVolume = 0.4
        try JSONEncoder().encode(s).write(to: real.appendingPathComponent("settings.json"))
        try Data("x".utf8).write(to: real.appendingPathComponent("taps.json"))
        let before = try Data(contentsOf: real.appendingPathComponent("settings.json"))
        let link = try tempFolder().appendingPathComponent("Soundmap")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        XCTAssertTrue(SettingsStore.isLink(link)); XCTAssertFalse(SettingsStore.isLink(real))
        XCTAssertTrue(SettingsStore.isBehindALink(link.appendingPathComponent("settings.json")))
        let store = SettingsStore(folder: link)
        var loaded = store.loadSettings()
        XCTAssertEqual(loaded.masterVolume, SoundmapSettings().masterVolume, "the usual settings")
        XCTAssertTrue(store.problems.last?.line.hasPrefix("Soundmap's settings folder is a link to another place.") ?? false, "\(store.problems)")
        loaded.masterVolume = 0.9
        XCTAssertFalse(store.save(loaded)); store.flush()
        store.save(history: [HistoryEvent(text: "a line")]); store.flush()
        defer { SingleInstance.release() }
        XCTAssertTrue(SingleInstance.acquire(at: link.appendingPathComponent(".running.lock")), "the app still starts")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: real.path).sorted(), ["settings.json", "taps.json"], "nothing was made behind the link, not even the lock file")
        XCTAssertEqual(try Data(contentsOf: real.appendingPathComponent("settings.json")), before)
    }
}

// SoundmapHelper — privileged launchd daemon (registered with SMAppService.daemon by the app).
// It accepts exactly one command, "restart the sound service", and only from the signed Soundmap app.
//
// Fix round 24 Dec:
//  A3  The limit on restarts lives HERE, in the root helper, so that no bug in the app can loop it again: at least
//      10 minutes between restarts and at most 3 in 24 hours. The times are kept in a file only root can write.
//  B   The AirPlay helper process is stopped together with the sound service. On macOS 27.2.1 the AirPlay helper,
//      when it outlives a sound-service restart, registers its driver again for every registration it ever made and
//      keeps the old ones (3, 5, 9, 17 … 16385 after 14 restarts on 23 Dec), which flooded the sound service. A fresh
//      AirPlay helper registers once. launchd starts both again on demand.
// Fix round 3 (25 Dec), B3: the order is AirPlay helper, sound service, wait for the new sound-service process,
//      AirPlay helper once more (SoundmapCore `RestartSequence`): the tester got 2 registrations when a fresh
//      AirPlay helper registered with the sound service that was still on its way out.
//  E9  On macOS 27.2 the AirPlay helper ignores a polite stop (SIGTERM, what `killall` sends): every
//      Repair doubled the registrations again. Now it is frozen first (SIGSTOP, proven), the sound service is
//      restarted, then the frozen helper is killed (SIGKILL) and the helper waits until that process number is
//      gone. If it cannot be frozen, nothing is restarted and the reply says so; a frozen helper never runs again.
// Fix round 4 (26 Dec):
//  F3  A frozen AirPlay helper can never be left behind, also not when THIS process is ended in the middle: what is
//      about to be frozen is written down first (`FrozenNote`), every start of the helper and a timer look at the
//      note and at the process table and kill what is still frozen (`FrozenCleanup`); SIGTERM and the "my app is
//      gone" watch wait for a running sequence to end (`HelperLifecycle`); launchd starts the helper at load and
//      again after a crash or a kill (RunAtLoad, KeepAlive › SuccessfulExit false in the plist), so the clean-up
//      does not depend on the app.

import Foundation
import ServiceManagement
import SoundmapCore

// Fix round 4 (F4): BEFORE ANYTHING ELSE the helper looks at where its own file is. In the Trash, outside an app, or
// inside an app that is not a signed Soundmap: it takes its own job out of launchd, writes one line, and goes. It
// never listens there. This runs at every start, also at the start macOS gives the job at boot (`HelperPlace`).
enum Leave {
    /// Takes this helper's job out of launchd. (launchd ends this process as part of it; exit code 0 otherwise, so
    /// that launchd does not start it again by itself.)
    static func bootout() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["bootout", "system/\(HelperIdentity.machService)"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }
    /// Asks macOS to forget the registration (so the job is not loaded again at the next start of the Mac), and
    /// waits at most 0.7 s for its answer, so that a helper started from the Trash can never sit there waiting for
    /// macOS. Measured in the VM (27.2): by hand the whole leave takes 0.1 s; macOS ends this process as part of
    /// taking the registration back (0.25 s to 1.8 s after the request, right after a restart of the Mac).
    /// (Right after a restart the helper process exists for about 10 s BEFORE its first instruction runs: a sample
    /// showed macOS's loader still reading the app's code from the disk. Nothing here can shorten that; the process
    /// serves nothing in that time.) Returns what is known by then, for the log.
    static func unregister() -> String {
        let done = DispatchSemaphore(value: 0)
        var said = ""
        SMAppService.daemon(plistName: HelperIdentity.plistName).unregister { error in
            said = error.map { "macOS kept the registration (\($0.localizedDescription))" } ?? "macOS took the registration back"
            done.signal()
        }
        return done.wait(timeout: .now() + 0.7) == .success ? said : "macOS has the request and has not answered within 0.7 s"
    }
    /// One line into the root-owned log next to the record of restarts (the system log hides the helper's words).
    static func log(_ text: String) {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let line = "\(f.string(from: Date())) \(text)\n"
        NSLog("SoundmapHelper: %@", text)
        let url = URL(fileURLWithPath: "/Library/Application Support/Soundmap Helper/restart-log.txt")
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? Data(line.utf8).write(to: url) }
    }
    static func ifMisplaced() {
        // Round 5 (G4): only the job launchd started may do anything at all, also "give the registration back".
        // (The re-tester ran a copy of the helper from a folder named .Trash as a normal user: it took the INSTALLED
        // helper's registration away.) Any other start: one line, nothing touched, exit 64.
        guard HelperStart.isTheJob() else {
            FileHandle.standardError.write(Data((HelperStart.line + "\n").utf8))
            exit(HelperStart.exitCode)
        }
        let path = HelperPlace.currentPath() ?? ""
        let v = HelperPlace.verdict(path: path)
        guard v != .fine else { return }
        // Written down FIRST: taking the registration back ends this process (seen in the VM: macOS takes the job
        // out of launchd as part of it, and nothing after that call ran).
        log("started from \(path): \(v.why). Serving nothing; giving the registration back to macOS, taking the job out of launchd, and going.")
        let said = unregister()
        log("still here after that: \(said)")
        bootout()
        exit(0)
    }
}
Leave.ifMisplaced()

enum SoundServiceRestart {
    /// Root-owned (the helper runs as root): /Library/Application Support/Soundmap Helper/restarts.json
    static let stateURL = URL(fileURLWithPath: "/Library/Application Support/Soundmap Helper/restarts.json")

    /// The name of one process (empty: no such process).
    static func name(of pid: Int32) -> String {
        var buf = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buf, UInt32(buf.count)) > 0 else { return "" }
        return String(cString: buf)
    }

    /// E9: a signal to ONE process, and only ever to the sound service or the AirPlay helper (the name is looked at
    /// right before, so a process number that was given to another program in the meantime is never touched).
    /// true = sent, or that process is gone already.
    static func signal(_ pid: Int32, _ sig: Int32) -> Bool {
        let n = name(of: pid)
        if n.isEmpty { return true }
        guard n == RestartSequence.service || n == RestartSequence.airPlay, pid > 1 else { return false }
        return kill(pid, sig) == 0 || errno == ESRCH
    }

    /// E9: is that process frozen (stopped by SIGSTOP) right now? Read from the process table.
    static func isFrozen(_ pid: Int32) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        return info.pbi_status == 4   // SSTOP in <sys/proc.h>
    }

    /// The pids of the running processes with that name (read from the process table; asks nothing of them).
    static func pids(named name: String) -> Set<Int32> {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        var all = [pid_t](repeating: 0, count: Int(n) + 64)
        let got = proc_listallpids(&all, Int32(all.count * MemoryLayout<pid_t>.stride))
        guard got > 0 else { return [] }
        var out = Set<Int32>()
        var buf = [CChar](repeating: 0, count: 256)
        for pid in all.prefix(Int(got)) where pid > 0 {
            guard proc_name(pid, &buf, UInt32(buf.count)) > 0 else { continue }
            if String(cString: buf) == name { out.insert(pid) }
        }
        return out
    }

    /// What each restart did, step by step, with the time (root-owned, next to the record of restarts; the system
    /// log hides the helper's own words as "<private>"). The last 400 lines are kept.
    static let logURL = URL(fileURLWithPath: "/Library/Application Support/Soundmap Helper/restart-log.txt")
    static func note(_ line: String) {
        NSLog("SoundmapHelper: %@", line)
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        var lines = ((try? String(contentsOf: logURL, encoding: .utf8)) ?? "").split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        lines.append("\(f.string(from: Date())) \(line)")
        try? (lines.suffix(400).joined(separator: "\n") + "\n").write(to: logURL, atomically: true, encoding: .utf8)
    }

    /// Fix round 3 (B3, E9): the AirPlay helper is frozen (proven), the sound service restarted (proven gone, the new
    /// process waited for), then the frozen AirPlay helper is killed (proven gone): `RestartSequence`, which also
    /// says why. launchd starts both again. At most 10 s; every step is logged. `record`: see `RestartSequence.run`.
    static func run(record: () -> Bool) -> RestartSequence.Outcome {
        RestartSequence.run(RestartSequence.Steps(
            pids: { pids(named: $0) },
            signal: { signal($0, $1) },
            isFrozen: { isFrozen($0) },
            sleep: { Thread.sleep(forTimeInterval: $0) },
            uptime: { ProcessInfo.processInfo.systemUptime },
            log: { note($0) },
            noteFrozen: { Frozen.writeDown($0) },
            noteGone: { Frozen.strike($0) }), record: record)
    }
}

/// Fix round 4 (F3): the note of frozen AirPlay helpers and the clean-up after a helper that was ended mid-sequence.
/// Everything here runs under `HelperService.lock`, like the sequence itself, so the two never overlap.
enum Frozen {
    /// Root-owned, next to the record of restarts.
    static let noteURL = URL(fileURLWithPath: "/Library/Application Support/Soundmap Helper/frozen.json")
    static let me: (pid: Int32, start: Double) = { let p = getpid(); return (p, ProcFacts.of(p)?.start ?? 0) }()

    /// Before the sequence freezes them. false = not written (then nothing is frozen).
    static func writeDown(_ pids: Set<Int32>) -> Bool {
        var note = FrozenNote.load(from: noteURL)
        let now = Date()
        for pid in pids.sorted() {
            guard let f = ProcFacts.of(pid) else { continue }   // gone already: nothing to freeze, nothing to note
            note.entries.removeAll { $0.pid == pid }
            note.entries.append(FrozenNote.Entry(pid: pid, start: f.start, at: now, byPid: me.pid, byStart: me.start))
        }
        return note.save(to: noteURL)
    }

    /// After the sequence has seen them gone.
    static func strike(_ pids: Set<Int32>) {
        var note = FrozenNote.load(from: noteURL)
        let before = note.entries.count
        note.entries.removeAll { pids.contains($0.pid) }
        if note.entries.count != before { _ = note.save(to: noteURL) }
    }

    static var world: FrozenCleanup.World {
        FrozenCleanup.World(
            facts: { ProcFacts.of($0) },
            pids: { SoundServiceRestart.pids(named: $0) },
            kill: { SoundServiceRestart.signal($0, SIGKILL) },
            sleep: { Thread.sleep(forTimeInterval: $0) },
            uptime: { ProcessInfo.processInfo.systemUptime },
            now: { Date() },
            log: { SoundServiceRestart.note($0) })
    }

    /// One look (at every start, every 5 s, and the moment a line comes of age). Returns when to look next for a
    /// line that is waiting, if any.
    @discardableResult
    static func sweep() -> TimeInterval? {
        HelperService.lock.lock(); defer { HelperService.lock.unlock() }
        var note = FrozenNote.load(from: noteURL)
        let was = note
        let r = FrozenCleanup.sweep(&note, me: me.pid, world)
        if note != was, !note.save(to: noteURL) { SoundServiceRestart.note("frozen note: could not be written") }
        return r.nextLook
    }

    static let queue = DispatchQueue(label: "soundmap.helper.frozen", qos: .utility)
    static var timer: DispatchSourceTimer?
    /// Looks now, then every 5 s; a line that comes of age sooner gets its own look right then.
    static func startWatching() {
        queue.async {
            look()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 5, repeating: 5)
            t.setEventHandler { look() }
            t.resume()
            timer = t
        }
    }
    private static func look() {
        if let next = sweep(), next < 5 {
            queue.asyncAfter(deadline: .now() + next + 0.1) { _ = sweep() }
        }
    }
}

/// F3: the helper never ends in the middle of a sequence (see `HelperLifecycle`).
let lifecycle = HelperLifecycle(exit: { exit($0) })

final class HelperService: NSObject, SoundmapHelperProtocol {
    static let lock = NSLock()

    func restartAllowance(withReply reply: @escaping (Bool, Double, String) -> Void) {
        Self.lock.lock(); defer { Self.lock.unlock() }
        let now = Date()
        switch RestartLimiter.load(from: SoundServiceRestart.stateURL).verdict(now: now) {
        case .allowed: reply(true, 0, "")
        case .refused(let until, let tooSoon):
            reply(false, until.timeIntervalSince1970, RestartLimiter.reason(until: until, tooSoon: tooSoon, now: now))
        }
    }

    func restartSoundService(withReply reply: @escaping (Bool, String) -> Void) {
        Self.lock.lock(); defer { Self.lock.unlock() }
        // never on behalf of an app that is no longer there, or of an older copy of this helper's own file
        guard OwnBinary.stillMine() else {
            reply(false, "The repair helper belongs to a copy of Soundmap that is no longer there. Press Update helper in Sound Doctor.")
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { lifecycle.exitWhenIdle(0) }
            return
        }
        let now = Date()
        var limiter = RestartLimiter.load(from: SoundServiceRestart.stateURL)
        if case .refused(let until, let tooSoon) = limiter.verdict(now: now) {
            let why = RestartLimiter.reason(until: until, tooSoon: tooSoon, now: now)
            NSLog("SoundmapHelper: restart refused: \(why)")
            reply(false, why)
            return
        }
        // E9: the AirPlay helper is frozen first and PROVEN frozen; only then is the restart written down (if the time
        // cannot be kept, nothing more is done) and the sound service touched. An AirPlay helper that cannot be
        // frozen costs none of the three restarts a day, because nothing was restarted.
        // F3: from here to the end of the sequence this process does not exit, whoever asks (`lifecycle`)
        lifecycle.begin()
        let out = SoundServiceRestart.run(record: {
            limiter.record(now: now)
            guard limiter.save(to: SoundServiceRestart.stateURL) else {
                NSLog("SoundmapHelper: could not write \(SoundServiceRestart.stateURL.path); not restarting")
                return false
            }
            return true
        })
        let answer = RestartSequence.reply(for: out)
        reply(answer.ok, answer.line)
        if lifecycle.exitPending { SoundServiceRestart.note("asked to stop during the restart: finished it first, going now") }
        lifecycle.end()
    }
}

final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        // Every message on this connection must come from a process that satisfies our requirement
        // (our app's bundle ID, signed by our team). Anything else is dropped by the system.
        c.setCodeSigningRequirement(HelperIdentity.appRequirement)
        c.exportedInterface = NSXPCInterface(with: SoundmapHelperProtocol.self)
        c.exportedObject = HelperService()
        c.resume()
        return true
    }
}

/// Part 2 (4): a helper must not outlive its app. Version 2.0.2 could leave the helper running as root after
/// the app had been removed (launchd keeps a running job's process whatever happens to its files). This helper looks
/// every 30 s whether the file it was started from is still the same file. Another file (the app was replaced by
/// another copy): it exits, and launchd starts the helper of the copy that is there now the next time it is asked
/// for. No file, twice in a row (the app was removed): it also takes its own job out of launchd, then exits.
enum OwnBinary {
    static let path: String = {
        var buf = [CChar](repeating: 0, count: 4096)
        let n = proc_pidpath(getpid(), &buf, UInt32(buf.count))
        return n > 0 ? String(cString: buf) : (Bundle.main.executablePath ?? "")
    }()
    static func identity() -> (ino: UInt64, mtime: Int)? {
        var st = stat()
        guard !path.isEmpty, stat(path, &st) == 0 else { return nil }
        return (UInt64(st.st_ino), Int(st.st_mtimespec.tv_sec))
    }
    static let atStart = identity()
    static func stillMine() -> Bool {
        guard let a = atStart else { return true }   // could not be read at start: never exit on a guess
        guard let now = identity() else { return false }
        return now.ino == a.ino && now.mtime == a.mtime
    }
}
_ = OwnBinary.atStart
let ownBinaryWatch = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
ownBinaryWatch.schedule(deadline: .now() + 5, repeating: 5)
var ownBinaryMissing = 0
ownBinaryWatch.setEventHandler {
    // F4: the app was dragged to the Trash while this helper runs (its own path follows the file): no second look
    // needed, it is known where the file went. Not in the middle of a restart sequence; the next look does it then.
    if let now = HelperPlace.currentPath(), HelperPlace.inTrash(now), !lifecycle.inSequence {
        SoundServiceRestart.note("the app this helper belongs to was moved to the Trash; giving the registration back to macOS, taking the job out of launchd, and going")
        let said = Leave.unregister()
        Leave.log("still here after that: \(said)")
        Leave.bootout()
        lifecycle.exitWhenIdle(0)
        return
    }
    guard !OwnBinary.stillMine() else { ownBinaryMissing = 0; return }
    if OwnBinary.identity() != nil {
        // another file is there now: the app was replaced by another copy. launchd starts that copy's helper when
        // it is asked for; this one only has to go.
        NSLog("SoundmapHelper: the app this helper belongs to was replaced; exiting")
        // (F3: never in the middle of a restart sequence; exit code 0, so launchd does not start it again by itself)
        lifecycle.exitWhenIdle(0)
        return
    }
    // nothing is there: the app was removed (deleted outright). Looked at six times, 5 s apart (30 s), so an update that
    // deletes the app and puts the new copy in place is not taken for a removal. Then the helper takes its own job
    // out of launchd as well, so nothing of Soundmap stays loaded, and goes.
    ownBinaryMissing += 1
    guard ownBinaryMissing >= 6 else { return }
    // F3: never in the middle of a restart sequence (the next look, 30 s later, does it)
    guard !lifecycle.inSequence else { return }
    NSLog("SoundmapHelper: the app this helper belongs to is gone; unloading and exiting")
    Leave.bootout()
    lifecycle.exitWhenIdle(0)
}
ownBinaryWatch.resume()

// F3: asked to stop (launchd sends SIGTERM when the registration is taken away or replaced, and at shutdown): a
// restart sequence that is running is finished first (it is bounded at 10 s; launchd waits 20 s before it kills).
signal(SIGTERM, SIG_IGN)
let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: DispatchQueue.global(qos: .userInitiated))
termSource.setEventHandler {
    if lifecycle.exitWhenIdle(0) { SoundServiceRestart.note("asked to stop in the middle of a restart: finishing it first") }
}
termSource.resume()

// F3: what an earlier helper process left frozen is cleaned up now, and looked for every 5 s from here on.
Frozen.startWatching()

let delegate = ListenerDelegate()
let listener = NSXPCListener(machServiceName: HelperIdentity.machService)
listener.delegate = delegate
listener.resume()
NSLog("SoundmapHelper: listening on \(HelperIdentity.machService)")
RunLoop.main.run()

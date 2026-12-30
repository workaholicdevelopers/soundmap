import Darwin
import Foundation

// Fix round 4 (26 Dec), F3: a frozen AirPlay helper can never be left behind.
//
// The restart sequence (`RestartSequence`) freezes the AirPlay helper (SIGSTOP), restarts the sound service and then
// kills the frozen process. The re-tester ended Soundmap's root helper in the middle (kill -9 after 60 ms / 1 s, and
// "Update helper" landing mid-Repair): the AirPlay helper stayed frozen for minutes, 3 of 3, because nothing but the
// process that froze it knew about it.
//
// Now the helper WRITES DOWN what it is about to freeze, before it freezes it (`FrozenNote`, a root-owned file next
// to the record of restarts), and every start of the helper and a timer in it look at that note and at the process
// table (`FrozenCleanup.sweep`):
//   - a noted process that is gone (or whose number now belongs to another process): the line is removed;
//   - a noted process that is still the same process (same number AND same start time), still called like the
//     AirPlay helper and still stopped: killed (SIGKILL), proven gone, the line removed, one log line. This is done
//     when the note is older than 15 s (a sequence takes at most 10 s), or AT ONCE when the helper process that
//     wrote the note no longer exists (then nobody is left who would finish the job);
//   - independent of any note: a process of the system's own AirPlay helper program that is found stopped is
//     written into the note as "found stopped" and killed once it has stayed stopped for 15 s.
//
// Why killing a stopped AirPlay helper is safe: nobody stops that process on purpose. It is a background service
// without a terminal, macOS itself never freezes it with SIGSTOP (sleep and App Nap do not use the stopped state),
// and System Integrity Protection keeps debuggers off it. A stopped one does nothing for anybody: AirPlay does not
// work while it is stopped and launchd starts no second one beside it. Killing it is what every Repair does anyway,
// and launchd starts a fresh one the moment it is needed. Letting it CONTINUE instead would be the harmful choice:
// it would register its driver twice with the new sound service (the doubling of 23 Dec).
//
// Everything here works on a process table that is handed in, so it is tested on the host with a made-up one.

/// What the process table says about one process.
public struct ProcFacts: Equatable, Sendable {
    public var name: String
    /// when the process started (seconds since 1970, with its microseconds): tells a process from a later one that
    /// was given the same number
    public var start: Double
    /// stopped by SIGSTOP right now
    public var stopped: Bool
    /// the program file, when it can be read
    public var path: String?
    public init(name: String, start: Double, stopped: Bool, path: String? = nil) { self.name = name; self.start = start; self.stopped = stopped; self.path = path }

    /// The real thing, from the kernel's process table (asks nothing of the process itself).
    public static func of(_ pid: Int32) -> ProcFacts? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        var nameBuf = [CChar](repeating: 0, count: 256)
        let name = proc_name(pid, &nameBuf, UInt32(nameBuf.count)) > 0 ? String(cString: nameBuf) : ""
        var pathBuf = [CChar](repeating: 0, count: 4096)
        let path = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count)) > 0 ? String(cString: pathBuf) : nil
        return ProcFacts(name: name, start: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6,
                         stopped: info.pbi_status == 4 /* SSTOP in <sys/proc.h> */, path: path)
    }
}

/// The helper's note of the processes it froze: `/Library/Application Support/Soundmap Helper/frozen.json`.
public struct FrozenNote: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var pid: Int32
        /// start time of that process
        public var start: Double
        /// when it was frozen (or first found stopped)
        public var at: Date
        /// the helper process that froze it (0 = nobody of ours: it was found stopped)
        public var byPid: Int32
        public var byStart: Double
        public init(pid: Int32, start: Double, at: Date, byPid: Int32, byStart: Double) {
            self.pid = pid; self.start = start; self.at = at; self.byPid = byPid; self.byStart = byStart
        }
    }
    public var entries: [Entry] = []
    public init(entries: [Entry] = []) { self.entries = entries }

    /// Never more lines than this (the AirPlay helper is one process; look-alikes of a normal user are a handful).
    public static let mostEntries = 64

    /// A file that is missing or cannot be read is an empty note: the "found stopped" rule still finds what is there.
    public static func load(from url: URL) -> FrozenNote {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber, size.intValue <= 1 << 20,
              let d = try? Data(contentsOf: url), let n = try? JSONDecoder().decode(FrozenNote.self, from: d) else { return FrozenNote() }
        return FrozenNote(entries: Array(n.entries.filter { $0.pid > 1 && $0.start.isFinite }.prefix(mostEntries)))
    }

    /// Written so that only its owner can change it (run as root: root's own, like the record of restarts).
    /// An empty note removes the file. false = it could not be written.
    public func save(to url: URL) -> Bool {
        let fm = FileManager.default
        if entries.isEmpty {
            if fm.fileExists(atPath: url.path) { return (try? fm.removeItem(at: url)) != nil }
            return true
        }
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            try JSONEncoder().encode(self).write(to: url, options: .atomic)
            var attrs: [FileAttributeKey: Any] = [.posixPermissions: 0o644]
            if getuid() == 0 { attrs[.ownerAccountID] = 0; attrs[.groupOwnerAccountID] = 0 }
            try fm.setAttributes(attrs, ofItemAtPath: url.path)
            return true
        } catch { return false }
    }
}

public enum FrozenCleanup {
    /// A note older than this is acted on whoever wrote it (a sequence takes at most 10 s).
    public static let age: TimeInterval = 15
    /// The most a kill is waited for.
    public static let goneWait: TimeInterval = 2
    public static let look: TimeInterval = 0.05
    /// The helper's own name (the writer of a note must still be this to count as alive).
    public static let helperName = "SoundmapHelper"
    /// Where the system's own AirPlay helper lives. The "found stopped" rule only ever touches a process whose
    /// program file is under one of these (never a normal user's look-alike of the same name).
    public static let systemFolders = ["/usr/libexec/", "/System/Library/"]

    public struct World {
        public var facts: (Int32) -> ProcFacts?
        /// the process numbers of the running processes of that name
        public var pids: (String) -> Set<Int32>
        /// SIGKILL to one process; true = sent, or it is gone already
        public var kill: (Int32) -> Bool
        public var sleep: (TimeInterval) -> Void
        /// a clock that only goes forward, in seconds
        public var uptime: () -> TimeInterval
        public var now: () -> Date
        public var log: (String) -> Void
        public init(facts: @escaping (Int32) -> ProcFacts?, pids: @escaping (String) -> Set<Int32>, kill: @escaping (Int32) -> Bool,
                    sleep: @escaping (TimeInterval) -> Void, uptime: @escaping () -> TimeInterval, now: @escaping () -> Date,
                    log: @escaping (String) -> Void) {
            self.facts = facts; self.pids = pids; self.kill = kill; self.sleep = sleep; self.uptime = uptime; self.now = now; self.log = log
        }
    }

    public struct Report: Equatable, Sendable {
        /// frozen AirPlay helpers that were killed and are gone
        public var killed: [Int32] = []
        /// killed, but still there after the wait (the line stays; the next look tries again)
        public var notGone: [Int32] = []
        /// lines removed because their process is gone, is another process now, or runs again
        public var removed: [Int32] = []
        /// stopped AirPlay helpers found without a line (written down now)
        public var found: [Int32] = []
        /// lines that stay for a later look
        public var waiting: [Int32] = []
        /// how long until the next line comes of age (nil = nothing waits)
        public var nextLook: TimeInterval?
        public var changed: Bool { !(killed.isEmpty && removed.isEmpty && found.isEmpty) }
    }

    /// Is the helper process that wrote this line still there? (same number, same start time, still our helper)
    static func writerAlive(_ e: FrozenNote.Entry, _ w: World) -> Bool {
        guard e.byPid > 1, let f = w.facts(e.byPid) else { return false }
        return abs(f.start - e.byStart) < 0.001 && f.name == helperName
    }

    /// One look at the note and the process table. `me`: this helper process (a line it wrote itself is never
    /// taken for an orphan). The caller holds the helper's lock, so no sequence of THIS process is in flight.
    public static func sweep(_ note: inout FrozenNote, me: Int32 = getpid(), _ w: World) -> Report {
        var r = Report()
        let now = w.now()
        var keep: [FrozenNote.Entry] = []
        for e in note.entries {
            let old = { () -> Bool in let a = now.timeIntervalSince(e.at); return a >= age || a < 0 }()
            guard let f = w.facts(e.pid), abs(f.start - e.start) < 0.001, f.name == RestartSequence.airPlay else {
                r.removed.append(e.pid)
                w.log("frozen note: process \(e.pid) is gone; line removed")
                continue
            }
            guard f.stopped else {
                // written down but not (or no longer) stopped: a sequence that is just about to freeze it, or someone
                // let it run again. Nothing to kill; the line goes once it is old.
                if old { r.removed.append(e.pid); w.log("frozen note: process \(e.pid) is not stopped; line removed") } else { keep.append(e); r.waiting.append(e.pid) }
                continue
            }
            // still the same process, still frozen
            let orphan = e.byPid != 0 && e.byPid != me && !writerAlive(e, w)
            guard old || orphan else { keep.append(e); r.waiting.append(e.pid); continue }
            _ = w.kill(e.pid)
            let end = w.uptime() + goneWait
            var gone = false
            while true {
                if w.facts(e.pid).map({ abs($0.start - e.start) >= 0.001 }) ?? true { gone = true; break }
                if w.uptime() + look > end { break }
                w.sleep(look)
            }
            let why = e.byPid == 0 ? "it was found stopped and stayed stopped for \(Int(age)) s"
                : orphan ? "the helper process that froze it (\(e.byPid)) is gone" : "it was frozen more than \(Int(age)) s ago"
            if gone {
                r.killed.append(e.pid)
                w.log("frozen note: killed the frozen AirPlay helper \(e.pid) (\(why)); it is gone")
            } else {
                r.notGone.append(e.pid); keep.append(e)
                w.log("frozen note: the frozen AirPlay helper \(e.pid) was killed (\(why)) but is STILL THERE; trying again at the next look")
            }
        }
        // independent of the note: the system's AirPlay helper, stopped, with no line → written down, killed in 15 s
        let known = Set(keep.map(\.pid))
        for pid in w.pids(RestartSequence.airPlay).subtracting(known).sorted() where keep.count < FrozenNote.mostEntries {
            guard let f = w.facts(pid), f.stopped, f.name == RestartSequence.airPlay,
                  let path = f.path, systemFolders.contains(where: { path.hasPrefix($0) }) else { continue }
            keep.append(FrozenNote.Entry(pid: pid, start: f.start, at: now, byPid: 0, byStart: 0))
            r.found.append(pid); r.waiting.append(pid)
            w.log("frozen note: found the AirPlay helper \(pid) stopped (nobody of ours froze it); written down")
        }
        note.entries = keep
        r.nextLook = keep.map { max(0, age - now.timeIntervalSince($0.at)) }.min()
        return r
    }
}

/// Fix round 4 (F3): the helper never ends in the middle of a restart sequence. Asked to stop (SIGTERM from launchd
/// when its registration is taken away or replaced, or its own "my app is gone" watch), it finishes the sequence
/// first (at most 10 s) and exits then.
public final class HelperLifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = 0
    private var pending: Int32?
    private let exitNow: (Int32) -> Void
    /// How long after the last sequence ended the exit happens (the reply to the app goes out first).
    public var settle: TimeInterval = 0.3
    public init(exit: @escaping (Int32) -> Void) { exitNow = exit }

    /// A restart sequence starts / has ended.
    public func begin() { lock.lock(); busy += 1; lock.unlock() }
    public func end() {
        lock.lock()
        busy = max(0, busy - 1)
        let go = busy == 0 ? pending : nil
        lock.unlock()
        if let go { leave(go) }
    }
    public var inSequence: Bool { lock.lock(); defer { lock.unlock() }; return busy > 0 }
    public var exitPending: Bool { lock.lock(); defer { lock.unlock() }; return pending != nil }

    /// Exit now when no sequence runs; otherwise as soon as the running one has ended. Returns true when it had to wait.
    @discardableResult
    public func exitWhenIdle(_ code: Int32 = 0) -> Bool {
        lock.lock()
        if busy > 0 { if pending == nil { pending = code }; lock.unlock(); return true }
        lock.unlock()
        exitNow(code)
        return false
    }

    private func leave(_ code: Int32) {
        if settle <= 0 { exitNow(code); return }
        DispatchQueue.global().asyncAfter(deadline: .now() + settle) { [exitNow] in exitNow(code) }
    }
}

/// Fix round 4 (F3): what the person reads when the helper gave no answer to "restart the sound service" (it was
/// ended in the middle, or could not be reached). The app knocks on the helper's door once more (that starts a fresh
/// helper, which cleans up what the old one left frozen), looks at the process table, and says what is true now.
public enum UnfinishedRepair {
    public static let mark = "The repair helper stopped in the middle of the restart."
    /// What became of the sound service (found in the VM: ended 60 ms in, the helper had already told the sound
    /// service to stop; a moment later there was no sound-service process at all, and macOS started one 8 s later).
    public enum Service: Equatable, Sendable {
        /// the same process as before the Repair
        case untouched
        /// another process than before
        case restarted
        /// no sound-service process right now: it was stopped, macOS starts it again by itself
        case starting

        public init(before: Date?, now: Date?) {
            self = now == nil ? .starting : (now == before ? .untouched : .restarted)
        }
    }

    /// - helperBack: the helper answered the second knock
    /// - airPlayStopped: an AirPlay helper process is still in the stopped state
    public static func line(helperBack: Bool, airPlayStopped: Bool, service state: Service) -> String {
        let serviceRestarted = state != .untouched
        let service = state == .restarted ? "The sound service did restart."
            : state == .starting ? "The sound service was stopped, and macOS is starting it again." : "The sound service was not restarted."
        if airPlayStopped {
            // (this line carries `RestartSequence.airPlayMark`, so no further Repair is offered)
            return "\(mark) \(service) One thing is left: \(RestartSequence.airPlayMark) is still stopped"
                + (helperBack ? ": the helper ends it within 20 seconds. If AirPlay does not come back, restart the Mac."
                              : " and the helper could not be started again. Restart the Mac.")
        }
        if helperBack { return "\(mark) Soundmap started it again and it cleaned up after itself. \(service)" }
        if serviceRestarted { return "\(mark) \(service) The helper could not be started again; if sound is wrong, restart the Mac." }
        return "The repair helper could not be reached, so nothing was restarted."
    }
    /// A line of this kind (History then shows it as it is, without "Repair was not run").
    public static func isUnfinished(_ line: String) -> Bool { line.hasPrefix(mark) }
    public static func line(helperBack: Bool, airPlayStopped: Bool, serviceRestarted: Bool) -> String {
        line(helperBack: helperBack, airPlayStopped: airPlayStopped, service: serviceRestarted ? .restarted : .untouched)
    }
}

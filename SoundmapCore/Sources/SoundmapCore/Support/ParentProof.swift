import CryptoKit
import Darwin
import Foundation
import Security

/// Fix round 4 (26 Dec), F4: how a second process of Soundmap (`--guardian`, `--helper replace`) knows that the
/// running Soundmap app really started it.
///
/// Round 3 compared program paths: "my parent runs the same file as I do". The re-tester got past it with three
/// lines: fork, let the PARENT turn itself into Soundmap (exec `Soundmap --uninstall`), let the child exec the
/// command. A parent's identity alone can never be the proof, because any process can become Soundmap after it has
/// already made its children. (Tried here too: the kernel's "who is at the other end of this socket" follows the
/// process number, so it names the parent as what it has BECOME, not as what it was when it made the socket.)
///
/// So the parent has to answer for THIS child, at a moment when it provably is Soundmap:
///   1. the app makes a socket pair and gives one end to the child as its standard input (`makeChannel`);
///   2. the child first checks that its parent, now, passes Soundmap's code-signing requirement (bundle identifier
///      and team). From here on that process runs Soundmap's code and nothing else;
///   3. only then does the child make up 32 random bytes and send them; the app answers with a hash of them and of
///      what the child is for;
///   4. the child takes the answer only if the kernel says that the process which last wrote at the other end of the
///      socket is its parent (`LOCAL_PEERPID` follows the last read or write).
/// A stranger who holds a copy of the other end can write the right answer, but then the kernel names the stranger,
/// not the parent. A parent that became Soundmap by exec runs Soundmap's code, and Soundmap's code only ever answers
/// on sockets it made itself, for children it started itself.
///
/// Round 5 (26 Dec), G3. The second re-tester got past that too (`vm/ppbypass.c`): the stranger makes the socket,
/// gives its end to a signed Soundmap that is started SUSPENDED as the child's parent, reads the question itself,
/// writes all of the answer but its last byte (nothing in the answer is secret), and lets the suspended Soundmap
/// print its own first line onto the socket: one time in 256 that line's first letter is the missing byte, and the
/// kernel names the parent as the last writer. `--helper replace` ran after 1 s, `--guardian` after 10 s.
/// Three things close it:
///   a. BEFORE any question is sent, the kernel must name the parent as the other end, by audit token, and that
///      token must pass the signing requirement (a socket a stranger made names the stranger: measured, the token
///      and the process number at the other end are the maker's until somebody else writes);
///   b. the question is asked three times, each with fresh random bytes and its own answer, and after each answer
///      the kernel must name the parent again. A stranger can at best let the parent's own output supply the last
///      byte of ONE answer; what follows in that output is then read as the next answer and is wrong;
///   c. `--guardian` only ever guards its own parent.
/// It still rests on what the kernel says about a socket, not on a secret (Soundmap has no place to keep one that
/// another program of the same person could not read), so it is written down as hardening, with what a stranger
/// gains if it is passed after all: see SPEC R12.
public enum ParentProof {
    public static let nonceBytes = 32
    /// G3: how many times the question is asked.
    public static let rounds = 3
    /// How long the child waits for the answer, and the app for the question.
    public static let childWait: TimeInterval = 3
    public static let parentWait: TimeInterval = 20

    static func answer(_ nonce: Data, purpose: String, round: Int) -> Data {
        Data(SHA256.hash(data: nonce + Data("soundmap-started-this:\(purpose):\(round)".utf8)))
    }

    private static func setTimeout(_ fd: Int32, _ seconds: TimeInterval) {
        var tv = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - Double(Int(seconds))) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }
    private static func readAll(_ fd: Int32, _ n: Int) -> Data? {
        var out = Data(); var buf = [UInt8](repeating: 0, count: n)
        while out.count < n {
            let r = read(fd, &buf, n - out.count)
            if r <= 0 { if r < 0 && errno == EINTR { continue }; return nil }
            out.append(buf, count: r)
        }
        return out
    }
    private static func writeAll(_ fd: Int32, _ d: Data) -> Bool {
        var sent = 0
        return d.withUnsafeBytes { raw -> Bool in
            while sent < d.count {
                let r = write(fd, raw.baseAddress! + sent, d.count - sent)
                if r <= 0 { if r < 0 && errno == EINTR { continue }; return false }
                sent += r
            }
            return true
        }
    }

    // MARK: the app's side

    /// A channel for one child. Returns the end to hand to the child as its standard input; the other end is
    /// answered once, on a thread of its own, and closed.
    public static func makeChannel(purpose: String) -> FileHandle? {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return nil }
        let mine = fds[0]
        _ = fcntl(mine, F_SETFD, FD_CLOEXEC)
        setTimeout(mine, parentWait)
        let t = Thread {
            defer { close(mine) }
            for round in 0..<rounds {
                guard let nonce = readAll(mine, nonceBytes), writeAll(mine, answer(nonce, purpose: purpose, round: round)) else { return }
            }
            // (kept open a moment more: the child reads the answer, then asks the kernel who wrote it)
            Thread.sleep(forTimeInterval: 2)
        }
        t.name = "soundmap.parent-proof"
        t.start()
        return FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
    }

    // MARK: the child's side

    /// Does the process pass Soundmap's code-signing requirement right now?
    public static func isSignedSoundmap(_ pid: pid_t) -> Bool {
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess, let code else { return false }
        var req: SecRequirement?
        guard SecRequirementCreateWithString(HelperIdentity.appRequirement as CFString, [], &req) == errSecSuccess, let req else { return false }
        return SecCodeCheckValidity(code, [], req) == errSecSuccess
    }

    /// The process that last read or wrote at the other end of this socket, as the kernel has it (nil: not a socket).
    public static func peer(of fd: Int32) -> pid_t? {
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) == 0, pid > 0 else { return nil }
        return pid
    }

    /// G3: the audit token of the process at the other end of this socket, as the kernel has it now.
    public static func peerToken(of fd: Int32) -> audit_token_t? {
        var token = audit_token_t()
        var len = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, 0x006 /* LOCAL_PEERTOKEN */, &token, &len) == 0 else { return nil }
        return token
    }
    /// G3: is the process at the other end of this socket `parent`, and does it pass Soundmap's signing requirement?
    /// Asked by audit token (the kernel's own name for one run of one program), not by process number or path.
    public static func peerIsSignedSoundmap(fd: Int32, parent: pid_t) -> Bool {
        guard var token = peerToken(of: fd), pid_t(token.val.5) == parent else { return false }
        let data = Data(bytes: &token, count: MemoryLayout<audit_token_t>.size)
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: data] as CFDictionary, [], &code) == errSecSuccess, let code else { return false }
        var req: SecRequirement?
        guard SecRequirementCreateWithString(HelperIdentity.appRequirement as CFString, [], &req) == errSecSuccess, let req else { return false }
        return SecCodeCheckValidity(code, [], req) == errSecSuccess
    }

    /// The child's check. `fd`: the inherited end (standard input). `parent`: who must have answered. `isSoundmap`:
    /// the signing check (tests hand in their own; nil = the real one, by the audit token of the socket's other end).
    public static func parentVouches(purpose: String, fd: Int32 = 0, parent: pid_t = getppid(),
                                     isSoundmap: ((pid_t) -> Bool)? = nil) -> Bool {
        // launchd is nobody's Soundmap; a pipe or a file is no proof; and (G3 a) the other end of the socket must be
        // the parent BEFORE anything is sent: a socket that somebody else made names its maker
        guard parent > 1, peer(of: fd) == parent else { return false }
        guard isSoundmap?(parent) ?? peerIsSignedSoundmap(fd: fd, parent: parent) else { return false }
        setTimeout(fd, childWait)
        for round in 0..<rounds {                                       // (G3 b)
            var nonce = Data(count: nonceBytes)
            guard nonce.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, nonceBytes, $0.baseAddress!) }) == errSecSuccess else { return false }
            guard writeAll(fd, nonce), let got = readAll(fd, SHA256.byteCount) else { return false }
            guard got == answer(nonce, purpose: purpose, round: round) else { return false }
            guard peer(of: fd) == parent else { return false }          // and it was the parent that wrote it
        }
        return true
    }
}

/// Fix round 4 (F4): only one copy of Soundmap runs for a person. The running app holds a lock on a file in its
/// settings folder for as long as it lives (the kernel lets go of it when the process ends, however it ends); a
/// second copy cannot take it and exits at once, before it makes an engine.
public enum SingleInstance {
    public static var lockURL: URL { SettingsStore().folder.appendingPathComponent(".running.lock") }
    private static var held: Int32 = -1

    /// true = this process is the one copy now (or the lock could not even be tried: never block a start on a guess).
    public static func acquire(at url: URL = lockURL) -> Bool {
        if held >= 0 { return true }
        // (a settings folder that is itself a link: nothing is made or opened behind it; the look at the process list
        // in main.swift still keeps a second copy from starting)
        if SettingsStore.isLink(url.deletingLastPathComponent()) { return true }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Round 5 (the re-tester's LOW 8): the lock file as a symbolic link to another file made Soundmap write its
        // process number over that file at start (over its own settings.json, when the link pointed there). Nothing
        // is ever WRITTEN to the lock file now (the lock is the kernel's, not the file's content), a link is never
        // followed, and a link in its place is taken away (the link itself, not what it points to).
        var fd = open(url.path, O_RDONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        if fd < 0, errno == ELOOP {
            unlink(url.path)
            fd = open(url.path, O_RDONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        }
        guard fd >= 0 else { return true }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            held = fd
            return true
        }
        let busy = errno == EWOULDBLOCK
        close(fd)
        return !busy
    }

    /// Is some process holding the lock right now? (tests, and the uninstall's "is a copy still running")
    public static func isHeld(at url: URL = lockURL) -> Bool {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
        return errno == EWOULDBLOCK
    }

    /// Lets go (tests).
    public static func release() { if held >= 0 { flock(held, LOCK_UN); close(held); held = -1 } }
}

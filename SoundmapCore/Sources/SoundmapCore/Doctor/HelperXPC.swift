import Foundation

/// The privileged helper's XPC interface: one command and one question.
@objc(SoundmapHelperProtocol)
public protocol SoundmapHelperProtocol {
    /// Restarts the Mac's sound service (and the AirPlay helper with it, see Helper/main.swift). Refused, in plain
    /// words, when the last restart was less than 10 minutes ago or there were 3 in the last 24 hours.
    func restartSoundService(withReply reply: @escaping (Bool, String) -> Void)
    /// May the sound service be restarted now? (allowed, seconds since 1970 when it is allowed again or 0, reason)
    func restartAllowance(withReply reply: @escaping (Bool, Double, String) -> Void)
}

public enum HelperIdentity {
    public static let machService = "com.workaholicdevelopers.soundmap.helper"
    public static let plistName = "com.workaholicdevelopers.soundmap.helper.plist"
    // A local build must supply its own signing team to use the optional helper.
    // Leave this placeholder unchanged for builds that only mix audio.
    public static let teamID = "UNCONFIGURED"
    public static let appBundleID = "com.workaholicdevelopers.soundmap"
    public static let helperBundleID = "com.workaholicdevelopers.soundmap.helper"
    /// The helper only talks to our signed app.
    public static let appRequirement = "identifier \"\(appBundleID)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""
    /// The app only talks to our signed helper.
    public static let helperRequirement = "identifier \"\(helperBundleID)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""
}

/// App-side client of the helper.
public final class HelperClient {
    public init() {}

    private func connect(timeout: TimeInterval, failed: @escaping (String) -> Void) -> (SoundmapHelperProtocol, () -> Bool)? {
        let conn = NSXPCConnection(machServiceName: HelperIdentity.machService, options: .privileged)
        conn.remoteObjectInterface = NSXPCInterface(with: SoundmapHelperProtocol.self)
        if #available(macOS 13.0, *) { conn.setCodeSigningRequirement(HelperIdentity.helperRequirement) }
        let lock = NSLock()
        var finished = false
        /// true the first time only; closes the connection
        let finishOnce: () -> Bool = {
            lock.lock(); defer { lock.unlock() }
            if finished { return false }
            finished = true
            conn.invalidationHandler = nil; conn.interruptionHandler = nil
            conn.invalidate()
            return true
        }
        let fail: (String) -> Void = { msg in if finishOnce() { DispatchQueue.main.async { failed(msg) } } }
        conn.invalidationHandler = { fail("The helper connection closed.") }
        conn.interruptionHandler = { fail("The helper stopped unexpectedly.") }
        conn.resume()
        let proxy = conn.remoteObjectProxyWithErrorHandler { err in fail("Helper not reachable: \(err.localizedDescription)") }
        guard let helper = proxy as? SoundmapHelperProtocol else { fail("Helper interface mismatch."); return nil }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { fail("The helper did not answer in \(Int(timeout)) s.") }
        return (helper, finishOnce)
    }

    /// `completion` on the main queue.
    public func restartSoundService(timeout: TimeInterval = 15, completion: @escaping (Bool, String) -> Void) {
        guard let (helper, done) = connect(timeout: timeout, failed: { completion(false, $0) }) else { return }
        helper.restartSoundService { ok, msg in if done() { DispatchQueue.main.async { completion(ok, msg) } } }
    }

    /// What came of asking the helper for a restart.
    public enum RestartAnswer: Equatable, Sendable {
        /// the helper answered: (the sound service restarted, its line)
        case answered(Bool, String)
        /// no answer: the connection broke, the helper ended, or it could not be reached (fix round 4, F3)
        case broke(String)
    }

    /// The same as `restartSoundService`, but a helper that gave no answer is told apart from one that said no.
    /// `completion` on the main queue.
    public func restart(timeout: TimeInterval = 15, completion: @escaping (RestartAnswer) -> Void) {
        guard let (helper, done) = connect(timeout: timeout, failed: { completion(.broke($0)) }) else { return }
        helper.restartSoundService { ok, msg in if done() { DispatchQueue.main.async { completion(.answered(ok, msg)) } } }
    }

    /// Fix round 4 (F3): comes back when the helper is not in the middle of a restart (its one question waits for
    /// the same lock as a restart, which takes at most 10 s), or when it cannot be asked at all. Used before the
    /// helper's registration is taken away or replaced, by whichever process does that. `completion` on the main
    /// queue: true = the helper answered.
    public func whenIdle(timeout: TimeInterval = 12, completion: @escaping (Bool) -> Void) {
        restartAllowance(timeout: timeout) { completion($0 != nil) }
    }

    /// `completion` on the main queue; nil when the helper could not be asked.
    public func restartAllowance(timeout: TimeInterval = 5, completion: @escaping (RepairAllowance?) -> Void) {
        guard let (helper, done) = connect(timeout: timeout, failed: { _ in completion(nil) }) else { return }
        helper.restartAllowance { allowed, until, reason in
            if done() {
                DispatchQueue.main.async {
                    let free = until > 0 ? Date(timeIntervalSince1970: until) : nil
                    // B6: the helper runs as root and writes the time its own way ("14:32"); the person reads it
                    // the way their Mac is set
                    completion(RepairAllowance(allowed: allowed, until: free, reason: RestartLimiter.inPersonTime(reason, until: free, now: Date())))
                }
            }
        }
    }
}

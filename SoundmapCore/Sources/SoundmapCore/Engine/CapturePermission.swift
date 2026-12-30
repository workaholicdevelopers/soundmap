import Foundation

/// Whether macOS lets Soundmap hear other apps ("System Audio Recording").
public enum CapturePermission: Equatable, Sendable {
    case granted, denied, notAsked, unknown
}

/// Asks macOS directly instead of guessing from silence: silence only means nothing is playing.
public enum CapturePermissionCheck {
    private typealias PreflightFn = @convention(c) (CFString, CFDictionary?) -> Int
    private static let preflightFn: PreflightFn? = {
        guard let h = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW),
              let s = dlsym(h, "TCCAccessPreflight") else { return nil }
        return unsafeBitCast(s, to: PreflightFn.self)
    }()

    private static let lock = NSLock()
    nonisolated(unsafe) private static var fresh: CapturePermission?
    nonisolated(unsafe) private static var freshAt = Date.distantPast
    nonisolated(unsafe) private static var freshRunning = false

    /// The answer to use. macOS does not refresh the answer inside a process that asked while it runs, so while
    /// this process still sees "not asked" a fresh copy of Soundmap (`Soundmap --permission`) is asked in the
    /// background, at most every 2 s.
    public static func current() -> CapturePermission {
        let p = preflight()
        guard p == .notAsked, Bundle.main.bundleIdentifier == AppGrouper.soundmapBundleID,
              let exe = Bundle.main.executablePath else { return p }
        lock.lock(); defer { lock.unlock() }
        if !freshRunning && Date().timeIntervalSince(freshAt) > 2 {
            freshRunning = true
            DispatchQueue.global(qos: .utility).async {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: exe)
                task.arguments = ["--permission"]
                let pipe = Pipe(); task.standardOutput = pipe; task.standardError = FileHandle.nullDevice
                var answer: CapturePermission?
                if (try? task.run()) != nil {
                    let deadline = Date().addingTimeInterval(3)
                    while task.isRunning && Date() < deadline { usleep(20_000) }
                    if task.isRunning { task.terminate() }
                    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    answer = out.contains(": granted") ? .granted : out.contains(": denied") ? .denied : out.contains(": notAsked") ? .notAsked : nil
                }
                lock.lock(); fresh = answer; freshAt = Date(); freshRunning = false; lock.unlock()
            }
        }
        return fresh ?? p
    }

    /// 0 = allowed, 1 = denied, anything else = not decided yet. `.unknown` if the check itself is unavailable.
    public static func preflight() -> CapturePermission {
        guard let f = preflightFn else { return .unknown }
        switch f("kTCCServiceAudioCapture" as CFString, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .notAsked
        }
    }
}

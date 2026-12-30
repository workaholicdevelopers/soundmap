import Foundation
#if canImport(AppKit)
import AppKit
#endif

/// Facts about running processes that the grouper needs (faked in tests).
public protocol ProcessInfoProviding {
    /// The process macOS holds responsible for `pid` (e.g. Safari for a WebKit web-content process).
    func responsiblePID(for pid: Int32) -> Int32?
    func bundleID(forPID pid: Int32) -> String?
    func appName(forBundleID bundleID: String) -> String?
    func processName(forPID pid: Int32) -> String?
    /// Bundle IDs of running regular (Dock) apps.
    func runningAppBundleIDs() -> [String]
    /// false: there is no such process any more (it exited after the sound service listed it).
    func processExists(_ pid: Int32) -> Bool
}
public extension ProcessInfoProviding {
    func processExists(_ pid: Int32) -> Bool { true }
}

/// Groups Core Audio process objects into apps the user recognises.
public struct AppGrouper {
    public var info: ProcessInfoProviding
    public var ownPID: Int32
    /// Other copies of Soundmap (a second instance, test helpers) are never tapped either.
    public var ownBundleID: String
    public static let soundmapBundleID = "com.workaholicdevelopers.soundmap"
    public init(info: ProcessInfoProviding, ownPID: Int32 = ProcessInfo.processInfo.processIdentifier, ownBundleID: String = AppGrouper.soundmapBundleID) {
        self.info = info; self.ownPID = ownPID; self.ownBundleID = ownBundleID
    }

    /// Helper bundle-ID suffixes stripped to find the parent app.
    static let helperSuffixes = [".helper.renderer", ".helper.plugin", ".helper.gpu", ".helper.alerts", ".helper", ".Helper",
                                 ".WebContent", ".GPU", ".Networking", ".framework.AudioComponentRegistrar"]
    /// Processes that are part of macOS itself and never shown as an "app".
    static let ignoredBundleIDs: Set<String> = ["com.apple.audio.coreaudiod", "com.apple.CoreSpeech", "com.apple.siri.embeddedspeech",
                                                 "com.apple.controlcenter", "com.apple.audio.AudioComponentRegistrar"]

    public func groupKey(for p: AudioProcess, running: [String]) -> String? {
        if p.pid == ownPID { return nil }
        if let rp = info.responsiblePID(for: p.pid), rp != p.pid, rp > 1 {
            if rp == ownPID { return nil }
            if let b = info.bundleID(forPID: rp), !b.isEmpty { return b == ownBundleID ? nil : b }
        } else if p.pid > 0, !info.processExists(p.pid) {
            // Round 3 (E7): a process that exited between the sound service's list and this look has no responsible
            // app any more. It used to fall through to its own bundle (or "pid:NNN") and became an app of its own:
            // in the replay of 23 Dec a Terminal child now and then showed up as a second app, and Soundmap tried to
            // build a route for a process that was gone. A process that is gone belongs to no app.
            return nil
        }
        var bundle = p.bundleID.isEmpty ? (info.bundleID(forPID: p.pid) ?? "") : p.bundleID
        if bundle == ownBundleID { return nil }
        if bundle.isEmpty {
            return p.pid > 0 ? "pid:\(p.pid)" : nil
        }
        if Self.ignoredBundleIDs.contains(bundle) { return nil }
        if running.contains(bundle) { return bundle }
        // Strip helper suffixes: com.google.Chrome.helper.renderer -> com.google.Chrome
        var changed = true
        while changed {
            changed = false
            for s in Self.helperSuffixes where bundle.hasSuffix(s) {
                bundle = String(bundle.dropLast(s.count)); changed = true
            }
        }
        if running.contains(bundle) { return bundle }
        // Longest running-app bundle ID that prefixes this one.
        if let parent = running.filter({ bundle.hasPrefix($0 + ".") }).max(by: { $0.count < $1.count }) { return parent }
        // WebKit helpers without a responsible process: Safari when it runs.
        if bundle.hasPrefix("com.apple.WebKit"), running.contains("com.apple.Safari") { return "com.apple.Safari" }
        return bundle
    }

    public func group(_ processes: [AudioProcess]) -> [AppAudio] {
        let running = info.runningAppBundleIDs()
        var byKey: [String: AppAudio] = [:]
        var order: [String] = []
        for p in processes {
            guard let key = groupKey(for: p, running: running) else { continue }
            if var a = byKey[key] {
                a.pids.append(p.pid); a.processObjectIDs.append(p.id); a.isPlaying = a.isPlaying || p.isRunningOutput
                if p.isRunningOutput { a.playingObjectIDs.append(p.id) }
                byKey[key] = a
            } else {
                let name: String
                if key.hasPrefix("pid:") { name = info.processName(forPID: p.pid) ?? key }
                else { name = info.appName(forBundleID: key) ?? Self.fallbackName(key) }
                byKey[key] = AppAudio(bundleID: key, name: name, pids: [p.pid], processObjectIDs: [p.id], isPlaying: p.isRunningOutput,
                                      playingObjectIDs: p.isRunningOutput ? [p.id] : [])
                order.append(key)
            }
        }
        var result = order.compactMap { byKey[$0] }
        // Same-named apps (two afplay processes, two builds of one app) get told apart by process number
        let counts = Dictionary(grouping: result, by: \.name).mapValues(\.count)
        for i in result.indices where (counts[result[i].name] ?? 0) > 1 {
            result[i].name += " · \(result[i].pids.min() ?? 0)"
        }
        return result
    }

    static func fallbackName(_ bundleID: String) -> String {
        let last = bundleID.split(separator: ".").last.map(String.init) ?? bundleID
        return last.prefix(1).uppercased() + last.dropFirst()
    }
}

#if canImport(AppKit)
/// Real process facts from NSWorkspace / libproc.
public final class SystemProcessInfo: ProcessInfoProviding {
    private typealias RespFn = @convention(c) (pid_t) -> pid_t
    private let respFn: RespFn? = {
        guard let h = dlopen(nil, RTLD_NOW), let s = dlsym(h, "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(s, to: RespFn.self)
    }()
    private var nameCache: [String: String] = [:]

    public init() {}

    public func responsiblePID(for pid: Int32) -> Int32? {
        guard let f = respFn, pid > 0 else { return nil }
        let r = f(pid)
        return r > 0 ? r : nil
    }

    public func bundleID(forPID pid: Int32) -> String? {
        NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    public func processExists(_ pid: Int32) -> Bool {
        // Read from the process table. A process that is on its way out (exiting, or gone and not collected yet)
        // counts as gone: macOS no longer says which app it belonged to. When the table cannot be read for it
        // (another user's process), a signal that does nothing tells whether it is there.
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size {
            return info.pbi_status != 5 /* SZOMB */ && info.pbi_flags & 4 /* PROC_FLAG_INEXIT */ == 0
        }
        if errno == ESRCH { return false }
        return kill(pid, 0) == 0 || errno != ESRCH
    }

    public func appName(forBundleID bundleID: String) -> String? {
        if let n = nameCache[bundleID] { return n }
        var name = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName
        if name == nil, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        if let name { nameCache[bundleID] = name }
        return name
    }

    public func processName(forPID pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 256)
        return proc_name(pid, &buf, 256) > 0 ? String(cString: buf) : nil
    }

    public func runningAppBundleIDs() -> [String] {
        NSWorkspace.shared.runningApplications.compactMap { $0.activationPolicy == .regular ? $0.bundleIdentifier : nil }
    }
}
#endif

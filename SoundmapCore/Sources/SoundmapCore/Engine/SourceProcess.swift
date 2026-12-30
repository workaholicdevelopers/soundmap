import Darwin
import Foundation

/// What the kernel says about the processes behind an app's sound (round 4, R4-1).
///
/// Core Audio keeps reporting kAudioProcessPropertyIsRunningOutput = 1 for a process that was stopped with SIGSTOP
/// (and, at times, for a paused Safari for a few seconds), so on its own that flag cannot tell the watchdog that an
/// app is silent because it is not running. A process is taken as stopped when the kernel has it in the stopped
/// state, or when it has used no CPU time at all for a second: a process that plays sound always does.
public enum SourceProcess {
    /// true when the kernel has the process in the stopped state (SIGSTOP, SIGTSTP, a debugger).
    public static func isStopped(pid: pid_t) -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return false }
        return Int32(info.kp_proc.p_stat) == SSTOP
    }

    /// User + system CPU time of the process in Mach absolute time units (0 when it cannot be read).
    public static func cpuTime(pid: pid_t) -> UInt64 {
        var ru = rusage_info_v2()
        let r = withUnsafeMutablePointer(to: &ru) { p in
            proc_pid_rusage(pid, RUSAGE_INFO_V2, UnsafeMutableRawPointer(p).assumingMemoryBound(to: rusage_info_t?.self))
        }
        return r == 0 ? ru.ri_user_time &+ ru.ri_system_time : 0
    }

    /// Follows the processes of one app over time: `update` is called a few times a second.
    public struct Tracker: Sendable {
        /// how long a process may use no CPU at all before it counts as stopped
        public static let stillFor: TimeInterval = 1.0
        private var cpu: UInt64 = 0
        private var cpuChangedAt: Date?
        public private(set) var stopped = false
        public init() {}

        /// `allStopped`: every process is in the kernel's stopped state. `cpu`: their summed CPU time.
        /// Returns whether the app counts as stopped now.
        @discardableResult
        public mutating func update(allStopped: Bool, cpu: UInt64, at now: Date) -> Bool {
            if cpuChangedAt == nil || cpu != self.cpu { self.cpu = cpu; cpuChangedAt = now }
            let still = cpu != 0 && now.timeIntervalSince(cpuChangedAt!) >= Self.stillFor
            stopped = allStopped || still
            return stopped
        }
    }
}

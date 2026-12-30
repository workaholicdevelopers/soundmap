import Darwin
import Foundation

/// Fix round 3 (E6): WHICH process the Mac's sound service is. Every tap, aggregate and IO proc of ours is a number
/// that only means something inside one sound-service process. When that process is replaced (someone restarted it,
/// it crashed, the person pressed Repair) the same number may be nothing, or SOMEONE ELSE'S device: a person's own
/// Multi-Output Device, for one. Asking the new process to destroy "our" number would then destroy theirs.
///
/// Found in the VM (27.2, the sound service killed with live routes): the engine was told about the new process about
/// half a second after it happened, and in that half second the watchdog had already "released" two aggregates by
/// their old numbers. So every object now remembers the sound-service process it was made in, and looks, right before
/// any call that destroys by number, whether that process is still the one. If not, the numbers are forgotten and
/// nothing is asked.
///
/// Read from the kernel's process table only (process number and the moment the process started): no question to
/// the sound service, no signal, nothing that can wait.
public struct ServiceIdentity: Equatable, Sendable {
    public var pid: Int32
    /// the moment the process started, in microseconds (a process number can be given out again; this cannot)
    public var started: Int64
    public init(pid: Int32, started: Int64) { self.pid = pid; self.started = started }

    public static let processName = "coreaudiod"

    /// The sound-service process of this moment (nil: there is none, or the table could not be read).
    public static func current() -> ServiceIdentity? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        let stride = MemoryLayout<kinfo_proc>.stride
        let capacity = size / stride + 64
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
        size = capacity * stride
        guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return nil }
        var best: ServiceIdentity?
        for i in 0..<min(capacity, size / stride) where name(of: procs[i]) == processName && alive(procs[i]) {
            let id = ServiceIdentity(pid: procs[i].kp_proc.p_pid, started: startTime(procs[i]))
            // (should there ever be two, the younger one is the one that answers)
            if best == nil || id.started > best!.started { best = id }
        }
        return best
    }

    /// Is the sound service still THIS process? One look at one entry of the process table.
    public func isStillTheService() -> Bool {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &kp, &size, nil, 0) == 0, size >= MemoryLayout<kinfo_proc>.stride else { return false }
        return kp.kp_proc.p_pid == pid && Self.alive(kp) && Self.name(of: kp) == Self.processName && Self.startTime(kp) == started
    }

    private static func name(of kp: kinfo_proc) -> String {
        var comm = kp.kp_proc.p_comm
        let length = MemoryLayout.size(ofValue: comm)
        return withUnsafePointer(to: &comm) { $0.withMemoryRebound(to: CChar.self, capacity: length) { String(cString: $0) } }
    }
    private static func startTime(_ kp: kinfo_proc) -> Int64 {
        Int64(kp.kp_proc.p_un.__p_starttime.tv_sec) * 1_000_000 + Int64(kp.kp_proc.p_un.__p_starttime.tv_usec)
    }
    /// (5 = SZOMB: gone, not collected yet)
    private static func alive(_ kp: kinfo_proc) -> Bool { kp.kp_proc.p_stat != 5 }
}

/// What an object of ours does with its numbers when it is asked to go.
public enum NumbersVerdict: Equatable, Sendable {
    /// the sound service is the process they were made in: destroy them
    case destroy
    /// it is another process (or none): forget them, ask nothing
    case forget

    /// `madeIn`: the sound-service process the object was made in (nil: it could not be told then; as before, destroy).
    public static func of(madeIn: ServiceIdentity?, stillThere: (ServiceIdentity) -> Bool = { $0.isStillTheService() }) -> NumbersVerdict {
        guard let madeIn else { return .destroy }
        return stillThere(madeIn) ? .destroy : .forget
    }
}

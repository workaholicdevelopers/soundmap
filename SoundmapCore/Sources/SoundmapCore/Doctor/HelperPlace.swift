import Darwin
import Foundation
import Security

/// Fix round 4 (26 Dec), F4: the root helper only works from inside a real, installed Soundmap.
///
/// The re-tester dragged Soundmap to the Trash and restarted the Mac: the helper's launchd job was back, and a knock
/// from any program made macOS start the helper as root from `~/.Trash/…/SoundmapHelper`, where it stayed running.
/// Now the helper looks at where its own file is before it does anything else, at every start:
///   - inside a Trash folder (a path part `.Trash` or `.Trashes`), or
///   - not at `<Something>.app/Contents/MacOS/SoundmapHelper`, or
///   - in an app whose main program is not a Soundmap that passes the code-signing requirement
/// → it takes its own job out of launchd, writes one line to its log, and exits. It never listens there.
public enum HelperPlace {
    public enum Verdict: Equatable, Sendable {
        case fine
        /// the app was moved to the Trash
        case inTrash
        /// the helper's file is not inside an app bundle at all
        case notInAnApp
        /// the app it sits in is not a signed Soundmap
        case notSoundmap

        /// Why the helper goes, for its log.
        public var why: String {
            switch self {
            case .fine: return ""
            case .inTrash: return "its app is in the Trash"
            case .notInAnApp: return "its file is not inside an app"
            case .notSoundmap: return "the app around it is not a signed Soundmap"
            }
        }
    }

    public static let helperName = "SoundmapHelper"
    public static let appProgramName = "Soundmap"

    public static func inTrash(_ path: String) -> Bool {
        path.split(separator: "/").contains { $0 == ".Trash" || $0 == ".Trashes" }
    }

    /// `<X>.app` for a helper at `<X>.app/Contents/MacOS/SoundmapHelper`; nil for any other shape.
    public static func bundle(of path: String) -> URL? {
        let parts = (path as NSString).standardizingPath.split(separator: "/").map(String.init)
        guard parts.count >= 4, parts[parts.count - 1] == helperName, parts[parts.count - 2] == "MacOS",
              parts[parts.count - 3] == "Contents", parts[parts.count - 4].hasSuffix(".app") else { return nil }
        return URL(fileURLWithPath: "/" + parts.dropLast(3).joined(separator: "/"), isDirectory: true)
    }

    /// Does the app's main program pass Soundmap's code-signing requirement (bundle identifier and team)? The seal
    /// of the main program is checked, not every file of the app (that would take a second at every start).
    public static func isSignedSoundmap(_ bundle: URL) -> Bool {
        let program = bundle.appendingPathComponent("Contents/MacOS/\(appProgramName)")
        guard FileManager.default.fileExists(atPath: program.path) else { return false }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code else { return false }
        var req: SecRequirement?
        guard SecRequirementCreateWithString(HelperIdentity.appRequirement as CFString, [], &req) == errSecSuccess, let req else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSDoNotValidateResources), req) == errSecSuccess
    }

    public static func verdict(path: String, isSoundmap: (URL) -> Bool = HelperPlace.isSignedSoundmap) -> Verdict {
        if inTrash(path) { return .inTrash }
        guard let b = bundle(of: path) else { return .notInAnApp }
        return isSoundmap(b) ? .fine : .notSoundmap
    }

    /// Where a process's program file is NOW (it follows the file when the app is moved, e.g. to the Trash).
    public static func currentPath(of pid: pid_t = getpid()) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        return n > 0 ? String(cString: buf) : nil
    }
}

/// Fix round 5 (26 Dec), G4: WHO started the helper's program.
///
/// The second re-tester: any program of the person could take the installed helper's registration away, without a
/// password: copy the app into a folder named `.Trash`, run the copy's helper by hand. The copy saw "I am in the
/// Trash" and gave the registration back to macOS, which works for a normal user and from any signed copy. Run by
/// hand in place, the helper's program stayed running as that user, listening to nothing it could own.
///
/// The helper's program now does its work, and its "I am in the wrong place" leave, ONLY as the job launchd started:
/// it runs as root, its parent is launchd, and launchd named the job for it (`XPC_SERVICE_NAME` is the helper's
/// label). Started any other way (by hand, by a stranger, as the person, with sudo) it prints one line, touches
/// nothing, and exits with 64.
public enum HelperStart {
    public static let exitCode: Int32 = 64
    public static let line = "SoundmapHelper is started by macOS for Soundmap and does nothing when started by hand."
    public static func isTheJob(uid: uid_t = getuid(), parent: pid_t = getppid(),
                                serviceName: String? = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"],
                                label: String = HelperIdentity.machService) -> Bool {
        uid == 0 && parent == 1 && serviceName == label
    }
}

/// Fix round 4 (F4): the other processes of Soundmap that run for this person (the app, its guardian, a second
/// copy, also one that runs from the Trash). Uninstalling ends them; a new copy does not start beside one.
public enum SoundmapProcesses {
    public struct One: Equatable, Sendable {
        public var pid: pid_t
        /// the process that started it
        public var parent: pid_t
        public var path: String
        /// how many words its command line has (1 = the app itself; more = a tool form like `--guardian 123`)
        public var argc: Int
        public var isApp: Bool { argc <= 1 }
    }

    /// A program file that is Soundmap's main program inside an app bundle.
    public static func isAppProgram(_ path: String) -> Bool { path.hasSuffix(".app/Contents/MacOS/\(HelperPlace.appProgramName)") }

    /// How many words the command line of a process has (nil: cannot be read; another person's process).
    public static func argc(of pid: pid_t) -> Int? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size >= 4 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size >= 4 else { return nil }
        return Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
    }

    /// Every other process of this person whose program is a Soundmap app's main program.
    public static func others(than me: pid_t = getpid()) -> [One] {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        var all = [pid_t](repeating: 0, count: Int(n) + 64)
        let got = proc_listallpids(&all, Int32(all.count * MemoryLayout<pid_t>.stride))
        guard got > 0 else { return [] }
        var out: [One] = []
        for pid in all.prefix(Int(got)) where pid > 1 && pid != me {
            guard let path = HelperPlace.currentPath(of: pid), isAppProgram(path), let argc = argc(of: pid) else { continue }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            let parent = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? pid_t(info.pbi_ppid) : 0
            out.append(One(pid: pid, parent: parent, path: path, argc: argc))
        }
        return out.sorted { $0.pid < $1.pid }
    }
}

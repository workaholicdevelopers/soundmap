import Darwin
import Foundation

/// Fix round 3 (25 Dec), B4: the hidden commands and test hooks of the app work only on a Mac that was set up for
/// testing.
///
/// The tester found `Soundmap --helper repair|install|replace|uninstall|login`, `--uninstall`, `--set-default`,
/// `--set-rate`, `--test-output`, `--post-cmd-key` and the rest in the Release binary without any switch: any program
/// of the person could run them (one moves the app to the Trash, one changes the Mac's main output, one restarts the
/// sound service within the helper's limit).
///
/// The switch is a FILE ONLY ROOT CAN MAKE: `/Library/Application Support/Soundmap Helper/testing`. A normal person
/// never has it (it takes `sudo`); a test VM gets it with two commands:
///
///     sudo mkdir -p "/Library/Application Support/Soundmap Helper"
///     sudo touch "/Library/Application Support/Soundmap Helper/testing"
///
/// The same Release binary that is offered to people can therefore still be driven in a VM. A Debug build has the
/// switch on always (it never leaves the developer's Mac).
///
/// With the switch off, `main.swift`
///   - refuses every test command (`refused(_:)` names them all) with one line and exit code 64;
///   - takes every `SOUNDMAP_…` environment variable away before anything reads it, except the harmless ones in
///     `harmlessEnvironment` (so `SOUNDMAP_TEST_HOOKS`, `SOUNDMAP_NO_ENGINE`, `SOUNDMAP_WATCHDOG` … do nothing);
///   - runs `--helper replace` and `--guardian` only when Soundmap itself started them (they are how the "Update
///     helper" button and the crash guard work; fix round 4: proven by `ParentProof`, no longer by comparing program
///     paths), and asks before `--uninstall` does anything;
///   - (fix round 4) with or without the switch: a command line with anything Soundmap does not know starts nothing.
public enum TestSwitch {
    public static let path = "/Library/Application Support/Soundmap Helper/testing"

    /// Set once by `main.swift`, before anything else runs. False until then (and in the helper).
    public private(set) static var on = false
    public static func set(_ v: Bool) { on = v }

    /// What the file system says about one path (lstat: a link is not followed).
    public struct FileFacts: Equatable, Sendable {
        public var owner: uid_t
        /// S_IFMT bits
        public var kind: mode_t
        /// permission bits
        public var mode: mode_t
        public init(owner: uid_t, kind: mode_t, mode: mode_t) { self.owner = owner; self.kind = kind; self.mode = mode }
        public var isRegularFile: Bool { kind == S_IFREG }
        public var isFolder: Bool { kind == S_IFDIR }
        public var writableByOthers: Bool { mode & (S_IWGRP | S_IWOTH) != 0 }
    }

    public static func facts(_ path: String) -> FileFacts? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return FileFacts(owner: st.st_uid, kind: st.st_mode & S_IFMT, mode: st.st_mode & 0o7777)
    }

    /// Is the switch file there, and could only root have put it there? A plain file owned by root that nobody else
    /// can write, in a folder owned by root that nobody else can write. Not a link.
    public static func fileSaysOn(path: String = TestSwitch.path, facts: (String) -> FileFacts? = TestSwitch.facts) -> Bool {
        guard let f = facts(path), f.isRegularFile, f.owner == 0, !f.writableByOthers else { return false }
        let folder = (path as NSString).deletingLastPathComponent
        guard let d = facts(folder), d.isFolder, d.owner == 0, !d.writableByOthers else { return false }
        return true
    }

    /// `debugBuild` comes from the app target (`#if DEBUG` in main.swift).
    public static func decide(debugBuild: Bool, path: String = TestSwitch.path, facts: (String) -> FileFacts? = TestSwitch.facts) -> Bool {
        debugBuild || fileSaysOn(path: path, facts: facts)
    }

    // MARK: the command line

    /// Commands for tests only: refused while the switch is off.
    public static let testOnly: Set<String> = [
        "--engine-test", "--bench-space", "--post-cmd-key", "--test-query", "--test-output", "--test-route", "--test-break",
        "--tap-experiment", "--tap-exp2", "--make-multi", "--mic-experiment", "--set-default", "--set-input", "--set-rate",
        "--monitor", "--permission", "--processes", "--devices",
    ]
    /// `--helper <what>`: all of them are for tests, except `replace` when Soundmap itself runs it.
    public static let helperCommands: Set<String> = ["status", "install", "repair", "allowance", "login", "replace-as-app", "replace", "uninstall"]
    /// Commands the app starts itself as a second process: they run only when the process that started them is this
    /// same Soundmap (or the switch is on).
    public static let ownOnly: Set<String> = ["--guardian"]
    /// Asks the person first (the switch on: no question, for the VM scripts).
    public static let asksFirst: Set<String> = ["--uninstall"]
    /// Every flag `main.swift` knows. (A test reads main.swift and fails if it knows one that is not listed here.)
    public static var known: Set<String> { testOnly.union(ownOnly).union(asksFirst).union(["--helper"]) }

    public enum Verdict: Equatable, Sendable {
        /// nothing special on the command line, or everything on it is allowed: go on
        case run
        /// a test command while the switch is off, or something Soundmap does not know: say `line`, exit 64, do nothing
        case refuse(flag: String, line: String)
        /// `--uninstall` while the switch is off: ask the person first
        case ask(flag: String)
    }

    public static func refusedLine(_ flag: String) -> String {
        "Soundmap: \(flag) is a test command. It is switched off on this Mac."
    }
    public static func unknownLine(_ arg: String) -> String {
        "Soundmap: \(SettingsLimits.name(arg, max: 60)) is not something Soundmap understands. Nothing was started."
    }

    /// Fix round 4 (F4): the first argument on the command line that Soundmap does not know (nil = it knows them
    /// all). The re-tester started second full copies of the app with `--Helper repair`, `-helper repair` and
    /// `--helper=repair`: none is a command, so each was taken for a plain start. Now a start with anything unknown
    /// is no start at all. Known: the commands in `known` and the words that belong to them, and the settings macOS
    /// itself may put on a command line (`-NSSomething value`, `-AppleSomething value`, `-psn_…`).
    public static func unknownArgument(_ arguments: [String]) -> String? {
        let args = Array(arguments.dropFirst())
        var afterCommand = false, defaultsValue = false
        for a in args {
            if a.hasPrefix("-NS") || a.hasPrefix("-Apple") { defaultsValue = true; continue }
            if a.hasPrefix("-psn_") { continue }
            if a.hasPrefix("-") {
                guard known.contains(a) else { return a }
                afterCommand = true; defaultsValue = false
                continue
            }
            // a plain word: the value of a macOS setting, or a word that belongs to a command before it
            if defaultsValue { defaultsValue = false; continue }
            if !afterCommand { return a }
        }
        return nil
    }

    /// What to do with this command line. `vouched`: did the running Soundmap app itself start this process, for
    /// this purpose ("guardian", "helper-replace")? Asked only when it matters (`ParentProof.parentVouches`).
    public static func verdict(arguments: [String], on: Bool, vouched: (String) -> Bool) -> Verdict {
        // (F4) with or without the switch: something Soundmap does not know is never a reason to start anything
        if let bad = unknownArgument(arguments) { return .refuse(flag: bad, line: unknownLine(bad)) }
        if on { return .run }
        let args = Array(arguments.dropFirst())
        for (i, a) in args.enumerated() {
            if testOnly.contains(a) { return .refuse(flag: a, line: refusedLine(a)) }
            if ownOnly.contains(a), !vouched(String(a.dropFirst(2))) { return .refuse(flag: a, line: refusedLine(a)) }
            if a == "--helper" {
                let what = i + 1 < args.count ? args[i + 1] : ""
                if what == "replace", vouched("helper-replace") { continue }
                return .refuse(flag: "--helper \(what)".trimmingCharacters(in: .whitespaces), line: refusedLine("--helper \(what)".trimmingCharacters(in: .whitespaces)))
            }
        }
        if let a = args.first(where: { asksFirst.contains($0) }) { return .ask(flag: a) }
        return .run
    }

    /// The same with a plain yes or no (tests of round 3).
    public static func verdict(arguments: [String], on: Bool, startedBySoundmap: Bool) -> Verdict {
        verdict(arguments: arguments, on: on, vouched: { _ in startedBySoundmap })
    }

    // MARK: the environment

    /// `SOUNDMAP_…` variables that change nothing a person could not do with a click: kept when the switch is off.
    public static let harmlessEnvironment: Set<String> = ["SOUNDMAP_VERBOSE", "SOUNDMAP_OPEN_STUDIO", "SOUNDMAP_OPEN_PANEL", "SOUNDMAP_ONBOARDING"]

    /// The variables to take away while the switch is off.
    public static func variablesToRemove(from environment: [String: String], on: Bool) -> [String] {
        guard !on else { return [] }
        return environment.keys.filter { $0.hasPrefix("SOUNDMAP_") && !harmlessEnvironment.contains($0) }.sorted()
    }

    /// Takes them out of this process's environment. Returns what was removed.
    @discardableResult
    public static func scrubEnvironment(on: Bool) -> [String] {
        let gone = variablesToRemove(from: ProcessInfo.processInfo.environment, on: on)
        for k in gone { unsetenv(k) }
        return gone
    }
}

/// The words of the uninstall question (Settings › Uninstall Soundmap, and `--uninstall` typed by hand).
public enum UninstallWords {
    public static let title = "Uninstall Soundmap?"
    public static let detail = "Every app plays normally again. Soundmap quits, the repair helper and the login item are removed, and Soundmap goes to the Trash. Your settings stay on this Mac (Library › Application Support › Soundmap) in case you install it again. \(keptFolder)"
    /// The row in Settings. (Round 3 said "Dragging the app to the Trash by hand leaves the helper behind". Fix round
    /// 4, F4: the helper now notices within seconds that its app is in the Trash and removes itself for good; the
    /// button is still the tidy way, because it also lets go of every app's sound and removes the login item first.)
    public static let settingsRow = "Quits Soundmap, lets go of every app, removes the repair helper and the login item, and moves Soundmap to the Trash. If you drag the app to the Trash yourself instead, quit Soundmap first; the repair helper then removes itself within a few seconds."
    /// Fix round 4 (F4): the one thing that stays on purpose, in one plain line.
    public static let keptFolder = "One small folder stays on purpose, /Library/Application Support/Soundmap Helper: it holds the record of sound-service restarts, so that removing Soundmap and installing it again cannot be used to get round the limit of three restarts a day."
    public static let confirm = "Uninstall"
}

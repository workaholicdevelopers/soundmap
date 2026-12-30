import AppKit
import SoundmapCore
import SoundmapUI

let args = CommandLine.arguments

// Fix round 3 (25 Dec), B4: the hidden commands below and the SOUNDMAP_… test hooks work only on a Mac that was set
// up for testing: a Debug build, or a file only root can make (`TestSwitch.path`; SoundmapCore `TestSwitch` says
// how a tester makes it in a VM). On everybody else's Mac a test command prints one line and does nothing, the test
// variables are taken out of the environment before anything reads them, `--uninstall` asks first, and the two
// commands Soundmap starts itself (`--guardian`, `--helper replace`) run only when Soundmap started them.
// Fix round 4 (26 Dec), F4: "Soundmap started them" is proven by the running app itself (`ParentProof`: an
// inherited socket on which the app, checked to be signed Soundmap, answers a fresh question), no longer by
// comparing program paths; a command line with anything Soundmap does not know starts nothing (exit 64); and only
// one copy of the app runs (`SingleInstance`, further down).
#if DEBUG
let debugBuild = true
#else
let debugBuild = false
#endif
TestSwitch.set(TestSwitch.decide(debugBuild: debugBuild))
if !TestSwitch.on { TestSwitch.scrubEnvironment(on: false) }
if case .refuse(_, let line) = TestSwitch.verdict(arguments: args, on: TestSwitch.on, vouched: { ParentProof.parentVouches(purpose: $0) }) {
    print(line); fflush(stdout)
    exit(64)
}

/// Fix round 24 Dec (D2): nothing that talks to the Mac's sound service runs on a main thread, not even in the
/// hidden test tools and the guardian (which have no window). Their work runs on a thread of its own; the main thread
/// only keeps its run loop going.
func offMain(_ body: @escaping () -> Void) -> Never {
    let t = Thread { body(); exit(0) }
    t.stackSize = 8 << 20
    t.name = "soundmap.tool"
    t.start()
    while true { RunLoop.main.run(until: .distantFuture) }
}

if let i = args.firstIndex(of: "--engine-test"), i + 1 < args.count {
    offMain { EngineHarness.run(specPath: args[i + 1]) }
}

if let i = args.firstIndex(of: "--bench-space") { SpaceBench.run(seconds: i + 1 < args.count ? Double(args[i + 1]) ?? 20 : 20) }

if let i = args.firstIndex(of: "--guardian"), i + 1 < args.count {
    let watched = pid_t(args[i + 1]) ?? 0
    // round 5 (G3 c): a guardian only ever guards the Soundmap that started it (with the test switch on, tests may
    // name another process)
    guard TestSwitch.on || watched == getppid() else {
        print("Soundmap: --guardian only guards the Soundmap that started it. Nothing was started."); exit(64)
    }
    offMain { Guardian.run(parent: watched) }
}

if args.contains("--uninstall") {
    // the VM form of Settings › Uninstall Soundmap: removes the helper and the login item, moves the app to the Trash
    MainActor.assumeIsolated {
        if !TestSwitch.on {
            // B4: typed (or run by some program) on a Mac that is not a test Mac: the same question as the Settings
            // button, and Cancel is the button Return presses. Nothing is removed without the person's yes.
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = UninstallWords.title
            alert.informativeText = UninstallWords.detail
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: UninstallWords.confirm)
            app.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertSecondButtonReturn else { print("uninstall: cancelled, nothing was removed"); exit(0) }
        }
        // F4: a Soundmap that is running (and its guardian, and any second copy) quits first, letting go of every
        // app's sound; then the helper and the login item are removed and the app goes to the Trash
        Uninstaller.run(moveToTrash: true, quitOthers: true) { o in
            print("uninstall: " + o.lines.joined(separator: "; ") + (o.clean ? "" : " — " + Uninstaller.Outcome.whatToDo)); fflush(stdout)
            exit(o.clean ? 0 : 7)
        }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 45) { print("uninstall: timed out"); exit(4) }
    while true { RunLoop.main.run(until: .distantFuture) }
}

if let i = args.firstIndex(of: "--helper"), i + 1 < args.count {
    MainActor.assumeIsolated { HelperCLI.run(args[i + 1]) }
}

if let i = args.firstIndex(of: "--post-cmd-key"), i + 1 < args.count {
    TestCLI.postCommandKey(args[i + 1], delay: i + 2 < args.count ? Double(args[i + 2]) ?? 0 : 0)
}
if let i = args.firstIndex(of: "--test-query") { TestCLI.testQuery(what: i + 1 < args.count ? args[i + 1] : "state") }
if let i = args.firstIndex(of: "--test-output"), i + 1 < args.count { offMain { TestCLI.testOutput(seconds: Double(args[i + 1]) ?? 60) } }
if let i = args.firstIndex(of: "--test-route"), i + 2 < args.count { TestCLI.testRoute(app: args[i + 1], uid: args[i + 2]) }
if let i = args.firstIndex(of: "--test-break"), i + 2 < args.count { TestCLI.testBreak(app: args[i + 1], how: args[i + 2]) }
if let i = args.firstIndex(of: "--tap-experiment"), i + 2 < args.count { offMain { TestCLI.tapExperiment(pid: Int32(args[i + 1]) ?? 0, out: args[i + 2]) } }
if let i = args.firstIndex(of: "--tap-exp2"), i + 4 < args.count { offMain { TapExperiment2.run(pid: Int32(args[i + 1]) ?? 0, variant: args[i + 2], teardown: args[i + 3], out: args[i + 4]) } }
if let i = args.firstIndex(of: "--make-multi"), i + 1 < args.count { offMain { TestCLI.makeMulti(seconds: Double(args[i + 1]) ?? 60) } }
if let i = args.firstIndex(of: "--mic-experiment"), i + 2 < args.count { offMain { TestCLI.micExperiment(pid: Int32(args[i + 1]) ?? 0, variant: args[i + 2]) } }
if let i = args.firstIndex(of: "--set-default"), i + 1 < args.count { offMain { TestCLI.setDefault(args[i + 1]) } }
if let i = args.firstIndex(of: "--set-input"), i + 1 < args.count { offMain { TestCLI.setInput(args[i + 1]) } }
if let i = args.firstIndex(of: "--set-rate"), i + 2 < args.count { offMain { TestCLI.setRate(args[i + 1], Double(args[i + 2]) ?? 48_000) } }
if let i = args.firstIndex(of: "--monitor"), i + 4 < args.count {
    offMain {
        TestCLI.monitor(seconds: Double(args[i + 1]) ?? 60, out: args[i + 2], uids: args[i + 3].split(separator: ",").map(String.init),
                        freqs: args[i + 4].split(separator: ",").compactMap { Double($0) },
                        windowMs: i + 5 < args.count ? Double(args[i + 5]) ?? 100 : 100)
    }
}
if args.contains("--permission") { print("System Audio Recording: \(CapturePermissionCheck.preflight())"); exit(0) }
if args.contains("--processes") {
    offMain {
        for p in CoreAudioSystem().processes() where p.isRunningOutput || p.isRunningInput {
            print("pid \(p.pid) \(p.bundleID.isEmpty ? "(no bundle)" : p.bundleID) out=\(p.isRunningOutput) in=\(p.isRunningInput)")
        }
    }
}
if args.contains("--devices") {
    offMain {
        let sys = CoreAudioSystem()
        for d in sys.devices() {
            let mute = d.inputChannels > 0 ? " inputMute=\(sys.inputMute(uid: d.uid).map { "\($0)" } ?? "n/a")" : ""
            print("\(d.uid) | \(d.name) | out=\(d.outputChannels) in=\(d.inputChannels) | \(d.transport.label) | hwVolume=\(d.hasHardwareVolume)\(mute)")
        }
        print("default input: \(sys.defaultInputUID() ?? "none")")
    }
}

// F4: only one copy of Soundmap runs. A second one (started with `open -n`, from another folder, by a program) goes
// at once, before it makes an engine or opens a port. The lock is this build's own; a copy of an older build that is
// still running holds none, so the list of running apps is looked at as well.
let otherCopies = SoundmapProcesses.others().filter(\.isApp)
guard SingleInstance.acquire(), otherCopies.isEmpty else {
    print("Soundmap is already running\(otherCopies.first.map { " (process \($0.pid))" } ?? ""). This copy did not start."); fflush(stdout)
    exit(64)
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.run()

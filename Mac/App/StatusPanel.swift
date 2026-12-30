import AppKit
import Carbon.HIToolbox
import ServiceManagement
import SoundmapCore
import SoundmapUI
import SwiftUI

/// The menu-bar panel: a borderless floating panel under the status item (glass card, 400 pt wide).
@MainActor
final class StatusPanel: NSPanel {
    private var monitor: Any?
    private let host: NSHostingView<AnyView>
    private let metrics = PanelMetrics()
    /// Top-left corner under the menu bar icon; kept when the content grows or shrinks.
    private var anchor: NSPoint?

    init(content: AnyView) {
        host = NSHostingView(rootView: AnyView(PanelShell(content: content, metrics: metrics).themed()))
        super.init(contentRect: NSRect(x: 0, y: 0, width: 400, height: 600), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .statusBar
        backgroundColor = .clear
        isOpaque = false
        // The window server draws the shadow around the rounded card's shape. (A SwiftUI shadow inside the window
        // was cut off at the window edge — a hard rectangular box — and left lines behind after closing.)
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        contentView = host
        isReleasedWhenClosed = false
        NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: self, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let a = self.anchor, self.isVisible else { return }
                if abs(self.frame.maxY - a.y) > 0.5 || abs(self.frame.minX - a.x) > 0.5 { self.setFrameTopLeftPoint(a) }
                self.invalidateShadow()
            }
        }
    }

    override var canBecomeKey: Bool { true }

    func show(below button: NSStatusBarButton) {
        guard let bw = button.window else { return }
        let b = bw.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = bw.screen ?? NSScreen.main
        // the panel never runs past the bottom of the screen: "Playing now" scrolls instead
        metrics.maxHeight = (screen?.visibleFrame.height ?? 900) - 16
        metrics.visible = true
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        var x = b.midX - size.width / 2
        if let vf = screen?.visibleFrame { x = min(max(vf.minX + 8, x), vf.maxX - size.width - 8) }
        setContentSize(NSSize(width: size.width, height: min(size.height, metrics.maxHeight)))
        anchor = NSPoint(x: x, y: b.minY - 4)
        setFrameTopLeftPoint(anchor!)
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        invalidateShadow()
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    override func resignKey() {
        super.resignKey()
        close()
    }

    override func close() {
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        metrics.visible = false
        super.close()
    }
}

@Observable final class PanelMetrics {
    var maxHeight: CGFloat = 900
    /// meters only move while the panel is open
    var visible = false
}

/// Glass card around the panel content; grows with content, its app list scrolls when tall.
struct PanelShell: View {
    @Environment(\.palette) var p
    var content: AnyView
    var metrics: PanelMetrics
    var body: some View {
        content
            .environment(\.panelMaxHeight, metrics.maxHeight)
            .environment(\.metersLive, metrics.visible)
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(p.isDark ? Color(red: 0.08, green: 0.10, blue: 0.145).opacity(0.97) : Color(red: 0.985, green: 0.99, blue: 1).opacity(0.98)))
            .background(AuroraBackground(intensity: 0.35).clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous)))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(p.line2))
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .fixedSize()
    }
}

/// System-wide shortcuts through Carbon hot keys (no Accessibility permission needed).
@MainActor
final class HotKeys {
    private var refs: [EventHotKeyRef] = []
    private var handlers: [UInt32: () -> Void] = [:]
    private var nextID: UInt32 = 1
    private static var installed = false
    private static weak var current: HotKeys?

    init() {
        HotKeys.current = self
        guard !HotKeys.installed else { return }
        HotKeys.installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let id = hk.id
            DispatchQueue.main.async { MainActor.assumeIsolated { HotKeys.current?.handlers[id]?() } }
            return noErr
        }, 1, &spec, nil, nil)
    }

    func register(_ s: Shortcut, _ action: @escaping () -> Void) {
        var ref: EventHotKeyRef?
        let id = nextID; nextID += 1
        let hkID = EventHotKeyID(signature: OSType(0x534D_4150), id: id) // 'SMAP'
        if RegisterEventHotKey(s.keyCode, s.modifiers, hkID, GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
            refs.append(ref)
            handlers[id] = action
        } else {
            Log.info("could not register shortcut \(s.display)")
        }
    }

    func unregisterAll() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
        handlers.removeAll()
    }
}

/// Installs the privileged helper with SMAppService and asks it to restart coreaudiod.
final class HelperRepairService: RepairService {
    private let service = SMAppService.daemon(plistName: HelperIdentity.plistName)
    private let client = HelperClient()

    var isReady: Bool { service.status == .enabled }
    var statusText: String {
        switch service.status {
        case .enabled: return "Repair helper installed"
        case .requiresApproval: return "Repair helper waits for approval in Login Items"
        // macOS reports "not found" for a daemon that was simply never registered, so both read the same
        case .notRegistered, .notFound: return Self.copyInTrashIsInTheWay() ? HelperWords.copyInTrash : "Repair helper not installed yet"
        @unknown default: return "Repair helper status unknown"
        }
    }

    /// Round 4 (F4): has a helper just said that macOS started it from a copy of Soundmap in the Trash? (The end
    /// of the helper's log; the file is the helper's, anybody may read it.)
    static func copyInTrashIsInTheWay() -> Bool {
        guard let h = FileHandle(forReadingAtPath: "/Library/Application Support/Soundmap Helper/restart-log.txt") else { return false }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > 2000 ? size - 2000 : 0)
        let tail = String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self)
        return HelperWords.startedFromTrash(log: tail)
    }

    func install() -> Bool {
        do {
            try service.register()
        } catch {
            Log.info("helper register: \(error.localizedDescription)")
        }
        if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        return service.status == .enabled
    }

    /// Fix round 4 (F3): a restart asked by THIS process is on its way (the helper's sequence takes up to 10 s).
    /// "Update helper", uninstall and quit wait for it.
    private(set) var restartInFlight = false

    /// Calls `then` on the main queue once no restart asked by this process is on its way (at most `atMost` s).
    func afterRestartInFlight(atMost: TimeInterval = 14, then: @escaping () -> Void) {
        guard restartInFlight, atMost > 0 else { then(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [self] in afterRestartInFlight(atMost: atMost - 0.2, then: then) }
    }

    func restartSoundService(completion: @escaping (Bool, String) -> Void) {
        if service.status != .enabled { _ = install() }
        guard service.status == .enabled else { completion(false, statusText); return }
        let serviceBefore = SoundDoctor.coreaudiodStart()
        restartInFlight = true
        client.restart { [self] answer in
            switch answer {
            case .answered(let ok, let msg):
                restartInFlight = false
                completion(ok, msg)
            case .broke(let why):
                // F3: no answer (the helper was ended in the middle, or the connection broke). Knock once more: that
                // starts a fresh helper, and a fresh helper first cleans up what the old one left frozen. Then look at
                // what is true now and say it in plain words.
                Log.error("helper: no answer to the restart (\(why)); knocking once more")
                client.restartAllowance(timeout: 8) { [self] a in
                    settleAfterBrokenRestart(helperBack: a != nil, serviceBefore: serviceBefore, looks: 12, completion: completion)
                }
            }
        }
    }

    /// Up to 3 s for the fresh helper to end a frozen AirPlay helper, then the line.
    private func settleAfterBrokenRestart(helperBack: Bool, serviceBefore: Date?, looks: Int, completion: @escaping (Bool, String) -> Void) {
        let stopped = SoundDoctor.processes(named: RestartSequence.airPlay).contains { $0.stopped }
        if stopped, helperBack, looks > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [self] in
                settleAfterBrokenRestart(helperBack: helperBack, serviceBefore: serviceBefore, looks: looks - 1, completion: completion)
            }
            return
        }
        restartInFlight = false
        let line = UnfinishedRepair.line(helperBack: helperBack, airPlayStopped: stopped,
                                         service: UnfinishedRepair.Service(before: serviceBefore, now: SoundDoctor.coreaudiodStart()))
        Log.error("helper: \(line)")
        completion(false, line)
    }

    /// The helper's own answer (it keeps the limit: 10 minutes apart, 3 in 24 hours).
    /// No answer is asked for once more two seconds later before it counts (a helper that launchd was just starting
    /// is not "from an older version").
    func allowance(completion: @escaping (RepairAllowance?) -> Void) {
        guard service.status == .enabled else { completion(nil); return }
        // round 4 (F3): a job that launchd holds under another build's terms counts as an older helper
        // (`HelperWords.jobBuild`); looked at off the main thread, and not again once it was right
        if !jobKnownCurrent {
            DispatchQueue.global(qos: .utility).async { [self] in
                let p = Self.launchctlPrint()
                let mine = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
                let other = p.loaded && HelperWords.jobIsFromAnotherBuild(p.text, mine: mine)
                DispatchQueue.main.async { [self] in
                    if other {
                        Log.info("helper: launchd holds its job under build \(HelperWords.jobBuild(p.text) ?? "?")'s terms, this is build \(mine): it counts as an older helper until it is updated")
                        completion(nil)
                    } else {
                        if p.loaded { jobKnownCurrent = true }
                        askAllowance(completion: completion)
                    }
                }
            }
            return
        }
        askAllowance(completion: completion)
    }
    private var jobKnownCurrent = false
    private func askAllowance(completion: @escaping (RepairAllowance?) -> Void) {
        client.restartAllowance { [client] a in
            if let a { completion(a); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { client.restartAllowance(completion: completion) }
        }
    }

    /// Part 2 (4): a helper left behind by an older Soundmap keeps running after an update (launchd keeps the old
    /// process, and the registration still counts as "enabled"). Unregistering makes launchd stop it; registering
    /// again loads the helper inside THIS copy of the app. No restart of the Mac. If macOS wants the person's approval
    /// again, Login Items is opened and the text says so.
    /// The work is done by a second, short-lived copy of this program (`Soundmap --helper replace`), not by the app
    /// that shows the window. Measured in the VM: asked from the running app, macOS reused its old record of the helper
    /// every time (six tries, up to 80 s apart) and then refused to start the new helper; asked from a process that
    /// had just started, it made a new record (four of five tries; the fifth came 3.7 s after the old helper went, and
    /// the round after it worked).
    func replaceHelper(completion: @escaping (Bool, String) -> Void) {
        // F3: never while a Repair asked by this app is on its way
        if restartInFlight { afterRestartInFlight { [self] in replaceHelper(completion: completion) }; return }
        guard let exe = Bundle.main.executableURL else { replaceHelperHere(completion: completion); return }
        let p = Process()
        p.executableURL = exe
        p.arguments = ["--helper", "replace"]
        // round 4 (F4): the second process does the work only when this app vouches for it (`ParentProof`)
        if let channel = ParentProof.makeChannel(purpose: "helper-replace") { p.standardInput = channel }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        p.terminationHandler = { p in
            let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            // the child's one line: "replace: ready=true|false <what to tell the person>"
            let line = text.split(separator: "\n").last { $0.hasPrefix("replace: ") }.map(String.init) ?? ""
            let ok = p.terminationStatus == 0 && line.contains("ready=true")
            let msg = line.replacingOccurrences(of: "replace: ready=false ", with: "").replacingOccurrences(of: "replace: ready=true ", with: "")
            Log.info("helper update by the second process: exit \(p.terminationStatus), \(line)")
            DispatchQueue.main.async { [self] in
                // (the second process has not seen an earlier try: the choice between "switch off and on" and "restart
                // the Mac" is made here, where it is known what was shown before)
                let text = msg.isEmpty || line.isEmpty || msg == HelperWords.switchOffAndOn ? stuckLine() : msg
                completion(ok, ok ? "" : text)
            }
        }
        do { try p.run() } catch {
            Log.info("helper update: the second process could not be started (\(error.localizedDescription)); doing it here")
            replaceHelperHere(completion: completion)
        }
    }
    /// The replacement itself (what `Soundmap --helper replace` runs).
    func replaceHelperHere(completion: @escaping (Bool, String) -> Void) {
        // F3: the registered helper may be in the middle of a restart that ANOTHER process asked for (the re-tester's
        // "Update helper lands mid-Repair"): its registration is not touched before it has answered that it is idle
        // (or cannot be asked at all, as 2.0.2's helper cannot).
        client.whenIdle { [self] _ in replaceRound(1, began: Date(), completion: completion) }
    }
    /// When the new registration is made, in seconds after the old one was first taken away, per round.
    ///
    /// Measured in the VM (macOS 26.6.2): when macOS reuses its old record of the helper, it refuses to start the new
    /// one ("Launch Constraint Violation, constraint not matched": the rule it kept still describes the older copy's
    /// helper. The two test copies used different signing identities). From a
    /// process started over ssh a registration 3.7 s after the old helper went was refused once and those made 31,
    /// 85, 110 and 137 s after it worked; from the app's own session it was refused every time, however long the
    /// wait (9 of 9, up to 80 s and 3 minutes). So there is ONE round at 3 s (enough when macOS has nothing against the
    /// new helper), and if the helper does not answer after it, the person is shown the one step that worked every
    /// time in the VM (`stuckText`). SOUNDMAP_HELPER_GAPS="3,35,80" adds rounds for tests.
    static let registerAt: [TimeInterval] = (ProcessInfo.processInfo.environment["SOUNDMAP_HELPER_GAPS"]?
        .split(separator: ",").compactMap { Double($0) }).flatMap { $0.isEmpty ? nil : $0 } ?? [3]
    private func replaceRound(_ round: Int, began: Date, completion: @escaping (Bool, String) -> Void) {
        let before = Self.helperPID()
        let last = round >= Self.registerAt.count
        service.unregister { [self] error in
            if let error { Log.info("helper unregister (round \(round)): \(error.localizedDescription)") }
            // launchd stops the old process; the label must be free before it can be loaded again
            Self.afterJobGone(atMost: 5) { [self] gone in
                if !gone { Log.info("helper: the old job is still loaded after unregistering") }
                let wait = max(3, Self.registerAt[min(round, Self.registerAt.count) - 1] - Date().timeIntervalSince(began))
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [self] in
                    do { try service.register() } catch { Log.info("helper register (round \(round)): \(error.localizedDescription)") }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [self] in
                        switch service.status {
                        case .enabled:
                            // the proof that the new one runs: it can say whether a restart is allowed
                            answers(tries: 2) { [self] yes in
                                if yes {
                                    Log.info("helper: updated in round \(round), \(Int(Date().timeIntervalSince(began))) s")
                                    completion(true, ""); return
                                }
                                Log.info("helper: no answer after the update, round \(round) (old process still running: \(before != nil && before == Self.helperPID()))")
                                if last {
                                    SMAppService.openSystemSettingsLoginItems()
                                    completion(false, stuckLine())
                                } else { replaceRound(round + 1, began: began, completion: completion) }
                            }
                        case .requiresApproval:
                            SMAppService.openSystemSettingsLoginItems()
                            completion(false, "The old helper is gone. macOS asks once more before the new one may run: switch Soundmap on in System Settings › General › Login Items & Extensions. Nothing else is needed.")
                        default:
                            if last { completion(false, stuckLine()) } else { replaceRound(round + 1, began: began, completion: completion) }
                        }
                    }
                }
            }
        }
    }
    /// Round 4 (F5): what to say when the new helper is registered but silent. The first time: the one step in Login
    /// Items. When that was already shown in this run and launchd says macOS refuses the helper for a code-signing
    /// reason: "restart the Mac" (the re-tester's mixed-up state; nothing on screen said so).
    private var shownSwitchStep = false
    private func stuckLine() -> String {
        if Self.copyInTrashIsInTheWay() { return HelperWords.copyInTrash }
        let line = HelperWords.stuck(launchctlPrint: Self.launchctlPrint().text, triedBefore: shownSwitchStep)
        shownSwitchStep = true
        return line
    }

    /// Does the helper answer the question only this version's helper knows? Asked up to `tries` times, 2 s apart.
    private func answers(tries: Int, _ done: @escaping (Bool) -> Void) {
        client.restartAllowance(timeout: 3) { [self] a in
            if a != nil { done(true); return }
            if tries <= 1 { done(false); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in answers(tries: tries - 1, done) }
        }
    }
    /// What the person must do when macOS does not start the new helper after the replacement. Done in the VM, where
    /// it happened every time (the two copies there are signed in different ways): switching Soundmap off and on
    /// under "Allow in the Background" made macOS write a new record, and the new helper answered. No restart.
    static let stuckText = HelperWords.switchOffAndOn

    /// Uninstall: takes the helper's registration away (launchd stops the helper). `completion(what happened, clean)`.
    /// Always asked, whatever the status says: a registration left by an older copy can read as "not found".
    func removeHelper(completion: @escaping (String, Bool) -> Void) {
        // F3: not in the middle of a restart, whoever asked for it (see `replaceHelperHere`)
        if restartInFlight { afterRestartInFlight { [self] in removeHelper(completion: completion) }; return }
        client.whenIdle { [self] _ in removeHelperNow(completion: completion) }
    }
    private func removeHelperNow(completion: @escaping (String, Bool) -> Void) {
        let was = service.status
        service.unregister { error in
            if let error { Log.info("helper unregister: \(error.localizedDescription)") }
            Self.afterJobGone(atMost: 5) { gone in
                if gone {
                    completion(was == .notRegistered || was == .notFound ? "no repair helper was registered" : "repair helper removed", true)
                } else {
                    completion("the repair helper is still loaded (\(error?.localizedDescription ?? "macOS kept it"))", false)
                }
            }
        }
    }

    // MARK: what launchd says (reading only: no password, no change)

    private static func launchctlPrint() -> (loaded: Bool, text: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["print", "system/\(HelperIdentity.machService)"]
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = Pipe()
        do { try p.run() } catch { return (false, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus == 0, String(data: data, encoding: .utf8) ?? "")
    }
    /// Is the helper's job loaded in launchd (registered, whether or not its process runs)?
    static func jobLoaded() -> Bool { launchctlPrint().loaded }
    /// The helper's process, if it runs.
    static func helperPID() -> Int32? {
        let t = launchctlPrint().text
        guard let r = t.range(of: #"(?m)^\s*pid = (\d+)"#, options: .regularExpression) else { return nil }
        return Int32(t[r].split(separator: "=").last?.trimmingCharacters(in: .whitespaces) ?? "")
    }
    /// Calls `then(gone)` on the main queue once the job is no longer loaded, or after `atMost` seconds.
    private static func afterJobGone(atMost: TimeInterval, then: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let end = Date().addingTimeInterval(atMost)
            var gone = !jobLoaded()
            while !gone && Date() < end { Thread.sleep(forTimeInterval: 0.25); gone = !jobLoaded() }
            // a moment more: the label is free a little after the job has gone
            Thread.sleep(forTimeInterval: 0.5)
            DispatchQueue.main.async { then(gone) }
        }
    }
}

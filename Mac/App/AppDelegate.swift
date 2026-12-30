import AppKit
import ServiceManagement
import SoundmapCore
import SoundmapUI
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var controller: SoundmapController!
    var statusItem: NSStatusItem!
    var panel: StatusPanel!
    var studio: NSWindow?
    var studioPage = StudioPageBox()
    let hotKeys = HotKeys()
    var signalSources: [DispatchSourceSignal] = []
    var repair: HelperRepairService!
    let micBadge = MicBadge()
    var onboarding: NSWindow?
    var permissionTimer: Timer?
    var audioCaptureSeen = false
    /// Round 5: nil in this version (`RemoteFeature.available` is false): the remote's server is not even made.
    var remoteServer: RemoteServer?
    var pairingWindow: NSWindow?
    var pairedName: String?
    var pairingEnd: RemoteServer.PairingEnd?
    var headTracker: HeadTrackingCoordinator!

    func applicationDidFinishLaunching(_ notification: Notification) {
        repair = HelperRepairService()
        let store = SettingsStore()
        // Round 4 (F1): each of Soundmap's files is written at most once in 2 s (what comes sooner waits, the latest
        // wins; `flush` at quit), and an entry for an app that runs is never dropped as unused.
        store.minWriteGap = 2
        // Fix round 24 Dec (D1): the engine lives on its own queue (EngineFront), every look at the sound system on the
        // gateway's queue inside the controller, and the pulse (E1) watches whether the sound service answers at all.
        let engine: AudioEngineProtocol = ProcessInfo.processInfo.environment["SOUNDMAP_NO_ENGINE"] == "1" ? FakeEngine() : EngineFront(TapEngine())
        let pulse = HALPulse()
        controller = SoundmapController(audio: CoreAudioSystem(), displays: SystemDisplays(), processInfo: SystemProcessInfo(),
                                        windows: SystemWindowList(), engine: engine, store: store, repair: repair, pulse: pulse)
        ToneTest.shared.mayAsk = { [weak pulse] in (pulse?.health ?? .ok) == .ok }
        controller.battery = SystemProfilerBattery()
        controller.onLowBattery = { BatteryNotifier.post($0) }
        if !(engine is FakeEngine) {
            Guardian.spawn()
            controller.onTappedPIDsChange = { Guardian.write(pids: $0, clean: false) }
        }
        store.isRunning = { [weak self] id in
            MainActor.assumeIsolated { self?.controller.apps.contains { $0.bundleID == id } ?? false }
        }
        // round 4 (F5): "Open at login" in the settings follows what macOS really has registered
        let loginItem = SMAppService.mainApp.status == .enabled
        if controller.settings.launchAtLogin != loginItem { controller.settings.launchAtLogin = loginItem }
        controller.start(live: true)
        // the guardian could not confirm that every app played again after Soundmap last ended (fix round v2-2)
        if let d = try? Data(contentsOf: Guardian.attentionURL), let pids = try? JSONDecoder().decode([Int32].self, from: d), !pids.isEmpty {
            try? FileManager.default.removeItem(at: Guardian.attentionURL)
            controller.addHistory("When Soundmap last stopped, \(pids.count == 1 ? "an app" : "\(min(pids.count, 99)) apps") did not play again straight away (paused, or still silent). If one stays silent, pause it and play again.")
        }
        controller.readBattery()
        headTracker = HeadTrackingCoordinator(controller: controller)
        installSignalHandlers()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // a saved name lets macOS remember where the person dragged the icon (⌘-drag). macOS still shifts every
        // app's icon left when it adds its own (Now Playing, Screen Recording); no app can pin its icon against that.
        statusItem.autosaveName = "SoundmapStatusItem"
        statusItem.button?.image = StatusIcon.image(muted: false)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem.button?.setAccessibilityLabel("Soundmap")
        installMainMenu()

        panel = StatusPanel(content: AnyView(PanelView(controller: controller).environment(\.actions, actions)))
        applyAppearance()
        observeSettings()
        registerHotKeys()

        // Round 5: the iPhone remote is switched off in this version. No server object, no listener, no port, no
        // advertising, no pairing; what settings.json says about the remote is kept and not used.
        if RemoteFeature.available {
            let server = RemoteServer(controller: controller, available: RemoteFeature.available)
            server.iconProvider = { IconCache.shared.pngBase64($0) }
            server.onPaired = { [weak self] name in self?.pairedName = name; self?.pairingEnd = nil; self?.refreshPairing() }
            server.onPairingEnded = { [weak self] why in self?.pairingEnd = why; self?.refreshPairing() }
            remoteServer = server
        }
        // Round 4 (F2): nothing that comes over the network opens the pairing window; it opens only on the person's
        // own "Pair an iPhone" (`showPairing`). When the code goes without a phone, the window says why.
        applyRemote()

        controller.onMicMuteChange = { [weak self] m in self?.micBadge.update(muted: m) }
        micBadge.update(muted: controller.micMuted)
        // permissions may be granted while the first-run window is open
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshOnboarding() }
        }

        watchRemoteForOnboarding()
        if !controller.settings.onboardingDone || ProcessInfo.processInfo.environment["SOUNDMAP_ONBOARDING"] == "1" { showOnboarding() }
        if let v = ProcessInfo.processInfo.environment["SOUNDMAP_OPEN_STUDIO"] { openStudio(StudioPage(rawValue: v) ?? .mixer) }
        if RemoteFeature.available, ProcessInfo.processInfo.environment["SOUNDMAP_PAIR"] == "1" { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.showPairing() } }
        if ProcessInfo.processInfo.environment["SOUNDMAP_OPEN_PANEL"] == "1" { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.togglePanel() } }
        // Debug builds always; Release only on a Mac set up for testing (fix round 3, B4: `TestSwitch`, a file only
        // root can make) AND launched with SOUNDMAP_TEST_HOOKS=1 (VM measurements of the shipped build)
        if Self.testHooks {
            // `Soundmap --test-query`: what the main thread knows right now, answered from copies it already holds
            DistributedNotificationCenter.default().addObserver(forName: TestCLI.queryNote, object: nil, queue: .main) { [weak self] n in
                let id = n.userInfo?["id"] as? String ?? ""
                MainActor.assumeIsolated {
                    guard let c = self?.controller else { return }
                    let data = (try? JSONSerialization.data(withJSONObject: c.debugState(), options: [.sortedKeys])) ?? Data("{}".utf8)
                    DistributedNotificationCenter.default().postNotificationName(TestCLI.answerNote, object: nil,
                        userInfo: ["id": id, "json": String(decoding: data, as: UTF8.self)], deliverImmediately: true)
                }
            }
            // VM tests: `Soundmap --test-route <app name or id> <uid>` routes an app without clicking
            DistributedNotificationCenter.default().addObserver(forName: TestCLI.routeNote, object: nil, queue: .main) { [weak self] n in
                let app = n.userInfo?["app"] as? String ?? "", uid = n.userInfo?["uid"] as? String ?? ""
                MainActor.assumeIsolated {
                    guard let c = self?.controller else { return }
                    if let how = n.userInfo?["break"] as? String {
                        // `--test-break mic micmute:1|0`: what ⌥⌘M / "Mute microphone" does (fix round v2-1 H1 proof)
                        if how.hasPrefix("micmute:") { c.setMicMuted(how.hasSuffix("1")); return }
                        // `--test-break mic meter:1|0`: the Microphone page opens / closes (its level meter)
                        if how.hasPrefix("meter:") { if how.hasSuffix("1") { c.startMicMeter() } else { c.stopMicMeter() }; return }
                        // `--test-break <app> vol:0.3` / `mute:1`: set an app's volume or mute (leak measurements)
                        let rows = c.apps.filter { $0.bundleID == app || $0.name == app || $0.name.hasPrefix(app + " · ") }
                        if how.hasPrefix("vol:"), let v = Double(how.dropFirst(4)) { rows.forEach { c.setVolume($0.bundleID, v) }; return }
                        if how.hasPrefix("mute:") { rows.forEach { c.setMuted($0.bundleID, how.hasSuffix("1")) }; return }
                        c.debugBreakRoute(app, how: how); return
                    }
                    for row in c.apps where row.bundleID == app || row.name == app || row.name.hasPrefix(app + " · ") { c.setOutputs(row.bundleID, uid.isEmpty ? [] : [uid]) }
                }
            }
        }
    }

    /// 768 points high or less (with the Dock and menu bar, about 660 left for a window).
    static var shortScreen: Bool { ((NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.height ?? 900) < 720 }

    static var testHooks: Bool {
        #if DEBUG
        return true
        #else
        // (with the switch off, main.swift has already taken the variable out of the environment)
        return TestSwitch.on && ProcessInfo.processInfo.environment["SOUNDMAP_TEST_HOOKS"] == "1"
        #endif
    }

    /// Fix round 4 (F3): quitting waits for a Repair that is on its way (the helper's sequence takes at most 10 s),
    /// so the person is not left without its result and the helper is not cut off by an uninstall that follows.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let repair, repair.restartInFlight else { return .terminateNow }
        Log.info("quit: waiting for the Repair that is on its way")
        repair.afterRestartInFlight { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        headTracker?.stop()
        controller?.shutdown()
        controller?.store?.flush()
        Guardian.write(pids: [], clean: true)
    }

    // MARK: actions for the UI

    var actions: UIActions {
        var a = UIActions()
        a.openStudio = { [weak self] page in self?.openStudio(page) }
        a.openSystemSettings = { pane in SystemSettingsLink.open(pane) }
        a.closePanel = { [weak self] in self?.panel.close() }
        a.quit = { NSApp.terminate(nil) }
        a.speakerTest = { uid, ch in ToneTest.shared.play(uid: uid, channel: ch) }
        a.installHelper = { [weak self] in
            _ = self?.repair.install(); self?.controller.runDoctor()
            // round 4: a helper that macOS starts from a copy in the Trash gives the registration back within a
            // second; the row is read again then, so that it says what is in the way
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.controller.runDoctor() }
        }
        a.uninstall = { [weak self] in
            // F3: not while a Repair is on its way (it is waited for, at most 14 s)
            if let r = self?.repair, r.restartInFlight { r.afterRestartInFlight { self?.actions.uninstall() }; return }
            // the documented way to uninstall: every app is let go, the helper and the login item are removed,
            // the app goes to the Trash (part 2, 4)
            self?.headTracker?.stop()
            self?.controller?.shutdown()
            self?.controller?.store?.flush()
            Guardian.write(pids: [], clean: true)
            // (round 4, F4: a second copy of Soundmap that may be running quits as part of it)
            Uninstaller.run(moveToTrash: true, quitOthers: true) { out in
                Log.info("uninstall: " + out.lines.joined(separator: "; "))
                if !out.clean {
                    // macOS kept the helper: the person is told exactly what to do before Soundmap goes
                    let alert = NSAlert()
                    alert.messageText = "One thing is left to do by hand"
                    alert.informativeText = Uninstaller.Outcome.whatToDo
                    NSApp.activate(ignoringOtherApps: true)
                    alert.runModal()
                }
                exit(0)
            }
        }
        a.setLaunchAtLogin = { on in
            do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
            catch { Log.info("launch at login: \(error.localizedDescription)") }
        }
        a.launchAtLoginIsOn = { SMAppService.mainApp.status == .enabled }
        a.recentreHead = { [weak self] in self?.headTracker.recentre() }
        a.startPairing = { [weak self] in self?.showPairing() }
        a.closePairing = { [weak self] in self?.pairingWindow?.close() }
        a.enableRemote = { [weak self] in self?.controller.settings.remoteEnabled = true; self?.refreshOnboarding() }
        a.finishOnboarding = { [weak self] in
            self?.controller.settings.onboardingDone = true
            self?.controller.saveNow()
            self?.onboarding?.close()
            self?.onboarding = nil
            if let b = self?.statusItem.button { self?.panel.show(below: b) }
        }
        return a
    }

    /// Opens or closes the remote's port to match Settings. Round 4 (F2): Soundmap listens on the network only
    /// while the remote is on AND a phone is paired, or while a pairing code is showing (`RemoteServer.sync`).
    func applyRemote() { remoteServer?.sync() }

    /// "Pair an iPhone", pressed by the person (Settings, onboarding). The only way a pairing code comes to show.
    func showPairing() {
        // round 5: with the remote switched off in this version nothing happens: no window, no code, no setting changed
        guard RemoteFeature.available, let remoteServer else { return }
        if !controller.settings.remoteEnabled { controller.settings.remoteEnabled = true }
        // a code already on screen stays
        if controller.remote.pairingCode == nil || !(pairingWindow?.isVisible ?? false) {
            pairedName = nil; pairingEnd = nil
            _ = remoteServer.startPairing()
        }
        applyRemote()
        if pairingWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 320), styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isReleasedWhenClosed = false
            w.level = .floating
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.remoteServer?.cancelPairing() }
            }
            pairingWindow = w
        }
        refreshPairing()
        pairingWindow?.center()
        NSApp.activate(ignoringOtherApps: true)
        pairingWindow?.makeKeyAndOrderFront(nil)
    }

    func refreshPairing() {
        guard let w = pairingWindow else { return }
        let host = NSHostingView(rootView: AnyView(PairingView(controller: controller, pairedName: pairedName, tooManyWrongCodes: pairingEnd == .wrongCodes)
            .environment(\.actions, actions).themed()
            .background(AuroraBackground(intensity: 0.6).themed())))
        w.contentView = host
        w.setContentSize(host.fittingSize)
    }

    var permissionStatus: PermissionStatus {
        if controller.engineState == .running && !controller.levels.apps.values.allSatisfy({ max($0[0], $0[1]) == 0 }) { audioCaptureSeen = true }
        let audio: Bool?
        switch CapturePermissionCheck.current() {
        case .granted: audio = true
        case .denied: audio = false
        case .notAsked: audio = nil
        case .unknown: audio = controller.engineState == .permissionMissing ? false : (audioCaptureSeen ? true : nil)
        }
        return PermissionStatus(audioCapture: audio, helper: repair.isReady,
                                localNetwork: RemoteFeature.available && controller.settings.remoteEnabled ? controller.remote.localNetwork : nil,
                                remoteOn: controller.settings.remoteEnabled)
    }

    func showOnboarding() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 520), styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: onboardingRoot())
        w.contentView = host
        w.setContentSize(host.fittingSize)
        // keep the whole window (and its button) inside the visible area: above the Dock, below the menu bar
        if let vis = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            var f = w.frame
            f.origin.x = vis.midX - f.width / 2
            f.origin.y = max(vis.minY + 8, vis.midY - f.height / 2 + min(60, (vis.height - f.height) / 4))
            if f.maxY > vis.maxY { f.origin.y = max(vis.minY, vis.maxY - f.height) }
            w.setFrame(f, display: false)
        } else {
            w.center()
        }
        onboarding = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    func onboardingRoot() -> AnyView {
        AnyView(OnboardingView(controller: controller, status: permissionStatus, compact: Self.shortScreen)
            .environment(\.actions, actions).themed()
            .background(AuroraBackground(intensity: 0.7).themed()))
    }

    /// Round 3: the Local Network card changed to "Allowed" only at the next 3-second permission check. Refresh the
    /// onboarding the moment the remote's state changes (the Mac was advertised, or macOS refused it).
    private func watchRemoteForOnboarding() {
        withObservationTracking {
            _ = controller.remote.localNetwork
            _ = controller.settings.remoteEnabled
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.refreshOnboarding()
                    self?.watchRemoteForOnboarding()
                }
            }
        }
    }

    func refreshOnboarding() {
        guard let w = onboarding, w.isVisible, let host = w.contentView as? NSHostingView<AnyView> else { return }
        host.rootView = onboardingRoot()
    }

    @objc func togglePanel() {
        guard let button = statusItem.button else { return }
        if let e = NSApp.currentEvent, e.type == .rightMouseUp || (e.type == .leftMouseUp && e.modifierFlags.contains(.control)) {
            panel.close()
            statusItem.menu = statusMenu()
            button.performClick(nil)   // shows the menu
            statusItem.menu = nil      // left click opens the panel again
            return
        }
        if panel.isVisible { panel.close() } else { panel.show(below: button) }
    }

    /// Right-click menu on the menu bar icon.
    func statusMenu() -> NSMenu {
        let m = NSMenu()
        m.addItem(withTitle: "Open Studio", action: #selector(menuOpenStudio), keyEquivalent: "").target = self
        m.addItem(withTitle: "Sound Doctor", action: #selector(menuOpenDoctor), keyEquivalent: "").target = self
        m.addItem(withTitle: "Settings…", action: #selector(menuOpenSettings), keyEquivalent: ",").target = self
        m.addItem(.separator())
        m.addItem(withTitle: "Quit Soundmap", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return m
    }
    @objc func menuOpenStudio() { openStudio(.mixer) }
    @objc func menuOpenDoctor() { openStudio(.doctor) }
    @objc func menuOpenSettings() { openStudio(.settings) }

    /// A menu-bar app has no main menu of its own, so ⌘Q, ⌘W and copy/paste did nothing. Studio shows this menu
    /// bar while it is open.
    func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let app = NSMenu(title: "Soundmap")
        app.addItem(withTitle: "About Soundmap", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Settings…", action: #selector(menuOpenSettings), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Soundmap", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Soundmap", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = app
        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        let winItem = NSMenuItem(); main.addItem(winItem)
        let win = NSMenu(title: "Window")
        win.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        winItem.submenu = win
        NSApp.windowsMenu = win
        NSApp.mainMenu = main
    }

    func openStudio(_ page: StudioPage) {
        panel?.close()
        studioPage.page = page
        if studio == nil {
            let root = StudioRoot(c: controller, box: studioPage).environment(\.actions, actions)
            // fits a 1024 × 768 screen: never wider or taller than the screen it opens on
            let vf = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: min(1240, vf.width - 24), height: min(760, vf.height - 24)),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.title = "Soundmap"
            w.contentMinSize = NSSize(width: min(StudioRoot.minWidth, vf.width - 24), height: min(560, vf.height - 24))
            let host = NSHostingView(rootView: root)
            // the window's size limits are set above; without this the hosting view re-measured the whole Studio
            // for the window's min/max size on every meter update
            host.sizingOptions = []
            w.contentView = host
            w.isReleasedWhenClosed = false
            w.center()
            w.setFrameAutosaveName("SoundmapStudio")
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    let v = w.isVisible && w.occlusionState.contains(.visible)
                    if self?.studioPage.visible != v { self?.studioPage.visible = v }
                }
            }
            // registered once, when the window is made (it used to be added on every open)
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.studioPage.visible = false
                    NSApp.setActivationPolicy(.accessory)
                }
            }
            studio = w
        }
        // A menu-bar app must become a regular app before it can be frontmost with a menu bar (and ⌘Q);
        // activation only sticks once the policy change has gone through, so activate on the next turn too.
        let wasMenuBarOnly = NSApp.activationPolicy() != .regular
        NSApp.setActivationPolicy(.regular)
        studioPage.visible = true
        studio?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            self?.studio?.makeKeyAndOrderFront(nil)
            if wasMenuBarOnly { self?.handMenuBarOver() }
        }
    }

    /// Round 3: opened from the panel (Soundmap is already active then, as a menu-bar-only app), Studio could come to
    /// the front with the previous app's menus still in the menu bar: becoming a regular app while already active does
    /// not hand the menu bar over, and deactivating alone did not either (measured in the VM). Stepping through the
    /// Dock and back does. This is done every time Studio turns Soundmap into a regular app, because the system's own
    /// "who owns the menu bar" answers (menuBarOwningApplication, ownsMenuBar) named Safari in the VM even while
    /// Soundmap's menus were on screen, so they cannot decide it.
    private func handMenuBarOver() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, self.studio?.isVisible == true else { return }
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.activate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                NSApp.activate(ignoringOtherApps: true)
                self.studio?.makeKeyAndOrderFront(nil)
                Log.info("menu bar handed to Soundmap (via the Dock)")
            }
        }
    }

    // MARK: appearance + settings changes

    func applyAppearance() {
        let a: NSAppearance?
        switch controller.settings.appearance {
        case .system: a = nil
        case .light: a = NSAppearance(named: .aqua)
        case .dark: a = NSAppearance(named: .darkAqua)
        }
        NSApp.appearance = a
    }

    func observeSettings() {
        withObservationTracking {
            _ = controller.settings.appearance
            _ = controller.settings.masterMuted
            _ = controller.settings.panelShortcut
            _ = controller.settings.micMuteShortcut
            _ = controller.settings.remoteEnabled
            _ = controller.settings.remotePort
            _ = controller.settings.pairedPhones
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.applyAppearance()
                    self.statusItem.button?.image = StatusIcon.image(muted: self.controller.settings.masterMuted)
                    self.registerHotKeys()
                    self.applyRemote()
                    self.observeSettings()
                }
            }
        }
    }

    func registerHotKeys() {
        hotKeys.unregisterAll()
        hotKeys.register(controller.settings.panelShortcut) { [weak self] in self?.togglePanel() }
        hotKeys.register(controller.settings.micMuteShortcut) { [weak self] in
            guard let c = self?.controller else { return }
            c.setMicMuted(!c.micMuted)
        }
    }

    // MARK: clean shutdown on SIGTERM / SIGINT: taps go away, apps play normally

    func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    let go = {
                        Log.info("signal \(sig): releasing taps and quitting")
                        self?.controller?.shutdown()
                        self?.controller?.store?.flush()
                        Guardian.write(pids: [], clean: true)
                        exit(0)
                    }
                    // F3: a Repair that is on its way is waited for first
                    if let r = self?.repair, r.restartInFlight { r.afterRestartInFlight(then: go) } else { go() }
                }
            }
            src.resume()
            signalSources.append(src)
        }
    }
}

/// Holds the Studio's current page so the panel can open a specific one.
@Observable final class StudioPageBox {
    var page: StudioPage = .mixer
    /// false while the Studio window is closed, minimised or fully covered: its meters then stop reading levels
    var visible = true
}

struct StudioRoot: View {
    /// Fits a 1024-px-wide screen with room to spare.
    static let minWidth: CGFloat = 940
    var c: SoundmapController
    @Bindable var box: StudioPageBox
    var body: some View {
        StudioView(controller: c, page: $box.page)
            .environment(\.metersLive, box.visible)
            .themed()
            .background(AuroraBackground(intensity: 0.7).themed())
            .ignoresSafeArea()
    }
}

enum SystemSettingsLink {
    static func open(_ pane: SettingsPane) {
        let s: String
        switch pane {
        case .audioCapture: s = "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture"
        case .localNetwork: s = "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork"
        case .microphone: s = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        case .loginItems: s = "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"
        case .sound: s = "x-apple.systempreferences:com.apple.Sound-Settings.extension"
        case .camera: s = "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
        case .bluetooth: s = "x-apple.systempreferences:com.apple.BluetoothSettings"
        }
        if let u = URL(string: s) { NSWorkspace.shared.open(u) }
    }
}

/// Menu-bar icon: the Soundmap pin drawn as a template image.
enum StatusIcon {
    static func image(muted: Bool) -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { r in
            let s = r.width / 24
            NSColor.black.setStroke(); NSColor.black.setFill()
            let pin = NSBezierPath()
            // pin outline: circle top + point at the bottom
            pin.appendArc(withCenter: NSPoint(x: 12 * s, y: 10 * s), radius: 7.5 * s, startAngle: 145, endAngle: 35, clockwise: true)
            pin.line(to: NSPoint(x: 12 * s, y: 21.5 * s))
            pin.close()
            pin.lineWidth = 1.8 * s
            pin.lineJoinStyle = .round
            pin.stroke()
            for (i, h) in [3.0, 6.0, 4.0].enumerated() {
                let x = (9 + Double(i) * 3) * s
                let bar = NSBezierPath(roundedRect: NSRect(x: x - 0.9 * s, y: (10 - h / 2) * s, width: 1.8 * s, height: h * s), xRadius: 0.9 * s, yRadius: 0.9 * s)
                bar.fill()
            }
            if muted {
                let slash = NSBezierPath(); slash.move(to: NSPoint(x: 3 * s, y: 3 * s)); slash.line(to: NSPoint(x: 21 * s, y: 21 * s))
                slash.lineWidth = 2 * s; slash.stroke()
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}

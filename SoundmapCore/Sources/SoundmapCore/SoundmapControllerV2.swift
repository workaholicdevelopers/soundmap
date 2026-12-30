import Foundation

/// Head tracking as it runs (written by the app's tracker, read by the UI).
public struct HeadTrackingStatus: Equatable, Sendable {
    public enum Source: String, Sendable { case none, headphones, camera }
    public var source: Source = .none
    /// camera running (its light is on)
    public var cameraOn = false
    public var faceSeen = false
    /// smoothed listener pose (degrees) for the Space visual
    public var yaw = 0.0, pitch = 0.0, roll = 0.0
    /// the camera could not be used (no camera, permission refused): plain words
    public var problem: String?
    /// the same in two or three words for pills ("No camera found")
    public var problemShort: String?
    /// the problem is a refused permission (the UI offers Camera settings)
    public var permissionDenied = false
    public init() {}
}

// MARK: - v2: Hi-Fi Guard, AirPods card, Soundmap Space, device sound

extension SoundmapController {
    // MARK: Hi-Fi Guard

    /// Runs on every refresh: keeps the default input off a Bluetooth headset's mic (SPEC v2 V1).
    func runHiFiGuard() {
        let snap = gateway.snapshot
        let decision = HiFiGuard.decide(devices: devices, processes: snap.processes, mainOutputUID: mainOutputUID,
                                        defaultInputUID: snap.defaultInputUID, settings: settings.hiFiGuard)
        let had = hadHeadset
        hadHeadset = decision.status != nil
        if let st = decision.status { lastHeadsetOutputUID = st.outputUID }
        if decision.status == nil && had { hiFiSwitchBackAt = nil }
        // "Use the headset mic on purpose" lasts until the headset disconnects (M3): not when the sound merely moves
        // to the speakers for a moment, or a scene picks another main output
        if settings.hiFiGuard.allowHeadsetMic {
            let present = { (uid: String) in self.devices.contains { $0.uid == uid } }
            let gone = lastHeadsetOutputUID.map { !present($0) }
                ?? (decision.status == nil && !devices.contains { $0.isOutput && HiFiGuard.isBluetooth($0) })
            if gone {
                settings.hiFiGuard.allowHeadsetMic = false
                lastHeadsetOutputUID = nil
            }
        }
        if decision.status != nil && !had { lastBatteryRead = .distantPast; readBattery() }
        if let to = decision.switchInputTo, guardSwitchingTo != to, !soundServiceWaiting {
            let hs = decision.status!
            guardSwitchingTo = to
            var switched = false
            // the change is made on the gateway's queue; its answer comes back here (at once with fakes)
            change(.defaultInput(to)) { [weak self] ok in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.guardSwitchingTo = nil
                    guard ok else { return }
                    switched = true
                    // the saved pick follows, so nothing of Soundmap's own (mute, meter, the Microphone page) stays on the headset mic
                    self.settings.inputDeviceUID = to
                    self.addHistory("**\(self.deviceName(hs.outputUID))** is your output, so Soundmap kept the microphone on **\(self.deviceName(to))**: sound stays hi-fi.", .device)
                    // so the banner shows the new state at once
                    let s2 = self.gateway.snapshot
                    self.headset = HiFiGuard.decide(devices: self.devices, processes: s2.processes, mainOutputUID: self.mainOutputUID,
                                                    defaultInputUID: s2.defaultInputUID, settings: self.settings.hiFiGuard).status
                    let live = self.inputUID
                    if live != self.shownInputUID { self.shownInputUID = live }
                }
            }
            if switched { return }
        }
        if headset != decision.status {
            if let s = decision.status, s.callMode, headset?.callMode != true {
                let who = s.micHolders.map(appName).joined(separator: ", ")
                addHistory(who.isEmpty
                    ? "**\(deviceName(s.outputUID))** dropped to call quality (\(HeadsetStatus.rateLabel(s.sampleRate))): an app is using its microphone."
                    : "**\(who)** opened the **\(deviceName(s.outputUID))** microphone, so sound dropped to call quality\(s.sampleRate > 0 && s.sampleRate < 44_100 ? " (\(HeadsetStatus.rateLabel(s.sampleRate)))" : "").", .device)
            }
            headset = decision.status
        }
    }

    public func appName(_ bundleID: String) -> String { apps.first { $0.bundleID == bundleID }?.name ?? processInfoProvider.appName(forBundleID: bundleID) ?? AppGrouper.fallbackName(bundleID) }

    /// The mic the guard would use instead of the headset's.
    public var hiFiReplacementMic: AudioDevice? { HiFiGuard.replacementMic(devices: devices, settings: settings.hiFiGuard) }

    /// One click: move the default input off the headset (and stop allowing its mic).
    public func switchBackToHiFi() {
        let name = headset.map { deviceName($0.outputUID) } ?? "your headphones"
        guard let m = hiFiReplacementMic else {
            // nothing to switch to: say so instead of claiming a switch (L3)
            addHistory("There is no other microphone, so **\(name)** keep using their own. Connect a USB mic or a webcam to get hi-fi sound back during calls.", .device)
            return
        }
        guard sendDefaultInput(m.uid) else { return }   // the sound service is not answering: nothing is changed
        settings.hiFiGuard.allowHeadsetMic = false
        settings.inputDeviceUID = m.uid
        hiFiSwitchBackAt = now()
        addHistory("You switched **\(name)** back to hi-fi.", .device)
        refresh()
    }

    /// Plain words for the banner when call mode stays after "Switch back to hi-fi": the app chose the headset mic itself.
    public var hiFiAdvice: String? {
        guard let hs = headset, hs.callMode, let t = hiFiSwitchBackAt, now().timeIntervalSince(t) >= 2 else { return nil }
        let mic = hiFiReplacementMic.map { deviceName($0.uid) } ?? "another mic"
        guard let app = hs.micHolders.first.map(appName) else {
            return "The headphones are still in call mode. Close the call, or pick \(mic) in the app that is using the microphone."
        }
        return "\(app) picked the \(deviceName(hs.outputUID)) mic itself. In \(app)'s audio settings choose \(mic)."
    }

    public func setHiFiGuard(_ on: Bool) {
        settings.hiFiGuard.enabled = on
        addHistory(on ? "**Hi-Fi Guard** is on." : "**Hi-Fi Guard** is off.", .info)
        replan()
    }
    public func setAllowHeadsetMic(_ on: Bool) {
        settings.hiFiGuard.allowHeadsetMic = on
        if on, let hs = headset, let mic = hs.micUID { sendDefaultInput(mic) }
        refresh()
    }
    public func setPreferredMics(_ uids: [String]) { settings.hiFiGuard.preferredMics = uids; replan() }

    // MARK: AirPods card

    public func readBattery() {
        guard let b = battery else { return }
        lastBatteryRead = now()
        b.read { [weak self] list in MainActor.assumeIsolated { self?.batteryRead(list) } }
    }

    func batteryRead(_ all: [HeadphoneInfo]) {
        let list = all.filter(\.isHeadphones)
        if list != headphones { headphones = list }
        var classes: [String: String] = [:]
        for d in all { if let m = d.minorType, !d.address.isEmpty { classes[d.address] = m } }
        if classes != bluetoothClasses { bluetoothClasses = classes; applyPlans() }
        guard settings.hiFiGuard.lowBatteryAlerts else { _ = batteryAlerts.update(list); return }
        for a in batteryAlerts.update(list) {
            addHistory("**\(a.name)** \(a.part == "Battery" ? "battery" : a.part.lowercased() + " AirPod") is at \(a.level) %.", .device)
            onLowBattery?(a)
        }
    }

    /// Battery info for a Core Audio output (matched by Bluetooth address, then by name).
    public func headphoneInfo(forOutput uid: String) -> HeadphoneInfo? {
        guard let d = devices.first(where: { $0.uid == uid }) else { return nil }
        if let a = d.bluetoothAddress, let h = headphones.first(where: { $0.address == a }) { return h }
        return headphones.first { $0.name == d.name }
    }

    /// The headphones the AirPods card shows: the headset in use, else any connected pair with battery.
    public var cardHeadphones: (info: HeadphoneInfo?, outputUID: String?)? {
        if let hs = headset { return (headphoneInfo(forOutput: hs.outputUID), hs.outputUID) }
        if let h = headphones.first {
            let uid = devices.first { $0.bluetoothAddress == h.address && $0.isOutput }?.uid
            return (h, uid)
        }
        return nil
    }

    func tickV2() {
        let info = engine.spatialInfo()
        if info != spatial { spatial = info }
        if now().timeIntervalSince(lastBatteryRead) >= 60, battery != nil,
           headset != nil || devices.contains(where: { $0.transport == .bluetooth || $0.transport == .bluetoothLE }) {
            readBattery()
        }
        // a Bluetooth output whose class is not known yet: ask macOS soon (speakers must not get binaural meanwhile)
        let unknown = devices.compactMap { d in d.isOutput && HiFiGuard.isBluetooth(d) ? d.bluetoothAddress : nil }
            .filter { bluetoothClasses[$0] == nil && !classAsked.contains($0) }
        if battery != nil, !unknown.isEmpty, now().timeIntervalSince(lastBatteryRead) >= 3 {
            classAsked.formUnion(unknown)   // once per device; the minute-by-minute read covers the rest
            readBattery()
        }
        if hiFiSwitchBackAt != nil { runHiFiGuard() }
        // the advice appears 2 s after "Switch back to hi-fi" with no state change of its own: publish it
        let advice = hiFiAdvice
        if advice != shownHiFiAdvice { shownHiFiAdvice = advice }
    }

    // MARK: Soundmap Space

    public func updateSpace(_ change: (inout SpaceSettings) -> Void) {
        var s = settings.space
        change(&s)
        guard s != settings.space else { return }
        let was = settings.space.enabled
        settings.space = s
        if s.enabled != was { addHistory(s.enabled ? "**Soundmap Space** is on for headphones." : "**Soundmap Space** is off.", .info) }
        applyPlans(); onChange?()
    }
    public func setAppSpace(_ bundleID: String, _ v: AppSpace?) { settings.apps[bundleID, default: AppSettings()].space = v; applyPlans() }
    public func setAppRoom(_ bundleID: String, _ r: RoomPreset?) { settings.apps[bundleID, default: AppSettings()].room = r; applyPlans() }

    /// Apps whose sound is rendered in Space right now (on a headphone output).
    public var spaceApps: [AppRow] {
        let r = router
        return playingApps.filter { a in a.outputs.contains { r.outputMode(a.bundleID, $0) == .binaural } }
    }
    /// Headphone outputs present now.
    public var headphoneOutputs: [AudioDevice] { let r = router; return outputDevices.filter { r.isHeadphones($0.uid) } }
    /// Space is rendering for at least one playing app (camera head tracking only runs then).
    public var spaceRendering: Bool { !spaceApps.isEmpty && !settings.space.compareOff }

    /// Camera head tracking: the listener's head pose (degrees) into every Space route.
    public func setHeadPose(yaw: Double, pitch: Double, roll: Double) { engine.setHeadPose(yaw: yaw, pitch: pitch, roll: roll) }

    // MARK: device sound (EQ, loudness, surround, headphones)

    public func setDeviceEQ(_ uid: String, _ eq: DeviceEQ) { settings.devices[uid, default: DeviceSettings()].eq = eq.isFlat && eq.preset == .flat ? nil : eq; applyPlans() }
    public func setDeviceLoudness(_ uid: String, _ on: Bool) { settings.devices[uid, default: DeviceSettings()].loudness = on ? true : nil; applyPlans() }
    public func setDeviceSurround(_ uid: String, _ on: Bool) {
        settings.devices[uid, default: DeviceSettings()].surround = on ? true : nil
        addHistory(on ? "**\(deviceName(uid))** plays a 5.1 upmix now (for a 5.1 soundbar or receiver)." : "**\(deviceName(uid))** plays stereo again.", .device)
        applyPlans()
    }
    public func setDeviceHeadphones(_ uid: String, _ h: Bool?) { settings.devices[uid, default: DeviceSettings()].headphones = h; applyPlans() }
    public func isHeadphones(_ uid: String) -> Bool { router.isHeadphones(uid) }
}

extension SoundmapController {
    /// What the main thread knows right now, from copies it already holds: nothing here asks the sound service or the
    /// engine queue anything (test CLI `--test-query`, fix round 24 Dec).
    public func debugState() -> [String: Any] {
        var d: [String: Any] = [:]
        d["time"] = Date().timeIntervalSince1970
        d["soundService"] = soundService.rawValue
        d["banner"] = soundServiceWaiting ? Self.waitingText : ""
        d["engineState"] = "\(engineState)"
        d["counters"] = engine.counters().dictionary
        d["routes"] = engine.debugDescription()
        d["errors"] = engine.errors
        d["problems"] = engine.problems
        d["tappedPIDs"] = engine.tappedPIDs().map { Int($0) }
        if let f = engine as? EngineFront { d["engineStepAge"] = (f.secondsSinceStep * 1000).rounded() / 1000 }
        d["looksStarted"] = gateway.looksStarted
        d["looksFinished"] = gateway.looksFinished
        d["devices"] = devices.count
        d["apps"] = apps.map { ["id": $0.bundleID, "playing": $0.isPlaying, "processes": $0.processObjectIDs.count] }
        d["doctor"] = doctor.summary
        if let p = pulse as? HALPulse { d["pulseLastAnswer"] = (p.lastAnswer * 1000).rounded() / 1000; d["pulseProbes"] = p.probes }
        d["mainThread"] = Thread.isMainThread
        return d
    }

    /// Tests: one slow tick of the v2 parts (Space info, battery, guard).
    public func tickForTests() { tickV2() }
}

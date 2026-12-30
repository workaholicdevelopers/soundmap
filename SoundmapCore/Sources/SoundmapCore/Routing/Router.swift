import Foundation

/// Pure routing decisions: which devices each app plays on and with what gain.
public struct Router {
    public var settings: SoundmapSettings
    /// Output devices that are present right now.
    public var outputs: [AudioDevice]
    public var systemDefaultUID: String?
    /// bundleID -> device UID chosen by "sound follows window"
    public var followTargets: [String: String] = [:]
    public var soloBundleID: String? = nil
    public var duckedBundleIDs: Set<String> = []
    public var activeScene: SoundScene? = nil
    /// v2: the connected headphones report head motion (the spatial mixer then tracks the head itself)
    public var headphoneMotion = false
    /// v2 fix round 1: Bluetooth address -> class of device minor type ("Headphones", "Loudspeaker", ...)
    public var bluetoothClasses: [String: String] = [:]

    public init(settings: SoundmapSettings, outputs: [AudioDevice], systemDefaultUID: String?) {
        self.settings = settings; self.outputs = outputs; self.systemDefaultUID = systemDefaultUID
    }

    public func isPresent(_ uid: String) -> Bool { outputs.contains { $0.uid == uid && $0.isAlive } }

    /// The main output: the system default, or the first present preferred output if the default is gone.
    public var mainOutputUID: String? {
        if let d = systemDefaultUID, isPresent(d) { return d }
        return fallbackUID(excluding: [])
    }

    /// First present device in the preferred order, then anything with outputs (built-in first).
    public func fallbackUID(excluding: Set<String>) -> String? {
        for uid in settings.preferredOutputOrder where !excluding.contains(uid) && isPresent(uid) { return uid }
        let candidates = outputs.filter { $0.isAlive && !excluding.contains($0.uid) && $0.transport != .virtual }
        return (candidates.first { $0.transport == .builtIn } ?? candidates.first ?? outputs.first { !excluding.contains($0.uid) })?.uid
    }

    /// When the preferred device order says a better device is present than the current default, returns it.
    public func preferredSwitch() -> String? {
        guard let first = settings.preferredOutputOrder.first(where: isPresent), first != systemDefaultUID else { return nil }
        // only switch "back" if the current default is lower in the order (or not in it)
        let cur = systemDefaultUID.flatMap { settings.preferredOutputOrder.firstIndex(of: $0) } ?? Int.max
        let idx = settings.preferredOutputOrder.firstIndex(of: first) ?? Int.max
        return idx < cur ? first : nil
    }

    public enum OutputReason: Equatable { case followsWindow, pinned, chosen, fallback, main }

    /// Devices this app should play on, and why.
    public func outputs(for bundleID: String) -> (uids: [String], reason: OutputReason) {
        let app = settings.app(bundleID)
        // "Movie": everything that is not pinned plays on the main output (the TV), unless the scene says otherwise
        if let sc = activeScene, sc.symbol == "movie", !app.pinned, sc.apps[bundleID]?.outputs == nil, let m = mainOutputUID {
            return ([m], .main)
        }
        if settings.followWindow, !app.pinned, let t = followTargets[bundleID], isPresent(t) {
            return ([t], .followsWindow)
        }
        let chosen = app.outputs.filter(isPresent)
        if !chosen.isEmpty { return (chosen, app.pinned ? .pinned : .chosen) }
        if let m = mainOutputUID { return ([m], app.outputs.isEmpty ? .main : .fallback) }
        return ([], .main)
    }

    public func effectiveGain(for bundleID: String) -> Double {
        let app = settings.app(bundleID)
        if settings.masterMuted || app.muted { return 0 }
        if let s = soloBundleID, s != bundleID { return 0 }
        var g = app.volume * settings.masterVolume
        if duckedBundleIDs.contains(bundleID) { g *= settings.duckingLevel }
        return max(0, min(4, g))
    }

    // MARK: v2 — Soundmap Space, surround, device EQ

    /// Space is on for this app (its own choice, else the global switch).
    public func spaceOn(_ bundleID: String) -> Bool { settings.app(bundleID).space.map { $0 == .on } ?? settings.space.enabled }

    /// Headphones: the user's word for the device, else what the device looks like.
    public func isHeadphones(_ uid: String) -> Bool {
        if let h = settings.device(uid).headphones { return h }
        guard let d = outputs.first(where: { $0.uid == uid }) else { return false }
        return d.looksLikeHeadphones(bluetoothMinorType: d.bluetoothAddress.flatMap { bluetoothClasses[$0] })
    }

    /// The output offers "Surround 5.1 upmix" (≥ 6 channels).
    public func canSurround(_ uid: String) -> Bool { (outputs.first { $0.uid == uid }?.outputChannels ?? 0) >= 6 }

    /// How this app plays on this output. Binaural only ever on headphones; speakers get bypass or Wide.
    public func outputMode(_ bundleID: String, _ uid: String) -> OutputMode {
        if settings.device(uid).surround == true && canSurround(uid) { return .surround51 }
        guard spaceOn(bundleID) else { return .stereo }
        if isHeadphones(uid) { return .binaural }
        return settings.space.speakers == .wide ? .wide : .stereo
    }

    public func plan(for app: AppAudio) -> RoutePlan? {
        let outs = outputs(for: app.bundleID).uids
        guard !outs.isEmpty, !app.processObjectIDs.isEmpty else { return nil }
        let sp = settings.space
        let specs = outs.map { uid -> RoutePlan.OutputSpec in
            let d = settings.device(uid)
            return RoutePlan.OutputSpec(gain: d.volume, balance: d.balance, delayMs: d.delayMs, mode: outputMode(app.bundleID, uid),
                                        loudness: d.loudness ?? false, eqGains: (d.eq?.isFlat ?? true) ? [] : d.eq!.gains,
                                        wideAmount: sp.wideAmount)
        }
        var space: RoutePlan.SpacePlan?
        if specs.contains(where: { $0.mode == .binaural || $0.mode == .surround51 }) {
            space = RoutePlan.SpacePlan(mix: sp.compareOff ? 0 : sp.strength, width: sp.width, layout: sp.layout,
                                        room: settings.app(app.bundleID).room ?? sp.room, earProfile: sp.earProfile,
                                        headphoneTracking: sp.headTracking && headphoneMotion)
        }
        return RoutePlan(bundleID: app.bundleID, processObjectIDs: app.processObjectIDs, outputUIDs: outs,
                         gain: effectiveGain(for: app.bundleID), eqGains: settings.app(app.bundleID).eq.gains,
                         limiterCeiling: (activeScene?.limiter ?? false) ? 0.35 : 0.98, outputs: specs, space: space,
                         playingObjectIDs: app.playingObjectIDs)
    }

    /// Which apps get ducked: every non-call app while a call app is playing.
    public static func ducked(playing: [AppAudio], settings: SoundmapSettings) -> Set<String> {
        guard settings.duckingEnabled, playing.contains(where: { settings.isCallApp($0.bundleID) }) else { return [] }
        return Set(playing.filter { !settings.isCallApp($0.bundleID) }.map(\.bundleID))
    }
}

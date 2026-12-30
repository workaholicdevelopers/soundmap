import Foundation

public enum Appearance: String, Codable, CaseIterable, Sendable {
    case system, dark, light
    public var label: String { rawValue.capitalized }
}

/// A keyboard shortcut (Carbon virtual key code + Carbon modifier mask).
public struct Shortcut: Codable, Hashable, Sendable {
    public var keyCode: UInt32
    public var modifiers: UInt32
    public init(keyCode: UInt32, modifiers: UInt32) { self.keyCode = keyCode; self.modifiers = modifiers }

    // Carbon modifier bits
    public static let cmd: UInt32 = 1 << 8, shift: UInt32 = 1 << 9, option: UInt32 = 1 << 11, control: UInt32 = 1 << 12
    /// ⌥⌘S
    public static let defaultPanel = Shortcut(keyCode: 1, modifiers: cmd | option)
    /// ⌥⌘M
    public static let defaultMicMute = Shortcut(keyCode: 46, modifiers: cmd | option)

    public var display: String {
        var s = ""
        if modifiers & Shortcut.control != 0 { s += "⌃" }
        if modifiers & Shortcut.option != 0 { s += "⌥" }
        if modifiers & Shortcut.shift != 0 { s += "⇧" }
        if modifiers & Shortcut.cmd != 0 { s += "⌘" }
        return s + Shortcut.keyName(keyCode)
    }

    public static func keyName(_ code: UInt32) -> String {
        let map: [UInt32: String] = [0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V", 11: "B", 12: "Q",
                                     13: "W", 14: "E", 15: "R", 16: "Y", 17: "T", 31: "O", 32: "U", 34: "I", 35: "P", 37: "L",
                                     38: "J", 40: "K", 45: "N", 46: "M", 49: "Space", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5"]
        return map[code] ?? "#\(code)"
    }
}

public enum EQPreset: String, Codable, CaseIterable, Sendable {
    case flat, voice, bass, movie, podcast, custom
    public var label: String { rawValue.capitalized }
    /// Gains (dB) for the 10 bands 31 Hz … 16 kHz.
    public var gains: [Double] {
        switch self {
        case .flat, .custom: return Array(repeating: 0, count: 10)
        case .voice: return [-6, -4, -2, 0, 2, 4, 4, 3, 1, -1]
        case .bass: return [6, 5, 4, 2, 0, 0, 0, 0, 0, 0]
        case .movie: return [4, 3, 1, 0, 0, 1, 2, 3, 3, 2]
        case .podcast: return [-4, -3, -1, 1, 3, 4, 3, 1, -1, -3]
        }
    }
}

public struct EQSettings: Codable, Hashable, Sendable {
    public static let bandFrequencies: [Double] = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    public var preset: EQPreset
    public var gains: [Double]
    public init(preset: EQPreset = .flat, gains: [Double]? = nil) {
        self.preset = preset
        self.gains = gains ?? preset.gains
    }
    public static let flat = EQSettings()
    public var isFlat: Bool { gains.allSatisfy { abs($0) < 0.01 } }
    /// From a file (fix round 3, B2): always ten bands, each a real number within ± 24 dB.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        preset = Lossy.get(decoder, c, .preset, EQPreset.flat)
        gains = Safe.gains(Lossy.get(decoder, c, .gains, preset.gains))
    }
}

/// v2: presets of the per-output-device EQ (10 bands 31 Hz … 16 kHz).
public enum DeviceEQPreset: String, Codable, CaseIterable, Sendable {
    case flat, airPods2, warm, bright, voice, custom
    public var label: String {
        switch self {
        case .flat: return "Flat"
        case .airPods2: return "AirPods 2"
        case .warm: return "Warm"
        case .bright: return "Bright"
        case .voice: return "Voice"
        case .custom: return "Custom"
        }
    }
    public var gains: [Double] {
        switch self {
        case .flat, .custom: return Array(repeating: 0, count: 10)
        // AirPods (2nd generation): a little sub-bass and air, a slight dip where they sound hard (2–4 kHz)
        case .airPods2: return [2.5, 1.5, 0.5, 0, 0, 0, -1.0, -1.5, 0.5, 2.0]
        case .warm: return [3, 2.5, 1.5, 0.5, 0, 0, -0.5, -1, -1.5, -2]
        case .bright: return [-1, -0.5, 0, 0, 0, 0.5, 1.5, 2.5, 3, 3]
        case .voice: return [-5, -3.5, -1.5, 0, 1.5, 3, 3, 2, 0.5, -1]
        }
    }
}

public struct DeviceEQ: Codable, Hashable, Sendable {
    public var preset: DeviceEQPreset
    public var gains: [Double]
    public init(preset: DeviceEQPreset = .flat, gains: [Double]? = nil) { self.preset = preset; self.gains = gains ?? preset.gains }
    public var isFlat: Bool { gains.allSatisfy { abs($0) < 0.01 } }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        preset = Lossy.get(decoder, c, .preset, DeviceEQPreset.flat)
        gains = Safe.gains(Lossy.get(decoder, c, .gains, preset.gains))
    }
}

/// v2: Soundmap Space for one app (nil in AppSettings = follow the global switch).
public enum AppSpace: String, Codable, CaseIterable, Sendable {
    case on, off
}

/// What speakers (non-headphone outputs) get while Space is on.
public enum SpeakerMode: String, Codable, CaseIterable, Sendable {
    case bypass, wide
    public var label: String { self == .bypass ? "Bypass" : "Wide" }
}

/// Soundmap Space (SPEC v2 V2–V5).
public struct SpaceSettings: Codable, Hashable, Sendable {
    /// on for every app on headphone outputs (apps can override)
    public var enabled = false
    /// A/B: listen to plain stereo for a moment without changing anything else
    public var compareOff = false
    public var strength = 0.85          // 0 … 1
    public var width = 1.0              // 0 … 1.5
    public var layout: BedLayout = .surround714
    public var room: RoomPreset = .off
    public var earProfile: EarProfileMode = .auto
    /// head tracking wanted (headphone motion when the headphones have it, else the camera if `cameraAllowed`)
    public var headTracking = false
    public var cameraAllowed = false
    public var speakers: SpeakerMode = .bypass
    public var wideAmount = 0.5
    public init() {}
    public init(from decoder: Decoder) throws {
        let d = SpaceSettings(); let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { Lossy.get(decoder, c, k, def) }
        enabled = v(.enabled, d.enabled); compareOff = v(.compareOff, d.compareOff)
        strength = Safe.number(v(.strength, d.strength), in: 0...1, or: d.strength)
        width = Safe.number(v(.width, d.width), in: 0...1.5, or: d.width)
        layout = v(.layout, d.layout); room = v(.room, d.room); earProfile = v(.earProfile, d.earProfile); headTracking = v(.headTracking, d.headTracking)
        cameraAllowed = v(.cameraAllowed, d.cameraAllowed); speakers = v(.speakers, d.speakers)
        wideAmount = Safe.number(v(.wideAmount, d.wideAmount), in: 0...1, or: d.wideAmount)
    }
}

/// Hi-Fi Guard (SPEC v2 V1).
public struct HiFiGuardSettings: Codable, Hashable, Sendable {
    public var enabled = true
    /// mics to use instead of a Bluetooth headset's mic, best first (device UIDs); empty = first non-Bluetooth mic
    public var preferredMics: [String] = []
    /// the user allowed the headset mic on purpose (a call); cleared when the headset disconnects
    public var allowHeadsetMic = false
    public var lowBatteryAlerts = true
    public init() {}
    public init(from decoder: Decoder) throws {
        let d = HiFiGuardSettings(); let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { Lossy.get(decoder, c, k, def) }
        enabled = v(.enabled, d.enabled); preferredMics = Array(Lossy.list(decoder, c, .preferredMics, d.preferredMics).prefix(64))
        allowHeadsetMic = v(.allowHeadsetMic, d.allowHeadsetMic); lowBatteryAlerts = v(.lowBatteryAlerts, d.lowBatteryAlerts)
    }
}

public struct AppSettings: Codable, Hashable, Sendable {
    public var volume: Double = 1.0          // 0…4
    public var muted: Bool = false
    public var outputs: [String] = []        // device UIDs; empty = follow the main output
    public var eq: EQSettings = .flat
    public var pinned: Bool = false          // never follows its window
    public var isCallApp: Bool? = nil        // nil = use the built-in list
    public var lastName: String? = nil
    /// v2: Soundmap Space for this app (nil = follow the global switch)
    public var space: AppSpace? = nil
    /// v2: room for this app (nil = the global room)
    public var room: RoomPreset? = nil
    public init() {}
    public init(volume: Double, muted: Bool = false, outputs: [String] = [], eq: EQSettings = .flat, pinned: Bool = false) {
        self.volume = volume; self.muted = muted; self.outputs = outputs; self.eq = eq; self.pinned = pinned
    }
    /// From a file (fix round 3, B2): missing keys are the usual values, the volume is a real number in 0…4.
    public init(from decoder: Decoder) throws {
        let d = AppSettings(); let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { Lossy.get(decoder, c, k, def) }
        volume = Safe.number(v(.volume, d.volume), in: 0...4, or: d.volume)
        muted = v(.muted, d.muted)
        outputs = Array(Lossy.list(decoder, c, .outputs, d.outputs).filter { !$0.isEmpty }.prefix(32))
        eq = v(.eq, d.eq); pinned = v(.pinned, d.pinned); isCallApp = v(.isCallApp, d.isCallApp)
        lastName = v(.lastName, d.lastName).map { Safe.text($0) }
        space = v(.space, d.space); room = v(.room, d.room)
    }
}

public struct DeviceSettings: Codable, Hashable, Sendable {
    public var friendlyName: String? = nil
    public var kind: DeviceKind? = nil       // user override
    public var volume: Double = 1.0          // software gain for routed audio (0…1)
    public var balance: Double = 0           // −1 (left) … +1 (right)
    public var delayMs: Double = 0           // lip-sync delay 0…500 (a file may say up to 2000)
    public var lastSeenName: String? = nil
    /// v2: EQ of this output (on top of each app's own EQ)
    public var eq: DeviceEQ? = nil
    /// v2: loudness levelling on this output
    public var loudness: Bool? = nil
    /// v2: "Surround 5.1 upmix" on a multichannel output
    public var surround: Bool? = nil
    /// v2: user says these are (true) / are not (false) headphones; nil = decide from the device
    public var headphones: Bool? = nil
    public init() {}
    /// The longest delay a settings file may ask for (the slider goes to 500 ms).
    public static let maxDelayMs: Double = 2000
    /// From a file (fix round 3, B2). `"delayMs": 1e300` crashed the app at every start: every number is made
    /// real and put inside its range here, before the engine sees it.
    public init(from decoder: Decoder) throws {
        let d = DeviceSettings(); let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { Lossy.get(decoder, c, k, def) }
        friendlyName = v(.friendlyName, d.friendlyName).map { Safe.text($0) }
        kind = v(.kind, d.kind)
        volume = Safe.number(v(.volume, d.volume), in: 0...1, or: d.volume)
        balance = Safe.number(v(.balance, d.balance), in: -1...1, or: d.balance)
        delayMs = Safe.number(v(.delayMs, d.delayMs), in: 0...Self.maxDelayMs, or: d.delayMs)
        lastSeenName = v(.lastSeenName, d.lastSeenName).map { Safe.text($0) }
        eq = v(.eq, d.eq); loudness = v(.loudness, d.loudness); surround = v(.surround, d.surround); headphones = v(.headphones, d.headphones)
    }
}

public enum SceneTrigger: Codable, Hashable, Sendable {
    case appStarts(bundleID: String)
    case deviceConnects(uid: String)
    case timeWindow(startMinute: Int, endMinute: Int)

    public var label: String {
        switch self {
        case let .appStarts(b): return "When \(b) starts playing"
        case let .deviceConnects(u): return "When \(u) connects"
        case let .timeWindow(s, e): return String(format: "Every day %02d:%02d–%02d:%02d", s / 60, s % 60, e / 60, e % 60)
        }
    }

    /// The same trigger with its numbers inside a day (0…1439 minutes).
    var safe: SceneTrigger {
        if case let .timeWindow(s, e) = self { return .timeWindow(startMinute: min(max(s, 0), 1439), endMinute: min(max(e, 0), 1439)) }
        return self
    }
}

public struct SceneAppState: Codable, Hashable, Sendable {
    public var volume: Double
    public var muted: Bool
    public var outputs: [String]?
    public init(volume: Double, muted: Bool = false, outputs: [String]? = nil) { self.volume = volume; self.muted = muted; self.outputs = outputs }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        volume = Safe.number(Lossy.get(decoder, c, .volume, 1.0), in: 0...4, or: 1)
        muted = Lossy.get(decoder, c, .muted, false)
        let o: [String]? = Lossy.get(decoder, c, .outputs, nil)
        outputs = o.map { Array($0.filter { !$0.isEmpty }.prefix(32)) }
    }
}

public struct SoundScene: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var subtitle: String
    public var symbol: String            // work | meeting | movie | night | custom
    public var builtIn: Bool
    public var masterVolume: Double?
    public var defaultOutputUID: String?
    public var apps: [String: SceneAppState]
    public var limiter: Bool             // Night: limiter on + lower peaks
    public var triggers: [SceneTrigger]
    public var autoEnabled: Bool

    public init(id: String, name: String, subtitle: String, symbol: String, builtIn: Bool = false, masterVolume: Double? = nil,
                defaultOutputUID: String? = nil, apps: [String: SceneAppState] = [:], limiter: Bool = false,
                triggers: [SceneTrigger] = [], autoEnabled: Bool = false) {
        self.id = id; self.name = name; self.subtitle = subtitle; self.symbol = symbol; self.builtIn = builtIn
        self.masterVolume = masterVolume; self.defaultOutputUID = defaultOutputUID; self.apps = apps; self.limiter = limiter
        self.triggers = triggers; self.autoEnabled = autoEnabled
    }

    /// From a file (fix round 3, B2): a scene needs its id; everything else has a usual value.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { Lossy.get(decoder, c, k, def) }
        id = Safe.text(try c.decode(String.self, forKey: .id), max: 100)
        guard !id.isEmpty else { throw DecodingError.dataCorruptedError(forKey: .id, in: c, debugDescription: "a scene without an id") }
        name = Safe.text(v(.name, "Scene")); subtitle = Safe.text(v(.subtitle, "")); symbol = Safe.text(v(.symbol, "custom"), max: 40)
        builtIn = v(.builtIn, false)
        let mv: Double? = v(.masterVolume, nil)
        masterVolume = mv.flatMap { $0.isFinite ? Safe.number($0, in: 0...1, or: 1) : nil }
        defaultOutputUID = v(.defaultOutputUID, nil)
        apps = Lossy.map(decoder, c, .apps, [:])
        limiter = v(.limiter, false)
        triggers = Array(Lossy.list(decoder, c, .triggers, [SceneTrigger]()).map(\.safe).prefix(32))
        autoEnabled = v(.autoEnabled, false)
    }

    public static let builtIns: [SoundScene] = [
        SoundScene(id: "work", name: "Work", subtitle: "speakers + headset", symbol: "work", builtIn: true, masterVolume: 0.72),
        SoundScene(id: "meeting", name: "Meeting", subtitle: "headset, music low", symbol: "meeting", builtIn: true,
                   apps: ["com.spotify.client": SceneAppState(volume: 0.3), "com.apple.Music": SceneAppState(volume: 0.3)],
                   triggers: [.appStarts(bundleID: "us.zoom.xos")], autoEnabled: true),
        SoundScene(id: "movie", name: "Movie", subtitle: "everything to TV", symbol: "movie", builtIn: true, masterVolume: 0.85),
        SoundScene(id: "night", name: "Night", subtitle: "quiet, no peaks", symbol: "night", builtIn: true, masterVolume: 0.4,
                   limiter: true, triggers: [.timeWindow(startMinute: 23 * 60, endMinute: 7 * 60)], autoEnabled: false),
    ]
}

/// Everything Soundmap remembers. Stored as JSON in ~/Library/Application Support/Soundmap/settings.json.
public struct SoundmapSettings: Codable, Hashable, Sendable {
    public var schema: Int = 1
    public var appearance: Appearance = .system
    public var launchAtLogin: Bool = false
    public var panelShortcut: Shortcut = .defaultPanel
    public var micMuteShortcut: Shortcut = .defaultMicMute
    public var followWindow: Bool = false
    // Fix round 24 Dec (A1): there is no "repair automatically" any more. On 23 Dec it restarted the Mac's sound
    // service 14 times for a screen a restart could not help. Old settings files may still carry the key
    // "autoRepair": it is not read (unknown keys are skipped) and never written again.
    public var duckingEnabled: Bool = true
    public var duckingLevel: Double = 0.30
    public var remoteEnabled: Bool = false
    public var remotePort: UInt16 = 7655
    public var pairedPhones: [String: String] = [:]     // token -> device name
    public var masterVolume: Double = 1.0
    public var masterMuted: Bool = false
    public var mainOutputUID: String? = nil             // nil = whatever macOS uses
    public var preferredOutputOrder: [String] = []
    public var alertDeviceUID: String? = nil
    public var inputDeviceUID: String? = nil
    public var scenes: [SoundScene] = SoundScene.builtIns
    /// No scene is active until the user (or a trigger) picks one: a scene shows Active only once its settings are applied.
    public var activeSceneID: String? = nil
    public var apps: [String: AppSettings] = [:]
    public var devices: [String: DeviceSettings] = [:]
    public var screenNames: [String: String] = [:]      // display stableKey -> friendly name
    public var screensWithAudio: [String] = []          // display stableKeys that have had audio before
    public var screensWithoutSpeakers: [String] = []    // user said: this screen has no speakers
    /// Fix round 24 Dec (A4): screens (display stableKey) whose sound a restart of the sound service did not bring
    /// back, and when that was tried. Sound Doctor shows them as a note without a Repair button, until their sound
    /// device appears again.
    public var restartDidNotHelp: [String: Date] = [:]
    public var callApps: [String] = SoundmapSettings.defaultCallApps
    public var onboardingDone: Bool = false
    public var engineEnabled: Bool = true
    /// v2
    public var space = SpaceSettings()
    public var hiFiGuard = HiFiGuardSettings()

    public init() {}

    public static let defaultCallApps = ["us.zoom.xos", "com.microsoft.teams2", "com.microsoft.teams", "com.apple.FaceTime",
                                          "net.whatsapp.WhatsApp", "desktop.WhatsApp", "com.tinyspeck.slackmacgap",
                                          "com.hnc.Discord", "com.skype.skype", "com.cisco.webexmeetingsapp", "com.google.Chrome.app.meet"]

    public func app(_ bundleID: String) -> AppSettings { apps[bundleID] ?? AppSettings() }
    public func device(_ uid: String) -> DeviceSettings { devices[uid] ?? DeviceSettings() }
    public func isCallApp(_ bundleID: String) -> Bool { apps[bundleID]?.isCallApp ?? callApps.contains(bundleID) }

    // Tolerant decoding: missing keys fall back to defaults so old files keep working.
    // Fix round 3 (B2): a key or an entry that is there but cannot be read is skipped on its own and written down
    // (`DecodeLosses`), and every number is made real and put inside its range (`Safe`).
    public init(from decoder: Decoder) throws {
        let d = SoundmapSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { Lossy.get(decoder, c, k, def) }
        func texts(_ k: CodingKeys, _ def: [String], max: Int = 500) -> [String] {
            Array(Lossy.list(decoder, c, k, def).filter { !$0.isEmpty }.prefix(max))
        }
        schema = v(.schema, d.schema); appearance = v(.appearance, d.appearance); launchAtLogin = v(.launchAtLogin, d.launchAtLogin)
        panelShortcut = v(.panelShortcut, d.panelShortcut); micMuteShortcut = v(.micMuteShortcut, d.micMuteShortcut)
        followWindow = v(.followWindow, d.followWindow)
        duckingEnabled = v(.duckingEnabled, d.duckingEnabled)
        duckingLevel = Safe.number(v(.duckingLevel, d.duckingLevel), in: 0...1, or: d.duckingLevel)
        remoteEnabled = v(.remoteEnabled, d.remoteEnabled)
        remotePort = v(.remotePort, d.remotePort)
        if remotePort < 1024 { remotePort = d.remotePort }      // 0 and the system's own ports are never ours
        pairedPhones = Self.safePhones(Lossy.map(decoder, c, .pairedPhones, d.pairedPhones))
        masterVolume = Safe.number(v(.masterVolume, d.masterVolume), in: 0...1, or: d.masterVolume)
        masterMuted = v(.masterMuted, d.masterMuted); mainOutputUID = v(.mainOutputUID, d.mainOutputUID)
        preferredOutputOrder = texts(.preferredOutputOrder, d.preferredOutputOrder); alertDeviceUID = v(.alertDeviceUID, d.alertDeviceUID)
        inputDeviceUID = v(.inputDeviceUID, d.inputDeviceUID)
        // scenes one by one; twice the same id is kept once; a list with nothing readable in it is the built-in list
        let got: ([SoundScene], Int)? = Lossy.counted(decoder, c, .scenes)
        if let got, !(got.0.isEmpty && got.1 > 0) {
            var seen = Set<String>()
            scenes = Array(got.0.filter { seen.insert($0.id).inserted }.prefix(200))
        } else {
            scenes = d.scenes
        }
        activeSceneID = v(.activeSceneID, d.activeSceneID)
        apps = Lossy.map(decoder, c, .apps, d.apps)
        devices = Lossy.map(decoder, c, .devices, d.devices)
        screenNames = Lossy.map(decoder, c, .screenNames, d.screenNames).mapValues { Safe.text($0) }
        screensWithAudio = texts(.screensWithAudio, d.screensWithAudio); screensWithoutSpeakers = texts(.screensWithoutSpeakers, d.screensWithoutSpeakers)
        restartDidNotHelp = Lossy.map(decoder, c, .restartDidNotHelp, d.restartDidNotHelp)
        callApps = texts(.callApps, d.callApps); onboardingDone = v(.onboardingDone, d.onboardingDone)
        engineEnabled = v(.engineEnabled, d.engineEnabled)
        space = v(.space, d.space); hiFiGuard = v(.hiFiGuard, d.hiFiGuard)
        // Fix round 4 (F1): the hard caps of the model (`SettingsLimits`: 500 apps, 100 scenes, 16 outputs per app,
        // 10 phones, 256 bytes a text). What a file holds beyond them is not taken in, and it is written down as a
        // loss, so the store keeps a copy of the file before it writes a smaller one.
        for line in enforceLimits() { Lossy.note(decoder, text: line) }
    }

    /// The shortest token a paired phone may have in the file. Soundmap's own are 48 characters. (The tester's file
    /// had `"pairedPhones": {"": ""}`: an empty token would have let anyone in who said hello with no token at all.)
    public static let minTokenLength = 32

    static func safePhones(_ p: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        for (token, name) in p where token.count >= minTokenLength && token.count <= 200 {
            out[token] = name.isEmpty ? "iPhone" : Safe.text(name, max: 60)
        }
        return out
    }
}

// MARK: - History

public struct HistoryEvent: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var date: Date
    /// Human sentence. Words wrapped in **double stars** are shown bold.
    public var text: String
    public var kind: Kind
    /// How many times this same line happened within an hour (nil = once); `date` is the latest.
    public var count: Int?
    public enum Kind: String, Codable, Sendable { case route, device, doctor, scene, ducking, info }
    public init(id: UUID = UUID(), date: Date = Date(), text: String, kind: Kind = .info, count: Int? = nil) {
        self.id = id; self.date = date; self.text = text; self.kind = kind; self.count = count
    }
    /// From a file (fix round 3, B2): a line needs its date and its text; the count is 1…1,000,000 or nothing.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = Lossy.get(decoder, c, .id, UUID())
        date = try c.decode(Date.self, forKey: .date)
        text = Safe.text(try c.decode(String.self, forKey: .text), max: 2000)
        kind = Lossy.get(decoder, c, .kind, Kind.info)
        let n: Int? = Lossy.get(decoder, c, .count, nil)
        count = n.map { min(max($0, 1), 1_000_000) }
    }
}

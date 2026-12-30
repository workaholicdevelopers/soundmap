import Foundation

// In-memory stand-ins for the system services. Used by unit tests, by the screenshot renderer,
// and by the app's `--demo <fixture.json>` mode. They never touch real audio hardware.

public final class FakeAudioSystem: AudioSystemProviding {
    /// Everything is answered from memory, so the gateway reads it on the caller's thread (tests see each change at once).
    public var answersInstantly: Bool { true }
    public var onChange: ((AudioSystemChange) -> Void)?
    public var deviceList: [AudioDevice] { didSet { onChange?(.devices) } }
    public var processList: [AudioProcess] { didSet { onChange?(.processes) } }
    public var defaultOutput: String? { didSet { onChange?(.defaultOutput) } }
    public var defaultSystemOutput: String? { didSet { onChange?(.defaultSystemOutput) } }
    public var defaultInput: String? { didSet { if defaultInput != oldValue { onChange?(.defaultInput) } } }
    public var volumes: [String: Double] = [:]
    public var mutes: [String: Bool] = [:]

    public init(devices: [AudioDevice] = [], processes: [AudioProcess] = [], defaultOutput: String? = nil) {
        deviceList = devices; processList = processes
        self.defaultOutput = defaultOutput ?? devices.first(where: \.isOutput)?.uid
        defaultSystemOutput = self.defaultOutput
        defaultInput = devices.first(where: \.isInput)?.uid
        for d in devices where d.hasHardwareVolume { volumes[d.uid] = 0.5 }
    }

    public func devices() -> [AudioDevice] { deviceList }
    public func processes() -> [AudioProcess] { processList }
    public func defaultOutputUID() -> String? { defaultOutput }
    public func defaultSystemOutputUID() -> String? { defaultSystemOutput }
    public func defaultInputUID() -> String? { defaultInput }
    public func setDefaultOutput(uid: String) -> Bool { guard deviceList.contains(where: { $0.uid == uid }) else { return false }; defaultOutput = uid; return true }
    public func setDefaultSystemOutput(uid: String) -> Bool { guard deviceList.contains(where: { $0.uid == uid }) else { return false }; defaultSystemOutput = uid; return true }
    public func setDefaultInput(uid: String) -> Bool { defaultInput = uid; return true }
    public func hardwareVolume(uid: String) -> Double? { volumes[uid] }
    public func setHardwareVolume(uid: String, _ v: Double) -> Bool { guard volumes[uid] != nil else { return false }; volumes[uid] = v; return true }
    public func hardwareMute(uid: String) -> Bool? { mutes[uid] }
    public func setHardwareMute(uid: String, _ m: Bool) -> Bool { mutes[uid] = m; return true }
    public var inputMutes: [String: Bool] = [:]
    public func inputMute(uid: String) -> Bool? { inputMutes[uid] ?? false }
    /// mics with no mute switch and no input volume (fix round v2-1)
    public var unmutableInputs: Set<String> = []
    public func setInputMute(uid: String, _ m: Bool) -> Bool { guard !unmutableInputs.contains(uid) else { return false }; inputMutes[uid] = m; return true }
    public func startListening() {}
    public func stopListening() {}

    public func unplug(_ uid: String) { deviceList.removeAll { $0.uid == uid }; if defaultOutput == uid { defaultOutput = deviceList.first(where: \.isOutput)?.uid } }
    public func plug(_ d: AudioDevice) { deviceList.append(d) }
}

public final class FakeDisplays: DisplayProviding {
    public var onChange: (() -> Void)?
    public var list: [DisplayInfo] { didSet { onChange?() } }
    public var driverUIDs: [String]
    public init(_ list: [DisplayInfo], driverUIDs: [String] = []) { self.list = list; self.driverUIDs = driverUIDs }
    public func displays() -> [DisplayInfo] { list }
    public func displayAudioDriverUIDs() -> [String] { driverUIDs }
    public func startListening() {}
    public func stopListening() {}
}

public final class FakeProcessInfo: ProcessInfoProviding {
    public var responsible: [Int32: Int32] = [:]
    public var bundles: [Int32: String] = [:]
    public var names: [String: String] = [:]
    public var running: [String] = []
    public init(names: [String: String] = [:], running: [String] = []) { self.names = names; self.running = running }
    public func responsiblePID(for pid: Int32) -> Int32? { responsible[pid] }
    public func bundleID(forPID pid: Int32) -> String? { bundles[pid] }
    public func appName(forBundleID bundleID: String) -> String? { names[bundleID] }
    /// A fixture app without a bundle ("pid:7103", "afplay · 7103") names its process like the real one ("afplay").
    public func processName(forPID pid: Int32) -> String? { names["pid:\(pid)"].map { $0.components(separatedBy: " · ")[0] } ?? "process \(pid)" }
    public func runningAppBundleIDs() -> [String] { running }
    /// processes that have exited since the sound service listed them
    public var gone: Set<Int32> = []
    public func processExists(_ pid: Int32) -> Bool { !gone.contains(pid) }
}

/// A whole desk described in JSON (displays, devices, playing apps, levels). See Tests/Fixtures/demo-desk.json.
public struct DeskFixture: Codable {
    public struct FixtureApp: Codable {
        public var bundleID: String
        public var name: String
        public var pid: Int32
        public var playing: Bool
        public var volume: Double
        public var muted: Bool?
        public var outputs: [String]?
        public var eq: String?
        public var pinned: Bool?
        public var level: Double?
        public var windowOnDisplay: Int?   // index into displays
        public init(bundleID: String, name: String, pid: Int32, playing: Bool, volume: Double, muted: Bool? = nil, outputs: [String]? = nil,
                    eq: String? = nil, pinned: Bool? = nil, level: Double? = nil, windowOnDisplay: Int? = nil) {
            self.bundleID = bundleID; self.name = name; self.pid = pid; self.playing = playing; self.volume = volume; self.muted = muted
            self.outputs = outputs; self.eq = eq; self.pinned = pinned; self.level = level; self.windowOnDisplay = windowOnDisplay
        }
    }
    public var displays: [DisplayInfo]
    public var devices: [AudioDevice]
    public var defaultOutput: String
    public var alertDevice: String?
    public var deviceNames: [String: String]
    public var deviceKinds: [String: DeviceKind]?
    public var screenNames: [String: String]
    public var apps: [FixtureApp]
    /// device UIDs that disappeared in the 18 Dec incident (screen has picture, no sound)
    public var missingAudioCase: [String]?
    public var history: [String]?
    public var masterVolume: Double?

    public static func load(_ url: URL) throws -> DeskFixture {
        try JSONDecoder().decode(DeskFixture.self, from: Data(contentsOf: url))
    }

    public func makeAudioSystem(missingAudio: Bool = false) -> FakeAudioSystem {
        let gone = Set(missingAudio ? (missingAudioCase ?? []) : [])
        let devs = devices.filter { !gone.contains($0.uid) }
        let procs = apps.enumerated().map { i, a in
            AudioProcess(id: AudioObjectIDValue(500 + i), pid: a.pid, bundleID: a.bundleID, isRunningOutput: a.playing)
        }
        let sys = FakeAudioSystem(devices: devs, processes: procs, defaultOutput: defaultOutput)
        sys.defaultSystemOutput = alertDevice ?? defaultOutput
        return sys
    }

    public func makeDisplays(missingAudio: Bool = false) -> FakeDisplays {
        let gone = Set(missingAudio ? (missingAudioCase ?? []) : [])
        let drivers = displays.compactMap(\.edidUUID).filter { !gone.contains($0) }
        return FakeDisplays(displays, driverUIDs: drivers)
    }

    public func makeProcessInfo() -> FakeProcessInfo {
        var names: [String: String] = [:]
        for a in apps { names[a.bundleID] = a.name }
        return FakeProcessInfo(names: names, running: apps.map(\.bundleID))
    }

    public func applyNames(to s: inout SoundmapSettings) {
        for (uid, name) in deviceNames { s.devices[uid, default: DeviceSettings()].friendlyName = name }
        for (uid, kind) in deviceKinds ?? [:] { s.devices[uid, default: DeviceSettings()].kind = kind }
        for (k, name) in screenNames { s.screenNames[k] = name }
        for a in apps {
            var st = AppSettings(volume: a.volume, muted: a.muted ?? false, outputs: a.outputs ?? [])
            if let e = a.eq, let p = EQPreset(rawValue: e) { st.eq = EQSettings(preset: p) }
            st.pinned = a.pinned ?? false
            s.apps[a.bundleID] = st
        }
        s.alertDeviceUID = alertDevice
        s.screensWithAudio = displays.filter(\.supportsAudio).map(\.stableKey)
        if let m = masterVolume { s.masterVolume = m }
    }
}

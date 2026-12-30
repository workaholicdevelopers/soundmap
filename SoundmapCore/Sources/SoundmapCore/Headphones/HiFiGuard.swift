import Foundation

/// What the Hi-Fi Guard sees about the Bluetooth headset that is the main output.
public struct HeadsetStatus: Equatable, Sendable {
    public var outputUID: String
    public var name: String
    /// the headset's own microphone device (Bluetooth headsets show up as two Core Audio devices)
    public var micUID: String?
    public var sampleRate: Double
    /// Bluetooth dropped to the hands-free (call) profile: low sample rate, mono
    public var callMode: Bool
    /// apps holding the headset mic right now (bundle IDs)
    public var micHolders: [String]
    /// the default input is (still) the headset mic
    public var defaultInputIsHeadsetMic: Bool

    /// "Hi-Fi · 48 kHz" / "Call mode · 24 kHz"
    public var qualityLabel: String { "\(callMode ? "Call mode" : "Hi-Fi") · \(Self.rateLabel(sampleRate))" }
    public static func rateLabel(_ r: Double) -> String {
        guard r > 0 else { return "—" }
        let k = r / 1000
        return k == k.rounded() ? "\(Int(k)) kHz" : String(format: "%.1f kHz", k)
    }
}

/// Hi-Fi Guard decisions (SPEC v2 V1). Pure: the controller feeds it the device list and acts on the result.
public enum HiFiGuard {
    public struct Decision: Equatable, Sendable {
        public var status: HeadsetStatus?
        /// move the default input to this mic now
        public var switchInputTo: String?
    }

    public static func isBluetooth(_ d: AudioDevice) -> Bool { d.transport == .bluetooth || d.transport == .bluetoothLE }

    /// The Bluetooth headset that is the main output, and its microphone.
    public static func headset(devices: [AudioDevice], mainOutputUID: String?) -> (output: AudioDevice, mic: AudioDevice?)? {
        guard let uid = mainOutputUID, let out = devices.first(where: { $0.uid == uid && $0.isOutput }), isBluetooth(out) else { return nil }
        let mic = devices.first { d in
            d.isInput && isBluetooth(d) && d.uid != out.uid &&
                ((d.bluetoothAddress != nil && d.bluetoothAddress == out.bluetoothAddress) || (out.bluetoothAddress == nil && d.name == out.name))
        } ?? (out.isInput ? out : nil)
        return (out, mic)
    }

    /// The mic to use instead of a headset's: the first present preferred mic, else the first non-Bluetooth,
    /// non-virtual input (a USB headset, a webcam, the Mac's own mic).
    public static func replacementMic(devices: [AudioDevice], settings: HiFiGuardSettings) -> AudioDevice? {
        let inputs = devices.filter { $0.isInput && !$0.isHidden && $0.isAlive }
        for uid in settings.preferredMics { if let d = inputs.first(where: { $0.uid == uid && !isBluetooth($0) }) { return d } }
        return inputs.first { !isBluetooth($0) && $0.transport != .virtual && $0.transport != .aggregate }
    }

    /// `ownPID`: Soundmap itself never counts as holding the mic (its route to a device that has a mic shows up as input).
    public static func decide(devices: [AudioDevice], processes: [AudioProcess], mainOutputUID: String?, defaultInputUID: String?,
                              settings: HiFiGuardSettings, ownPID: Int32 = getpid()) -> Decision {
        guard let hs = headset(devices: devices, mainOutputUID: mainOutputUID) else { return Decision(status: nil, switchInputTo: nil) }
        let micID = hs.mic?.id
        let holders = processes.filter { p in p.pid != ownPID && p.isRunningInput && micID != nil && (p.inputDeviceIDs ?? []).contains(micID!) }
            .map(\.bundleID)
        let rate = hs.output.sampleRate
        let onHeadsetMic = defaultInputUID != nil && (defaultInputUID == hs.mic?.uid
            || devices.first(where: { $0.uid == defaultInputUID })?.bluetoothAddress.map { $0 == hs.output.bluetoothAddress } == true)
        let status = HeadsetStatus(outputUID: hs.output.uid, name: hs.output.name, micUID: hs.mic?.uid, sampleRate: rate,
                                   callMode: (rate > 0 && rate < 44_100) || !holders.isEmpty, micHolders: Array(Set(holders)).sorted(),
                                   defaultInputIsHeadsetMic: onHeadsetMic)
        var target: String?
        if settings.enabled, !settings.allowHeadsetMic, onHeadsetMic, let r = replacementMic(devices: devices, settings: settings) {
            target = r.uid
        }
        return Decision(status: status, switchInputTo: target)
    }
}

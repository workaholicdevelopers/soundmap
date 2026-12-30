import CoreAudio
import Foundation

public enum AudioSystemChange: Sendable, Equatable {
    case devices, defaultOutput, defaultSystemOutput, defaultInput, processes, deviceAlive(UInt32), serviceRestarted
}

/// Everything Soundmap needs from the Core Audio HAL, behind a protocol so the logic can be tested with fakes.
///
/// Fix round 24 Dec (D1): the controller never calls any of this itself. `AudioGateway` does, on its own queue, and
/// hands the main thread a finished `SystemSnapshot`. Only a provider that `answersInstantly` (a fake that reads from
/// memory) is asked on the caller's thread.
public protocol AudioSystemProviding: AnyObject {
    /// true: every call returns at once from memory (fakes). The real system never does.
    var answersInstantly: Bool { get }
    func devices() -> [AudioDevice]
    func processes() -> [AudioProcess]
    /// The process objects that play right now: one cheap question per process, no full look.
    func playingObjects() -> Set<AudioObjectIDValue>
    /// PID hints for a few new clients between full looks. The gateway uses these only to
    /// decide whether a normal look should be brought forward.
    func newClients(excluding seen: Set<AudioObjectIDValue>) -> [AudioObjectIDValue: Int32]
    func defaultOutputUID() -> String?
    func defaultSystemOutputUID() -> String?
    func defaultInputUID() -> String?
    @discardableResult func setDefaultOutput(uid: String) -> Bool
    @discardableResult func setDefaultSystemOutput(uid: String) -> Bool
    @discardableResult func setDefaultInput(uid: String) -> Bool
    func hardwareVolume(uid: String) -> Double?
    @discardableResult func setHardwareVolume(uid: String, _ v: Double) -> Bool
    func hardwareMute(uid: String) -> Bool?
    @discardableResult func setHardwareMute(uid: String, _ m: Bool) -> Bool
    func inputMute(uid: String) -> Bool?
    @discardableResult func setInputMute(uid: String, _ m: Bool) -> Bool
    /// Called whenever something changes, on any queue (the gateway takes it from there).
    var onChange: ((AudioSystemChange) -> Void)? { get set }
    func startListening()
    func stopListening()
    /// The per-device and per-process listeners follow the device and process lists (called by the gateway, on its
    /// queue, after either list changed).
    func syncListeners()
}

public extension AudioSystemProviding {
    var answersInstantly: Bool { false }
    func playingObjects() -> Set<AudioObjectIDValue> { Set(processes().filter(\.isRunningOutput).map(\.id)) }
    func syncListeners() {}
    func newClients(excluding seen: Set<AudioObjectIDValue>) -> [AudioObjectIDValue: Int32] { [:] }
}

/// The real Core Audio implementation.
///
/// Every question about a process is a round trip to the Mac's sound service: with 38 audio processes one full look
/// took 41–72 ms in the original measurement. Fix round 24 Dec: NOTHING here may run on the main thread (the helpers in `CA`
/// stop the process if it does, in Debug builds and under SOUNDMAP_ASSERT_OFF_MAIN). All of it is called by
/// `AudioGateway` on its queue; the state below belongs to that queue.
public final class CoreAudioSystem: AudioSystemProviding, @unchecked Sendable {
    static let testHeadsetUID = ProcessInfo.processInfo.environment["SOUNDMAP_TEST_HEADSET"]
    /// Set on the main thread, called on the listener queue: behind a lock.
    public var onChange: ((AudioSystemChange) -> Void)? {
        get { flagLock.lock(); defer { flagLock.unlock() }; return handler }
        set { flagLock.lock(); handler = newValue; flagLock.unlock() }
    }
    private var handler: ((AudioSystemChange) -> Void)?
    private let system = AudioObjectID(kAudioObjectSystemObject)
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var aliveListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var processListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    /// v2: per-process "is running input" and per-device sample rate (Hi-Fi Guard: Bluetooth call mode)
    private var inputListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var rateListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var jackListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    /// Core Audio delivers notifications here, never on the main queue: a tap or aggregate made while main-queue
    /// listeners were waiting timed out (about 1.5 s per try, "AudioHardwareCreateProcessTap failed").
    static let listenerQueue = DispatchQueue(label: "soundmap.coreaudio-listeners")
    private var listening = false
    /// what never changes for a process object
    private var identities: [AudioObjectID: (pid: pid_t, bundleID: String)] = [:]
    /// device UID -> object ID as of the last look at the device list
    private var idByUID: [String: AudioObjectID] = [:]
    private let flagLock = NSLock()
    private var restarted = false
    private var resync = false
    /// Names that belong to our own private devices (never listed).
    public static let ownDevicePrefix = "Soundmap-"

    public init() {}
    deinit {
        // listeners end with the object; taking them off is a call into the sound service, so never here on the
        // main thread
        let all = listeners
        let subs: [([AudioObjectID: AudioObjectPropertyListenerBlock], AudioObjectPropertySelector, AudioObjectPropertyScope)] = [
            (aliveListeners, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal),
            (processListeners, kAudioProcessPropertyIsRunningOutput, kAudioObjectPropertyScopeGlobal),
            (inputListeners, kAudioProcessPropertyIsRunningInput, kAudioObjectPropertyScopeGlobal),
            (rateListeners, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
            (jackListeners, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput)]
        guard !all.isEmpty || subs.contains(where: { !$0.0.isEmpty }) else { return }
        DispatchQueue.global(qos: .utility).async {
            for (id, a, block) in all { var aa = a; AudioObjectRemovePropertyListenerBlock(id, &aa, Self.listenerQueue, block) }
            for (table, sel, scope) in subs {
                for (id, block) in table { var a = CA.address(sel, scope); AudioObjectRemovePropertyListenerBlock(id, &a, Self.listenerQueue, block) }
            }
        }
    }

    public func devices() -> [AudioDevice] {
        let list = CA.array(system, kAudioHardwarePropertyDevices, of: AudioObjectID.self).compactMap(device(for:))
        idByUID = Dictionary(list.map { ($0.uid, AudioObjectID($0.id)) }, uniquingKeysWith: { a, _ in a })
        return list
    }

    /// The object behind a UID: the last look's answer when it still holds, else asked.
    private func id(forUID uid: String) -> AudioObjectID? {
        if let id = idByUID[uid], CA.string(id, kAudioDevicePropertyDeviceUID) == uid { return id }
        let id = CA.deviceID(forUID: uid)
        idByUID[uid] = id
        return id
    }

    func device(for id: AudioObjectID) -> AudioDevice? {
        guard let uid = CA.string(id, kAudioDevicePropertyDeviceUID) else { return nil }
        let name = CA.string(id, kAudioObjectPropertyName) ?? uid
        if name.hasPrefix(Self.ownDevicePrefix) || uid.hasPrefix(Self.ownDevicePrefix) { return nil }
        var transport = CA.transport(CA.get(id, kAudioDevicePropertyTransportType, default: UInt32(0)))
        // VM tests only: SOUNDMAP_TEST_HEADSET=<uid> makes that device look like a Bluetooth headset (the VM has none)
        if let fake = Self.testHeadsetUID, fake == uid { transport = .bluetooth }
        let out = CA.channelCount(id, scope: kAudioObjectPropertyScopeOutput)
        let inp = CA.channelCount(id, scope: kAudioObjectPropertyScopeInput)
        let hidden: UInt32 = CA.get(id, kAudioDevicePropertyIsHidden, default: 0)
        let alive: UInt32 = CA.get(id, kAudioDevicePropertyDeviceIsAlive, default: 1)
        var d = AudioDevice(id: id, uid: uid, name: name,
                            manufacturer: CA.string(id, kAudioObjectPropertyManufacturer) ?? "",
                            transport: transport, outputChannels: out, inputChannels: inp,
                            sampleRate: CA.get(id, kAudioDevicePropertyNominalSampleRate, default: Float64(0)),
                            hasHardwareVolume: volumeElement(id) != nil,
                            isAlive: alive != 0, isHidden: hidden != 0)
        if transport == .aggregate { d.isMultiOutput = CA.isStackedAggregate(id) }
        if transport == .builtIn, out > 0, CA.has(id, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput) {
            d.headphoneJack = CA.get(id, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput, default: UInt32(0)) == 0x6864706E   // 'hdpn'
        }
        return d
    }

    /// The full look.
    /// process objects that have been read in full before, and those seen once without being read (round 3b)
    private var readInFull: Set<AudioObjectID> = []
    private var seenOnce: Set<AudioObjectID> = []

    public func processes() -> [AudioProcess] {
        flagLock.lock(); let again = restarted; restarted = false; flagLock.unlock()
        if again { identities = [:] }   // the sound service restarted: object numbers start again
        let ids = CA.array(system, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self)
        let present = Set(ids)
        identities = identities.filter { present.contains($0.key) }
        // Round 3b (E11): a process that is seen for the first time and does not play is asked only whose it is
        // (three questions instead of four or six). Most such processes are helper programs that are gone before the
        // next look; one that stays is read in full from its second sighting on, one that plays at once.
        if again { readInFull = []; seenOnce = [] }
        readInFull.formIntersection(present)
        let before = seenOnce.intersection(present)
        var firstSightings: Set<AudioObjectID> = []
        defer { seenOnce = firstSightings }
        return ids.compactMap { id -> AudioProcess? in
            if !readInFull.contains(id), !before.contains(id), CA.quick(id, kAudioProcessPropertyIsRunningOutput) == 0 {
                // (round 3c: it is reported, with whose it is and nothing else, so that an app whose route is being
                // kept between two sounds can take its new helper in before the helper plays)
                firstSightings.insert(id)
                let pid = CA.get(id, kAudioProcessPropertyPID, default: pid_t(-1))
                return AudioProcess(id: id, pid: pid, bundleID: CA.string(id, kAudioProcessPropertyBundleID) ?? "",
                                    isRunningOutput: false, isRunningInput: false, outputDeviceIDs: [], inputDeviceIDs: [])
            }
            readInFull.insert(id)
            let who: (pid: pid_t, bundleID: String)
            if let known = identities[id] { who = known } else {
                who = (CA.get(id, kAudioProcessPropertyPID, default: pid_t(-1)), CA.string(id, kAudioProcessPropertyBundleID) ?? "")
                if who.pid > 0, !who.bundleID.isEmpty { identities[id] = who }
            }
            let running = CA.quick(id, kAudioProcessPropertyIsRunningOutput)
            let runningIn = CA.quick(id, kAudioProcessPropertyIsRunningInput)
            let devs = running != 0 ? CA.array(id, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput, of: AudioObjectID.self) : []
            let ins = runningIn != 0 ? CA.array(id, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput, of: AudioObjectID.self) : []
            return AudioProcess(id: id, pid: who.pid, bundleID: who.bundleID,
                                isRunningOutput: running != 0, isRunningInput: runningIn != 0, outputDeviceIDs: devs, inputDeviceIDs: ins)
        }
    }

    /// One list, then just the PID of at most four new clients. No per-device look, no listener
    /// changes, no queries about any of the existing apps.
    public func newClients(excluding seen: Set<AudioObjectIDValue>) -> [AudioObjectIDValue: Int32] {
        let ids = CA.array(system, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self)
        var found: [AudioObjectIDValue: Int32] = [:]
        for id in ids.lazy.filter({ !seen.contains($0) }).prefix(4) {
            found[id] = CA.get(id, kAudioProcessPropertyPID, default: pid_t(-1))
        }
        return found
    }

    /// One question per process.
    public func playingObjects() -> Set<AudioObjectIDValue> {
        Set(CA.array(system, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self)
            .filter { CA.quick($0, kAudioProcessPropertyIsRunningOutput) != 0 })
    }

    private func uid(ofDefault selector: AudioObjectPropertySelector) -> String? {
        let id: AudioObjectID = CA.get(system, selector, default: AudioObjectID(kAudioObjectUnknown))
        return id == kAudioObjectUnknown ? nil : CA.string(id, kAudioDevicePropertyDeviceUID)
    }
    public func defaultOutputUID() -> String? { uid(ofDefault: kAudioHardwarePropertyDefaultOutputDevice) }
    public func defaultSystemOutputUID() -> String? { uid(ofDefault: kAudioHardwarePropertyDefaultSystemOutputDevice) }
    public func defaultInputUID() -> String? { uid(ofDefault: kAudioHardwarePropertyDefaultInputDevice) }

    private func setDefault(_ selector: AudioObjectPropertySelector, uid: String) -> Bool {
        guard let id = id(forUID: uid) else { return false }
        return CA.set(system, selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain, id) == noErr
    }
    public func setDefaultOutput(uid: String) -> Bool { setDefault(kAudioHardwarePropertyDefaultOutputDevice, uid: uid) }
    public func setDefaultSystemOutput(uid: String) -> Bool { setDefault(kAudioHardwarePropertyDefaultSystemOutputDevice, uid: uid) }
    public func setDefaultInput(uid: String) -> Bool { setDefault(kAudioHardwarePropertyDefaultInputDevice, uid: uid) }

    /// The element that carries a settable output volume (main, or channel 1), if any.
    private func volumeElement(_ id: AudioObjectID) -> AudioObjectPropertyElement? {
        for el: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1]
        where CA.isSettable(id, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, el) { return el }
        return nil
    }

    public func hardwareVolume(uid: String) -> Double? {
        guard let id = id(forUID: uid), let el = volumeElement(id) else { return nil }
        return Double(CA.get(id, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, el, default: Float32(0)))
    }

    public func setHardwareVolume(uid: String, _ v: Double) -> Bool {
        guard let id = id(forUID: uid), let el = volumeElement(id) else { return false }
        let value = Float32(min(1, max(0, v)))
        if el == kAudioObjectPropertyElementMain {
            return CA.set(id, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, el, value) == noErr
        }
        var ok = false
        for ch: AudioObjectPropertyElement in 1...UInt32(max(1, CA.channelCount(id, scope: kAudioObjectPropertyScopeOutput)))
        where CA.isSettable(id, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, ch) {
            ok = CA.set(id, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, ch, value) == noErr || ok
        }
        return ok
    }

    public func hardwareMute(uid: String) -> Bool? {
        guard let id = id(forUID: uid), CA.isSettable(id, kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput) else { return nil }
        return CA.get(id, kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput, default: UInt32(0)) != 0
    }

    public func setHardwareMute(uid: String, _ m: Bool) -> Bool {
        guard let id = id(forUID: uid), CA.isSettable(id, kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput) else { return false }
        return CA.set(id, kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain, UInt32(m ? 1 : 0)) == noErr
    }

    public func inputMute(uid: String) -> Bool? {
        guard let id = id(forUID: uid), CA.has(id, kAudioDevicePropertyMute, kAudioObjectPropertyScopeInput) else { return nil }
        return CA.get(id, kAudioDevicePropertyMute, kAudioObjectPropertyScopeInput, default: UInt32(0)) != 0
    }

    /// Mutes the microphone: the device mute control if it has one, otherwise input volume 0 (restored on unmute).
    public func setInputMute(uid: String, _ m: Bool) -> Bool {
        guard let id = id(forUID: uid) else { return false }
        if CA.isSettable(id, kAudioDevicePropertyMute, kAudioObjectPropertyScopeInput) {
            return CA.set(id, kAudioDevicePropertyMute, kAudioObjectPropertyScopeInput, kAudioObjectPropertyElementMain, UInt32(m ? 1 : 0)) == noErr
        }
        var any = false
        for el: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1, 2]
        where CA.isSettable(id, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeInput, el) {
            if m { savedInputVolume[uid] = Double(CA.get(id, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeInput, el, default: Float32(1))) }
            let v = Float32(m ? 0 : (savedInputVolume[uid] ?? 1))
            CA.set(id, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeInput, el, v)
            any = true
        }
        // no mute switch and no input volume: this mic cannot be muted from outside (fix round v2-1: never claim it is)
        return any
    }
    private var savedInputVolume: [String: Double] = [:]

    // MARK: listening

    public func startListening() {
        guard !listening else { return }
        CA.offMain()
        listening = true
        let pairs: [(AudioObjectPropertySelector, AudioSystemChange)] = [
            (kAudioHardwarePropertyDevices, .devices),
            (kAudioHardwarePropertyDefaultOutputDevice, .defaultOutput),
            (kAudioHardwarePropertyDefaultSystemOutputDevice, .defaultSystemOutput),
            (kAudioHardwarePropertyDefaultInputDevice, .defaultInput),
            (kAudioHardwarePropertyProcessObjectList, .processes),
            (kAudioHardwarePropertyServiceRestarted, .serviceRestarted),
        ]
        for (sel, change) in pairs {
            var a = CA.address(sel)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self else { return }
                if change == .serviceRestarted { self.flagLock.lock(); self.restarted = true; self.resync = true; self.flagLock.unlock() }
                self.onChange?(change)
            }
            if AudioObjectAddPropertyListenerBlock(system, &a, Self.listenerQueue, block) == noErr {
                listeners.append((system, a, block))
            }
        }
        syncListeners()
    }

    /// Per-device "is alive" and per-process "is running output" listeners.
    public func syncListeners() {
        guard listening else { return }
        CA.offMain()
        let ids = Set(CA.array(system, kAudioHardwarePropertyDevices, of: AudioObjectID.self))
        let procs = Set(CA.array(system, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self))
        flagLock.lock(); let again = resync; resync = false; flagLock.unlock()
        // nothing came or went since the last time (an "is playing" change, say): nothing to do
        if !again, ids == syncedDevices, procs == syncedProcesses { return }
        let devicesChanged = again || ids != syncedDevices
        syncedDevices = ids; syncedProcesses = procs
        for (id, block) in aliveListeners where !ids.contains(id) {
            var a = CA.address(kAudioDevicePropertyDeviceIsAlive)
            AudioObjectRemovePropertyListenerBlock(id, &a, Self.listenerQueue, block)
            aliveListeners[id] = nil
        }
        for id in ids where aliveListeners[id] == nil {
            var a = CA.address(kAudioDevicePropertyDeviceIsAlive)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.onChange?(.deviceAlive(id)) }
            if AudioObjectAddPropertyListenerBlock(id, &a, Self.listenerQueue, block) == noErr { aliveListeners[id] = block }
        }
        sync(&processListeners, ids: procs, selector: kAudioProcessPropertyIsRunningOutput, change: .processes)
        sync(&inputListeners, ids: procs, selector: kAudioProcessPropertyIsRunningInput, change: .processes)
        guard devicesChanged else { return }   // the rest is about devices
        sync(&rateListeners, ids: ids, selector: kAudioDevicePropertyNominalSampleRate, change: .devices)
        // a built-in output's jack (headphones plugged / unplugged) is a data-source change, not a new device (L5)
        let jacks = Set(ids.filter { CA.has($0, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput) })
        sync(&jackListeners, ids: jacks, selector: kAudioDevicePropertyDataSource, scope: kAudioObjectPropertyScopeOutput, change: .devices)
    }
    private var syncedDevices: Set<AudioObjectID> = []
    private var syncedProcesses: Set<AudioObjectID> = []

    private func sync(_ table: inout [AudioObjectID: AudioObjectPropertyListenerBlock], ids: Set<AudioObjectID>,
                      selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                      change: AudioSystemChange) {
        for (id, block) in table where !ids.contains(id) {
            var a = CA.address(selector, scope)
            AudioObjectRemovePropertyListenerBlock(id, &a, Self.listenerQueue, block)
            table[id] = nil
        }
        for id in ids where table[id] == nil {
            var a = CA.address(selector, scope)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.onChange?(change) }
            if AudioObjectAddPropertyListenerBlock(id, &a, Self.listenerQueue, block) == noErr { table[id] = block }
        }
    }

    public func stopListening() {
        guard listening else { return }
        CA.offMain()
        for (id, a, block) in listeners { var aa = a; AudioObjectRemovePropertyListenerBlock(id, &aa, Self.listenerQueue, block) }
        listeners.removeAll()
        listening = false
        var a = CA.address(kAudioDevicePropertyDeviceIsAlive)
        for (id, block) in aliveListeners { AudioObjectRemovePropertyListenerBlock(id, &a, Self.listenerQueue, block) }
        aliveListeners.removeAll()
        sync(&processListeners, ids: [], selector: kAudioProcessPropertyIsRunningOutput, change: .processes)
        sync(&inputListeners, ids: [], selector: kAudioProcessPropertyIsRunningInput, change: .processes)
        sync(&rateListeners, ids: [], selector: kAudioDevicePropertyNominalSampleRate, change: .devices)
        sync(&jackListeners, ids: [], selector: kAudioDevicePropertyDataSource, scope: kAudioObjectPropertyScopeOutput, change: .devices)
    }
}

import CoreAudio
import Foundation

/// Fix round v2-3 (N1): an app that only records is not routed.
///
/// Core Audio says "running output" for any IO on a device that has outputs, also when the app only reads its input
/// (VM: a raw IOProc and an AudioQueue recorder on BlackHole both report running output and input; an AVAudioEngine
/// recorder on an input-only device reports output off). Such an app is "listened to" instead: one shared, UNMUTED
/// stereo-mixdown tap per app in one private aggregate, no DSP, no output, nothing changed for the app. When one of
/// them sends sound (a call app when the other side speaks, a game with voice chat) it gets its route at once; its
/// first fraction of a second plays on its own output, as it would without Soundmap.
final class ListenTap: EngineListener {
    /// bundle IDs in tap order
    let bundleIDs: [String]
    private var taps: [AudioObjectID] = []
    private var descs: [CATapDescription] = []
    private let note: (EngineOps.Kind) -> Void
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    /// per tap: the loudest sample seen since the listener started (audio thread writes, main thread reads)
    private let peaks: UnsafeMutablePointer<Float>
    /// sound above about -100 dBFS counts as playing
    static let heardLevel: Float = 1e-5

    /// The apps whose every output IO also records (and at least one such process runs): candidates for listening.
    static func recordsOnly(_ objects: [UInt32]) -> Bool {
        var duplex = false
        for o in objects {
            let out = CA.quick(AudioObjectID(o), kAudioProcessPropertyIsRunningOutput) != 0
            let inp = out && CA.quick(AudioObjectID(o), kAudioProcessPropertyIsRunningInput) != 0
            if out && !inp { return false }
            if out && inp { duplex = true }
        }
        return duplex
    }

    init(apps: [(bundleID: String, objects: [UInt32])], note: @escaping (EngineOps.Kind) -> Void = { _ in }) throws {
        CA.offMain()
        self.note = note
        bundleIDs = apps.map(\.bundleID)
        peaks = .allocate(capacity: max(1, apps.count)); peaks.initialize(repeating: 0, count: max(1, apps.count))
        // the clock: the device the first app plays to (any of them will do: nothing is written to it)
        var clock: String?
        for a in apps { for o in a.objects {
            if clock == nil, let d = CA.array(AudioObjectID(o), kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput, of: AudioObjectID.self).first {
                clock = CA.string(d, kAudioDevicePropertyDeviceUID)
            }
        } }
        // Round 3 (found in the replay of 23 Dec): an app whose helper programs come and go may name a process that is
        // gone by now. Only processes that still exist are listened to; when an app has none left, nothing is made
        // and the engine looks again a moment later (it does NOT route these apps instead: they only record).
        let live = Set(CA.array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self))
        let apps = apps.map { a in (bundleID: a.bundleID, objects: a.objects.filter { live.isEmpty || live.contains(AudioObjectID($0)) }) }
        guard !apps.contains(where: { $0.objects.isEmpty }) else { throw EngineError.gone }
        guard let clock else { throw EngineError("listen: no device") }
        var list: [[String: Any]] = []
        for a in apps {
            let desc = CATapDescription(stereoMixdownOfProcesses: a.objects.map { AudioObjectID($0) })
            desc.uuid = UUID(); desc.name = "Soundmap-listen-\(a.bundleID)"; desc.isPrivate = true; desc.muteBehavior = .unmuted
            var tap = AudioObjectID(kAudioObjectUnknown)
            note(.tapCreate)
            let st = AudioHardwareCreateProcessTap(desc, &tap)
            guard st == noErr, tap != kAudioObjectUnknown else {
                destroy()
                // '!obj': a process went away in that very moment
                if st == kAudioHardwareBadObjectError { throw EngineError.gone }
                throw EngineError("listen tap", st)
            }
            taps.append(tap); descs.append(desc)
            list.append([kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: CA.string(tap, kAudioTapPropertyUID) ?? desc.uuid.uuidString])
        }
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Soundmap-listen",
            kAudioAggregateDeviceUIDKey: "Soundmap-listen-\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: clock,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: clock]],
            kAudioAggregateDeviceTapListKey: list,
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        note(.aggregateCreate)
        var st = AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg)
        guard st == noErr, agg != kAudioObjectUnknown else { destroy(); throw EngineError("listen aggregate", st) }
        aggregateID = agg
        let subIn = CA.deviceID(forUID: clock).map { CA.streamChannelCounts($0, scope: kAudioObjectPropertyScopeInput).count } ?? 0
        let n = apps.count, pk = peaks
        let block: AudioDeviceIOBlock = { _, inInputData, _, _, _ in
            let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            for k in 0..<n where subIn + k < inList.count {
                let b = inList[subIn + k]
                guard let d = b.mData else { continue }
                let p = d.assumingMemoryBound(to: Float.self)
                var m = pk[k]
                for i in 0..<Int(b.mDataByteSize) / 4 { m = max(m, abs(p[i])) }
                pk[k] = m
            }
        }
        var pid: AudioDeviceIOProcID?
        st = AudioDeviceCreateIOProcIDWithBlock(&pid, agg, nil, block)
        guard st == noErr, let pid else { destroy(); throw EngineError("listen IOProc", st) }
        procID = pid
        // only the taps are read: the clock device's own input (a headset mic) stays off
        let aggIn = CA.streamChannelCounts(agg, scope: kAudioObjectPropertyScopeInput)
        if subIn > 0 && aggIn.count > subIn { AppRoute.setInputStreamUsage(agg, pid, on: (0..<aggIn.count).map { $0 >= subIn }) }
        st = AudioDeviceStart(agg, pid)
        guard st == noErr else { destroy(); throw EngineError("listen start", st) }
        Log.info("listening (no route) to \(bundleIDs): they only record so far")
    }

    /// The apps that sent sound since the listener started.
    func heard() -> [String] {
        bundleIDs.enumerated().compactMap { peaks[$0.offset] > Self.heardLevel ? $0.element : nil }
    }

    /// Fix round 24 Dec (C2): the same apps with other processes: the lists go to the existing taps, nothing is made
    /// or destroyed.
    func setProcesses(_ apps: [String: [UInt32]]) -> Bool {
        CA.offMain()
        var ta = CA.address(kAudioTapPropertyDescription)
        var ok = true
        // (round 3: only processes that still exist are named; an app that has none left keeps the list it had)
        let live = Set(CA.array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self))
        for (i, b) in bundleIDs.enumerated() where i < taps.count {
            guard let objs = apps[b], !objs.isEmpty else { continue }
            let want = objs.map { AudioObjectID($0) }.filter { live.isEmpty || live.contains($0) }
            guard !want.isEmpty else { continue }
            guard Set(descs[i].processes) != Set(want) else { continue }
            let before = descs[i].processes
            descs[i].processes = want
            var d: CATapDescription = descs[i]
            note(.descriptionSet)
            let st = AudioObjectSetPropertyData(taps[i], &ta, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), &d)
            if st != noErr { descs[i].processes = before; ok = false; Log.error("listener: process list of \(b) not taken in place (\(CA.fourCC(st)))") }
        }
        return ok
    }

    /// E6: the sound-service process these numbers were made in (see `ServiceIdentity`).
    private let madeIn: ServiceIdentity? = ServiceIdentity.current()

    func destroy() {
        if aggregateID != kAudioObjectUnknown || !taps.isEmpty {
            CA.offMain()
            // the sound service is another process now: the numbers are forgotten, nothing is asked
            if NumbersVerdict.of(madeIn: madeIn) == .forget { forget(); return }
        }
        if let pid = procID, aggregateID != kAudioObjectUnknown { AudioDeviceStop(aggregateID, pid); AudioDeviceDestroyIOProcID(aggregateID, pid) }
        procID = nil
        if aggregateID != kAudioObjectUnknown { note(.aggregateDestroy); AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        for t in taps { note(.tapDestroy); AudioHardwareDestroyProcessTap(t) }
        taps = []; descs = []
    }

    /// Round 3 (E6): the sound service is a new process; these numbers are not ours any more. No call is made.
    func forget() {
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        taps = []; descs = []
    }

    deinit { destroy(); peaks.deallocate() }
}

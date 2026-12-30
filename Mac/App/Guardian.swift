import CoreAudio
import Darwin
import Foundation
import SoundmapCore

/// Fix round v2-1 (H2): a tiny second process that outlives Soundmap. Soundmap keeps a list of the apps it holds a
/// (muted) tap on in `taps.json`; on a clean quit it marks the list clean. If Soundmap dies any other way (kill -9, a
/// crash), the guardian wakes and gives every app on the list a short unmuted tap of its own, then removes it: Core Audio
/// works the app's mute out again from scratch, so no mute of ours can stay behind. Then the guardian exits.
enum Guardian {
    typealias State = TapsState

    static var stateURL: URL { SettingsStore().folder.appendingPathComponent("taps.json") }
    static var logURL: URL { SettingsStore().folder.appendingPathComponent("guardian.log") }
    /// PIDs the guardian could not confirm as playing again; the next Soundmap start mentions them in History.
    static var attentionURL: URL { SettingsStore().folder.appendingPathComponent("guardian-attention.json") }

    enum Check: Equatable {
        case plays, noSignal, notRunning
        var text: String {
            switch self {
            case .plays: return "plays again (output running, sound seen)"
            case .noSignal: return "output running but silent (paused, or still muted)"
            case .notRunning: return "not playing now (paused or stopped)"
            }
        }
    }

    /// A short unmuted tap on the process (stereo mixdown, or its own device's stream), then removed.
    static func nudge(_ obj: UInt32, stereo: Bool) -> OSStatus {
        let objs = [AudioObjectID(obj)]
        var desc = CATapDescription(stereoMixdownOfProcesses: objs)
        if !stereo, let (uid, _) = outputDevice(obj) { desc = CATapDescription(processes: objs, deviceUID: uid, stream: 0) }
        desc.uuid = UUID(); desc.isPrivate = true; desc.muteBehavior = .unmuted
        var tap = AudioObjectID(kAudioObjectUnknown)
        let st = AudioHardwareCreateProcessTap(desc, &tap)
        usleep(100_000)
        if st == noErr { AudioHardwareDestroyProcessTap(tap) }
        return st
    }

    /// The process's single output device (UID, object), if it has one.
    static func outputDevice(_ obj: UInt32) -> (String, AudioObjectID)? {
        var a = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyDevices, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var sz: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(obj), &a, 0, nil, &sz) == noErr, sz >= 4 else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(sz) / 4)
        guard AudioObjectGetPropertyData(AudioObjectID(obj), &a, 0, nil, &sz, &ids) == noErr, let d = ids.first else { return nil }
        var ua = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var cf: Unmanaged<CFString>?; var usz = UInt32(MemoryLayout<CFString?>.size)
        guard AudioObjectGetPropertyData(d, &ua, 0, nil, &usz, &cf) == noErr, let u = cf?.takeRetainedValue() else { return nil }
        return (u as String, d)
    }

    /// Does the process run its output, and does sound come out of it? Listens 0.4 s through an unmuted tap.
    static func check(_ obj: UInt32) -> Check {
        var ra = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningOutput, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var running: UInt32 = 0; var rsz = UInt32(4)
        AudioObjectGetPropertyData(AudioObjectID(obj), &ra, 0, nil, &rsz, &running)
        guard running != 0, let (devUID, _) = outputDevice(obj) else { return .notRunning }
        let desc = CATapDescription(stereoMixdownOfProcesses: [AudioObjectID(obj)])
        desc.uuid = UUID(); desc.isPrivate = true; desc.muteBehavior = .unmuted
        var tap = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateProcessTap(desc, &tap) == noErr else { return .noSignal }
        defer { AudioHardwareDestroyProcessTap(tap) }
        var ta = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var tcf: Unmanaged<CFString>?; var tsz = UInt32(MemoryLayout<CFString?>.size)
        AudioObjectGetPropertyData(tap, &ta, 0, nil, &tsz, &tcf)
        let tapUID = (tcf?.takeRetainedValue() as String?) ?? desc.uuid.uuidString
        let dict: [String: Any] = [kAudioAggregateDeviceNameKey: "Soundmap-guardian", kAudioAggregateDeviceUIDKey: "Soundmap-guardian-\(UUID().uuidString)",
                                   kAudioAggregateDeviceMainSubDeviceKey: devUID, kAudioAggregateDeviceIsPrivateKey: true,
                                   kAudioAggregateDeviceTapAutoStartKey: true,
                                   kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: devUID]],
                                   kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: true]]]
        var agg = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg) == noErr else { return .noSignal }
        defer { AudioHardwareDestroyAggregateDevice(agg) }
        let peak = UnsafeMutablePointer<Float>.allocate(capacity: 1); peak.initialize(to: 0)
        defer { peak.deallocate() }
        var proc: AudioDeviceIOProcID?
        AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { _, inp, _, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inp))
            guard let last = list.last, let d = last.mData else { return }   // the tap is the last input stream
            let p = d.assumingMemoryBound(to: Float.self)
            for i in 0..<Int(last.mDataByteSize) / 4 { peak.pointee = max(peak.pointee, abs(p[i])) }
        }
        guard let proc else { return .noSignal }
        AudioDeviceStart(agg, proc)
        usleep(400_000)
        AudioDeviceStop(agg, proc); AudioDeviceDestroyIOProcID(agg, proc)
        return peak.pointee > 1e-5 ? .plays : .noSignal
    }

    /// Written by the app whenever the tapped apps change, and with `clean: true` after a normal quit.
    static func write(pids: [Int32], clean: Bool) {
        let s = State(parent: getpid(), clean: clean, pids: pids)
        // (round 5: never through a symbolic link, here as in the settings store)
        guard !SettingsStore.isBehindALink(stateURL) else { return }
        if let d = try? JSONEncoder().encode(s) { try? d.write(to: stateURL, options: .atomic) }
    }

    /// Fix round 3 (B2): the list with every number made safe (`TapsFile`), and a taps.json that cannot be read is
    /// kept beside itself (taps.damaged-<date>.json) before a new one is written over it.
    static func read() -> State? { TapsFile.read(stateURL) }

    static func keepIfDamaged() {
        guard FileManager.default.fileExists(atPath: stateURL.path), read() == nil else { return }
        if let kept = TapsFile.keepIfDamaged(stateURL, store: SettingsStore()) {
            log("taps.json could not be read; kept as \(kept.lastPathComponent)")
        } else {
            log("taps.json could not be read and could not be kept")
        }
    }

    /// Starts the guardian for this app (live runs only).
    static func spawn() {
        guard let exe = Bundle.main.executablePath else { return }
        keepIfDamaged()
        write(pids: [], clean: false)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["--guardian", "\(getpid())"]
        // round 4 (F4): the guardian runs only when this app vouches for it, on a socket it inherits (`ParentProof`)
        if let channel = ParentProof.makeChannel(purpose: "guardian") { p.standardInput = channel }
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run(); Log.info("guardian started (pid \(p.processIdentifier))") } catch { Log.error("guardian not started: \(error)") }
    }

    static func log(_ s: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
        guard !SettingsStore.isBehindALink(logURL) else { return }
        if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? Data(line.utf8).write(to: logURL) }
    }

    /// `Soundmap --guardian <parent pid>`: waits for the parent to exit, then cleans up if it did not quit cleanly.
    static func run(parent: pid_t) -> Never {
        signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN); signal(SIGHUP, SIG_IGN)
        let kq = kqueue()
        var ev = kevent(ident: UInt(parent), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT), fflags: NOTE_EXIT, data: 0, udata: nil)
        if kevent(kq, &ev, 1, nil, 0, nil) == 0 {
            var out = kevent()
            while kevent(kq, nil, 0, &out, 1, nil) < 0 && errno == EINTR {}
        }   // else the parent is gone already
        guard let s = read(), s.parent == parent else { exit(0) }
        if s.clean { exit(0) }
        log("Soundmap (pid \(parent)) ended without letting go of \(s.pids.count) app(s): un-muting \(s.pids)")
        var attention: [Int32] = []
        for pid in s.pids where kill(pid, 0) == 0 {
            guard let obj = ProcessLookup.processObject(pid: pid) else { log("  pid \(pid): no longer plays through Core Audio"); continue }
            // 1. a short unmuted tap of its own: Core Audio works the app's mute out again from scratch
            let st = nudge(obj, stereo: true)
            // 2. check (fix round v2-2): the app runs its output and sound comes out of it. If not, nudge it on its
            //    own device's stream and look again; if that does not help either, say so (and Soundmap will too).
            var r = check(obj)
            if r != .plays { _ = nudge(obj, stereo: false); usleep(300_000); r = check(obj) }
            log("  pid \(pid): \(st == noErr ? "un-muted" : "tap refused (\(st))"); check: \(r.text)")
            if r == .notRunning || r == .noSignal { attention.append(pid) }
        }
        if !attention.isEmpty, !SettingsStore.isBehindALink(attentionURL), let d = try? JSONEncoder().encode(attention) { try? d.write(to: attentionURL, options: .atomic) }
        write(pids: [], clean: true)
        exit(0)
    }
}

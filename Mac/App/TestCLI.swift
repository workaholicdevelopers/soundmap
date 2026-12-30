import AppKit
import CoreAudio
import SoundmapCore

/// Public driver names used by the audio fixtures in a virtual Mac.
enum TestOutput {
    static let stereo = "BlackHole2ch_UID"
    static let surround = "BlackHole6ch_UID"
    static let multichannel = "BlackHole16ch_UID"
}

/// Hidden helpers for VM tests only.
enum TestCLI {
    static let routeNote = Notification.Name("com.workaholicdevelopers.soundmap.test-route")
    /// `--test-route <app> <uid>` (Debug builds): asks the running Soundmap to route an app.
    static func testRoute(app: String, uid: String) -> Never {
        DistributedNotificationCenter.default().postNotificationName(routeNote, object: nil, userInfo: ["app": app, "uid": uid], deliverImmediately: true)
        usleep(200_000); print("asked to route \(app) -> \(uid)"); exit(0)
    }
    /// `--test-break <app> stall|deaf` (Debug builds): breaks an app's route the way an IO stall or a dead tap would.
    static func testBreak(app: String, how: String) -> Never {
        DistributedNotificationCenter.default().postNotificationName(routeNote, object: nil, userInfo: ["app": app, "break": how], deliverImmediately: true)
        usleep(200_000); print("asked to break \(app) (\(how))"); exit(0)
    }
    static let queryNote = Notification.Name("com.workaholicdevelopers.soundmap.test-query")
    static let answerNote = Notification.Name("com.workaholicdevelopers.soundmap.test-answer")
    /// `--test-query [state]` (test hooks): asks the running Soundmap for what its MAIN thread knows right now (engine
    /// counters, routes, the sound-service banner) and prints the answer with the time it took. The app answers from
    /// copies it already holds, so a quick answer shows that its main thread is free (fix round 24 Dec, D4 / E3 / C6).
    static func testQuery(what: String) -> Never {
        let id = UUID().uuidString
        let t0 = Date()
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: answerNote, object: nil, queue: .main) { n in
            guard n.userInfo?["id"] as? String == id else { return }
            let ms = Date().timeIntervalSince(t0) * 1000
            print(String(format: "answer in %.0f ms: %@", ms, n.userInfo?["json"] as? String ?? "{}"))
            exit(0)
        }
        dnc.postNotificationName(queryNote, object: nil, userInfo: ["id": id, "what": what], deliverImmediately: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { print("no answer in 5000 ms"); exit(1) }
        while true { RunLoop.main.run(until: .distantFuture) }
    }

    /// `--post-cmd-key q|w [delay]`: after `delay` seconds, posts ⌘+key at the HID level, as a keyboard would, to
    /// the frontmost app (the VM's VNC server doesn't pass ⌘ through as a menu shortcut). VM only.
    static func postCommandKey(_ key: String, delay: Double) -> Never {
        // "opt-m" = ⌥⌘M, the default mic-mute shortcut (fix round v2-1 H1 proof)
        let codes: [String: CGKeyCode] = ["q": 12, "w": 13, "opt-m": 46]
        guard let code = codes[key] else { print("unknown key \(key)"); exit(1) }
        usleep(useconds_t(delay * 1_000_000))
        for down in [true, false] {
            let ev = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            ev?.flags = key.hasPrefix("opt-") ? [.maskCommand, .maskAlternate] : .maskCommand
            ev?.post(tap: .cghidEventTap)
            usleep(30_000)
        }
        print("posted cmd-\(key)"); exit(0)
    }

    /// `--test-output <seconds>`: a public aggregate over BlackHole 2ch called "Test HDMI" (no volume control),
    /// made the default output, removed again after <seconds>. VM only.
    static func testOutput(seconds: Double) -> Never {
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Test HDMI",
            kAudioAggregateDeviceUIDKey: "test-hdmi-\(getpid())",
            kAudioAggregateDeviceIsPrivateKey: 0,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: TestOutput.stereo]],
            kAudioAggregateDeviceMainSubDeviceKey: TestOutput.stereo,
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        let st = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg)
        guard st == noErr else { print("create failed \(st)"); exit(1) }
        usleep(500_000)
        let sys = CoreAudioSystem()
        let ok = sys.setDefaultOutput(uid: "test-hdmi-\(getpid())")
        print("Test HDMI id=\(agg) default=\(ok) hwVolume=\(sys.devices().first { $0.uid == "test-hdmi-\(getpid())" }?.hasHardwareVolume ?? false)")
        fflush(stdout)
        Thread.sleep(forTimeInterval: seconds)
        AudioHardwareDestroyAggregateDevice(agg)
        print("removed"); exit(0)
    }

    /// `--make-multi <seconds>`: a public Multi-Output Device "Test Multi" (BlackHole 2ch + 16ch), removed after <seconds>. VM only.
    static func makeMulti(seconds: Double) -> Never {
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Test Multi", kAudioAggregateDeviceUIDKey: "test-multi",
            kAudioAggregateDeviceIsPrivateKey: 0, kAudioAggregateDeviceIsStackedKey: 1,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: TestOutput.multichannel], [kAudioSubDeviceUIDKey: TestOutput.stereo]],
            kAudioAggregateDeviceMainSubDeviceKey: TestOutput.multichannel,
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        let st = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg)
        print("Test Multi st=\(st) id=\(agg)"); fflush(stdout)
        Thread.sleep(forTimeInterval: seconds)
        AudioHardwareDestroyAggregateDevice(agg); print("removed"); exit(0)
    }

    /// `--set-default <uid>`: makes a device the default output. VM only.
    /// `--set-rate <uid> <hz>`: sets a device's nominal sample rate (VM: a stand-in headset dropping to call quality).
    static func setRate(_ uid: String, _ hz: Double) -> Never {
        guard let d = CoreAudioSystem().devices().first(where: { $0.uid == uid }) else { print("no device \(uid)"); exit(1) }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var rate = hz
        let st = AudioObjectSetPropertyData(AudioObjectID(d.id), &addr, 0, nil, UInt32(MemoryLayout<Double>.size), &rate)
        usleep(300_000)
        print("set rate \(uid) \(hz): \(st) now \(CoreAudioSystem().devices().first { $0.uid == uid }?.sampleRate ?? 0)"); exit(0)
    }

    static func setInput(_ uid: String) -> Never {
        let sys = CoreAudioSystem()
        sys.setDefaultInput(uid: uid); usleep(200_000)
        print("default input now \(sys.defaultInputUID() ?? "none")"); exit(0)
    }

    static func setDefault(_ uid: String) -> Never {
        print("set default \(uid): \(CoreAudioSystem().setDefaultOutput(uid: uid))"); exit(0)
    }

    /// `--monitor <seconds> <out.txt> <uid,uid> <hz,hz>`: for every 100 ms, the level (dBFS, Goertzel on the left channel)
    /// of each test tone on each device's loopback input. One line per window: `t uid f1 f2 …`. VM only.
    static func monitor(seconds: Double, out: String, uids: [String], freqs: [Double], windowMs: Double = 100) -> Never {
        final class Ring {
            let cap = 48_000 * 4
            let buf: UnsafeMutablePointer<Float>
            var write = 0          // written by the IO thread only
            var read = 0
            init() { buf = .allocate(capacity: cap); buf.initialize(repeating: 0, count: cap) }
        }
        guard let fh = FileHandle(forWritingAtPath: out) ?? { FileManager.default.createFile(atPath: out, contents: nil); return FileHandle(forWritingAtPath: out) }() else { exit(1) }
        var monitors: [(uid: String, dev: AudioObjectID, ring: Ring, rate: Double)] = []
        for spec in uids {
            // "<uid>+all" (fix round 24 Dec): the sum of ALL the device's channels instead of the first one, so a
            // leak on any channel of a multichannel device shows (a mono app plays on the centre channel there)
            let allChannels = spec.hasSuffix("+all")
            let uid = allChannels ? String(spec.dropLast(4)) : spec
            var cfUID = uid as CFString
            var dev = AudioObjectID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            _ = withUnsafeMutablePointer(to: &cfUID) { p in
                AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<CFString>.size), p, &size, &dev)
            }
            guard dev != kAudioObjectUnknown else { print("no device \(uid)"); continue }
            var rate = Float64(48_000); size = UInt32(MemoryLayout<Float64>.size)
            a.mSelector = kAudioDevicePropertyNominalSampleRate
            AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &rate)
            let ring = Ring()
            var pid: AudioDeviceIOProcID?
            AudioDeviceCreateIOProcIDWithBlock(&pid, dev, nil) { _, inData, _, _, _ in
                let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
                guard list.count > 0, let d = list[0].mData else { return }
                let ch = max(1, Int(list[0].mNumberChannels))
                let n = Int(list[0].mDataByteSize) / (4 * ch)
                let p = d.assumingMemoryBound(to: Float.self)
                var w = ring.write
                if allChannels {
                    for i in 0..<n { var v: Float = 0; for c in 0..<ch { v += p[i * ch + c] }; ring.buf[w] = v; w += 1; if w == ring.cap { w = 0 } }
                } else {
                    for i in 0..<n { ring.buf[w] = p[i * ch]; w += 1; if w == ring.cap { w = 0 } }
                }
                ring.write = w
            }
            if let pid { AudioDeviceStart(dev, pid) }
            monitors.append((uid, dev, ring, rate))
        }
        let start = Date()
        fh.write("# monitor \(uids) freqs \(freqs) start \(String(format: "%.2f", start.timeIntervalSince1970))\n".data(using: .utf8)!)
        while Date().timeIntervalSince(start) < seconds {
            Thread.sleep(forTimeInterval: windowMs / 1000)
            let t = Date().timeIntervalSince(start)
            var line = String(format: windowMs < 100 ? "%.2f" : "%.1f", t)
            for m in monitors {
                let w = m.ring.write
                var n = w - m.ring.read; if n < 0 { n += m.ring.cap }
                var levels: [String] = []
                for f in freqs {
                    // Goertzel over the new samples, Hann-windowed: a loud tone on one frequency must not show up
                    // in another one's reading (a plain window let -22 dB at 660 Hz read as -55 dB at 440 Hz)
                    let k = 2 * cos(2 * Double.pi * f / m.rate)
                    var s1 = 0.0, s2 = 0.0, wsum = 0.0
                    var r = m.ring.read
                    for j in 0..<n {
                        let w = n > 1 ? 0.5 - 0.5 * cos(2 * Double.pi * Double(j) / Double(n - 1)) : 1
                        wsum += w
                        let s0 = Double(m.ring.buf[r]) * w + k * s1 - s2; s2 = s1; s1 = s0; r += 1; if r == m.ring.cap { r = 0 }
                    }
                    let power = s1 * s1 + s2 * s2 - k * s1 * s2
                    let amp = wsum > 0 ? 2 * sqrt(max(0, power)) / wsum : 0
                    levels.append(String(format: "%.1f", 20 * log10(max(amp, 1e-7))))
                }
                m.ring.read = w
                line += " \(m.uid.prefix(12)) " + levels.joined(separator: " ")
            }
            fh.write((line + "\n").data(using: .utf8)!)
        }
        try? fh.close()
        exit(0)
    }

    /// `--tap-experiment <pid> <out>`: times tap creation after different ways of tearing the old tap down. VM only.
    static func tapExperiment(pid: Int32, out: String) -> Never {
        var log = ""
        func say(_ s: String) { log += s + "\n"; try? log.write(toFile: out, atomically: true, encoding: .utf8) }
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size)
        var objs = [AudioObjectID](repeating: 0, count: Int(size) / 4)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &objs)
        func pidOf(_ o: AudioObjectID) -> pid_t {
            var pa = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var v = pid_t(-1); var sz = UInt32(4); AudioObjectGetPropertyData(o, &pa, 0, nil, &sz, &v); return v
        }
        guard let obj = objs.first(where: { pidOf($0) == pid }) else { say("no process"); exit(1) }
        func makeTap() -> (AudioObjectID, Double) {
            let d = CATapDescription(stereoMixdownOfProcesses: [obj]); d.uuid = UUID(); d.isPrivate = true; d.muteBehavior = .mutedWhenTapped
            var t = AudioObjectID(0); let t0 = Date(); let st = AudioHardwareCreateProcessTap(d, &t)
            if st != noErr { say("  tap status \(st)") }
            return (t, Date().timeIntervalSince(t0))
        }
        func makeAgg(_ tap: AudioObjectID) -> (AudioObjectID, AudioDeviceIOProcID?) {
            var ta = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var cf: Unmanaged<CFString>?; var sz = UInt32(MemoryLayout<CFString?>.size)
            AudioObjectGetPropertyData(tap, &ta, 0, nil, &sz, &cf)
            let tuid = (cf?.takeRetainedValue() as String?) ?? ""
            let dict: [String: Any] = [kAudioAggregateDeviceNameKey: "Soundmap-exp", kAudioAggregateDeviceUIDKey: "Soundmap-exp-\(UUID().uuidString)",
                kAudioAggregateDeviceMainSubDeviceKey: TestOutput.stereo, kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: TestOutput.stereo]],
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tuid, kAudioSubTapDriftCompensationKey: true]]]
            var agg = AudioObjectID(0); AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg)
            var p: AudioDeviceIOProcID?
            AudioDeviceCreateIOProcIDWithBlock(&p, agg, nil) { _, inp, _, outp, _ in
                let i = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inp)), o = UnsafeMutableAudioBufferListPointer(outp)
                if i.count > 1, o.count > 0, let s = i[1].mData, let d = o[0].mData { memcpy(d, s, Int(min(i[1].mDataByteSize, o[0].mDataByteSize))) }
            }
            if let p { AudioDeviceStart(agg, p) }
            return (agg, p)
        }
        func teardown(_ tap: AudioObjectID, _ agg: AudioObjectID, _ p: AudioDeviceIOProcID?, order: String) -> Double {
            let t0 = Date()
            if let p { AudioDeviceStop(agg, p); AudioDeviceDestroyIOProcID(agg, p) }
            if order == "tapFirst" { AudioHardwareDestroyProcessTap(tap); AudioHardwareDestroyAggregateDevice(agg) }
            else { AudioHardwareDestroyAggregateDevice(agg); AudioHardwareDestroyProcessTap(tap) }
            return Date().timeIntervalSince(t0)
        }
        for trial in ["aggFirst", "tapFirst", "aggFirst+300ms", "makeBeforeBreak", "aggFirst", "makeBeforeBreak"] {
            let (t1, _) = makeTap(); let (a1, p1) = makeAgg(t1)
            Thread.sleep(forTimeInterval: 1.5)
            if trial == "makeBeforeBreak" {
                let (t2, dt) = makeTap(); let (a2, p2) = makeAgg(t2)
                say(String(format: "%@: new tap %@ in %.3f s", trial, t2 != 0 ? "ok" : "FAILED", dt))
                let td = teardown(t1, a1, p1, order: "aggFirst")
                say(String(format: "   old teardown %.3f s", td))
                Thread.sleep(forTimeInterval: 1); _ = teardown(t2, a2, p2, order: "aggFirst")
            } else {
                let td = teardown(t1, a1, p1, order: trial.hasPrefix("tapFirst") ? "tapFirst" : "aggFirst")
                if trial.hasSuffix("300ms") { Thread.sleep(forTimeInterval: 0.3) }
                let (t2, dt) = makeTap()
                say(String(format: "%@: teardown %.3f s, new tap %@ in %.3f s", trial, td, t2 != 0 ? "ok" : "FAILED", dt))
                if t2 != 0 { let (a2, p2) = makeAgg(t2); Thread.sleep(forTimeInterval: 1); _ = teardown(t2, a2, p2, order: "aggFirst") }
            }
            Thread.sleep(forTimeInterval: 1)
        }
        say("done"); exit(0)
    }

    /// `--mic-experiment <pid> <variant>`: builds a tap + BlackHole aggregate the way <variant> says and runs it for 6 s,
    /// to see which way avoids the Microphone prompt. VM only.
    static func micExperiment(pid: Int32, variant: String) -> Never {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var pidv = pid; var obj = AudioObjectID(0); var sz = UInt32(4)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 4, &pidv, &sz, &obj)
        let d = CATapDescription(stereoMixdownOfProcesses: [obj]); d.uuid = UUID(); d.isPrivate = true; d.muteBehavior = .unmuted
        var tap = AudioObjectID(0); AudioHardwareCreateProcessTap(d, &tap)
        let sub: [String: Any] = variant == "channelsIn0" ? [kAudioSubDeviceUIDKey: TestOutput.stereo, kAudioSubDeviceInputChannelsKey: 0] : [kAudioSubDeviceUIDKey: TestOutput.stereo]
        var dict: [String: Any] = [kAudioAggregateDeviceNameKey: "Soundmap-mic", kAudioAggregateDeviceUIDKey: "Soundmap-mic-\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: d.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]]]
        if variant != "addLater" { dict[kAudioAggregateDeviceSubDeviceListKey] = [sub]; dict[kAudioAggregateDeviceMainSubDeviceKey] = TestOutput.stereo }
        var agg = AudioObjectID(0); let st = AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg)
        print("agg st=\(st)")
        var p: AudioDeviceIOProcID?
        AudioDeviceCreateIOProcIDWithBlock(&p, agg, nil) { _, _, _, _, _ in }
        print("ioproc created")
        if variant == "addLater" {
            var la = AudioObjectPropertyAddress(mSelector: kAudioAggregateDevicePropertyFullSubDeviceList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var list = [TestOutput.stereo] as CFArray
            let s2 = AudioObjectSetPropertyData(agg, &la, 0, nil, UInt32(MemoryLayout<CFArray>.size), &list)
            var ma = AudioObjectPropertyAddress(mSelector: kAudioAggregateDevicePropertyMainSubDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var main = TestOutput.stereo as CFString
            AudioObjectSetPropertyData(agg, &ma, 0, nil, UInt32(MemoryLayout<CFString>.size), &main)
            usleep(300_000)
            var oa = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            var osz: UInt32 = 0; AudioObjectGetPropertyDataSize(agg, &oa, 0, nil, &osz)
            oa.mScope = kAudioObjectPropertyScopeInput; var isz: UInt32 = 0; AudioObjectGetPropertyDataSize(agg, &oa, 0, nil, &isz)
            print("sub-device added st=\(s2) out streams=\(osz / 4) in streams=\(isz / 4)")
        }
        if let p { print("start st=\(AudioDeviceStart(agg, p))") }
        fflush(stdout)
        Thread.sleep(forTimeInterval: 6)
        if let p { AudioDeviceStop(agg, p); AudioDeviceDestroyIOProcID(agg, p) }
        AudioHardwareDestroyAggregateDevice(agg); AudioHardwareDestroyProcessTap(tap)
        print("done"); exit(0)
    }
}

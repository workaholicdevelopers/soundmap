import CoreAudio
import Foundation
import SoundmapCore

/// VM only (fix round v2-1, H2/H3): how a process tap behaves on an app whose own output is a multichannel device.
/// `--tap-exp2 <pid> <variant> <teardown> <outFile>`
///  variant:  mix (stereo mixdown, v2.0) | nomix (stereo mixdown with mixdown = false) | dev (tap of the device stream the
///            app plays to) | mixunmuted (stereo mixdown, unmuted) | rec (record only, no tap)
///  teardown: normal (stop IO, aggregate, tap) | tapfirst | unmute (unmute the tap, then normal) | kill (SIGKILL self)
/// Records the app's own device (BlackHole loop-back, all channels) and BlackHole 2ch (where the tap is sent, raw) and
/// writes RMS per channel before the tap, while tapped and after the teardown.
enum TapExperiment2 {
    static func run(pid: Int32, variant: String, teardown: String, out: String) -> Never {
        var log = ""
        func say(_ s: String) { log += s + "\n"; try? log.write(toFile: out, atomically: true, encoding: .utf8); print(s); fflush(stdout) }
        let ownUID = CommandLine.arguments.firstIndex(of: "--own").flatMap { i in i + 1 < CommandLine.arguments.count ? CommandLine.arguments[i + 1] : nil } ?? TestOutput.surround
        let ownCh = CA.deviceID(forUID: ownUID).map { CA.channelCount($0, scope: kAudioObjectPropertyScopeInput) } ?? 2
        if variant == "layout51" || variant == "layoutnone" {
            guard let id = CA.deviceID(forUID: ownUID) else { print("no device"); exit(1) }
            var a = CA.address(kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeOutput)
            var lay = AudioChannelLayout()
            lay.mChannelLayoutTag = variant == "layout51" ? kAudioChannelLayoutTag_MPEG_5_1_A : kAudioChannelLayoutTag_DiscreteInOrder | 6
            let st = AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<AudioChannelLayout>.size), &lay)
            var sz: UInt32 = 0; AudioObjectGetPropertyDataSize(id, &a, 0, nil, &sz)
            let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(sz), alignment: 16)
            AudioObjectGetPropertyData(id, &a, 0, nil, &sz, raw)
            let l = raw.assumingMemoryBound(to: AudioChannelLayout.self)
            let n = Int(l.pointee.mNumberChannelDescriptions)
            let labels = withUnsafePointer(to: &l.pointee.mChannelDescriptions) { p in
                UnsafeBufferPointer(start: UnsafeRawPointer(p).assumingMemoryBound(to: AudioChannelDescription.self), count: n).map { $0.mChannelLabel } }
            print("set layout st=\(st) tag=\(l.pointee.mChannelLayoutTag) labels=\(labels)"); exit(0)
        }
        let recOwn = DeviceRecorder(uid: ownUID, channels: ownCh)
        let recBH2 = DeviceRecorder(uid: TestOutput.stereo, channels: 2)
        do { try recOwn.start(); try recBH2.start() } catch { say("record failed \(error)"); exit(1) }
        func rmsDB(_ r: DeviceRecorder, from: Int, to: Int) -> [String] {
            let s = r.takeSamples(), ch = r.channels
            let n = s.count / ch
            let a = max(0, min(n, from)), b = max(a, min(n, to))
            return (0..<ch).map { c in
                var e = 0.0
                for f in a..<b { let v = Double(s[f * ch + c]); e += v * v }
                return String(format: "%.1f", b > a ? 10 * log10(max(e / Double(b - a), 1e-24)) : -240)
            }
        }
        func frames(_ r: DeviceRecorder) -> Int { r.takeSamples().count / r.channels }
        Thread.sleep(forTimeInterval: 1.5)
        let f0 = frames(recOwn)
        say("before: own \(rmsDB(recOwn, from: f0 - 48_000, to: f0).joined(separator: " "))")
        if variant == "rec" { Thread.sleep(forTimeInterval: 2); let f = frames(recOwn); say("rec: own \(rmsDB(recOwn, from: f - 96_000, to: f).joined(separator: " "))"); exit(0) }
        guard let obj = ProcessLookup.processObject(pid: pid) else { say("no process"); exit(1) }
        let devs = CA.array(AudioObjectID(obj), kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput, of: AudioObjectID.self)
        say("process devices: \(devs.map { CA.string($0, kAudioDevicePropertyDeviceUID) ?? "?" })")
        let desc: CATapDescription
        switch variant {
        case "dev":
            desc = CATapDescription(processes: [AudioObjectID(obj)], deviceUID: ownUID, stream: 0)
        default:
            desc = CATapDescription(stereoMixdownOfProcesses: [AudioObjectID(obj)])
            if variant == "nomix" { desc.isMixdown = false }
        }
        desc.uuid = UUID(); desc.isPrivate = true
        desc.muteBehavior = variant == "mixunmuted" ? .unmuted : .muted
        var tap = AudioObjectID(0)
        let st = AudioHardwareCreateProcessTap(desc, &tap)
        guard st == noErr else { say("tap failed \(st)"); exit(1) }
        var asbd = AudioStreamBasicDescription(); var sz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fa = CA.address(kAudioTapPropertyFormat)
        AudioObjectGetPropertyData(tap, &fa, 0, nil, &sz, &asbd)
        say("tap \(variant): format \(Int(asbd.mSampleRate)) Hz × \(asbd.mChannelsPerFrame) ch, mixdown=\(desc.isMixdown) mono=\(desc.isMono)")
        let tuid = CA.string(tap, kAudioTapPropertyUID) ?? desc.uuid.uuidString
        let dict: [String: Any] = [kAudioAggregateDeviceNameKey: "Soundmap-exp2", kAudioAggregateDeviceUIDKey: "Soundmap-exp2-\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: TestOutput.stereo, kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: TestOutput.stereo]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tuid, kAudioSubTapDriftCompensationKey: true]]]
        var agg = AudioObjectID(0)
        guard AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg) == noErr else { say("agg failed"); exit(1) }
        let tapRMS = UnsafeMutablePointer<Double>.allocate(capacity: 18); tapRMS.initialize(repeating: 0, count: 18)
        var p: AudioDeviceIOProcID?
        AudioDeviceCreateIOProcIDWithBlock(&p, agg, nil) { _, inp, _, outp, _ in
            let i = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inp)), o = UnsafeMutableAudioBufferListPointer(outp)
            guard i.count > 0, o.count > 0, let od = o[0].mData else { return }
            // the tap is the last input stream; copy its first two channels raw to BlackHole 2ch
            let ti = i.count - 1
            guard let s = i[ti].mData else { return }
            let ch = Int(i[ti].mNumberChannels), n = Int(i[ti].mDataByteSize) / 4 / max(1, ch)
            let src = s.assumingMemoryBound(to: Float.self), dst = od.assumingMemoryBound(to: Float.self)
            let och = Int(o[0].mNumberChannels), on = Int(o[0].mDataByteSize) / 4 / max(1, och)
            for f in 0..<min(n, on) {
                for c in 0..<och { dst[f * och + c] = c < ch ? src[f * ch + c] : 0 }
                for c in 0..<min(ch, 16) { let v = Double(src[f * ch + c]); tapRMS[c] += v * v }
            }
            tapRMS[16] += Double(min(n, on)); tapRMS[17] = Double(ch)
        }
        if let p { AudioDeviceStart(agg, p) }
        let t0 = frames(recOwn)
        Thread.sleep(forTimeInterval: 3)
        let t1 = frames(recOwn), b1 = frames(recBH2)
        let nch = Int(tapRMS[17]), cnt = max(1, tapRMS[16])
        say("tapped: tap input per ch \((0..<min(nch, 16)).map { String(format: "%.1f", 10 * log10(max(tapRMS[$0] / cnt, 1e-24))) }.joined(separator: " "))")
        say("tapped: own \(rmsDB(recOwn, from: t0 + 24_000, to: t1).joined(separator: " ")) | BH2 \(rmsDB(recBH2, from: b1 - 96_000, to: b1).joined(separator: " "))")
        if teardown == "kill" { say("killing self"); kill(getpid(), SIGKILL) }
        if teardown == "unmute" {
            desc.muteBehavior = .unmuted
            var ta = CA.address(kAudioTapPropertyDescription)
            var d: CATapDescription = desc
            say("unmute st=\(AudioObjectSetPropertyData(tap, &ta, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), &d))")
            Thread.sleep(forTimeInterval: 0.3)
        }
        if let p { AudioDeviceStop(agg, p); AudioDeviceDestroyIOProcID(agg, p) }
        if teardown == "tapfirst" { AudioHardwareDestroyProcessTap(tap); AudioHardwareDestroyAggregateDevice(agg) }
        else { AudioHardwareDestroyAggregateDevice(agg); AudioHardwareDestroyProcessTap(tap) }
        let a0 = frames(recOwn)
        Thread.sleep(forTimeInterval: 2.5)
        let a1 = frames(recOwn)
        say("after \(teardown): own \(rmsDB(recOwn, from: a0 + 24_000, to: a1).joined(separator: " "))")
        recOwn.stop(); recBH2.stop()
        exit(0)
    }
}

/// Small Core Audio helpers for the experiment (SoundmapCore's are internal).
private enum CA {
    static func address(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    static func deviceID(forUID uid: String) -> AudioObjectID? {
        var a = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var cf = uid as CFString; var id = AudioObjectID(0); var sz = UInt32(4)
        let st = withUnsafeMutablePointer(to: &cf) { AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<CFString>.size), $0, &sz, &id) }
        return st == noErr && id != 0 ? id : nil
    }
    static func channelCount(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope)
        var sz: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &sz) == noErr, sz > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(sz), alignment: 16); defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &sz, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }
    static func array(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, of: AudioObjectID.Type) -> [AudioObjectID] {
        var a = address(s, scope); var sz: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &sz) == noErr, sz > 0 else { return [] }
        var v = [AudioObjectID](repeating: 0, count: Int(sz) / 4)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &sz, &v) == noErr else { return [] }
        return v
    }
    static func string(_ id: AudioObjectID, _ s: AudioObjectPropertySelector) -> String? {
        var a = address(s); var cf: Unmanaged<CFString>?; var sz = UInt32(MemoryLayout<CFString?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &sz, &cf) == noErr else { return nil }
        return cf?.takeRetainedValue() as String?
    }
}

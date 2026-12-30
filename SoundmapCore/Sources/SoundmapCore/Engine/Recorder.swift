import CoreAudio
import Foundation

/// Records the input side of a device (e.g. BlackHole's loop-back) into memory. Test tool for the VM.
public final class DeviceRecorder {
    public let uid: String
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let lock = NSLock()
    private var samples: [Float] = []     // interleaved, `channels` per frame
    public private(set) var sampleRate: Double = 48_000
    /// channels kept per frame (2 = stereo; v2 surround tests keep 8)
    public let channels: Int

    public init(uid: String, channels: Int = 2) { self.uid = uid; self.channels = max(1, channels) }

    /// Not on the main thread (it talks to the sound service).
    public func start() throws {
        CA.offMain()
        guard let id = CA.deviceID(forUID: uid) else { throw EngineError("no device \(uid)") }
        deviceID = id
        sampleRate = CA.get(id, kAudioDevicePropertyNominalSampleRate, default: Float64(48_000))
        samples.reserveCapacity(Int(sampleRate) * 2 * 30)
        let block: AudioDeviceIOBlock = { [weak self] _, inInput, _, _, _ in
            guard let self else { return }
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput))
            guard list.count > 0, let d = list[0].mData else { return }
            let ch = Int(list[0].mNumberChannels)
            let frames = Int(list[0].mDataByteSize) / (4 * max(1, ch))
            let p = d.assumingMemoryBound(to: Float.self)
            self.lock.lock()
            let keep = self.channels
            for f in 0..<frames {
                for c in 0..<keep { self.samples.append(c < ch ? p[f * ch + c] : (c == 1 ? p[f * ch] : 0)) }
            }
            self.lock.unlock()
        }
        var pid: AudioDeviceIOProcID?
        var st = AudioDeviceCreateIOProcIDWithBlock(&pid, id, nil, block)
        guard st == noErr, let pid else { throw EngineError("record proc", st) }
        procID = pid
        st = AudioDeviceStart(id, pid)
        guard st == noErr else { throw EngineError("record start", st) }
    }

    public func stop() {
        if let pid = procID { CA.offMain(); AudioDeviceStop(deviceID, pid); AudioDeviceDestroyIOProcID(deviceID, pid) }
        procID = nil
    }

    public func takeSamples() -> [Float] { lock.lock(); defer { lock.unlock() }; return samples }

    /// 32-bit float WAV (`channels` channels).
    public func writeWAV(to url: URL) throws {
        let s = takeSamples()
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        let bytes = UInt32(s.count * 4)
        d.append(Data("RIFF".utf8)); u32(36 + bytes); d.append(Data("WAVE".utf8))
        d.append(Data("fmt ".utf8)); u32(16); u16(3); u16(UInt16(channels)); u32(UInt32(sampleRate)); u32(UInt32(sampleRate) * UInt32(4 * channels)); u16(UInt16(4 * channels)); u16(32)
        d.append(Data("data".utf8)); u32(bytes)
        s.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
        try d.write(to: url)
    }
}

public enum ProcessLookup {
    /// Core Audio process object for a PID (kAudioHardwarePropertyTranslatePIDToProcessObject).
    public static func processObject(pid: Int32) -> AudioObjectIDValue? {
        CA.offMain()
        var a = CA.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var inPID = pid
        var out = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<pid_t>.size), &inPID, &size, &out)
        return st == noErr && out != kAudioObjectUnknown ? out : nil
    }
}

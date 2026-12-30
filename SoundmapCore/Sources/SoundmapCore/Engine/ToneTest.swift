import CoreAudio
import Foundation

/// Plays a short soft chime on one channel of one device (Outputs page "Test left / right").
///
/// Fix round 24 Dec (D1): everything here is a call into the Mac's sound service, so it runs on the tone's own queue;
/// `play` and `stop` return at once.
public final class ToneTest: @unchecked Sendable {
    public static let shared = ToneTest()
    private let queue = DispatchQueue(label: "soundmap.tone-test", qos: .userInitiated)
    // queue only
    private var running: (AudioObjectID, AudioDeviceIOProcID)?
    private var generation = 0
    /// E1: asked before each tone; false while the sound service is not answering (no tone then).
    public var mayAsk: () -> Bool = { true }

    /// channel: 0 = left, 1 = right. Nothing plays if the device is not there.
    public func play(uid: String, channel: Int, seconds: Double = 0.7, frequency: Double = 660) {
        guard mayAsk() else { return }
        queue.async { [self] in
            CA.offMain()
            close()
            guard let dev = CA.deviceID(forUID: uid) else { return }
            let rate = CA.get(dev, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeOutput, default: Float64(48000))
            let total = Int(Safe.number(seconds, in: 0...60, or: 1) * Safe.number(rate, in: 8_000...768_000, or: 48_000))
            var pos = 0
            let block: AudioDeviceIOBlock = { _, _, _, outData, _ in
                let list = UnsafeMutableAudioBufferListPointer(outData)
                var chBase = 0
                for b in list {
                    guard let d = b.mData else { continue }
                    let nch = Int(b.mNumberChannels)
                    let frames = Int(b.mDataByteSize) / 4 / max(1, nch)
                    let f = d.assumingMemoryBound(to: Float.self)
                    for i in 0..<frames {
                        let n = pos + i
                        var v: Float = 0
                        if n < total {
                            let t = Double(n) / rate
                            let env = min(1, t / 0.02) * exp(-3.2 * t)            // soft attack, gentle decay
                            v = Float(0.25 * env * (sin(2 * .pi * frequency * t) + 0.3 * sin(4 * .pi * frequency * t)))
                        }
                        for c in 0..<nch { f[i * nch + c] = (chBase + c == channel) ? v : 0 }
                    }
                    chBase += nch
                }
                if let first = list.first { pos += Int(first.mDataByteSize) / 4 / max(1, Int(first.mNumberChannels)) }
            }
            var proc: AudioDeviceIOProcID?
            guard AudioDeviceCreateIOProcIDWithBlock(&proc, dev, nil, block) == noErr, let proc else { return }
            running = (dev, proc)
            generation += 1
            let mine = generation
            AudioDeviceStart(dev, proc)
            queue.asyncAfter(deadline: .now() + seconds + 0.2) { [self] in if generation == mine { close() } }
        }
    }

    public func stop() { queue.async { [self] in close() } }

    private func close() {
        guard let (dev, proc) = running else { return }
        CA.offMain()
        AudioDeviceStop(dev, proc)
        AudioDeviceDestroyIOProcID(dev, proc)
        running = nil
    }
}

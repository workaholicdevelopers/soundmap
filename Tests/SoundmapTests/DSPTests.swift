import AudioToolbox
import XCTest
@testable import SoundmapCore

/// Runs RouteProcessor on synthetic buffers (no audio hardware).
final class DSPTests: XCTestCase {
    let sr = 48_000.0

    func sine(_ f: Double, amp: Float = 0.25, frames: Int, phase0: Int = 0) -> [Float] {
        (0..<frames).flatMap { i -> [Float] in let v = amp * Float(sin(2 * .pi * f * Double(i + phase0) / sr)); return [v, v] }
    }

    /// Feeds `seconds` of interleaved stereo through the processor into `outputs` devices of 2 channels each; returns per-device interleaved output.
    func run(_ p: RouteProcessor, signal: (Int) -> [Float], seconds: Double, outputs: Int = 1, channels: Int = 2) -> [[Float]] {
        let block = 512
        var result = Array(repeating: [Float](), count: outputs)
        var done = 0
        let total = Int(seconds * sr)
        while done < total {
            let input = signal(done)
            let bufs = AudioBufferList.allocate(maximumBuffers: outputs)
            var storage: [UnsafeMutablePointer<Float>] = []
            for o in 0..<outputs {
                let s = UnsafeMutablePointer<Float>.allocate(capacity: block * channels)
                s.initialize(repeating: 0, count: block * channels)
                storage.append(s)
                bufs[o] = AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(block * channels * 4), mData: s)
            }
            input.withUnsafeBufferPointer { ip in
                p.processInput(inL: ip.baseAddress!, inR: ip.baseAddress! + 1, stride: 2, frames: block)
            }
            for o in 0..<outputs {
                p.writeOutput(o, buffers: bufs, layout: OutputLayout(buffers: [(o, channels)]), frames: block)
            }
            p.endCycle(frames: block)
            for o in 0..<outputs {
                result[o].append(contentsOf: UnsafeBufferPointer(start: storage[o], count: block * channels))
                storage[o].deallocate()
            }
            free(bufs.unsafeMutablePointer)
            done += block
        }
        return result
    }

    func rms(_ x: [Float], channel: Int = 0, channels: Int = 2, skip: Int = 4800) -> Double {
        var s = 0.0, n = 0
        var i = skip * channels + channel
        while i < x.count { s += Double(x[i] * x[i]); n += 1; i += channels }
        return sqrt(s / Double(max(1, n)))
    }
    func db(_ a: Double, _ b: Double) -> Double { 20 * log10(a / b) }

    func testGainMinus6AndPlus6() {
        let ref = rms(run(RouteProcessor(outputs: 1, sampleRate: sr), signal: { self.sine(440, frames: 512, phase0: $0) }, seconds: 0.5)[0])
        let p1 = RouteProcessor(outputs: 1, sampleRate: sr); p1.targetGain = 0.5
        let p2 = RouteProcessor(outputs: 1, sampleRate: sr); p2.targetGain = 2.0
        let half = rms(run(p1, signal: { self.sine(440, frames: 512, phase0: $0) }, seconds: 0.5)[0])
        let dbl = rms(run(p2, signal: { self.sine(440, frames: 512, phase0: $0) }, seconds: 0.5)[0])
        XCTAssertEqual(db(half, ref), -6.02, accuracy: 0.1)
        XCTAssertEqual(db(dbl, ref), 6.02, accuracy: 0.1)
    }

    func testMuteIsSilentAndBoostNeverClips() {
        let m = RouteProcessor(outputs: 1, sampleRate: sr); m.targetGain = 0
        XCTAssertLessThan(rms(run(m, signal: { self.sine(440, frames: 512, phase0: $0) }, seconds: 0.3)[0]), 1e-4)
        let b = RouteProcessor(outputs: 1, sampleRate: sr); b.targetGain = 4.0
        let out = run(b, signal: { self.sine(440, amp: 0.9, frames: 512, phase0: $0) }, seconds: 0.5)[0]
        XCTAssertLessThanOrEqual(out.map(abs).max() ?? 0, 1.0)
        XCTAssertGreaterThan(rms(out), 0.5)   // still loud
    }

    func testNightLimiterLowersPeaks() {
        let n = RouteProcessor(outputs: 1, sampleRate: sr); n.limiterCeiling = 0.35
        let out = run(n, signal: { self.sine(440, amp: 0.8, frames: 512, phase0: $0) }, seconds: 0.5)[0]
        XCTAssertLessThan(out.suffix(4800).map(abs).max() ?? 1, 0.42)
    }

    func testEQBandBoostIsMeasurable() {
        var gains = [Double](repeating: 0, count: 10); gains[5] = 6   // 1 kHz +6 dB
        let flat = rms(run(RouteProcessor(outputs: 1, sampleRate: sr), signal: { self.sine(1000, frames: 512, phase0: $0) }, seconds: 0.5)[0])
        let p = RouteProcessor(outputs: 1, sampleRate: sr); p.setEQ(gains: gains)
        let boosted = rms(run(p, signal: { self.sine(1000, frames: 512, phase0: $0) }, seconds: 0.5)[0])
        XCTAssertEqual(db(boosted, flat), 6, accuracy: 0.5)
        // a far-away tone is barely touched
        let p2 = RouteProcessor(outputs: 1, sampleRate: sr); p2.setEQ(gains: gains)
        let far = rms(run(p2, signal: { self.sine(100, frames: 512, phase0: $0) }, seconds: 0.5)[0])
        let farRef = rms(run(RouteProcessor(outputs: 1, sampleRate: sr), signal: { self.sine(100, frames: 512, phase0: $0) }, seconds: 0.5)[0])
        XCTAssertEqual(db(far, farRef), 0, accuracy: 0.6)
        // the curve the UI draws agrees
        XCTAssertEqual(EQMath.response(gains: gains, at: 1000), 6, accuracy: 0.3)
        for preset in EQPreset.allCases { XCTAssertEqual(preset.gains.count, 10) }
    }

    func testDelayAndMultiOutputAndBalance() {
        let p = RouteProcessor(outputs: 2, sampleRate: sr)
        p.setOutput(1, OutputParams(gain: 1, balance: 0, delayFrames: 4800))   // 100 ms on device 2
        // an impulse at frame 1000
        let outs = run(p, signal: { start in (0..<512).flatMap { i -> [Float] in start + i == 1000 ? [0.5, 0.5] : [0, 0] } }, seconds: 0.3, outputs: 2)
        let first0 = outs[0].enumerated().first { abs($0.element) > 0.1 }!.offset / 2
        let first1 = outs[1].enumerated().first { abs($0.element) > 0.1 }!.offset / 2
        XCTAssertEqual(first0, 1000, accuracy: 2)
        XCTAssertEqual(first1 - first0, 4800, accuracy: 2)

        let b = RouteProcessor(outputs: 1, sampleRate: sr)
        b.setOutput(0, OutputParams(gain: 1, balance: 1, delayFrames: 0))   // hard right
        let o = run(b, signal: { self.sine(440, frames: 512, phase0: $0) }, seconds: 0.3)[0]
        XCTAssertLessThan(rms(o, channel: 0), 1e-4)
        XCTAssertGreaterThan(rms(o, channel: 1), 0.1)
    }

    func testSixChannelDeviceGetsFrontLeftRightOnly() {
        let p = RouteProcessor(outputs: 1, sampleRate: sr)
        let o = run(p, signal: { self.sine(440, frames: 512, phase0: $0) }, seconds: 0.2, outputs: 1, channels: 6)[0]
        XCTAssertGreaterThan(rms(o, channel: 0, channels: 6), 0.1)
        XCTAssertGreaterThan(rms(o, channel: 1, channels: 6), 0.1)
        for c in 2..<6 { XCTAssertLessThan(rms(o, channel: c, channels: 6), 1e-6) }
    }

    func testSignalDetectionForPermissionWatchdog() {
        let p = RouteProcessor(outputs: 1, sampleRate: sr)
        _ = run(p, signal: { _ in [Float](repeating: 0, count: 1024) }, seconds: 0.1)
        XCTAssertFalse(p.sawSignal)
        _ = run(p, signal: { self.sine(440, frames: 512, phase0: $0) }, seconds: 0.05)
        XCTAssertTrue(p.sawSignal)
    }

    /// Feeds stereo-interleaved blocks of 512 frames: tone, then `zeros` frames of exact silence, then (if `resume`) tone again.
    private func dropouts(zeros: Int, resume: Bool) -> Int {
        let p = RouteProcessor(outputs: 1, sampleRate: sr)
        var frames = [Float](); var phase = 0
        func tone(_ n: Int) { for _ in 0..<n { let v = Float(0.25 * sin(2 * Double.pi * 440 * Double(phase) / sr)) + 0.01; frames += [v, v]; phase += 1 } }
        tone(4096); frames += [Float](repeating: 0, count: zeros * 2); if resume { tone(4096) }
        frames.withUnsafeBufferPointer { b in
            var at = 0
            while at < frames.count / 2 {
                let n = min(512, frames.count / 2 - at)
                p.processInput(inL: b.baseAddress! + at * 2, inR: b.baseAddress! + at * 2 + 1, stride: 2, frames: n)
                at += n
            }
        }
        return p.dropouts
    }

    func testDropoutsAreGapsInsideTheSoundNotStops() {
        XCTAssertEqual(dropouts(zeros: 300, resume: true), 1, "a 6 ms hole inside one block")
        XCTAssertEqual(dropouts(zeros: 2000, resume: true), 1, "a 42 ms hole across blocks")
        XCTAssertEqual(dropouts(zeros: 20, resume: true), 0, "under 1 ms is the sound itself")
        XCTAssertEqual(dropouts(zeros: Int(sr * 0.5), resume: true), 0, "half a second is a pause, not a dropout")
        XCTAssertEqual(dropouts(zeros: 3000, resume: false), 0, "sound that stops (pause, end of song) is not a dropout")
    }
}

import AudioToolbox
import XCTest
@testable import SoundmapCore

/// Soundmap Space and the v2 output stage, proven numerically on synthetic buffers (no audio hardware: the Apple
/// audio units render offline).
final class SpatialTests: XCTestCase {
    let sr = 48_000.0
    let block = 512

    // MARK: signals

    struct Noise {
        var state: UInt64 = 0x9E3779B97F4A7C15
        var b0: Float = 0, b1: Float = 0, b2: Float = 0, b3: Float = 0, b4: Float = 0, b5: Float = 0, b6: Float = 0
        mutating func white() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int64(bitPattern: state >> 11) % 2_000_000) / 1_000_000 - 1
        }
        /// Paul Kellet's pink filter.
        mutating func pink() -> Float {
            let w = white()
            b0 = 0.99886 * b0 + w * 0.0555179; b1 = 0.99332 * b1 + w * 0.0750759; b2 = 0.96900 * b2 + w * 0.1538520
            b3 = 0.86650 * b3 + w * 0.3104856; b4 = 0.55000 * b4 + w * 0.5329522; b5 = -0.7616 * b5 - w * 0.0168980
            let p = b0 + b1 + b2 + b3 + b4 + b5 + b6 + w * 0.5362
            b6 = w * 0.115926
            return p * 0.11
        }
    }

    /// Runs `seconds` of stereo through the processor. `signal(frameIndex) -> (L, R)`; outputs get `channels` each.
    /// Time spent inside processInput / writeOutput / endCycle during the last `run` (the work of the real IOProc).
    var processTime: TimeInterval = 0
    func run(_ p: RouteProcessor, seconds: Double, channels: [Int] = [2], signal: (Int) -> (Float, Float)) -> [[[Float]]] {
        processTime = 0
        let outputs = channels.count
        var result = channels.map { Array(repeating: [Float](), count: $0) }
        var done = 0
        let total = Int(seconds * sr)
        let inL = UnsafeMutablePointer<Float>.allocate(capacity: block), inR = UnsafeMutablePointer<Float>.allocate(capacity: block)
        defer { inL.deallocate(); inR.deallocate() }
        while done < total {
            for f in 0..<block { let v = signal(done + f); inL[f] = v.0; inR[f] = v.1 }
            let bufs = AudioBufferList.allocate(maximumBuffers: outputs)
            var storage: [UnsafeMutablePointer<Float>] = []
            for o in 0..<outputs {
                let s = UnsafeMutablePointer<Float>.allocate(capacity: block * channels[o])
                s.initialize(repeating: 0, count: block * channels[o])
                storage.append(s)
                bufs[o] = AudioBuffer(mNumberChannels: UInt32(channels[o]), mDataByteSize: UInt32(block * channels[o] * 4), mData: s)
            }
            let t0 = CFAbsoluteTimeGetCurrent()
            p.processInput(inL: inL, inR: inR, stride: 1, frames: block)
            for o in 0..<outputs { p.writeOutput(o, buffers: bufs, layout: OutputLayout(buffers: [(o, channels[o])]), frames: block) }
            p.endCycle(frames: block)
            processTime += CFAbsoluteTimeGetCurrent() - t0
            for o in 0..<outputs {
                for c in 0..<channels[o] { for f in 0..<block { result[o][c].append(storage[o][f * channels[o] + c]) } }
                storage[o].deallocate()
            }
            free(bufs.unsafeMutablePointer)
            done += block
        }
        return result
    }

    func energy(_ x: [Float], from: Int = 0) -> Double { x[min(from, x.count)...].reduce(0) { $0 + Double($1 * $1) } }
    func rms(_ x: [Float], from: Int = 4800) -> Double { sqrt(energy(x, from: from) / Double(max(1, x.count - from))) }
    func db(_ a: Double, _ b: Double) -> Double { 10 * log10(max(a, 1e-30) / max(b, 1e-30)) }
    func peakIndex(_ x: [Float], from: Int, to: Int) -> Int { (from..<to).max { abs(x[$0]) < abs(x[$1]) }! }

    func spaceProcessor(layout: BedLayout = .surround714, room: RoomPreset = .off) throws -> RouteProcessor {
        let p = RouteProcessor(outputs: 1, sampleRate: sr)
        let up = p.ensureUpmixer(); up.layout = layout
        let r = try SpatialRenderer(config: SpatialRenderConfig(layout: layout), sampleRate: sr)
        p.installRenderer(r)
        p.setRoom(room)
        p.setOutput(0, OutputParams(mode: .binaural))
        return p
    }

    // MARK: upmixer

    func testUpmixerCentreHardLeftSideAndLFE() {
        func bed(_ sig: (Int) -> (Float, Float), layout: BedLayout = .surround51) -> [Double] {
            let u = Upmixer(sampleRate: sr, maxFrames: block); u.layout = layout
            var e = [Double](repeating: 0, count: 12)
            let l = UnsafeMutablePointer<Float>.allocate(capacity: block), r = UnsafeMutablePointer<Float>.allocate(capacity: block)
            defer { l.deallocate(); r.deallocate() }
            for b in 0..<94 {   // ~1 s, the last half measured
                for f in 0..<block { let v = sig(b * block + f); l[f] = v.0; r[f] = v.1 }
                u.process(l: l, r: r, frames: block)
                if b >= 47 { for c in 0..<12 { for f in 0..<block { e[c] += Double(u.out[c][f] * u.out[c][f]) } } }
            }
            return e
        }
        var n = Noise()
        // a centred voice (same in both channels) goes mostly to C; the surrounds stay silent (mono-safe)
        let centre = bed { _ in let v = n.pink(); return (v, v) }
        XCTAssertGreaterThan(db(centre[2], centre[0]), 6, "centre carries a centred signal")
        XCTAssertLessThan(db(centre[4] + centre[5], centre[2]), -40, "no surround from mono")
        // hard left stays left: no centre, no right
        let left = bed { _ in (n.pink(), 0) }
        XCTAssertGreaterThan(db(left[0], left[2] + 1e-12), 30)
        XCTAssertLessThan(db(left[1] + 1e-12, left[0]), -40)
        // anti-phase (pure side) is ambience: surrounds get it, centre does not
        let side = bed { _ in let v = n.pink(); return (v, -v) }
        XCTAssertLessThan(db(side[2] + 1e-12, side[0]), -30)
        XCTAssertGreaterThan(db(side[4], side[0]), -6, "surrounds carry the side signal")
        // LFE: 60 Hz in, 2 kHz out
        let low = bed { i in let v = Float(0.3 * sin(2 * .pi * 60 * Double(i) / self.sr)); return (v, v) }
        let high = bed { i in let v = Float(0.3 * sin(2 * .pi * 2000 * Double(i) / self.sr)); return (v, v) }
        XCTAssertGreaterThan(db(low[3], high[3]), 40, "LFE is low-passed")
        // 7.1.4 adds rears and heights, 5.1 leaves them silent
        let full = bed({ _ in let v = n.pink(); return (v, -0.3 * v) }, layout: .surround714)
        let five = bed { _ in let v = n.pink(); return (v, -0.3 * v) }
        XCTAssertGreaterThan(full[6], 0.01); XCTAssertGreaterThan(full[8], 0.001)
        XCTAssertEqual(five[6] + five[8] + five[10], 0)
    }

    // MARK: renderer

    func testRendererInterauralDifferencesAndHeadYaw() throws {
        for layout in BedLayout.allCases {
            let r = try SpatialRenderer(config: SpatialRenderConfig(layout: layout), sampleRate: sr)
            func ears(channel: Int, yaw: Float = 0) -> (ild: Double, itd: Double) {
                r.setHeadPose(yaw: yaw, pitch: 0, roll: 0)
                let n = 2048
                let bed = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: layout.channels)
                for c in 0..<layout.channels { let b = UnsafeMutablePointer<Float>.allocate(capacity: n); b.initialize(repeating: 0, count: n); (bed + c).initialize(to: b) }
                let l = UnsafeMutablePointer<Float>.allocate(capacity: n), rr = UnsafeMutablePointer<Float>.allocate(capacity: n)
                defer { for c in 0..<layout.channels { bed[c].deallocate() }; bed.deallocate(); l.deallocate(); rr.deallocate() }
                // a few blocks of silence (parameter ramps settle), then the impulse
                for _ in 0..<8 { _ = r.render(bed: bed, frames: n, outL: l, outR: rr) }
                bed[channel][100] = 1
                XCTAssertTrue(r.render(bed: bed, frames: n, outL: l, outR: rr))
                let L = Array(UnsafeBufferPointer(start: l, count: n)), R = Array(UnsafeBufferPointer(start: rr, count: n))
                bed[channel][100] = 0
                for _ in 0..<2 { _ = r.render(bed: bed, frames: n, outL: l, outR: rr) }
                return (db(energy(L), energy(R)), Double(peakIndex(L, from: 90, to: 400) - peakIndex(R, from: 90, to: 400)) / sr * 1000)
            }
            let fl = ears(channel: 0), fr = ears(channel: 1), c = ears(channel: 2), ls = ears(channel: 4), rs = ears(channel: 5)
            print("Space \(layout.label): ILD/ITD L \(fl) R \(fr) C \(c) Ls \(ls) Rs \(rs); latency \(r.latencyFrames) frames")
            XCTAssertGreaterThan(fl.ild, 6); XCTAssertLessThan(fl.itd, -0.1, "left arrives at the left ear first")
            XCTAssertLessThan(fr.ild, -6); XCTAssertGreaterThan(fr.itd, 0.1)
            XCTAssertLessThan(abs(c.ild), 1.5, "centre stays centred"); XCTAssertLessThan(abs(c.itd), 0.05)
            XCTAssertGreaterThan(ls.ild, fl.ild, "surround is further to the side than the front")
            XCTAssertLessThan(rs.ild, fr.ild)
            // head turned 90° right: the centre speaker is now on the listener's left
            let turned = ears(channel: 2, yaw: 90), back = ears(channel: 2, yaw: -90)
            XCTAssertGreaterThan(turned.ild, 6); XCTAssertLessThan(back.ild, -6)
            XCTAssertLessThan(r.latencyFrames, 64)
        }
    }

    // MARK: whole chain

    func testSpaceChainCentredMonoSafeNoClipNoDenormalsLevelMatched() throws {
        let p = try spaceProcessor()
        var n = Noise()
        // 2 s of loud pink noise boosted 400 %, then 2 s of silence
        p.targetGain = 4
        let out = run(p, seconds: 4) { i in i < 96_000 ? { let v = n.pink() * 2; return (v, v) }() : (0, 0) }[0]
        let peak = out.flatMap { $0 }.map { abs($0) }.max()!
        XCTAssertLessThanOrEqual(peak, 1.0, "never clips")
        let tail = (out[0][100_000...] + out[1][100_000...])
        XCTAssertFalse(tail.contains { $0 != 0 && abs($0) < Float.leastNormalMagnitude }, "no denormals after silence")
        // a centred signal stays centred
        let l = energy(out[0], from: 9600), r = energy(out[1], from: 9600)
        XCTAssertLessThan(abs(db(l, r)), 1.5)

        // level match with plain stereo (pink, real stereo)
        func level(_ mode: OutputMode) throws -> Double {
            let q = mode == .binaural ? try spaceProcessor() : RouteProcessor(outputs: 1, sampleRate: sr)
            q.setOutput(0, OutputParams(mode: mode))
            var nn = Noise(), m = Noise(); m.state = 77
            let o = run(q, seconds: 3) { _ in let a = nn.pink() * 0.5, b = m.pink() * 0.5; return (0.7 * a + 0.3 * b, 0.3 * a + 0.7 * b) }[0]
            return energy(o[0], from: 24_000) + energy(o[1], from: 24_000)
        }
        let diff = db(try level(.binaural), try level(.stereo))
        print(String(format: "Space level vs plain stereo: %.2f dB (makeup %.3f)", diff, RouteProcessor.binauralMakeup))
        XCTAssertLessThan(abs(diff), 1.5, "Space as loud as plain stereo")

        // mono compatibility: the binaural render of a mono signal summed to mono loses < 3 dB against the dry mono sum
        let q = try spaceProcessor()
        var nn = Noise()
        let o = run(q, seconds: 2) { _ in let v = nn.pink() * 0.5; return (v, v) }[0]
        let monoSum = zip(o[0], o[1]).map { $0 + $1 }
        XCTAssertGreaterThan(db(energy(monoSum, from: 9600), energy(o[0], from: 9600) + energy(o[1], from: 9600)), 1.5, "mono sum keeps its level (no cancellation)")
    }

    func testHardLeftStaysLeftAndStrengthBlend() throws {
        let p = try spaceProcessor()
        var n = Noise()
        let o = run(p, seconds: 2) { _ in (n.pink() * 0.5, 0) }[0]
        // interaural level differences live above ~1 kHz (the head is small against long waves): measure 1–6 kHz
        func band(_ x: [Float]) -> [Float] {
            var a = Biquad(Biquad.highPass(1000, sr)), b = Biquad(Biquad.highPass(1000, sr)), c = Biquad(Biquad.lowPass(6000, sr)), d = Biquad(Biquad.lowPass(6000, sr))
            return x.map { d.process(c.process(b.process(a.process($0)))) }
        }
        let ild = db(energy(band(o[0]), from: 9600), energy(band(o[1]), from: 9600))
        print(String(format: "hard left through Space: ILD 1–6 kHz %.1f dB, broadband %.1f dB", ild, db(energy(o[0], from: 9600), energy(o[1], from: 9600))))
        XCTAssertGreaterThan(ild, 6, "left stays on the left ear")
        // A/B: Space off ramps to plain stereo: hard left is fully left again
        p.spaceMix = 0
        let off = run(p, seconds: 1) { _ in (n.pink() * 0.5, 0) }[0]
        XCTAssertLessThan(energy(off[1], from: 9600), energy(off[0], from: 9600) * 1e-6)
    }

    func testRoomAddsATailOnlyWhenOn() throws {
        func tail(_ room: RoomPreset) throws -> Double {
            let p = try spaceProcessor(room: room)
            let o = run(p, seconds: 1.5) { i in (i >= 4800 && i < 4848) ? (0.8, 0.8) : (0, 0) }[0]
            // energy 150 ms … 1 s after the click
            return energy(Array(o[0][12_000..<48_000])) + energy(Array(o[1][12_000..<48_000]))
        }
        let off = try tail(.off), studio = try tail(.studio), cinema = try tail(.cinema)
        print("room tails: off \(off) studio \(studio) cinema \(cinema)")
        XCTAssertLessThan(off, 1e-6)
        XCTAssertGreaterThan(studio, off + 1e-5)
        XCTAssertGreaterThan(cinema, studio, "a cinema rings longer than a studio")
    }

    func testCPUPerApp() throws {
        let p = try spaceProcessor(layout: .surround714, room: .cinema)
        p.setOutput(0, OutputParams(mode: .binaural, loudness: true))
        p.setDeviceEQ(0, gains: DeviceEQPreset.airPods2.gains)
        var n = Noise()
        _ = run(p, seconds: 10) { _ in let v = n.pink() * 0.3; return (v, 0.8 * v) }
        let secs = processTime
        print(String(format: "CPU: 10 s of 7.1.4 Space + Cinema room + device EQ + loudness took %.0f ms = %.2f %% of one core (debug build)", secs * 1000, secs * 10))
        XCTAssertLessThan(secs, 2.5, "under 25 % of a core per app in a debug build (Release: see --bench-space)")
    }

    // MARK: speakers, surround, device EQ, loudness

    func testWideIsMonoCompatibleAndWider() {
        let p = RouteProcessor(outputs: 1, sampleRate: sr)
        p.setOutput(0, OutputParams(mode: .wide, wideAmount: 1))
        var n = Noise()
        let mono = run(p, seconds: 1) { _ in let v = n.pink() * 0.4; return (v, v) }[0]
        XCTAssertEqual(zip(mono[0], mono[1]).map { abs($0 - $1) }.max()!, 0, accuracy: 1e-6, "mono stays mono")
        let q = RouteProcessor(outputs: 1, sampleRate: sr)
        let r = RouteProcessor(outputs: 1, sampleRate: sr); r.setOutput(0, OutputParams(mode: .wide, wideAmount: 1))
        var a = Noise(), b = Noise(); b.state = 5
        var a2 = Noise(), b2 = Noise(); b2.state = 5
        let plain = run(q, seconds: 1) { _ in let x = a.pink() * 0.3, y = b.pink() * 0.3; return (x + 0.5 * y, y + 0.5 * x) }[0]
        let wide = run(r, seconds: 1) { _ in let x = a2.pink() * 0.3, y = b2.pink() * 0.3; return (x + 0.5 * y, y + 0.5 * x) }[0]
        func sideRatio(_ o: [[Float]]) -> Double { db(energy(zip(o[0], o[1]).map { $0 - $1 }, from: 9600), energy(zip(o[0], o[1]).map { $0 + $1 }, from: 9600)) }
        XCTAssertGreaterThan(sideRatio(wide), sideRatio(plain) + 2, "Wide widens")
        XCTAssertEqual(db(energy(zip(wide[0], wide[1]).map { $0 + $1 }, from: 9600), energy(zip(plain[0], plain[1]).map { $0 + $1 }, from: 9600)), 0, accuracy: 0.1, "mono sum unchanged")
    }

    func testSurround51DiscreteChannelsAndMap() {
        let p = RouteProcessor(outputs: 1, sampleRate: sr)
        _ = p.ensureUpmixer()
        p.setOutput(0, OutputParams(mode: .surround51))
        var n = Noise()
        let left = run(p, seconds: 1, channels: [6]) { _ in (n.pink() * 0.4, 0) }[0]
        XCTAssertGreaterThan(db(energy(left[0], from: 9600), energy(left[2], from: 9600) + 1e-12), 30, "hard left on device channel 1 (L)")
        let q = RouteProcessor(outputs: 1, sampleRate: sr); _ = q.ensureUpmixer(); q.setOutput(0, OutputParams(mode: .surround51))
        let centre = run(q, seconds: 1, channels: [6]) { _ in let v = n.pink() * 0.4; return (v, v) }[0]
        XCTAssertGreaterThan(db(energy(centre[2], from: 9600), energy(centre[0], from: 9600)), 6, "centred voice on channel 3 (C)")
        XCTAssertLessThan(db(energy(centre[4], from: 9600) + energy(centre[5], from: 9600), energy(centre[2], from: 9600)), -40)
        let bass = run(q, seconds: 1, channels: [6]) { i in let v = Float(0.4 * sin(2 * .pi * 50 * Double(i) / self.sr)); return (v, v) }[0]
        XCTAssertGreaterThan(energy(bass[3], from: 9600), 1, "LFE on channel 4")
        // a device whose layout puts the surrounds first (Ls Rs L R C LFE) gets them where it wants them
        let m = RouteProcessor(outputs: 1, sampleRate: sr); _ = m.ensureUpmixer(); m.setOutput(0, OutputParams(mode: .surround51))
        m.setChannelMap(0, [4, 5, 0, 1, 2, 3])
        let mapped = run(m, seconds: 1, channels: [6]) { _ in (n.pink() * 0.4, 0) }[0]
        XCTAssertGreaterThan(energy(mapped[2], from: 9600), energy(mapped[0], from: 9600) * 10, "L moved to device channel 3")
        XCTAssertEqual(SurroundMap.map(labels: [5, 6, 1, 2, 3, 4], channels: 6), [4, 5, 0, 1, 2, 3])
        XCTAssertEqual(SurroundMap.map(labels: [], channels: 6), [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(SurroundMap.map(labels: [1, 2, 3, 4, 10, 11, 33, 34], channels: 8), [0, 1, 2, 3, 4, 5, -1, -1])
    }

    func testDeviceEQOnlyOnItsOutput() {
        let p = RouteProcessor(outputs: 2, sampleRate: sr)
        var g = [Double](repeating: 0, count: 10); g[5] = 6
        p.setDeviceEQ(1, gains: g)
        let o = run(p, seconds: 0.5, channels: [2, 2]) { i in let v = Float(0.1 * sin(2 * .pi * 1000 * Double(i) / self.sr)); return (v, v) }
        XCTAssertEqual(db(energy(o[1][0], from: 9600), energy(o[0][0], from: 9600)), 6, accuracy: 0.3)
    }

    func testLoudnessLevelsSlowlyAndNeverPumpsSilence() {
        let p = RouteProcessor(outputs: 1, sampleRate: sr)
        p.setOutput(0, OutputParams(loudness: true))
        var n = Noise()
        // a quiet programme (≈ −40 LUFS): raised, but at most +9 dB and at most 3 dB/s
        let quiet = run(p, seconds: 12) { _ in let v = n.pink() * 0.04; return (v, v) }[0][0]   // ≈ −40 LUFS
        print("loudness quiet: \(p.debugLoudness(0))")
        // 0.5 s windows: pink noise needs long windows for a steady level
        func blockRMS(_ x: [Float], _ s: Double) -> Double { let a = Int(s * sr); return sqrt(energy(Array(x[a..<(a + 24_000)])) / 24_000) }
        let start = blockRMS(quiet, 0.0), after1 = blockRMS(quiet, 1.0), end = blockRMS(quiet, 11.4)
        XCTAssertLessThanOrEqual(20 * log10(after1 / start), 3.5, "≤ 3 dB/s")
        XCTAssertEqual(p.debugLoudness(0).gainDB, 9, accuracy: 0.01, "capped at +9 dB")
        XCTAssertEqual(20 * log10(end / start), 8.2, accuracy: 1.0, "raised by ≈ 9 dB (the first window already rose a little)")
        // then 5 s of silence and the same quiet programme again: the gain did not run away during the pause
        var m = Noise()
        let resumed = run(p, seconds: 6) { i in i < 240_000 ? (0, 0) : { let v = m.pink() * 0.04; return (v, v) }() }[0][0]
        let peakAfter = resumed[240_000...].map { abs($0) }.max()!
        XCTAssertLessThan(peakAfter, 0.98)
        XCTAssertEqual(20 * log10(blockRMS(resumed, 5.4) / end), 0, accuracy: 1.5, "same level after the pause (nothing pumped up)")
        // a loud programme is brought down
        let q = RouteProcessor(outputs: 1, sampleRate: sr); q.setOutput(0, OutputParams(loudness: true))
        let loud = run(q, seconds: 6) { _ in let v = n.pink() * 1.2; return (v, v) }[0][0]
        print("loudness loud: \(q.debugLoudness(0)) rms0 \(blockRMS(loud, 0)) rms5 \(blockRMS(loud, 5.4))")
        XCTAssertLessThan(blockRMS(loud, 5.4), blockRMS(loud, 0.0) * 0.7, "a loud programme is brought down")
    }

    func testModeSwitchHasNoClick() throws {
        let p = try spaceProcessor()
        p.setOutput(0, OutputParams(mode: .stereo))
        var switched = false
        var maxJump: Float = 0
        var last: Float = 0
        let o = run(p, seconds: 1) { i in
            if i == 24_064 && !switched { switched = true; p.setOutput(0, OutputParams(mode: .wide)) }
            let v = Float(0.5 * sin(2 * .pi * 100 * Double(i) / self.sr)); return (v, v)
        }[0][0]
        for v in o[4800...] { maxJump = max(maxJump, abs(v - last)); last = v }
        XCTAssertLessThan(maxJump, 0.02, "a 100 Hz sine never jumps by more than its own slope allows")
    }

    func testRendererSwapKeepsOldAliveUntilCyclesPass() throws {
        let p = try spaceProcessor()
        weak var first = p.renderer
        var n = Noise()
        _ = run(p, seconds: 0.1) { _ in let v = n.pink() * 0.2; return (v, v) }
        p.installRenderer(try SpatialRenderer(config: SpatialRenderConfig(layout: .surround51), sampleRate: sr))
        p.ensureUpmixer().layout = .surround51
        XCTAssertNotNil(first, "kept until the audio thread has moved on")
        _ = run(p, seconds: 0.1) { _ in let v = n.pink() * 0.2; return (v, v) }
        p.collectRenderers()
        XCTAssertNil(first, "freed on the main thread after two cycles")
        XCTAssertEqual(p.renderer?.config.layout, .surround51)
    }
}

import AudioToolbox
import XCTest
@testable import SoundmapCore

/// Fix round v2-1: Space loudness on a K-weighted (BS.1770) measure, tone balance, and click-free changes while playing
/// (renderer swaps, Space on/off, A/B, room, Bypass/Wide), measured the way the tester measured them in the VM.
final class SpaceFixTests: XCTestCase {
    let sr = 48_000.0
    let block = 512
    typealias Noise = SpatialTests.Noise

    /// Runs the processor; `each(frameIndex)` may change settings at block starts. Returns output 0 (L, R).
    func run(_ p: RouteProcessor, seconds: Double, each: ((Int) -> Void)? = nil, signal: (Int) -> (Float, Float)) -> [[Float]] {
        var l: [Float] = [], r: [Float] = []
        let total = Int(seconds * sr)
        let inL = UnsafeMutablePointer<Float>.allocate(capacity: block), inR = UnsafeMutablePointer<Float>.allocate(capacity: block)
        let out = UnsafeMutablePointer<Float>.allocate(capacity: block * 2)
        defer { inL.deallocate(); inR.deallocate(); out.deallocate() }
        let bufs = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(bufs.unsafeMutablePointer) }
        var done = 0
        while done < total {
            each?(done)
            for f in 0..<block { let v = signal(done + f); inL[f] = v.0; inR[f] = v.1 }
            bufs[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(block * 8), mData: out)
            p.processInput(inL: inL, inR: inR, stride: 1, frames: block)
            p.writeOutput(0, buffers: bufs, layout: OutputLayout(buffers: [(0, 2)]), frames: block)
            p.endCycle(frames: block)
            for f in 0..<block { l.append(out[2 * f]); r.append(out[2 * f + 1]) }
            done += block
        }
        return [l, r]
    }

    /// BS.1770 K-weighted loudness of a stereo excerpt (LUFS, ungated).
    func lufs(_ x: [[Float]], from: Int) -> Double {
        var acc = 0.0
        for ch in x {
            var sh = Biquad(Biquad.highShelf(1681.97, gainDB: 4, sr)), hp = Biquad(Biquad.highPass(38.13, sr, q: 0.5003))
            var e = 0.0
            for (i, v) in ch.enumerated() { let y = Double(hp.process(sh.process(v))); if i >= from { e += y * y } }
            acc += e / Double(ch.count - from)
        }
        return -0.691 + 10 * log10(max(acc, 1e-30))
    }

    /// Peak of an 8th-order 3 kHz high-pass (the tester's click measure: a steady 440 Hz tone leaves almost nothing).
    func clickDB(_ x: [Float], from: Int, to: Int) -> Double {
        var hp = (0..<4).map { _ in Biquad(Biquad.highPass(3000, sr)) }
        var peak: Float = 0
        for (i, v) in x.enumerated() {
            var y = v
            for k in 0..<4 { y = hp[k].process(y) }
            if i >= from && i < to { peak = max(peak, abs(y)) }
        }
        return 20 * log10(max(Double(peak), 1e-12))
    }

    func spaceProcessor(_ plan: RoutePlan) -> RouteProcessor {
        let p = RouteProcessor(outputs: 1, sampleRate: sr)
        RouteSpace.apply(plan, old: nil, to: p, outputMap: [0], surroundMaps: [[]], name: "test")
        return p
    }
    func plan(mode: OutputMode, layout: BedLayout = .surround714, mix: Double = 0.85, room: RoomPreset = .off, ear: EarProfileMode = .off) -> RoutePlan {
        RoutePlan(bundleID: "t", processObjectIDs: [1], outputUIDs: ["o"], gain: 1,
                  outputs: [RoutePlan.OutputSpec(mode: mode)],
                  space: mode == .binaural ? RoutePlan.SpacePlan(mix: mix, layout: layout, room: room, earProfile: ear) : nil)
    }

    // MARK: M1 loudness and tone

    func measureLoudness(layout: BedLayout, mix: Double = 0.85, ear: EarProfileMode = .off) -> (centre: Double, left: Double, stereo: Double, tone: Double, bands: [(Double, Double)]) {
        /// Space minus plain stereo, each run with a fresh copy of the signal
        func diff(_ make: () -> (Int) -> (Float, Float)) -> Double {
            let sp = lufs(run(spaceProcessor(plan(mode: .binaural, layout: layout, mix: mix, ear: ear)), seconds: 4, signal: make()), from: 48_000)
            let st = lufs(run(spaceProcessor(plan(mode: .stereo, layout: layout, ear: ear)), seconds: 4, signal: make()), from: 48_000)
            return sp - st
        }
        let centre = diff { var a = Noise(); return { _ in let v = a.pink() * 0.4; return (v, v) } }
        let left = diff { var a = Noise(); return { _ in (a.pink() * 0.4, 0) } }
        let stereo = diff {
            var a = Noise(), b = Noise(); b.state = 77
            return { _ in let x = a.pink() * 0.4, y = b.pink() * 0.4; return (0.7 * x + 0.3 * y, 0.3 * x + 0.7 * y) }
        }
        let tone = diff { { i in let v = Float(0.25 * sin(2 * .pi * 440 * Double(i) / 48_000)); return (v, v) } }
        var bands: [(Double, Double)] = []
        for f in [31.0, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 12000, 16000] {
            func e(_ mode: OutputMode) -> Double {
                let p = spaceProcessor(plan(mode: mode, layout: layout, mix: mix, ear: ear))
                let o = run(p, seconds: 1) { i in let v = Float(0.25 * sin(2 * .pi * f * Double(i) / 48_000)); return (v, v) }
                return (o[0][24_000...] + o[1][24_000...]).reduce(0) { $0 + Double($1 * $1) }
            }
            bands.append((f, 10 * log10(e(.binaural) / e(.stereo))))
        }
        return (centre, left, stereo, tone, bands)
    }

    func testSpaceLoudnessMatchesStereoOnKWeightedMeasure() {
        // the default strength (85 %) and full strength (100 %: no dry signal at all)
        // ear profile Auto is the default (no personal profile on a test machine: macOS's standard ears either way)
        let cases: [(BedLayout, Double, EarProfileMode)] = [(.surround714, 0.85, .auto), (.surround51, 0.85, .auto), (.surround714, 1.0, .auto), (.surround714, 0.85, .off)]
        for (layout, mix, ear) in cases {
            let m = measureLoudness(layout: layout, mix: mix, ear: ear)
            print(String(format: "Space %@ at %.0f %%, ear %@ vs stereo (LUFS): centre %+.2f, left %+.2f, stereo pink %+.2f, 440 Hz tone %+.2f dB", layout.label, mix * 100, "\(ear)", m.centre, m.left, m.stereo, m.tone))
            print("  tone balance (Space − stereo): " + m.bands.map { String(format: "%.0f Hz %+.1f", $0.0, $0.1) }.joined(separator: ", "))
            XCTAssertEqual(m.centre, 0, accuracy: 1.5, "centred pink as loud as plain stereo (\(layout.label))")
            XCTAssertEqual(m.left, 0, accuracy: 1.5, "hard-left pink as loud as plain stereo (\(layout.label))")
            XCTAssertEqual(m.stereo, 0, accuracy: 1.5, "real stereo as loud as plain stereo (\(layout.label))")
            XCTAssertEqual(m.tone, 0, accuracy: 3, "a 440 Hz tone within 3 dB (\(layout.label))")
            for (f, d) in m.bands where f >= 63 && f <= 12_000 {
                XCTAssertEqual(d, 0, accuracy: 4.5, "tone balance at \(Int(f)) Hz within ±4.5 dB (\(layout.label))")
            }
        }
    }

    // MARK: M2 click-free changes while playing

    /// Plays a steady 440 Hz tone (−12 dBFS) through `from`, switches to `to` at 1.0 s (the same RouteSpace.apply the app
    /// uses), and returns the worst click (3 kHz high-pass peak) from just before the change to 0.6 s after it, plus the
    /// steady floor before it.
    func click(from: RoutePlan, to: RoutePlan, back: Bool = false) -> (click: Double, floor: Double) {
        let p = spaceProcessor(from)
        var cur = from
        let at = 48_128   // a block start just after 1 s
        let o = run(p, seconds: 2.2, each: { i in
            if i == at { RouteSpace.apply(to, old: cur, to: p, outputMap: [0], surroundMaps: [[]], name: "t"); cur = to }
            p.collectRenderers()
        }) { i in let v = Float(0.25 * sin(2 * .pi * 440 * Double(i) / 48_000)); return (v, v) }
        let c = max(clickDB(o[0], from: at - 2400, to: at + 28_800), clickDB(o[1], from: at - 2400, to: at + 28_800))
        let fl = max(clickDB(o[0], from: 24_000, to: at - 2400), clickDB(o[1], from: 24_000, to: at - 2400))
        return (c, fl)
    }

    func testChangesWhilePlayingAreClickFree() {
        let space = plan(mode: .binaural)
        var abOff = space; abOff.space?.mix = 0
        var l51 = space; l51.space?.layout = .surround51
        var cinema = space; cinema.space?.room = .cinema
        var ear = space; ear.space?.earProfile = .on
        var track = space; track.space?.headphoneTracking = true
        let stereo = plan(mode: .stereo)
        var wide = stereo; wide.outputs[0].mode = .wide
        let cases: [(String, RoutePlan, RoutePlan, Double)] = [
            ("A/B off", space, abOff, -60), ("A/B on", abOff, space, -60),
            ("layout 7.1.4 → 5.1", space, l51, -60), ("layout 5.1 → 7.1.4", l51, space, -60),
            ("Space off", space, stereo, -60), ("Space on", stereo, space, -60),
            ("room on (Cinema)", space, cinema, -60), ("room off", cinema, space, -60),
            ("Bypass → Wide", stereo, wide, -60), ("Wide → Bypass", wide, stereo, -60),
            ("ear profile change", space, ear, -60), ("headphone tracking on", space, track, -60),
        ]
        for (name, a, b, limit) in cases {
            let r = click(from: a, to: b)
            print(String(format: "click %@: %.1f dBFS (steady floor %.1f)", name, r.click, r.floor))
            XCTAssertLessThan(r.click, limit, "\(name) clicks")
        }
    }
}

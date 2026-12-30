import Foundation

/// Bed layouts Soundmap Space can render. Channel order of every bed buffer set:
/// 0 L, 1 R, 2 C, 3 LFE, 4 Ls, 5 Rs, 6 Lrs, 7 Rrs, 8 Ltf, 9 Rtf, 10 Ltr, 11 Rtr (the last six only for 7.1.4).
public enum BedLayout: String, Codable, CaseIterable, Sendable {
    case surround51 = "5.1"
    case surround714 = "7.1.4"
    public var channels: Int { self == .surround51 ? 6 : 12 }
    public var label: String { rawValue }
}

/// A small Schroeder all-pass with a fixed delay line (no allocation after init).
struct AllPass {
    let buf: UnsafeMutablePointer<Float>
    let size: Int
    var pos = 0
    let g: Float
    init(delay: Int, g: Float = 0.5) {
        size = max(1, delay); self.g = g
        buf = .allocate(capacity: size); buf.initialize(repeating: 0, count: size)
    }
    func free() { buf.deallocate() }
    @inline(__always) mutating func process(_ x: Float) -> Float {
        let d = buf[pos]
        var w = x + g * d
        if abs(w) < 1e-25 { w = 0 }
        buf[pos] = w
        pos += 1; if pos == size { pos = 0 }
        return d - g * w
    }
    mutating func reset() { buf.update(repeating: 0, count: size); pos = 0 }
}

/// A plain delay line.
struct DelayLine {
    let buf: UnsafeMutablePointer<Float>
    let size: Int
    var pos = 0
    init(_ n: Int) { size = max(1, n); buf = .allocate(capacity: size); buf.initialize(repeating: 0, count: size) }
    func free() { buf.deallocate() }
    @inline(__always) mutating func process(_ x: Float) -> Float {
        let y = buf[pos]; buf[pos] = x
        pos += 1; if pos == size { pos = 0 }
        return y
    }
    mutating func reset() { buf.update(repeating: 0, count: size); pos = 0 }
    @inline(__always) mutating func push(_ x: Float) {
        buf[pos] = x
        pos += 1; if pos == size { pos = 0 }
    }
    /// The sample pushed `lat` pushes ago (0 = the last one pushed; lat < size).
    @inline(__always) func peek(_ lat: Int) -> Float {
        var r = pos - 1 - lat; if r < 0 { r += size }
        return buf[r]
    }
    /// Pushes `x` and returns the sample from `lat` frames ago (lat < size; 0 = `x` itself).
    @inline(__always) mutating func read(_ lat: Int, push x: Float) -> Float {
        buf[pos] = x
        var r = pos - lat; if r < 0 { r += size }
        let y = buf[r]
        pos += 1; if pos == size { pos = 0 }
        return y
    }
}

/// Biquad with its own state (direct form I), denormal-safe.
struct Biquad {
    var c: BiquadCoefficients
    var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0
    init(_ c: BiquadCoefficients) { self.c = c }
    @inline(__always) mutating func process(_ x: Float) -> Float {
        var y = c.b0 * x + c.b1 * x1 + c.b2 * x2 - c.a1 * y1 - c.a2 * y2
        if abs(y) < 1e-25 { y = 0 }
        x2 = x1; x1 = x; y2 = y1; y1 = y
        return y
    }
    mutating func reset() { x1 = 0; x2 = 0; y1 = 0; y2 = 0 }

    /// RBJ low-pass / high-pass (Butterworth with q = 0.7071).
    static func lowPass(_ f: Double, _ fs: Double, q: Double = 0.70710678) -> BiquadCoefficients {
        let w = 2 * Double.pi * f / fs, a = sin(w) / (2 * q), cw = cos(w), a0 = 1 + a
        return BiquadCoefficients(b0: Float((1 - cw) / 2 / a0), b1: Float((1 - cw) / a0), b2: Float((1 - cw) / 2 / a0),
                                  a1: Float(-2 * cw / a0), a2: Float((1 - a) / a0))
    }
    static func highPass(_ f: Double, _ fs: Double, q: Double = 0.70710678) -> BiquadCoefficients {
        let w = 2 * Double.pi * f / fs, a = sin(w) / (2 * q), cw = cos(w), a0 = 1 + a
        return BiquadCoefficients(b0: Float((1 + cw) / 2 / a0), b1: Float(-(1 + cw) / a0), b2: Float((1 + cw) / 2 / a0),
                                  a1: Float(-2 * cw / a0), a2: Float((1 - a) / a0))
    }
    /// RBJ high shelf (S = 1).
    /// RBJ peaking EQ.
    static func peaking(_ f: Double, gainDB: Double, q: Double, _ fs: Double) -> BiquadCoefficients {
        let A = pow(10, gainDB / 40), w = 2 * Double.pi * f / fs, alpha = sin(w) / (2 * q), cw = cos(w)
        let a0 = 1 + alpha / A
        return BiquadCoefficients(b0: Float((1 + alpha * A) / a0), b1: Float(-2 * cw / a0), b2: Float((1 - alpha * A) / a0),
                                  a1: Float(-2 * cw / a0), a2: Float((1 - alpha / A) / a0))
    }
    static func highShelf(_ f: Double, gainDB: Double, _ fs: Double) -> BiquadCoefficients {
        let A = pow(10, gainDB / 40), w = 2 * Double.pi * f / fs, cw = cos(w), sw = sin(w)
        let alpha = sw / 2 * sqrt(2.0), sA = 2 * sqrt(A) * alpha
        let b0 = A * ((A + 1) + (A - 1) * cw + sA), b1 = -2 * A * ((A - 1) + (A + 1) * cw), b2 = A * ((A + 1) + (A - 1) * cw - sA)
        let a0 = (A + 1) - (A - 1) * cw + sA, a1 = 2 * ((A - 1) - (A + 1) * cw), a2 = (A + 1) - (A - 1) * cw - sA
        return BiquadCoefficients(b0: Float(b0 / a0), b1: Float(b1 / a0), b2: Float(b2 / a0), a1: Float(a1 / a0), a2: Float(a2 / a0))
    }
}

/// Stereo → multichannel bed. Our own design:
///  - centre: the part of the signal that is the same in both channels (correlated and balanced), estimated with
///    smoothed powers (≈ 30 ms), taken from the mid signal; the fronts keep the rest, so a centred voice moves to C;
///  - surrounds: the side signal (L − R) through different all-pass chains and short delays (decorrelated: diffuse,
///    behind the listener, no echo), plus a little of each front for envelopment; mono content gives no surround;
///  - LFE: mid through a 4th-order 120 Hz low-pass;
///  - 7.1.4: rear surrounds from further decorrelated side, heights from high-passed (> 1.5 kHz) ambience, quieter.
/// Real-time safe: every buffer is allocated in `init`.
public final class Upmixer: @unchecked Sendable {
    public let maxFrames: Int
    public let sampleRate: Double
    /// 12 output channels (see BedLayout), each `maxFrames` long.
    public let out: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    /// 0 … 1.5: level of the surround / rear / height ambience (main thread writes).
    public var width: Float = 1
    /// Bed to fill (main thread writes; extra channels stay silent for 5.1).
    public var layout: BedLayout = .surround51

    private var pL: Float = 0, pR: Float = 0, pX: Float = 0
    /// side-surround gain, eased to its target (0.85 in 5.1, 0.62 in 7.1.4) so a layout change has no step (M2)
    private var sideG: Float = 0.85
    private let smooth: Float
    private var lfe1: Biquad, lfe2: Biquad
    private var sideHP: Biquad, sideHP2: Biquad
    private var heightHPL: Biquad, heightHPR: Biquad
    /// 18 all-passes in one block (Ls 0-2, Rs 3-5, Lr 6-8, Rr 9-11, Hl 12-14, Hr 15-17): reached through a pointer, so
    /// the per-sample loop has no array copy-on-write or exclusivity checks (fix round v2-2: those were most of Space's CPU)
    private let aps: UnsafeMutablePointer<AllPass>
    private var dLs: DelayLine, dRs: DelayLine, dLr: DelayLine, dRr: DelayLine

    public init(sampleRate: Double, maxFrames: Int = RouteProcessor.maxFrames) {
        self.sampleRate = sampleRate; self.maxFrames = maxFrames
        out = .allocate(capacity: 12)
        for c in 0..<12 { let b = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames); b.initialize(repeating: 0, count: maxFrames); (out + c).initialize(to: b) }
        smooth = 1 - exp(-1 / Float(0.03 * sampleRate))
        lfe1 = Biquad(Biquad.lowPass(120, sampleRate)); lfe2 = Biquad(Biquad.lowPass(120, sampleRate))
        // bass stays in the front: the surrounds carry the side signal above 150 Hz only
        sideHP = Biquad(Biquad.highPass(150, sampleRate)); sideHP2 = Biquad(Biquad.highPass(150, sampleRate))
        heightHPL = Biquad(Biquad.highPass(1500, sampleRate)); heightHPR = Biquad(Biquad.highPass(1500, sampleRate))
        let k = sampleRate / 48_000
        let delays = [142, 107, 379, 131, 113, 347, 173, 211, 431, 181, 199, 409, 89, 157, 263, 97, 151, 271]
        aps = .allocate(capacity: delays.count)
        for (i, d) in delays.enumerated() { (aps + i).initialize(to: AllPass(delay: Int(Double(d) * k))) }
        // surround delays 9 / 11 ms, rears 15 / 17 ms: under the echo threshold, enough to separate from the fronts
        dLs = DelayLine(Int(0.009 * sampleRate)); dRs = DelayLine(Int(0.011 * sampleRate))
        dLr = DelayLine(Int(0.015 * sampleRate)); dRr = DelayLine(Int(0.017 * sampleRate))
    }

    deinit {
        for c in 0..<12 { out[c].deallocate() }
        out.deallocate()
        for i in 0..<18 { aps[i].free() }
        aps.deinitialize(count: 18); aps.deallocate()
        dLs.free(); dRs.free(); dLr.free(); dRr.free()
    }

    public func reset() {
        pL = 0; pR = 0; pX = 0
        lfe1.reset(); lfe2.reset(); sideHP.reset(); sideHP2.reset(); heightHPL.reset(); heightHPR.reset()
        for i in 0..<18 { aps[i].reset() }
        dLs.reset(); dRs.reset(); dLr.reset(); dRr.reset()
        for c in 0..<12 { out[c].update(repeating: 0, count: maxFrames) }
    }

    /// Fills the bed from `frames` frames of stereo. Audio thread.
    @inline(__always)
    public func process(l inL: UnsafePointer<Float>, r inR: UnsafePointer<Float>, frames: Int) {
        let n = min(frames, maxFrames)
        let w = max(0, min(1.5, width))
        let full = layout == .surround714
        let oL = out[0], oR = out[1], oC = out[2], oLFE = out[3], oLs = out[4], oRs = out[5]
        let oLr = out[6], oRr = out[7], oHl = out[8], oHr = out[9], oHrl = out[10], oHrr = out[11]
        let a = smooth
        // in 7.1.4 the surround ambience is shared between sides and rears (equal power)
        let sideTarget: Float = full ? 0.62 : 0.85
        var sideGain = sideG
        let sideStep: Float = 1 / Float(0.02 * sampleRate)
        // state in locals for the loop, written back after it (the delay and all-pass buffers are shared pointers)
        var pL = self.pL, pR = self.pR, pX = self.pX
        var lfe1 = self.lfe1, lfe2 = self.lfe2, sideHP = self.sideHP, sideHP2 = self.sideHP2
        var heightHPL = self.heightHPL, heightHPR = self.heightHPR
        var dLs = self.dLs, dRs = self.dRs, dLr = self.dLr, dRr = self.dRr
        let ap = aps
        for f in 0..<n {
            sideGain += max(-sideStep, min(sideStep, sideTarget - sideGain))
            let l = inL[f], r = inR[f]
            pL += (l * l - pL) * a; pR += (r * r - pR) * a; pX += (l * r - pX) * a
            if pL < 1e-20 { pL = 0 }; if pR < 1e-20 { pR = 0 }; if abs(pX) < 1e-20 { pX = 0 }
            let tot = pL + pR
            var cg: Float = 0
            var amb: Float = 0
            if tot > 1e-12 {
                let coh = max(0, pX) / max(1e-12, (pL * pR).squareRoot())       // 1 = same signal in both
                let bal = 1 - abs(pL - pR) / tot                                // 1 = equally loud
                cg = min(1, coh) * bal
                cg = cg * cg                                                    // only clearly centred content
                // the side signal is ambience only when both channels are about as loud (wide, diffuse or
                // out-of-phase sound); a source panned hard to one side has a big side signal too, but it belongs
                // to that side's front, so it is steered away from the surrounds
                amb = bal * bal
            }
            let m = 0.5 * (l + r)
            let s = 0.5 * (l - r)
            let cOut = cg * m
            // fronts keep what is not moved to the centre (70 % of the centred part leaves, the rest keeps the phantom)
            oL[f] = l - 0.7 * cOut
            oR[f] = r - 0.7 * cOut
            oC[f] = 0.85 * cOut
            oLFE[f] = lfe2.process(lfe1.process(m)) * 0.5
            // ambience: side above 150 Hz + a touch of each front
            let sh = sideHP2.process(sideHP.process(s)) * amb
            let ambL = sh + 0.18 * (l - cOut), ambR = -sh + 0.18 * (r - cOut)
            var ls = dLs.process(ambL), rs = dRs.process(ambR)
            for i in 0..<3 { ls = ap[i].process(ls); rs = ap[3 + i].process(rs) }
            oLs[f] = ls * sideGain * w
            oRs[f] = rs * sideGain * w
            // rears and heights always run (their filters stay warm), so switching 5.1 -> 7.1.4 starts them clean
            do {
                var lr = dLr.process(ambL), rr = dRr.process(ambR)
                for i in 0..<3 { lr = ap[6 + i].process(lr); rr = ap[9 + i].process(rr) }
                oLr[f] = lr * 0.62 * w
                oRr[f] = rr * 0.62 * w
                var hl = heightHPL.process(ambL), hr = heightHPR.process(ambR)
                for i in 0..<3 { hl = ap[12 + i].process(hl); hr = ap[15 + i].process(hr) }
                oHl[f] = hl * 0.38 * w; oHr[f] = hr * 0.38 * w
                oHrl[f] = hr * 0.26 * w; oHrr[f] = hl * 0.26 * w
            }
        }
        sideG = sideGain
        self.pL = pL; self.pR = pR; self.pX = pX
        self.lfe1 = lfe1; self.lfe2 = lfe2; self.sideHP = sideHP; self.sideHP2 = sideHP2
        self.heightHPL = heightHPL; self.heightHPR = heightHPR
        self.dLs = dLs; self.dRs = dRs; self.dLr = dLr; self.dRr = dRr
        if !full { for c in 6..<12 { out[c].update(repeating: 0, count: n) } }
    }
}

import CoreAudio
import Foundation

/// RBJ-cookbook biquad coefficients (normalised, a0 = 1).
public struct BiquadCoefficients: Equatable, Sendable {
    public var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    public init() {}
    public init(b0: Float, b1: Float, b2: Float, a1: Float, a2: Float) { self.b0 = b0; self.b1 = b1; self.b2 = b2; self.a1 = a1; self.a2 = a2 }

    /// Peaking EQ. Low and high ends use shelves so 31 Hz / 16 kHz behave like a "bass" / "air" knob.
    public static func band(index: Int, count: Int, frequency f0: Double, gainDB: Double, sampleRate fs: Double, q: Double = 1.41) -> BiquadCoefficients {
        guard abs(gainDB) > 0.001, fs > 0, f0 < fs / 2 else { return BiquadCoefficients() }
        let A = pow(10, gainDB / 40)
        let w0 = 2 * Double.pi * f0 / fs
        let cw = cos(w0), sw = sin(w0)
        var b0, b1, b2, a0, a1, a2: Double
        if index == 0 || index == count - 1 {
            // shelf (S = 1)
            let alpha = sw / 2 * sqrt(2.0)   // shelf slope S = 1
            let sA = 2 * sqrt(A) * alpha
            if index == 0 { // low shelf
                b0 = A * ((A + 1) - (A - 1) * cw + sA); b1 = 2 * A * ((A - 1) - (A + 1) * cw); b2 = A * ((A + 1) - (A - 1) * cw - sA)
                a0 = (A + 1) + (A - 1) * cw + sA; a1 = -2 * ((A - 1) + (A + 1) * cw); a2 = (A + 1) + (A - 1) * cw - sA
            } else { // high shelf
                b0 = A * ((A + 1) + (A - 1) * cw + sA); b1 = -2 * A * ((A - 1) + (A + 1) * cw); b2 = A * ((A + 1) + (A - 1) * cw - sA)
                a0 = (A + 1) - (A - 1) * cw + sA; a1 = 2 * ((A - 1) - (A + 1) * cw); a2 = (A + 1) - (A - 1) * cw - sA
            }
        } else {
            let alpha = sw / (2 * q)
            b0 = 1 + alpha * A; b1 = -2 * cw; b2 = 1 - alpha * A
            a0 = 1 + alpha / A; a1 = -2 * cw; a2 = 1 - alpha / A
        }
        return BiquadCoefficients(b0: Float(b0 / a0), b1: Float(b1 / a0), b2: Float(b2 / a0), a1: Float(a1 / a0), a2: Float(a2 / a0))
    }

    /// Magnitude response in dB at frequency f (used by the EQ curve drawing and tests).
    public func magnitudeDB(at f: Double, sampleRate fs: Double) -> Double {
        let w = 2 * Double.pi * f / fs
        let c1 = cos(w), s1 = sin(w), c2 = cos(2 * w), s2 = sin(2 * w)
        let nr = Double(b0) + Double(b1) * c1 + Double(b2) * c2, ni = -(Double(b1) * s1 + Double(b2) * s2)
        let dr = 1 + Double(a1) * c1 + Double(a2) * c2, di = -(Double(a1) * s1 + Double(a2) * s2)
        return 10 * log10((nr * nr + ni * ni) / max(1e-20, dr * dr + di * di))
    }
}

public enum EQMath {
    public static func coefficients(gains: [Double], sampleRate: Double) -> [BiquadCoefficients] {
        let f = EQSettings.bandFrequencies
        return f.indices.map { BiquadCoefficients.band(index: $0, count: f.count, frequency: f[$0], gainDB: $0 < gains.count ? gains[$0] : 0, sampleRate: sampleRate) }
    }

    /// Total response (dB) of the 10-band EQ at f.
    public static func response(gains: [Double], at f: Double, sampleRate: Double = 48_000) -> Double {
        coefficients(gains: gains, sampleRate: sampleRate).reduce(0) { $0 + $1.magnitudeDB(at: f, sampleRate: sampleRate) }
    }
}

@inline(__always) func dbToGain(_ db: Double) -> Double { pow(10, db / 20) }

/// How one output device gets an app's sound (v2).
public enum OutputMode: Int, Equatable, Sendable {
    /// plain stereo (v1)
    case stereo
    /// Soundmap Space: upmixed bed rendered for headphones
    case binaural
    /// speakers: gentle mid/side widening, bass kept mono
    case wide
    /// discrete 5.1 upmix to a multichannel output (soundbar / receiver)
    case surround51
}

/// Per-output-device parameters (written by the main thread, read by the audio thread).
public struct OutputParams: Equatable, Sendable {
    public var gain: Float = 1        // device volume (software)
    public var balance: Float = 0     // −1 … +1
    public var delayFrames: Int = 0   // lip-sync delay
    public var mode: OutputMode = .stereo
    /// loudness levelling on this output
    public var loudness: Bool = false
    /// Wide mode amount 0 … 1
    public var wideAmount: Float = 0.5
    public init(gain: Float = 1, balance: Float = 0, delayFrames: Int = 0, mode: OutputMode = .stereo, loudness: Bool = false, wideAmount: Float = 0.5) {
        self.gain = gain; self.balance = balance; self.delayFrames = delayFrames; self.mode = mode; self.loudness = loudness; self.wideAmount = wideAmount
    }
}

/// Short-term loudness levelling (our own): K-weighted mean square of the program over ~3 s, gated below −45 LUFS
/// (pauses never pull the estimate down, so nothing is pumped up after them), a slow gain (≤ 3 dB/s) towards the
/// target, limited to −12 … +9 dB. A warm start takes the first loud block as the estimate.
struct Leveler {
    static let targetLUFS: Float = -16, maxBoost: Float = 9, maxCut: Float = -12, slewDBPerSecond: Float = 3, gate: Float = -45
    var shL: Biquad, shR: Biquad, hpL: Biquad, hpR: Biquad
    var ms: Float = 0
    var warm = false
    var gainDB: Float = 0
    init(sampleRate fs: Double) {
        let sh = Biquad.highShelf(1681.97, gainDB: 4, fs), hp = Biquad.highPass(38.13, fs, q: 0.5003)
        shL = Biquad(sh); shR = Biquad(sh); hpL = Biquad(hp); hpR = Biquad(hp)
    }
    /// Measures a block and returns the gain (linear) at its start and end.
    mutating func update(l: UnsafePointer<Float>, r: UnsafePointer<Float>, frames n: Int, sampleRate fs: Double) -> (Float, Float) {
        let g0 = Self.lin(gainDB)
        guard n > 0 else { return (g0, g0) }
        var acc: Float = 0
        for f in 0..<n {
            let a = hpL.process(shL.process(l[f])), b = hpR.process(shR.process(r[f]))
            acc += a * a + b * b
        }
        let block = acc / Float(n)
        let blockLUFS = -0.691 + 10 * log10(max(block, 1e-12))
        if blockLUFS > Self.gate {
            if !warm { ms = block; warm = true } else { ms += (block - ms) * (1 - exp(-Float(n) / Float(3 * fs))) }
        }
        if warm {
            let loud = -0.691 + 10 * log10(max(ms, 1e-12))
            let target = max(Self.maxCut, min(Self.maxBoost, Self.targetLUFS - loud))
            let step = Self.slewDBPerSecond * Float(n) / Float(fs)
            gainDB += max(-step, min(step, target - gainDB))
        }
        return (g0, Self.lin(gainDB))
    }
    static func lin(_ db: Float) -> Float { pow(10, db / 20) }
    /// Loudness (LUFS) of the current estimate, for tests.
    var estimateLUFS: Float { -0.691 + 10 * log10(max(ms, 1e-12)) }
}

/// Per-output audio state (audio thread only).
struct OutputState {
    var activeMode: OutputMode = .stereo
    /// 0 … 1: output fades out on a change to or from surround 5.1, switches, fades back in (≈ 10 ms each way)
    var fade: Float = 1
    /// Fix round v2-1 (M2): between two stereo-shaped modes (plain, Space, Wide) the old and the new sound are
    /// crossfaded over 20 ms instead (no dip, no click): `prevMode` fades out while `activeMode` fades in.
    var prevMode: OutputMode = .stereo
    var xfade: Float = 1
    var wideHP: Biquad
    var leveler: Leveler
    var limEnv: Float = 0
    var eqGen = 0
    var eqOn = false
    init(sampleRate: Double) { wideHP = Biquad(Biquad.highPass(200, sampleRate)); leveler = Leveler(sampleRate: sampleRate) }
}

/// Describes where one output device's channels live in the aggregate's output buffer list.
public struct OutputLayout: Equatable, Sendable {
    /// For each output stream of this device: (buffer index in the aggregate's output list, channels in that buffer)
    public var buffers: [(index: Int, channels: Int)]
    public init(buffers: [(index: Int, channels: Int)]) { self.buffers = buffers }
    public static func == (a: OutputLayout, b: OutputLayout) -> Bool {
        a.buffers.map(\.index) == b.buffers.map(\.index) && a.buffers.map(\.channels) == b.buffers.map(\.channels)
    }
}

/// The real-time processing of one app's audio: gain (0…4, smoothed), 10-band EQ, limiter,
/// then per output: device gain, balance and delay. No allocation on the audio thread.
public final class RouteProcessor: @unchecked Sendable {
    public static let maxFrames = 8192
    public static let maxDelaySeconds = 0.5

    // ---- parameters (main thread writes) ----
    /// app volume × master × ducking; 0 when muted
    public var targetGain: Float = 1
    /// limiter ceiling (linear). 0.98 normally, lower for Night.
    public var limiterCeiling: Float = 0.98
    /// Gain that undoes the tap's mixdown loss (N/2 for an app on an N-channel device, see AppRoute.refreshSourceChannels).
    public private(set) var inputTrim: Float = 1
    public func setInputTrim(_ t: Float, immediately: Bool = false) {
        inputTrim = max(1, min(16, t))
        if immediately { currentGain = max(0, min(4, targetGain)) * inputTrim }
    }
    public private(set) var sampleRate: Double
    private var outputParams: UnsafeMutablePointer<OutputParams>
    public let outputCount: Int

    // ---- EQ (main thread prepares, audio thread adopts on generation change) ----
    private let pendingCoeffs = UnsafeMutablePointer<BiquadCoefficients>.allocate(capacity: 10)
    private let coeffs = UnsafeMutablePointer<BiquadCoefficients>.allocate(capacity: 10)
    private var pendingGen = 0
    private var appliedGen = 0
    private var eqActive = false
    private var pendingEqActive = false
    private let eqState = UnsafeMutablePointer<Float>.allocate(capacity: 10 * 2 * 4)  // band × channel × (x1,x2,y1,y2)

    // ---- audio state ----
    private var currentGain: Float = 1
    private var limiterEnv: Float = 0
    private let scratchL = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    private let scratchR = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    private let delayCapacity: Int
    private let delayBuffers: UnsafeMutablePointer<Float>   // outputCount × maxOutChannels × delayCapacity
    private var delayWrite: Int = 0
    /// Channels per output that can be delayed and written (5.1 needs 6).
    public static let maxOutChannels = 8

    // ---- v2: per output state, device EQ, spatial ----
    private let outState: UnsafeMutablePointer<OutputState>
    private let devPendingCoeffs: UnsafeMutablePointer<BiquadCoefficients>   // outputs × 10
    private let devCoeffs: UnsafeMutablePointer<BiquadCoefficients>
    private let devPendingGen: UnsafeMutablePointer<Int>
    private let devPendingOn: UnsafeMutablePointer<Bool>
    private let devEQState: UnsafeMutablePointer<Float>   // outputs × 10 bands × 8 ch × 4
    /// device channel -> bed channel (0…5) or −1, per output (surround 5.1)
    private let channelMaps: UnsafeMutablePointer<Int8>  // outputs × 16
    private let work: UnsafeMutablePointer<UnsafeMutablePointer<Float>>   // 8 work channels
    private let binL = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    private let binR = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    private let devPtr = UnsafeMutablePointer<UnsafeMutablePointer<Float>?>.allocate(capacity: 16)
    private let devStride = UnsafeMutablePointer<Int>.allocate(capacity: 16)
    /// Upmixer, made on the main thread the first time a plan needs a bed (never replaced).
    public private(set) var upmixer: Upmixer?
    /// The renderer the main thread wants (raw, retained by `ownedRenderers`); the audio thread adopts it at its next cycle.
    private var rendererPtr: UnsafeMutableRawPointer?
    private var rendererGen = 0
    /// Audio thread: the renderer in use, and the one fading out after a swap (fix round v2-1, M2). A new renderer
    /// starts cold (empty filters), so it first runs `warmFrames` unheard next to the old one, then the two are
    /// crossfaded over `swapFrames`; only then is the old one let go.
    private var curPtr: UnsafeMutableRawPointer?
    private var oldPtr: UnsafeMutableRawPointer?
    private var seenGen = 0
    private var curLatency = 0, oldLatency = 0
    private var swapPos = 0
    private let warmFrames: Int, swapFrames: Int
    /// renderers kept alive by the main thread: (renderer, cycle at which it was replaced; nil = current)
    private var ownedRenderers: [(SpatialRenderer, Int?)] = []
    /// Space is no longer wanted: the renderer goes once no output plays (or fades) Space any more
    private var rendererRetiring = false
    /// any output played Space in the last cycle (audio thread writes, main thread reads)
    public private(set) var binauralActive = false
    private let bin2L = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    private let bin2R = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    private let xfL = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    /// Space strength per frame of the block (tone correction is blended with it after the filters ran)
    private let mixBuf = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    private let xfR = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    /// Tone correction of the binaural render (M1): a 20 Hz high-pass (the mixer passes DC and infrasound up) and
    /// four peaking filters that undo the frontal-HRTF colouring the K-weighted comparison with plain stereo showed.
    private var toneL: [Biquad], toneR: [Biquad]
    /// Space mix target (0 = plain stereo on binaural outputs, A/B "off"), ramped over ~30 ms
    public var spaceMix: Float = 1
    private var currentMix: Float = 0
    /// binaural render of this cycle is valid
    private var binOK = false
    /// dry delay that lines the plain stereo up with the renderer's output for the strength blend
    private var dryDelay: DelayLine
    private var dryDelayR: DelayLine
    private var dryLatency = 0
    /// Level match of the binaural render to plain stereo on K-weighted loudness (BS.1770), fix round v2-1:
    /// SpaceFixTests.testSpaceLoudnessMatchesStereoOnKWeightedMeasure (v2.0 matched pink energy at 0.596, which left
    /// Space 3–4 LU quieter: the energy was ruled by boosted sub-bass and treble)
    public static let binauralMakeup: Float = 0.596 * 1.53   // −0.8 dB
    /// The tone correction filters (frequency, gain dB, Q); a 20 Hz high-pass goes first.
    static let toneCorrection: [(Double, Double, Double)] = [(30, -4, 1.2), (1400, 2, 1.0), (4000, -2, 2.0), (8000, 5, 3.0), (12000, -3, 3.0)]

    // ---- meters (audio thread writes, main thread reads and resets) ----
    public var peakL: Float = 0
    public var peakR: Float = 0
    /// true once any non-zero input sample was seen (proves the capture permission).
    public var sawSignal = false

    public init(outputs: Int, sampleRate: Double) {
        self.outputCount = max(1, outputs)
        self.sampleRate = sampleRate
        outputParams = .allocate(capacity: outputCount)
        outputParams.initialize(repeating: OutputParams(), count: outputCount)
        coeffs.initialize(repeating: BiquadCoefficients(), count: 10)
        pendingCoeffs.initialize(repeating: BiquadCoefficients(), count: 10)
        eqState.initialize(repeating: 0, count: 80)
        delayCapacity = Int(Self.maxDelaySeconds * max(sampleRate, 8000)) + Self.maxFrames + 1
        delayBuffers = .allocate(capacity: outputCount * Self.maxOutChannels * delayCapacity)
        delayBuffers.initialize(repeating: 0, count: outputCount * Self.maxOutChannels * delayCapacity)
        scratchL.initialize(repeating: 0, count: Self.maxFrames)
        scratchR.initialize(repeating: 0, count: Self.maxFrames)
        outState = .allocate(capacity: outputCount)
        outState.initialize(repeating: OutputState(sampleRate: sampleRate), count: outputCount)
        devPendingCoeffs = .allocate(capacity: outputCount * 10); devPendingCoeffs.initialize(repeating: BiquadCoefficients(), count: outputCount * 10)
        devCoeffs = .allocate(capacity: outputCount * 10); devCoeffs.initialize(repeating: BiquadCoefficients(), count: outputCount * 10)
        devPendingGen = .allocate(capacity: outputCount); devPendingGen.initialize(repeating: 0, count: outputCount)
        devPendingOn = .allocate(capacity: outputCount); devPendingOn.initialize(repeating: false, count: outputCount)
        devEQState = .allocate(capacity: outputCount * 320); devEQState.initialize(repeating: 0, count: outputCount * 320)
        channelMaps = .allocate(capacity: outputCount * 16)
        for i in 0..<outputCount { for c in 0..<16 { channelMaps[i * 16 + c] = c < 6 ? Int8(c) : -1 } }
        work = .allocate(capacity: Self.maxOutChannels)
        for c in 0..<Self.maxOutChannels { let b = UnsafeMutablePointer<Float>.allocate(capacity: Self.maxFrames); b.initialize(repeating: 0, count: Self.maxFrames); (work + c).initialize(to: b) }
        binL.initialize(repeating: 0, count: Self.maxFrames); binR.initialize(repeating: 0, count: Self.maxFrames)
        devPtr.initialize(repeating: nil, count: 16); devStride.initialize(repeating: 1, count: 16)
        dryDelay = DelayLine(256); dryDelayR = DelayLine(256)
        warmFrames = Int(0.02 * sampleRate); swapFrames = Int(0.02 * sampleRate)
        for b in [bin2L, bin2R, xfL, xfR, mixBuf] { b.initialize(repeating: 0, count: Self.maxFrames) }
        var tone = [Biquad(Biquad.highPass(20, sampleRate))]
        for (f, g, q) in Self.toneCorrection { tone.append(Biquad(Biquad.peaking(f, gainDB: g, q: q, sampleRate))) }
        toneL = tone; toneR = tone
    }

    deinit {
        outputParams.deallocate(); coeffs.deallocate(); pendingCoeffs.deallocate(); eqState.deallocate()
        delayBuffers.deallocate(); scratchL.deallocate(); scratchR.deallocate()
        outState.deallocate(); devPendingCoeffs.deallocate(); devCoeffs.deallocate(); devPendingGen.deallocate(); devPendingOn.deallocate()
        devEQState.deallocate(); channelMaps.deallocate()
        for c in 0..<Self.maxOutChannels { work[c].deallocate() }
        work.deallocate(); binL.deallocate(); binR.deallocate(); devPtr.deallocate(); devStride.deallocate()
        dryDelay.free(); dryDelayR.free()
        bin2L.deallocate(); bin2R.deallocate(); xfL.deallocate(); xfR.deallocate(); mixBuf.deallocate()
        ownedRenderers.removeAll()
    }

    // MARK: main-thread API

    public func setOutput(_ i: Int, _ p: OutputParams) {
        guard i >= 0, i < outputCount else { return }
        var q = p
        q.delayFrames = min(max(0, p.delayFrames), delayCapacity - Self.maxFrames - 1)
        outputParams[i] = q
    }
    public func output(_ i: Int) -> OutputParams { outputParams[i] }

    public func setEQ(gains: [Double]) {
        let c = EQMath.coefficients(gains: gains, sampleRate: sampleRate)
        for i in 0..<10 { pendingCoeffs[i] = c[i] }
        pendingEqActive = gains.contains { abs($0) > 0.01 }
        pendingGen &+= 1
    }

    /// Per-output-device EQ (v2), applied after the app's own EQ on that output only.
    public func setDeviceEQ(_ i: Int, gains: [Double]) {
        guard i >= 0, i < outputCount else { return }
        let c = EQMath.coefficients(gains: gains, sampleRate: sampleRate)
        for b in 0..<10 { devPendingCoeffs[i * 10 + b] = c[b] }
        devPendingOn[i] = gains.contains { abs($0) > 0.01 }
        devPendingGen[i] &+= 1
    }

    /// Device channel -> 5.1 bed channel (L R C LFE Ls Rs = 0…5, −1 = silent) for surround output `i`.
    public func setChannelMap(_ i: Int, _ map: [Int]) {
        guard i >= 0, i < outputCount else { return }
        for c in 0..<16 { channelMaps[i * 16 + c] = Int8(c < map.count ? max(-1, min(5, map[c])) : -1) }
    }

    /// Makes the upmixer (main thread, before any output asks for a bed).
    public func ensureUpmixer() -> Upmixer {
        if let u = upmixer { return u }
        let u = Upmixer(sampleRate: sampleRate, maxFrames: Self.maxFrames)
        upmixer = u
        return u
    }

    /// The renderer in use (main thread view).
    public var renderer: SpatialRenderer? { ownedRenderers.first { $0.1 == nil }?.0 }

    /// Installs a new renderer (or none). The audio thread picks it up at its next cycle and crossfades from the old one
    /// (M2); the old one is kept alive until the audio thread has let go of it, so it is never freed while in use.
    public func installRenderer(_ r: SpatialRenderer?) {
        for i in ownedRenderers.indices where ownedRenderers[i].1 == nil { ownedRenderers[i].1 = cycles }
        rendererRetiring = false
        if let r {
            r.setHeadPose(yaw: headYaw, pitch: headPitch, roll: headRoll)
            r.setRoom(room)
            ownedRenderers.append((r, nil))
            rendererPtr = Unmanaged.passUnretained(r).toOpaque()
        } else {
            rendererPtr = nil
        }
        rendererGen &+= 1
        collectRenderers()
    }

    /// Space is no longer wanted on any output: keep the renderer while an output still fades out of Space (so the
    /// fade plays Space, not a sudden switch to the dry sound), then let it go (`collectRenderers`).
    public func retireRendererWhenIdle() { if renderer != nil { rendererRetiring = true } }

    /// Drops renderers the audio thread can no longer be using (main thread); lets a retired renderer go once idle.
    public func collectRenderers(force: Bool = false) {
        if rendererRetiring && !binauralActive && (0..<outputCount).allSatisfy({ outputParams[$0].mode != .binaural }) {
            rendererRetiring = false
            installRenderer(nil)
            return
        }
        let want = rendererPtr, inUse = curPtr, fading = oldPtr
        ownedRenderers.removeAll { r, retired in
            let ptr = Unmanaged.passUnretained(r).toOpaque()
            guard let at = retired, ptr != want else { return false }
            if force || cycles == 0 { return true }
            return ptr != inUse && ptr != fading && cycles > at + 2
        }
    }

    private var headYaw: Float = 0, headPitch: Float = 0, headRoll: Float = 0
    private var room: RoomPreset = .off
    /// Room after the spatial mixer (live).
    public func setRoom(_ r: RoomPreset) { room = r; renderer?.setRoom(r) }
    public func setHeadPose(yaw: Float, pitch: Float, roll: Float) {
        headYaw = yaw; headPitch = pitch; headRoll = roll
        renderer?.setHeadPose(yaw: yaw, pitch: pitch, roll: roll)
    }

    /// Tests: loudness estimate (LUFS) and levelling gain (dB) of output `i`.
    public func debugLoudness(_ i: Int) -> (lufs: Float, gainDB: Float) { (outState[i].leveler.estimateLUFS, outState[i].leveler.gainDB) }

    /// Reads and resets the peak meters.
    public func takePeaks() -> (Float, Float) {
        let p = (peakL, peakR)
        peakL = 0; peakR = 0
        return p
    }

    // MARK: audio thread

    /// Processes `frames` frames of stereo input (`inL`/`inR` with a sample stride) into the processor's scratch buffers.
    @inline(__always)
    public func processInput(inL: UnsafePointer<Float>?, inR: UnsafePointer<Float>?, stride: Int, frames: Int) {
        let n = min(frames, Self.maxFrames)
        if pendingGen != appliedGen {
            for i in 0..<10 { coeffs[i] = pendingCoeffs[i] }
            eqActive = pendingEqActive
            appliedGen = pendingGen
        }
        // copy / deinterleave
        var any: Float = 0
        var gap = false
        let longestGap = Int(sampleRate * 0.3)
        for f in 0..<n {
            let l = inL?[f * stride] ?? 0
            let r = inR?[f * stride] ?? l
            scratchL[f] = l; scratchR[f] = r
            let a = max(abs(l), abs(r))
            any = max(any, a)
            if a == 0 {
                if gapRun < Int.max { gapRun += 1 }
            } else {
                if gapAfterSignal && gapRun >= 48 && gapRun < longestGap { gap = true }
                gapRun = 0; gapAfterSignal = true
            }
        }
        // A dropout: the app's sound stops dead for 1 to 300 ms and then comes back (its own process skipped IO
        // cycles). Seen in the VM before a tap went deaf or stopped muting its app; the watchdog re-arms the tap.
        // Sound that just stops (pause, end of a song) is not a dropout.
        if gap { dropouts &+= 1 }
        if debugDeaf { any = 0; for f in 0..<n { scratchL[f] = 0; scratchR[f] = 0 } }
        if any > 0 { sawSignal = true; zeroFrames = 0; signalBuffers &+= 1 } else { zeroFrames &+= n }
        if any > rawInputPeak { rawInputPeak = any }
        // EQ
        if eqActive {
            for b in 0..<10 {
                let c = coeffs[b]
                if c.b0 == 1 && c.b1 == 0 && c.b2 == 0 && c.a1 == 0 && c.a2 == 0 { continue }
                for ch in 0..<2 {
                    let st = eqState + (b * 2 + ch) * 4
                    let buf = ch == 0 ? scratchL : scratchR
                    var x1 = st[0], x2 = st[1], y1 = st[2], y2 = st[3]
                    for f in 0..<n {
                        let x = buf[f]
                        var y = c.b0 * x + c.b1 * x1 + c.b2 * x2 - c.a1 * y1 - c.a2 * y2
                        if abs(y) < 1e-25 { y = 0 }   // denormals
                        x2 = x1; x1 = x; y2 = y1; y1 = y
                        buf[f] = y
                    }
                    st[0] = x1; st[1] = x2; st[2] = y1; st[3] = y2
                }
            }
        }
        // gain (smoothed over ~5 ms) + limiter
        let target = max(0, min(4, targetGain)) * inputTrim
        let smooth: Float = 1 - exp(-1 / Float(0.005 * sampleRate))
        let release: Float = exp(-1 / Float(0.12 * sampleRate))
        let ceiling = max(0.05, min(1, limiterCeiling))
        var g = currentGain, env = limiterEnv
        var pl: Float = 0, pr: Float = 0
        for f in 0..<n {
            g += (target - g) * smooth
            var l = scratchL[f] * g, r = scratchR[f] * g
            let peak = max(abs(l), abs(r))
            env = peak > env ? peak : env * release + peak * (1 - release)
            if env > ceiling {
                let k = ceiling / env
                l *= k; r *= k
            }
            // final soft safety (never above 1.0)
            l = softClip(l); r = softClip(r)
            scratchL[f] = l; scratchR[f] = r
            pl = max(pl, abs(l)); pr = max(pr, abs(r))
        }
        currentGain = g; limiterEnv = env
        peakL = max(peakL, pl); peakR = max(peakR, pr)
        processSpatial(frames: n)
    }

    /// v2: the bed and the binaural render, once per cycle, when an output needs them.
    /// Fix round v2-1 (M2): the render runs whenever an output plays or fades Space, also while A/B holds the strength at
    /// 0 (the blend then is the delayed dry sound: no jump in time when the strength reaches 0 or leaves it); a renderer
    /// swap warms the new renderer up unheard, then crossfades.
    @inline(__always)
    private func processSpatial(frames n: Int) {
        var needBed = false, needBin = false
        for i in 0..<outputCount {
            let m = outputParams[i].mode
            if m == .binaural { needBin = true; needBed = true } else if m == .surround51 { needBed = true }
            let st = outState[i]
            for a in [st.activeMode, st.xfade < 1 ? st.prevMode : st.activeMode] {
                if a == .binaural { needBin = true; needBed = true } else if a == .surround51 { needBed = true }
            }
        }
        binauralActive = needBin
        binOK = false
        // adopt the renderer the main thread installed
        if rendererGen != seenGen {
            seenGen = rendererGen
            let want = rendererPtr
            if want != curPtr {
                if let c = curPtr, want != nil, oldPtr == nil || swapPos >= warmFrames {
                    // fade out the one in use (a swap already fading keeps its old one: never a jump)
                    oldPtr = c; oldLatency = curLatency
                } else if want == nil {
                    oldPtr = nil
                }
                curPtr = want
                curLatency = want.map { Unmanaged<SpatialRenderer>.fromOpaque($0).takeUnretainedValue().latencyFrames } ?? 0
                swapPos = 0
            }
        }
        guard needBed, let up = upmixer else { return }
        up.process(l: scratchL, r: scratchR, frames: n)
        guard needBin, let raw = curPtr else { return }
        let r = Unmanaged<SpatialRenderer>.fromOpaque(raw).takeUnretainedValue()
        guard r.render(bed: up.out, frames: n, outL: binL, outR: binR) else { return }
        var old: SpatialRenderer? = oldPtr.map { Unmanaged<SpatialRenderer>.fromOpaque($0).takeUnretainedValue() }
        if let o = old, !o.render(bed: up.out, frames: n, outL: bin2L, outR: bin2R) { old = nil }
        // tone correction on both renders (the filters' state follows the render actually heard)
        let target = max(0, min(1, spaceMix))
        let step: Float = 1 - exp(-1 / Float(0.03 * sampleRate))
        let k = Self.binauralMakeup
        let latN = min(curLatency, dryDelay.size - 1), latO = min(oldLatency, dryDelay.size - 1)
        var mix = currentMix
        var pos = swapPos
        let warm = warmFrames, len = max(1, swapFrames)
        var dryDelay = self.dryDelay, dryDelayR = self.dryDelayR   // locals for the loop (shared buffers), written back
        defer { self.dryDelay = dryDelay; self.dryDelayR = dryDelayR }
        for f in 0..<n {
            mix += (target - mix) * step
            if mix < 1e-6 && target == 0 { mix = 0 }
            dryDelay.push(scratchL[f]); dryDelayR.push(scratchR[f])
            var l = mix * binL[f] * k + (1 - mix) * dryDelay.peek(latN)
            var rr = mix * binR[f] * k + (1 - mix) * dryDelayR.peek(latN)
            if old != nil {
                // the new renderer's first `warm` frames are not heard; then old -> new over `len` frames (S-curve)
                let x: Float = pos < warm ? 0 : min(1, Float(pos - warm) / Float(len))
                let w = 0.5 - 0.5 * cos(Float.pi * x)
                let ol = mix * bin2L[f] * k + (1 - mix) * dryDelay.peek(latO)
                let or = mix * bin2R[f] * k + (1 - mix) * dryDelayR.peek(latO)
                l = ol + w * (l - ol); rr = or + w * (rr - or)
                pos += 1
            }
            binL[f] = l; binR[f] = rr; mixBuf[f] = mix
        }
        // tone correction (M1), as strong as Space itself: at strength 0 (A/B) the result is the plain sound. Run filter
        // by filter over the block (fix round v2-2: per sample through an array of filters cost a third of Space's CPU)
        xfL.update(from: binL, count: n); xfR.update(from: binR, count: n)
        toneL.withUnsafeMutableBufferPointer { fl in toneR.withUnsafeMutableBufferPointer { fr in
            for i in 0..<fl.count {
                var a = fl[i], b = fr[i]
                for f in 0..<n { xfL[f] = a.process(xfL[f]); xfR[f] = b.process(xfR[f]) }
                fl[i] = a; fr[i] = b
            }
        } }
        for f in 0..<n {
            let m = mixBuf[f]
            binL[f] += m * (xfL[f] - binL[f]); binR[f] += m * (xfR[f] - binR[f])
        }
        if old != nil && pos >= warm + len { oldPtr = nil }
        swapPos = pos
        currentMix = mix
        binOK = true
    }

    @inline(__always) private func softClip(_ x: Float) -> Float {
        let a = abs(x)
        if a <= 0.9 { return x }
        let y = 0.9 + 0.1 * tanh((a - 0.9) / 0.1)
        return x < 0 ? -y : y
    }

    /// Writes the processed audio to output device `i`. `buffers` are that device's output buffers
    /// (`data`, channels per buffer, interleaved). Per output: the source for its mode (stereo, binaural, wide, 5.1),
    /// device EQ, loudness, device gain, balance, delay and a safety limiter.
    @inline(__always)
    public func writeOutput(_ i: Int, buffers: UnsafeMutableAudioBufferListPointer, layout: OutputLayout, frames: Int) {
        guard i < outputCount else { return }
        if !outputOn {
            for (idx, _) in layout.buffers where idx < buffers.count {
                if let raw = buffers[idx].mData { memset(raw, 0, Int(buffers[idx].mDataByteSize)) }
            }
            return
        }
        let n = min(frames, Self.maxFrames)
        let p = outputParams[i]
        let st = outState + i
        // device channels: pointer + stride of each (up to 16), the whole buffer silenced first
        var devCount = 0
        for (idx, chans) in layout.buffers {
            guard idx < buffers.count, let raw = buffers[idx].mData else { continue }
            let ptr = raw.assumingMemoryBound(to: Float.self)
            let total = Int(buffers[idx].mDataByteSize) / MemoryLayout<Float>.size
            ptr.update(repeating: 0, count: total)
            for c in 0..<chans where devCount < 16 { devPtr[devCount] = ptr + c; devStride[devCount] = chans; devCount += 1 }
        }
        guard devCount > 0 else { return }
        // mode change (fix round v2-1, M2): between stereo-shaped modes (plain, Space, Wide) a 20 ms crossfade of the
        // old and the new sound; to or from surround 5.1 (other channels) a 10 ms fade out, switch, fade in
        let fadeStep: Float = 1 / Float(max(1, 0.010 * sampleRate))
        let xfStep: Float = 1 / Float(max(1, 0.020 * sampleRate))
        var mode = st.pointee.activeMode
        var fade = st.pointee.fade
        var xf = st.pointee.xfade
        let fadeDir: Float
        if p.mode != mode {
            if p.mode != .surround51 && mode != .surround51 && fade >= 1 {
                st.pointee.prevMode = mode; mode = p.mode; st.pointee.activeMode = mode; xf = 0; fadeDir = 0
                if mode == .wide { st.pointee.wideHP.reset() }
            } else if fade <= 0 { mode = p.mode; st.pointee.activeMode = mode; xf = 1; fadeDir = 1 } else { fadeDir = -1 }
        } else { fadeDir = fade < 1 ? 1 : 0 }
        if mode == .surround51 && (upmixer == nil || devCount < 3) { mode = .stereo }
        if mode == .binaural && !binOK { mode = .stereo }
        var prev = st.pointee.prevMode
        if prev == .binaural && !binOK { prev = .stereo }
        // 1. source into the work channels
        var nch = 2
        let w0 = work[0], w1 = work[1]
        func fill2(_ m: OutputMode, _ a: UnsafeMutablePointer<Float>, _ b: UnsafeMutablePointer<Float>) {
            switch m {
            case .binaural:
                a.update(from: binL, count: n); b.update(from: binR, count: n)
            case .wide:
                let k = 0.6 * max(0, min(1, p.wideAmount))
                for f in 0..<n {
                    let m = 0.5 * (scratchL[f] + scratchR[f]), s = 0.5 * (scratchL[f] - scratchR[f])
                    let sh = st.pointee.wideHP.process(s)
                    a[f] = m + s + k * sh; b[f] = m - s - k * sh
                }
            default:
                a.update(from: scratchL, count: n); b.update(from: scratchR, count: n)
            }
        }
        switch mode {
        case .surround51:
            nch = 6
            let bed = upmixer!.out
            let full = upmixer!.layout == .surround714
            for c in 0..<6 { work[c].update(from: bed[c], count: n) }
            if full {   // 7.1.4 bed: rears fold into the 5.1 surrounds
                let ls = work[4], rs = work[5], lr = bed[6], rr = bed[7]
                for f in 0..<n { ls[f] += lr[f]; rs[f] += rr[f] }
            }
        default:
            fill2(mode, w0, w1)
            if xf < 1 && prev != mode && prev != .surround51 {
                fill2(prev, xfL, xfR)
                var x = xf
                for f in 0..<n {
                    x = min(1, x + xfStep)
                    let w = 0.5 - 0.5 * cos(Float.pi * x)   // S-curve: no corner at either end
                    w0[f] = xfL[f] + w * (w0[f] - xfL[f]); w1[f] = xfR[f] + w * (w1[f] - xfR[f])
                }
                xf = x
            } else { xf = 1 }
        }
        st.pointee.xfade = xf
        // 2. device EQ (adopted on generation change)
        if devPendingGen[i] != st.pointee.eqGen {
            for b in 0..<10 { devCoeffs[i * 10 + b] = devPendingCoeffs[i * 10 + b] }
            st.pointee.eqOn = devPendingOn[i]
            st.pointee.eqGen = devPendingGen[i]
        }
        if st.pointee.eqOn {
            for b in 0..<10 {
                let c = devCoeffs[i * 10 + b]
                if c.b0 == 1 && c.b1 == 0 && c.b2 == 0 && c.a1 == 0 && c.a2 == 0 { continue }
                for ch in 0..<nch {
                    let s4 = devEQState + i * 320 + (b * 8 + ch) * 4
                    let buf = work[ch]
                    var x1 = s4[0], x2 = s4[1], y1 = s4[2], y2 = s4[3]
                    for f in 0..<n {
                        let x = buf[f]
                        var y = c.b0 * x + c.b1 * x1 + c.b2 * x2 - c.a1 * y1 - c.a2 * y2
                        if abs(y) < 1e-25 { y = 0 }
                        x2 = x1; x1 = x; y2 = y1; y1 = y
                        buf[f] = y
                    }
                    s4[0] = x1; s4[1] = x2; s4[2] = y1; s4[3] = y2
                }
            }
        }
        // 3. loudness (measured on the program), device gain, balance, fade, safety limiter, delay, write
        var lg0: Float = 1, lg1: Float = 1
        if p.loudness { (lg0, lg1) = st.pointee.leveler.update(l: scratchL, r: scratchR, frames: n, sampleRate: sampleRate) }
        let stereoish = nch == 2
        let bl: Float = stereoish && p.balance > 0 ? 1 - p.balance : 1
        let br: Float = stereoish && p.balance < 0 ? 1 + p.balance : 1
        let release: Float = exp(-1 / Float(0.08 * sampleRate))
        var env = st.pointee.limEnv
        let base = delayBuffers + i * Self.maxOutChannels * delayCapacity
        let delay = p.delayFrames
        let mono = devCount == 1
        let map = channelMaps + i * 16
        let invN = 1 / Float(max(1, n))
        for f in 0..<n {
            fade = max(0, min(1, fade + fadeDir * fadeStep))
            let lg = lg0 + (lg1 - lg0) * Float(f) * invN
            let g = p.gain * lg * fade
            var peak: Float = 0
            for ch in 0..<nch {
                var v = work[ch][f] * g
                if stereoish { v *= ch == 0 ? bl : br }
                work[ch][f] = v
                peak = max(peak, abs(v))
            }
            env = peak > env ? peak : env * release + peak * (1 - release)
            let lim: Float = env > 0.98 ? 0.98 / env : 1
            let wpos = (delayWrite + f) % delayCapacity
            let rd = (wpos - delay + delayCapacity) % delayCapacity
            var wpk: Float = 0
            for ch in 0..<nch {
                let d = base + ch * delayCapacity
                d[wpos] = work[ch][f] * lim
                let v = d[rd]
                work[ch][f] = v
                wpk = max(wpk, abs(v))
            }
            if stereoish {
                if mono { devPtr[0]![f * devStride[0]] = (work[0][f] + work[1][f]) * 0.5 }
                else { devPtr[0]![f * devStride[0]] = work[0][f]; devPtr[1]![f * devStride[1]] = work[1][f] }
            } else {
                for c in 0..<min(devCount, 16) {
                    let b = Int(map[c])
                    if b >= 0 && b < nch { devPtr[c]![f * devStride[c]] = work[b][f] }
                }
            }
            if wpk > writtenPeak { writtenPeak = wpk }
        }
        st.pointee.limEnv = env
        st.pointee.fade = fade
        if fade <= 0 && p.mode != st.pointee.activeMode { st.pointee.activeMode = p.mode }
    }

    /// Advances the shared delay write position; call once per IO cycle after all outputs were written.
    @inline(__always)
    /// IO cycles seen (the watchdog checks that this keeps moving)
    public private(set) var cycles = 0
    /// Largest tap input sample since the watchdog last looked (before any gain).
    public var rawInputPeak: Float = 0
    /// Largest sample actually written to an output device since the watchdog last looked.
    public var writtenPeak: Float = 0
    /// Short gaps of exact silence inside the app's sound (see processInput)
    public private(set) var dropouts = 0
    /// Buffers that carried sound (any non-zero sample); the watchdog uses it to see sound arrive after a wake
    public private(set) var signalBuffers = 0
    private var gapRun = 0, gapAfterSignal = false
    /// Frames in a row whose tap input was exactly zero (digital silence: a paused app, or a tap that stopped handing over sound)
    public private(set) var zeroFrames = 0
    /// IO cycles that did not follow the one before (Core Audio skipped cycles: an overload or a stalled machine).
    public private(set) var skips = 0
    /// Frames our IO actually ran (the watchdog compares it with the clock: a starved machine runs fewer)
    public private(set) var processedFrames = 0
    private var nextSampleTime: Double = -1
    /// Call at the start of each IO cycle with the output time stamp's sample time.
    @inline(__always)
    public func noteCycleTime(_ sampleTime: Double, frames: Int) {
        if nextSampleTime >= 0 && abs(sampleTime - nextSampleTime) > Double(frames) / 2 { skips &+= 1 }
        nextSampleTime = sampleTime + Double(frames)
        processedFrames &+= frames
    }
    /// Input time stamp of the last cycle (sample time, flags) — what the tap's side of the aggregate reports
    public var lastInputSampleTime: Double = 0
    public var lastInputFlags: UInt32 = 0
    public var lastInputHostTime: UInt64 = 0
    /// VM tests only: act as if the tap went deaf.
    public var debugDeaf = false
    /// False while the app still plays on its own (the tap is not muting it yet): outputs get silence.
    public var outputOn = true
    /// Watchdog side: read and reset both peaks.
    public func takeWatchPeaks() -> (input: Float, written: Float) {
        let r = (rawInputPeak, writtenPeak)
        rawInputPeak = 0; writtenPeak = 0
        return r
    }
    public func endCycle(frames: Int) {
        cycles &+= 1
        delayWrite = (delayWrite + min(frames, Self.maxFrames)) % delayCapacity
    }
}

import AudioToolbox
import Foundation

/// Room after the spatial mixer (AUReverb2).
public enum RoomPreset: String, Codable, CaseIterable, Sendable {
    case off, studio, livingRoom, cinema
    public var label: String {
        switch self {
        case .off: return "Off"
        case .studio: return "Studio"
        case .livingRoom: return "Living room"
        case .cinema: return "Cinema"
        }
    }
    /// AUReverb2 settings: dry/wet %, decay at 0 Hz / Nyquist (s), min / max delay (s), gain (dB).
    var reverb: (mix: Float, decay0: Float, decayN: Float, minDelay: Float, maxDelay: Float, gain: Float) {
        switch self {
        case .off: return (0, 0.5, 0.3, 0.008, 0.05, 0)
        case .studio: return (9, 0.45, 0.25, 0.004, 0.025, 0)
        case .livingRoom: return (15, 0.75, 0.4, 0.006, 0.04, 0)
        case .cinema: return (22, 1.6, 0.7, 0.012, 0.08, 0)
        }
    }
}

public enum EarProfileMode: String, Codable, CaseIterable, Sendable {
    case auto, on, off
    public var label: String { rawValue.capitalized }
    var raw: UInt32 { switch self { case .off: return 0; case .on: return 1; case .auto: return 2 } }
}

/// What a renderer is built with (anything here changes = a new renderer, swapped in by the route).
public struct SpatialRenderConfig: Equatable, Sendable {
    public var layout: BedLayout
    public var earProfile: EarProfileMode
    /// The mixer's own head tracking (headphones with motion sensors).
    public var headphoneTracking: Bool
    public init(layout: BedLayout = .surround714, earProfile: EarProfileMode = .auto, headphoneTracking: Bool = false) {
        self.layout = layout; self.earProfile = earProfile; self.headphoneTracking = headphoneTracking
    }
}

/// Binaural render of a bed: AUSpatialMixer (UseOutputType + Headphones, AmbienceBed) → optional AUReverb2.
/// Built and configured on the main thread; `render` is called on the audio thread and only reads preallocated memory.
public final class SpatialRenderer: @unchecked Sendable {
    public let config: SpatialRenderConfig
    public let sampleRate: Double
    public let maxFrames: Int
    private var mixer: AudioUnit?
    private var reverb: AudioUnit?
    private let outList: UnsafeMutableAudioBufferListPointer
    /// The bed the current render reads (set by `render` before AudioUnitRender pulls).
    fileprivate var bed: UnsafeMutablePointer<UnsafeMutablePointer<Float>>?
    fileprivate var bedFrames = 0
    fileprivate let channels: Int
    private var sampleTime: Double = 0
    /// Room on (read by the audio thread): renders through the reverb.
    public private(set) var roomOn = false
    public private(set) var room: RoomPreset = .off
    /// Render failures (audio thread counts; the route falls back to plain stereo for that cycle).
    public private(set) var failures = 0

    public static let layoutTag51: AudioChannelLayoutTag = kAudioChannelLayoutTag_MPEG_5_1_A    // L R C LFE Ls Rs
    /// L R C LFE Ls Rs Lrs Rrs Vhl Vhr Ltr Rtr (raw tag value: (192 << 16) | 12)
    public static let layoutTag714: AudioChannelLayoutTag = (192 << 16) | 12

    public init(config: SpatialRenderConfig, sampleRate: Double, maxFrames: Int = RouteProcessor.maxFrames) throws {
        self.config = config; self.sampleRate = sampleRate; self.maxFrames = maxFrames
        channels = config.layout.channels
        outList = AudioBufferList.allocate(maximumBuffers: 2)
        revList = AudioBufferList.allocate(maximumBuffers: 2)
        revInL = .allocate(capacity: maxFrames); revInR = .allocate(capacity: maxFrames)
        revOutL = .allocate(capacity: maxFrames); revOutR = .allocate(capacity: maxFrames)
        for b in [revInL, revInR, revOutL, revOutR] { b.initialize(repeating: 0, count: maxFrames) }
        do { try build() } catch { dispose(); throw error }
    }

    deinit { dispose() }

    private func dispose() {
        if let m = mixer { AudioUnitUninitialize(m); AudioComponentInstanceDispose(m) }
        if let r = reverb { AudioUnitUninitialize(r); AudioComponentInstanceDispose(r) }
        mixer = nil; reverb = nil
        free(outList.unsafeMutablePointer); free(revList.unsafeMutablePointer)
        revInL.deallocate(); revInR.deallocate(); revOutL.deallocate(); revOutR.deallocate()
    }

    private static func make(_ type: OSType, _ sub: OSType) throws -> AudioUnit {
        var d = AudioComponentDescription(componentType: type, componentSubType: sub, componentManufacturer: kAudioUnitManufacturer_Apple,
                                          componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &d) else { throw EngineError("audio unit \(CA.fourCC(OSStatus(bitPattern: sub))) not found") }
        var u: AudioUnit?
        let st = AudioComponentInstanceNew(comp, &u)
        guard st == noErr, let u else { throw EngineError("AudioComponentInstanceNew", st) }
        return u
    }

    private static func format(_ ch: Int, _ sr: Double) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(mSampleRate: sr, mFormatID: kAudioFormatLinearPCM,
                                    mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                                    mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: UInt32(ch),
                                    mBitsPerChannel: 32, mReserved: 0)
    }

    private func check(_ st: OSStatus, _ what: String) throws { if st != noErr { throw EngineError(what, st) } }

    private func build() throws {
        let m = try Self.make(kAudioUnitType_Mixer, kAudioUnitSubType_SpatialMixer)
        mixer = m
        func setU32(_ u: AudioUnit, _ p: AudioUnitPropertyID, _ s: AudioUnitScope, _ v: UInt32) -> OSStatus {
            var v = v; return AudioUnitSetProperty(u, p, s, 0, &v, 4)
        }
        try check(setU32(m, kAudioUnitProperty_ElementCount, kAudioUnitScope_Input, 1), "spatial mixer bus count")
        var inFmt = Self.format(channels, sampleRate)
        try check(AudioUnitSetProperty(m, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &inFmt, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "spatial mixer input format")
        var lay = AudioChannelLayout()
        lay.mChannelLayoutTag = config.layout == .surround51 ? Self.layoutTag51 : Self.layoutTag714
        try check(AudioUnitSetProperty(m, kAudioUnitProperty_AudioChannelLayout, kAudioUnitScope_Input, 0, &lay, UInt32(MemoryLayout<AudioChannelLayout>.size)), "spatial mixer input layout")
        var outFmt = Self.format(2, sampleRate)
        try check(AudioUnitSetProperty(m, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &outFmt, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "spatial mixer output format")
        var st = AudioChannelLayout(); st.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        _ = AudioUnitSetProperty(m, kAudioUnitProperty_AudioChannelLayout, kAudioUnitScope_Output, 0, &st, UInt32(MemoryLayout<AudioChannelLayout>.size))
        // kSpatializationAlgorithm_UseOutputType (7), kSpatialMixerSourceMode_AmbienceBed (3), kSpatialMixerOutputType_Headphones (1)
        try check(setU32(m, kAudioUnitProperty_SpatializationAlgorithm, kAudioUnitScope_Input, 7), "spatialization algorithm")
        try check(setU32(m, kAudioUnitProperty_SpatialMixerSourceMode, kAudioUnitScope_Input, 3), "source mode")
        try check(setU32(m, kAudioUnitProperty_SpatialMixerOutputType, kAudioUnitScope_Global, 1), "output type")
        if setU32(m, kAudioUnitProperty_SpatialMixerPersonalizedHRTFMode, kAudioUnitScope_Global, config.earProfile.raw) != noErr {
            Log.info("spatial: personalised HRTF mode not accepted")
        }
        if config.headphoneTracking, setU32(m, kAudioUnitProperty_SpatialMixerEnableHeadTracking, kAudioUnitScope_Global, 1) != noErr {
            Log.info("spatial: headphone head tracking not accepted")
        }
        try check(setU32(m, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, UInt32(maxFrames)), "spatial max frames")
        var cb = AURenderCallbackStruct(inputProc: spatialBedInput, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try check(AudioUnitSetProperty(m, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "spatial callback")
        try check(AudioUnitInitialize(m), "spatial mixer initialise")

        // room: AUReverb2 pulling from the mixer
        let r = try Self.make(kAudioUnitType_Effect, kAudioUnitSubType_Reverb2)
        reverb = r
        var f2 = Self.format(2, sampleRate)
        try check(AudioUnitSetProperty(r, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f2, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "reverb input format")
        try check(AudioUnitSetProperty(r, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &f2, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "reverb output format")
        try check(setU32(r, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, UInt32(maxFrames)), "reverb max frames")
        var cb2 = AURenderCallbackStruct(inputProc: spatialReverbInput, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try check(AudioUnitSetProperty(r, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb2, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "reverb callback")
        try check(AudioUnitInitialize(r), "reverb initialise")
        applyRoomSettings(.off)
        latencyFrames = measureLatency()
        useReverb = true
    }

    /// Frames between the bed and the binaural output (the dry signal is delayed by this much for the strength blend).
    public private(set) var latencyFrames = 0

    /// Renders one impulse on the left front channel and finds the left ear's peak, then resets the units.
    private func measureLatency() -> Int {
        let n = 512
        let bedPtrs = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: channels)
        for c in 0..<channels { let b = UnsafeMutablePointer<Float>.allocate(capacity: n); b.initialize(repeating: 0, count: n); (bedPtrs + c).initialize(to: b) }
        let l = UnsafeMutablePointer<Float>.allocate(capacity: n), r = UnsafeMutablePointer<Float>.allocate(capacity: n)
        defer {
            for c in 0..<channels { bedPtrs[c].deallocate() }
            bedPtrs.deallocate(); l.deallocate(); r.deallocate()
        }
        bedPtrs[0][0] = 1
        var lat = 0
        if render(bed: bedPtrs, frames: n, outL: l, outR: r) {
            var best: Float = 0
            for f in 0..<128 where abs(l[f]) > best { best = abs(l[f]); lat = f }
        }
        if let m = mixer { AudioUnitReset(m, kAudioUnitScope_Global, 0) }
        if let rv = reverb { AudioUnitReset(rv, kAudioUnitScope_Global, 0) }
        sampleTime = 0
        return lat
    }

    // MARK: main thread / any thread

    /// Listener head rotation in degrees (camera head tracking). Parameters are safe to set while rendering.
    public func setHeadPose(yaw: Float, pitch: Float, roll: Float) {
        guard let m = mixer else { return }
        AudioUnitSetParameter(m, kSpatialMixerParam_HeadYaw, kAudioUnitScope_Global, 0, max(-180, min(180, yaw)), 0)
        AudioUnitSetParameter(m, kSpatialMixerParam_HeadPitch, kAudioUnitScope_Global, 0, max(-90, min(90, pitch)), 0)
        AudioUnitSetParameter(m, kSpatialMixerParam_HeadRoll, kAudioUnitScope_Global, 0, max(-180, min(180, roll)), 0)
    }

    /// Room (fix round v2-1, L2): the reverb runs at 100 % wet on a copy of the mixer's output and our render blends it in
    /// sample by sample. Switching a room on first feeds the reverb unheard for 0.1 s (its echoes of what plays now are
    /// in place), then fades it in over 80 ms; off fades it out, then the reverb stops. Another room fades out, changes
    /// its settings, warms up and fades in again. No click, no switch of the signal path.
    public func setRoom(_ preset: RoomPreset) {
        room = preset
        roomOn = preset != .off
        pendingRoom = preset
        roomGen &+= 1
    }
    /// what the main thread asked for (the audio thread adopts it)
    private var pendingRoom: RoomPreset = .off
    private var roomGen = 0, seenRoomGen = 0
    /// audio thread: the room the reverb is set to, wet level target / now (0 … 1), warm-up frames left
    private var activeRoom: RoomPreset = .off
    private var wetTarget: Float = 0, wetNow: Float = 0
    private var warmLeft = 0
    private var reverbRunning = false
    private let revInL: UnsafeMutablePointer<Float>, revInR: UnsafeMutablePointer<Float>
    private let revOutL: UnsafeMutablePointer<Float>, revOutR: UnsafeMutablePointer<Float>
    private let revList: UnsafeMutableAudioBufferListPointer
    fileprivate var revFrames = 0

    /// false only while the latency is measured (the mixer alone)
    private var useReverb = false

    private func applyRoomSettings(_ preset: RoomPreset) {
        guard let r = reverb else { return }
        let v = preset.reverb
        AudioUnitSetParameter(r, kReverb2Param_DecayTimeAt0Hz, kAudioUnitScope_Global, 0, v.decay0, 0)
        AudioUnitSetParameter(r, kReverb2Param_DecayTimeAtNyquist, kAudioUnitScope_Global, 0, v.decayN, 0)
        AudioUnitSetParameter(r, kReverb2Param_MinDelayTime, kAudioUnitScope_Global, 0, v.minDelay, 0)
        AudioUnitSetParameter(r, kReverb2Param_MaxDelayTime, kAudioUnitScope_Global, 0, v.maxDelay, 0)
        AudioUnitSetParameter(r, kReverb2Param_Gain, kAudioUnitScope_Global, 0, v.gain, 0)
        AudioUnitSetParameter(r, kReverb2Param_DryWetMix, kAudioUnitScope_Global, 0, 100, 0)
        activeRoom = preset
    }

    /// Room on (audio thread side): reverb fed and blended into `outL`/`outR` (dry in, dry + room out).
    @inline(__always)
    private func renderRoom(outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>, frames n: Int, ts: inout AudioTimeStamp) {
        if roomGen != seenRoomGen { seenRoomGen = roomGen }
        let want = pendingRoom
        // another room while one plays: fade out first, then change (below)
        if want != activeRoom && want != .off && activeRoom != .off && wetNow > 0 { wetTarget = 0 }
        else { wetTarget = want == .off ? 0 : want.reverb.mix / 100 }
        if want != .off && (!reverbRunning || (want != activeRoom && wetNow == 0)) {
            if let r = reverb { AudioUnitReset(r, kAudioUnitScope_Global, 0) }
            applyRoomSettings(want)
            reverbRunning = true
            warmLeft = Int(0.1 * sampleRate)
            wetTarget = want.reverb.mix / 100
        }
        guard reverbRunning, let r = reverb else { return }
        revInL.update(from: outL, count: n); revInR.update(from: outR, count: n)
        let bytes = UInt32(n * 4)
        revList[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: revOutL)
        revList[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: revOutR)
        revFrames = n
        var flags = AudioUnitRenderActionFlags()
        guard AudioUnitRender(r, &flags, &ts, 0, UInt32(n), revList.unsafeMutablePointer) == noErr else { return }
        let wl = revList[0].mData.map { UnsafePointer($0.assumingMemoryBound(to: Float.self)) } ?? UnsafePointer(revOutL)
        let wr = revList[1].mData.map { UnsafePointer($0.assumingMemoryBound(to: Float.self)) } ?? UnsafePointer(revOutR)
        let step = 1 / Float(0.08 * sampleRate)
        var w = wetNow, warm = warmLeft
        for f in 0..<n {
            if warm > 0 { warm -= 1 } else { w += max(-step, min(step, wetTarget - w)) }
            if w > 0 { outL[f] += w * (wl[f] - outL[f]); outR[f] += w * (wr[f] - outR[f]) }
        }
        wetNow = w; warmLeft = warm
        if wetNow == 0 && wetTarget == 0 && warmLeft == 0 && pendingRoom == .off { reverbRunning = false }
    }

    /// True when Apple's spatial mixer says it renders with the listener's personalised ear profile.
    public var usesPersonalizedHRTF: Bool {
        guard let m = mixer else { return false }
        var v: UInt32 = 0, size = UInt32(4)
        return AudioUnitGetProperty(m, kAudioUnitProperty_SpatialMixerAnyInputIsUsingPersonalizedHRTF, kAudioUnitScope_Global, 0, &v, &size) == noErr && v != 0
    }

    // MARK: audio thread

    /// Renders `frames` frames of the bed (channel pointers in bed order) to binaural stereo in `outL` / `outR`.
    /// Returns false when the units failed (the caller then plays plain stereo).
    @inline(__always)
    public func render(bed: UnsafeMutablePointer<UnsafeMutablePointer<Float>>, frames: Int,
                       outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>) -> Bool {
        guard let m = mixer, frames > 0, frames <= maxFrames else { return false }
        self.bed = bed; bedFrames = frames
        let bytes = UInt32(frames * 4)
        outList[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: outL)
        outList[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: outR)
        var ts = AudioTimeStamp()
        ts.mSampleTime = sampleTime; ts.mFlags = .sampleTimeValid
        var flags = AudioUnitRenderActionFlags()
        let st = AudioUnitRender(m, &flags, &ts, 0, UInt32(frames), outList.unsafeMutablePointer)
        self.bed = nil
        if st != noErr { sampleTime += Double(frames); failures &+= 1; return false }
        // the units may hand back their own buffers
        if outList[0].mData != UnsafeMutableRawPointer(outL), let d = outList[0].mData { outL.update(from: d.assumingMemoryBound(to: Float.self), count: frames) }
        if outList[1].mData != UnsafeMutableRawPointer(outR), let d = outList[1].mData { outR.update(from: d.assumingMemoryBound(to: Float.self), count: frames) }
        if useReverb { renderRoom(outL: outL, outR: outR, frames: frames, ts: &ts) }
        sampleTime += Double(frames)
        return true
    }

    /// The reverb pulls its input: the copy of the mixer's output made by renderRoom.
    fileprivate func fillReverbInput(_ frames: UInt32, _ io: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let list = UnsafeMutableAudioBufferListPointer(io)
        let n = Int(frames)
        for ch in 0..<list.count {
            guard let d = list[ch].mData else { continue }
            let dst = d.assumingMemoryBound(to: Float.self)
            if n <= revFrames { dst.update(from: ch == 0 ? revInL : revInR, count: n) } else { dst.update(repeating: 0, count: n) }
        }
        return noErr
    }
}

/// The spatial mixer pulls the bed: copy our channel buffers into its input buffers.
private func spatialBedInput(_ ref: UnsafeMutableRawPointer, _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                             _ ts: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32,
                             _ io: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    let r = Unmanaged<SpatialRenderer>.fromOpaque(ref).takeUnretainedValue()
    guard let io else { return noErr }
    let list = UnsafeMutableAudioBufferListPointer(io)
    let n = Int(frames)
    for ch in 0..<list.count {
        guard let d = list[ch].mData else { continue }
        let dst = d.assumingMemoryBound(to: Float.self)
        if let bed = r.bed, ch < r.channels, n <= r.bedFrames { dst.update(from: bed[ch], count: n) }
        else { dst.update(repeating: 0, count: n) }
    }
    return noErr
}

private func spatialReverbInput(_ ref: UnsafeMutableRawPointer, _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                                _ ts: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32,
                                _ io: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    guard let io else { return noErr }
    return Unmanaged<SpatialRenderer>.fromOpaque(ref).takeUnretainedValue().fillReverbInput(frames, io)
}

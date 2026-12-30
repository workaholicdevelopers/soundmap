import CoreAudio
import Foundation

/// Fix round v2-2 (H3-mono): an app that plays to a multichannel device (for example, a 6-channel TV) is tapped on that
/// device's own stream, all N channels at full level, and folded to stereo here. Core Audio's stereo mixdown could not be
/// undone with one gain: it hands over stereo programme at 2/N but a mono app (which macOS puts on the centre channel)
/// at 1/2, whatever N is (VM, v2 fix round 2).
///
/// Fold, by the device's channel labels:
/// - left / right (and wide, total, left/right centre) -> left / right at 1
/// - centre (and mono, centre surround, top centre) -> both. At 1 when the centre is all there is (a mono app: it then
///   plays exactly as loud as on a stereo device), at 0.707 for real multichannel sound (the usual downmix). Fix round
///   v2-3 (N2): "all there is" means every other channel has been digitally silent (below about -100 dBFS) for 30 s.
///   macOS gives a mono app's other channels exact zeros, while a film's dialogue-only moments still have a quiet
///   score or room tone around them, so dialogue no longer swells by 3 dB when the music stops. The centre gain glides
///   over about 0.3 s.
/// - surrounds, rears and heights -> their side at 0.707; LFE is left out (as Core Audio's own mixdown does)
/// - channels without a label: the first two are left / right, the rest go to both at 0.5
public struct ChannelFold: Equatable, Sendable {
    public static let maxChannels = 32
    /// per device channel: gain to left, gain to right, and whether it is a centre channel (adaptive gain)
    public private(set) var toL: [Float]
    public private(set) var toR: [Float]
    public private(set) var isCentre: [Bool]
    public private(set) var isFront: [Bool]

    public init(labels: [UInt32], channels: Int) {
        let n = max(0, min(Self.maxChannels, channels))
        toL = Array(repeating: 0, count: Self.maxChannels); toR = toL
        isCentre = Array(repeating: false, count: Self.maxChannels); isFront = isCentre
        let labelled = labels.contains { $0 != kAudioChannelLabel_Unknown && $0 != kAudioChannelLabel_Unused && $0 < 0x10000 }
        let side: Float = 0.7071
        for c in 0..<n {
            let lab: UInt32 = labelled && c < labels.count ? labels[c] : kAudioChannelLabel_Unknown
            switch lab {
            case kAudioChannelLabel_Left, kAudioChannelLabel_LeftCenter, kAudioChannelLabel_LeftWide, kAudioChannelLabel_LeftTotal,
                 kAudioChannelLabel_HeadphonesLeft:
                toL[c] = 1; isFront[c] = true
            case kAudioChannelLabel_Right, kAudioChannelLabel_RightCenter, kAudioChannelLabel_RightWide, kAudioChannelLabel_RightTotal,
                 kAudioChannelLabel_HeadphonesRight:
                toR[c] = 1; isFront[c] = true
            case kAudioChannelLabel_Center, kAudioChannelLabel_Mono, kAudioChannelLabel_CenterSurround, kAudioChannelLabel_TopCenterSurround,
                 kAudioChannelLabel_VerticalHeightCenter, kAudioChannelLabel_TopBackCenter:
                toL[c] = 1; toR[c] = 1; isCentre[c] = true
            case kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LFE2:
                break
            case kAudioChannelLabel_LeftSurround, kAudioChannelLabel_LeftSurroundDirect, kAudioChannelLabel_RearSurroundLeft,
                 kAudioChannelLabel_VerticalHeightLeft, kAudioChannelLabel_TopBackLeft:
                toL[c] = side
            case kAudioChannelLabel_RightSurround, kAudioChannelLabel_RightSurroundDirect, kAudioChannelLabel_RearSurroundRight,
                 kAudioChannelLabel_VerticalHeightRight, kAudioChannelLabel_TopBackRight:
                toR[c] = side
            default:
                if c == 0 { toL[c] = 1; isFront[c] = true }
                else if c == 1 { toR[c] = 1; isFront[c] = true }
                else { toL[c] = 0.5; toR[c] = 0.5 }
            }
        }
    }

    /// How long the other channels must stay silent before the centre counts as a mono app again (seconds)
    public static let monoHold: Double = 30
    /// Audio thread state: the centre gain now (0.707 … 1) and the frames since a channel other than the centre carried
    /// sound (starts "long ago": a mono app gets its full level from the first moment)
    public struct State: Sendable { public var centre: Float = 1; public var quietOthers = Int.max / 2; public init() {} }

    /// Folds `frames` interleaved frames of `channels` channels into `outL` / `outR`.
    public func fold(_ p: UnsafePointer<Float>, channels: Int, frames: Int, sampleRate: Double, state: inout State,
                     outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>) {
        let ch = min(channels, Self.maxChannels)
        // how much sound the front pair and the centre carry in this block: a centre alone is a mono app
        var eOther: Float = 0, eCentre: Float = 0
        for f in Swift.stride(from: 0, to: frames, by: 4) {
            for c in 0..<ch {
                let v = p[f * channels + c]
                if isCentre[c] { eCentre += v * v } else { eOther += v * v }
            }
        }
        if eOther > 1e-9 { state.quietOthers = 0 } else if state.quietOthers < Int.max / 2 { state.quietOthers += frames }
        let mono = state.quietOthers >= Int(Self.monoHold * sampleRate)
        let target: Float = eOther > 1e-9 || !mono ? 0.7071 : (eCentre > 1e-9 ? 1 : state.centre)
        let k = min(1, Float(frames) / Float(0.3 * sampleRate))
        let c0 = state.centre, c1 = c0 + (target - c0) * k
        state.centre = c1
        let step = frames > 0 ? (c1 - c0) / Float(frames) : 0
        var cg = c0
        for f in 0..<frames {
            cg += step
            var l: Float = 0, r: Float = 0
            let base = f * channels
            for c in 0..<ch {
                let v = p[base + c]
                if isCentre[c] { l += cg * v; r += cg * v } else { l += toL[c] * v; r += toR[c] * v }
            }
            outL[f] = l; outR[f] = r
        }
    }
}

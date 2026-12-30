import CoreAudio
import Foundation

/// Where each channel of a multichannel output gets its sound in "Surround 5.1 upmix".
public enum SurroundMap {
    /// Device channel labels (AudioChannelLabel values, in device channel order) -> 5.1 bed channel
    /// (0 L, 1 R, 2 C, 3 LFE, 4 Ls, 5 Rs) or −1 for silence. No labels: the usual HDMI order L R C LFE Ls Rs.
    public static func map(labels: [UInt32], channels: Int) -> [Int] {
        guard !labels.isEmpty, labels.contains(where: { $0 != 0 && $0 != 0xFFFFFFFF }) else {
            return (0..<channels).map { $0 < 6 ? $0 : -1 }
        }
        var used = Set<Int>()
        var out: [Int] = []
        for i in 0..<channels {
            let l = i < labels.count ? labels[i] : 0
            var b: Int
            switch l {
            case 1: b = 0                    // left
            case 2: b = 1                    // right
            case 3: b = 2                    // centre
            case 4: b = 3                    // LFE screen
            case 5, 10, 33: b = 4            // left surround / side / rear
            case 6, 11, 34: b = 5            // right surround / side / rear
            default: b = -1
            }
            if b >= 0 && used.contains(b) { b = -1 }
            if b >= 0 { used.insert(b) }
            out.append(b)
        }
        return out
    }

    /// The device's preferred output channel layout as labels (empty when the device does not say).
    static func deviceLabels(_ id: AudioObjectID) -> [UInt32] {
        CA.offMain()
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyPreferredChannelLayout, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size >= UInt32(MemoryLayout<AudioChannelLayout>.size) else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return [] }
        let lay = raw.assumingMemoryBound(to: AudioChannelLayout.self)
        let n = Int(lay.pointee.mNumberChannelDescriptions)
        guard lay.pointee.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions, n > 0 else { return [] }
        let base = raw.advanced(by: MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!).assumingMemoryBound(to: AudioChannelDescription.self)
        return (0..<n).map { base[$0].mChannelLabel }
    }
}

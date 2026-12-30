import Foundation

/// Applies a route plan's v2 parts (output modes, device EQ, loudness, Space) to a processor. Main thread.
/// Kept apart from AppRoute so it can be tested without Core Audio.
public enum RouteSpace {
    /// `outputMap`: processor output index -> plan output index; `surroundMaps`: per processor output.
    public static func apply(_ p: RoutePlan, old: RoutePlan?, to proc: RouteProcessor, outputMap: [Int], surroundMaps: [[Int]], name: String) {
        let needBin = p.outputs.contains { $0.mode == .binaural }
        let needBed = needBin || p.outputs.contains { $0.mode == .surround51 }
        if needBed {
            let up = proc.ensureUpmixer()
            up.layout = needBin ? (p.space?.layout ?? .surround714) : .surround51
            up.width = Float(p.space?.width ?? 1)
        }
        var binOK = true
        if needBin {
            let want = (p.space ?? RoutePlan.SpacePlan()).renderConfig
            if proc.renderer?.config != want {
                do { proc.installRenderer(try SpatialRenderer(config: want, sampleRate: proc.sampleRate)) }
                catch { binOK = false; Log.error("Space for \(name): \(error); playing plain stereo") }
            }
        } else if proc.renderer != nil {
            // kept until no output fades out of Space any more (M2), then let go by collectRenderers
            proc.retireRendererWhenIdle()
        }
        proc.spaceMix = Float(max(0, min(1, p.space?.mix ?? 1)))
        proc.setRoom(p.space?.room ?? .off)
        for (k, i) in outputMap.enumerated() where i < p.outputs.count {
            let o = p.outputs[i]
            var mode = o.mode
            if mode == .binaural && !binOK { mode = .stereo }
            proc.setOutput(k, OutputParams(gain: Float(o.gain), balance: Float(o.balance),
                                           // (round 3, B2: a number that is not a number, or out of range, must never reach `Int(...)`: it traps)
                                           delayFrames: Int(Safe.number(o.delayMs, in: 0...DeviceSettings.maxDelayMs, or: 0) / 1000 * Safe.number(proc.sampleRate, in: 8_000...768_000, or: 48_000)), mode: mode,
                                           loudness: o.loudness, wideAmount: Float(o.wideAmount)))
            if old == nil || old!.outputs.indices.contains(i) == false || old!.outputs[i].eqGains != o.eqGains {
                proc.setDeviceEQ(k, gains: o.eqGains)
            }
            if mode == .surround51, k < surroundMaps.count { proc.setChannelMap(k, surroundMaps[k]) }
        }
    }
}

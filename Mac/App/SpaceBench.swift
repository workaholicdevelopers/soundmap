import CoreAudio
import Foundation
import SoundmapCore

/// `Soundmap --bench-space [seconds]`: offline CPU cost of Soundmap Space per app in this build (pure computation,
/// no audio device touched). Runs the same work as one route's IOProc on 512-frame cycles.
enum SpaceBench {
    static func run(seconds: Double) -> Never {
        let sr = 48_000.0, block = 512
        func measure(_ name: String, _ setup: (RouteProcessor) throws -> Void) {
            let p = RouteProcessor(outputs: 1, sampleRate: sr)
            do { try setup(p) } catch { print("\(name): \(error)"); return }
            let inL = UnsafeMutablePointer<Float>.allocate(capacity: block), inR = UnsafeMutablePointer<Float>.allocate(capacity: block)
            let out = UnsafeMutablePointer<Float>.allocate(capacity: block * 6)
            defer { inL.deallocate(); inR.deallocate(); out.deallocate() }
            let bufs = AudioBufferList.allocate(maximumBuffers: 1)
            defer { free(bufs.unsafeMutablePointer) }
            let ch = name.contains("5.1 out") ? 6 : 2
            bufs[0] = AudioBuffer(mNumberChannels: UInt32(ch), mDataByteSize: UInt32(block * ch * 4), mData: out)
            var seed: UInt32 = 1
            var spent = 0.0, done = 0
            while Double(done) < seconds * sr {
                for f in 0..<block { seed = seed &* 1_664_525 &+ 1_013_904_223; let v = (Float(seed >> 9) / 4_194_304 - 1) * 0.2; inL[f] = v; inR[f] = 0.7 * v }
                let t0 = CFAbsoluteTimeGetCurrent()
                p.processInput(inL: inL, inR: inR, stride: 1, frames: block)
                p.writeOutput(0, buffers: bufs, layout: OutputLayout(buffers: [(0, ch)]), frames: block)
                p.endCycle(frames: block)
                spent += CFAbsoluteTimeGetCurrent() - t0
                done += block
            }
            print(String(format: "%@: %.2f %% of one core", name, spent / (Double(done) / sr) * 100))
        }
        func space(_ layout: BedLayout, _ room: RoomPreset) -> (RouteProcessor) throws -> Void {
            { p in
                p.ensureUpmixer().layout = layout
                p.installRenderer(try SpatialRenderer(config: SpatialRenderConfig(layout: layout), sampleRate: sr))
                p.setRoom(room)
                p.setOutput(0, OutputParams(mode: .binaural))
            }
        }
        measure("plain stereo (v1 path)") { _ in }
        measure("Space 5.1, no room", space(.surround51, .off))
        measure("Space 7.1.4, no room", space(.surround714, .off))
        measure("Space 7.1.4 + Cinema + device EQ + loudness") { p in
            try space(.surround714, .cinema)(p)
            p.setOutput(0, OutputParams(mode: .binaural, loudness: true))
            p.setDeviceEQ(0, gains: DeviceEQPreset.airPods2.gains)
        }
        measure("Wide (speakers)") { p in p.setOutput(0, OutputParams(mode: .wide, wideAmount: 0.5)) }
        measure("Surround 5.1 out") { p in p.ensureUpmixer().layout = .surround51; p.setOutput(0, OutputParams(mode: .surround51)) }
        exit(0)
    }
}

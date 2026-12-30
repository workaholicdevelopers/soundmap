import Foundation
import SoundmapCore

/// VM test harness: `Soundmap --engine-test spec.json`. Drives the real tap engine with a scripted plan,
/// records what output devices receive (BlackHole loop-back) and writes WAVs + result.json. Never used in normal runs.
enum EngineHarness {
    struct RouteSpec: Codable {
        var pid: Int32
        /// Fix round 24 Dec: more processes of the same route (a later phase with another list changes it in place)
        var morePids: [Int32]?
        /// which of them play (default: all)
        var playingPids: [Int32]?
        var outputs: [String]
        var gain: Double?
        var eq: [Double]?
        var limiter: Double?
        var outputSpecs: [OutputSpecJSON]?
        /// v2: Soundmap Space for this route
        var space: SpaceJSON?
    }
    struct OutputSpecJSON: Codable {
        var gain: Double?; var balance: Double?; var delayMs: Double?
        /// v2: "stereo" | "binaural" | "wide" | "surround51"; loudness; device EQ gains
        var mode: String?; var loudness: Bool?; var eq: [Double]?; var wide: Double?
    }
    struct SpaceJSON: Codable { var mix: Double?; var width: Double?; var layout: String?; var room: String? }
    struct Phase: Codable { var at: Double; var routes: [RouteSpec] }
    struct Spec: Codable {
        var duration: Double
        var phases: [Phase]
        var record: [String]
        var outDir: String
        var exitWithoutCleanup: Bool?   // simulates a crash (no teardown)
        var setDefaultOutput: String?
        /// v2: channels to keep per recorded device (default 2)
        var recordChannels: [String: Int]?
    }

    static func run(specPath: String) -> Never {
        let spec: Spec
        do { spec = try JSONDecoder().decode(Spec.self, from: Data(contentsOf: URL(fileURLWithPath: specPath))) }
        catch { print("bad spec: \(error)"); exit(2) }
        let out = URL(fileURLWithPath: spec.outDir)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        Log.verbose = true

        let engine = TapEngine()
        var recorders: [DeviceRecorder] = []
        var result: [String: Any] = [:]
        var levelLog: [[String: Any]] = []
        var countersLog: [[String: Any]] = []
        if let uid = spec.setDefaultOutput { result["setDefault"] = CoreAudioSystem().setDefaultOutput(uid: uid) }
        for uid in spec.record {
            let r = DeviceRecorder(uid: uid, channels: spec.recordChannels?[uid] ?? 2)
            do { try r.start(); recorders.append(r) } catch { result["recordError-\(uid)"] = "\(error)" }
        }
        let start = Date()
        var phaseIndex = 0
        func plans(_ routes: [RouteSpec]) -> [RoutePlan] {
            routes.compactMap { r in
                guard let obj = ProcessLookup.processObject(pid: r.pid) else { result["noProcess-\(r.pid)"] = true; return nil }
                var objs = [obj], playing = [obj]
                for p in r.morePids ?? [] {
                    guard let o = ProcessLookup.processObject(pid: p) else { result["noProcess-\(p)"] = true; continue }
                    objs.append(o)
                    if r.playingPids?.contains(p) ?? true { playing.append(o) }
                }
                let outs = (r.outputSpecs ?? []).map {
                    RoutePlan.OutputSpec(gain: $0.gain ?? 1, balance: $0.balance ?? 0, delayMs: $0.delayMs ?? 0,
                                         mode: ["binaural": .binaural, "wide": .wide, "surround51": .surround51][$0.mode ?? ""] ?? OutputMode.stereo, loudness: $0.loudness ?? false,
                                         eqGains: $0.eq ?? [], wideAmount: $0.wide ?? 0.5)
                }
                let space = r.space.map {
                    RoutePlan.SpacePlan(mix: $0.mix ?? 0.85, width: $0.width ?? 1, layout: $0.layout == "5.1" ? .surround51 : .surround714,
                                        room: $0.room.flatMap { RoomPreset(rawValue: $0) } ?? .off)
                }
                return RoutePlan(bundleID: "pid:\(r.pid)", processObjectIDs: objs, outputUIDs: r.outputs, gain: r.gain ?? 1,
                                 eqGains: r.eq ?? [], limiterCeiling: r.limiter ?? 0.98, outputs: outs.isEmpty ? nil : outs, space: space,
                                 playingObjectIDs: playing)
            }
        }
        // the engine never runs on the main thread (fix round 24 Dec, D1): its own queue here too
        let engineQueue = DispatchQueue(label: "soundmap.engine-harness", qos: .userInteractive)
        let timer = DispatchSource.makeTimerSource(queue: engineQueue)
        timer.schedule(deadline: .now(), repeating: 0.05)
        timer.setEventHandler {
            let t = Date().timeIntervalSince(start)
            while phaseIndex < spec.phases.count && spec.phases[phaseIndex].at <= t {
                engine.apply(plans(spec.phases[phaseIndex].routes))
                result["debug-phase\(phaseIndex)"] = engine.debugDescription()
                result["errors-phase\(phaseIndex)"] = engine.errors
                phaseIndex += 1
            }
            engine.tick()
            if Int(t * 20) % 20 == 0 { countersLog.append(["t": t, "counters": engine.counters().dictionary]) }
            if Int(t * 15) % 15 == 0 { result["spatial"] = ["binauralRoutes": engine.spatialInfo().binauralRoutes] }
            let lv = engine.takeLevels()
            levelLog.append(["t": t, "levels": lv.mapValues { [Double($0.0), Double($0.1)] }])
            if t >= spec.duration {
                timer.cancel()
                if spec.exitWithoutCleanup == true {
                    // flush recordings, then die without tearing the engine down (like a crash)
                    for r in recorders { r.stop(); try? r.writeWAV(to: out.appendingPathComponent("rec-\(r.uid).wav")) }
                    print("exiting without cleanup"); fflush(stdout)
                    kill(getpid(), SIGKILL)
                }
                let finalDebug = engine.debugDescription()
                countersLog.append(["t": t, "counters": engine.counters().dictionary])
                engine.stopAll()
                for r in recorders { r.stop(); try? r.writeWAV(to: out.appendingPathComponent("rec-\(r.uid).wav")) }
                result["state"] = "\(engine.state)"
                result["counters"] = countersLog
                result["debug-final"] = finalDebug
                result["levels"] = levelLog
                if let d = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
                    try? d.write(to: out.appendingPathComponent("result.json"))
                }
                print("done"); exit(0)
            }
        }
        timer.resume()
        while true { Thread.sleep(forTimeInterval: 3600) }
    }
}

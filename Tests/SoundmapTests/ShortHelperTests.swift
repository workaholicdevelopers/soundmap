import AudioToolbox
import Foundation
@testable import SoundmapCore
import XCTest

/// The muted Terminal in retest2/engine/DEFECT-dead-route-burst.md. The clock, sources, listener
/// and routes are scripted. In particular, a live process need not be the one making sound.
final class ShortHelperTests: XCTestCase {
    private let app = "com.apple.Terminal"

    /// The listener heard a helper. It exited before the first build. The controller can take two
    /// seconds to see that, then still ask for the idle parent during its eight-second quiet grace.
    func testExitedPlayerCannotBeReplacedByItsIdleParent() throws {
        let rig = EngineRig()
        let music = rig.plan("music", [1])
        let first = rig.plan(app, [2, 3], playing: [3], gain: 0)
        let parent = rig.plan(app, [2], playing: [], gain: 0)
        rig.recordsOnly = [2, 3]
        let make = rig.engine.makeRoute
        var attempts = 0
        rig.engine.makeRoute = { [app] plan, start, note in
            guard plan.bundleID == app else { return try make(plan, start, note) }
            attempts += 1
            // A tap on the dead child alone is refused. A tap on the surviving parent
            // would succeed, but its IO would never start.
            guard plan.processObjectIDs.contains(where: { $0 != 3 }) else { throw EngineError.gone }
            let r = try XCTUnwrap(make(plan, start, note) as? FakeRoute)
            r.running = plan.playingObjectIDs.contains(4)
            r.ioRuns = r.running
            return r
        }
        rig.engine.apply([music, first])
        let player = try XCTUnwrap(rig.live.first)
        // FakeRoute's .tone supplies input only, which correctly trips the separate "did not
        // reach the speaker" check at nonzero gain. Give the control player an in-memory output.
        let out = AudioBufferList.allocate(maximumBuffers: 1)
        let memory = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        defer { free(out.unsafeMutablePointer); memory.deallocate() }
        out[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 512 * 4, mData: memory)
        let samples = (0..<256).map { Float(0.1 * sin(Double($0) * .pi / 16)) }
        func advance(_ seconds: TimeInterval) {
            samples.withUnsafeBufferPointer { buffer in
                rig.run(seconds) { _ in
                    player.processor.processInput(inL: buffer.baseAddress, inR: buffer.baseAddress, stride: 1, frames: 256)
                    player.processor.writeOutput(0, buffers: out, layout: OutputLayout(buffers: [(0, 2)]), frames: 256)
                }
            }
        }
        let listener = try XCTUnwrap(rig.listeners.first)
        listener.heardNow = [app]
        advance(0.15)
        XCTAssertGreaterThan(player.processor.writtenPeak, 0)
        XCTAssertTrue(listener.destroyed)
        XCTAssertEqual(attempts, 1)
        let afterExit = rig.counters
        advance(1.85)
        rig.recordsOnly = []
        for _ in 0..<4 { rig.engine.apply([music, parent]); advance(2) }
        rig.engine.apply([music])
        advance(10)
        XCTAssertEqual(attempts, 1, "a timer must not resurrect the stale playing list")
        XCTAssertEqual(rig.counters.tapCreate, afterExit.tapCreate)
        XCTAssertEqual(rig.counters.aggregateCreate, afterExit.aggregateCreate)
        XCTAssertTrue(rig.events.isEmpty)
        XCTAssertNil(rig.engine.errors[app])
        XCTAssertEqual(rig.engine.liveRouteIDs, ["music"])

        // The next real player must not spend five minutes outside Soundmap.
        rig.engine.apply([music, rig.plan(app, [2, 4], playing: [4], gain: 0)])
        advance(0.15)
        let next = try XCTUnwrap(rig.engine.liveRoute(app) as? FakeRoute)
        XCTAssertTrue(next.tapped.contains(4))
        XCTAssertTrue(next.ioRuns)
        XCTAssertEqual(next.plan.gain, 0)
        XCTAssertEqual(rig.counters.setAside, 0)
        XCTAssertEqual(rig.counters.calmCount, 0)
        XCTAssertEqual(rig.counters.letGo, 0)
        XCTAssertTrue(rig.engine.liveRoute("music") === player)
    }

    /// A late first look can already show only the idle parent, even without an earlier rejected build.
    func testQuietGraceIsNotAReasonToBuild() {
        let rig = EngineRig()
        let idle = rig.plan(app, [2], playing: [], gain: 0)
        rig.engine.apply([idle])
        rig.run(8)
        XCTAssertTrue(rig.journal.built.isEmpty)
        XCTAssertEqual(rig.counters.inWindow, 0)
        rig.engine.apply([rig.plan(app, [2, 3], playing: [3], gain: 0)])
        XCTAssertEqual(rig.journal.built.count, 1)
        XCTAssertTrue(rig.live.first?.tapped.contains(3) == true)
    }

    /// An exit can also race a successful tap create. A motionless route needs repair
    /// only if an actual player is waiting. A stale "playing" bit in the plan is not enough.
    func testNoWatchdogRepairsForAnIdleRouteWithNoCycles() throws {
        for ranFirst in [false, true] {
            let rig = EngineRig()
            let plan = rig.plan(app, [3], gain: 0)
            rig.engine.apply([plan])
            let route = try XCTUnwrap(rig.live.first)
            if ranFirst { route.feed = .tone; rig.run(2) }
            rig.run(10) { _ in
                for r in rig.live { r.running = false; r.ioRuns = false }
            }
            XCTAssertEqual(rig.journal.built.count, 1)
            XCTAssertTrue(rig.events.isEmpty)
            XCTAssertTrue(rig.engine.problems.isEmpty)
            XCTAssertEqual(rig.counters.waitingToGo, 0)
            rig.engine.apply([])
            rig.run(10)
            XCTAssertTrue(rig.events.isEmpty, "no false loss while the route is being kept")
            // A player really returns to a stalled route. The safeguard must still work.
            route.running = true
            rig.engine.apply([plan])
            rig.run(1.4)
            XCTAssertEqual(rig.journal.built.count, 2)
            XCTAssertEqual(rig.counters.setAside, 0)
            XCTAssertTrue(rig.live.last?.ioRuns == true)
        }
    }

    /// A child is reported as playing before the first buffers arrive. Seconds of idle IO
    /// before this return must not count as time the new child has been waiting for sound.
    func testReturningPlayerIsNotAlreadyLateOnItsFirstTick() throws {
        for offset in 0..<20 {
            let rig = EngineRig()
            rig.engine.apply([rig.plan(app, [2, 3], playing: [3], gain: 0)])
            let route = try XCTUnwrap(rig.live.first)
            route.running = false
            route.ioRuns = false
            rig.engine.apply([rig.plan(app, [2], playing: [], gain: 0)])
            rig.run(5 + Double(offset) * 0.05)
            // Try all phases of the 20 Hz mute guard and the 4 Hz watchdog.
            route.running = true
            rig.engine.apply([rig.plan(app, [2, 4], playing: [4], gain: 0)])
            rig.run(0.1)
            route.ioRuns = true
            route.feed = .tone
            rig.run(0.3)
            XCTAssertTrue(rig.live.first === route, "unnecessary rebuild at tick offset \(offset)")
            XCTAssertEqual(rig.counters.tapCreate, 1)
            XCTAssertTrue(route.tapped.contains(4))
            XCTAssertTrue(rig.events.isEmpty, "healthy start reported as a repair at offset \(offset)")
        }
    }

    func testNewPlayerDuringTheOldRetryDelayIsRoutedImmediately() {
        let rig = EngineRig()
        let make = rig.engine.makeRoute
        rig.engine.makeRoute = { plan, start, note in
            guard !plan.playingObjectIDs.contains(3) else { throw EngineError.gone }
            return try make(plan, start, note)
        }
        rig.engine.apply([rig.plan(app, [2, 3], playing: [3], gain: 0)])
        rig.run(0.1)
        rig.engine.apply([rig.plan(app, [2, 4], playing: [4], gain: 0)])
        rig.tick()
        XCTAssertEqual(rig.live.first?.tapped, [4])
        XCTAssertEqual(rig.counters.tapCreate, 1)
        XCTAssertEqual(rig.counters.aggregateCreate, 1)
    }

    func testOnlyALivePlayerCanBringItsIdleParentIntoTheTap() {
        let plan = EngineRig().plan(app, [2, 3, 4], playing: [3, 4], gain: 0)
        XCTAssertEqual(plan.tapObjects(stillIn: [2, 99]), [])
        XCTAssertEqual(plan.tapObjects(stillIn: [99]), [])
        XCTAssertEqual(plan.tapObjects(stillIn: [2, 4, 99]), [2, 4])
        XCTAssertEqual(plan.tapObjects(stillIn: [3, 4]), [3, 4])
        // An empty system list can mean no answer. It is not evidence that the player has gone.
        XCTAssertEqual(plan.tapObjects(stillIn: []), [2, 3, 4])
    }

    func testStalePlaybackCannotBeRevivedByOtherHelpersOrByTicks() {
        let rig = EngineRig()
        let make = rig.engine.makeRoute
        var tries = 0
        rig.engine.makeRoute = { plan, start, note in
            tries += 1
            guard tries != 1 else { throw EngineError.gone }
            return try make(plan, start, note)
        }
        for id in UInt32(10)..<50 {
            rig.engine.apply([rig.plan(app, [2, 3, id], playing: [3], gain: 0)])
            rig.run(0.25)
        }
        XCTAssertEqual(tries, 1)
        XCTAssertEqual(rig.counters.inWindow, 0)
        XCTAssertTrue(rig.events.isEmpty)
        XCTAssertTrue(rig.engine.errors.isEmpty)

        // A new playing interval can reuse the object number.
        rig.engine.apply([rig.plan(app, [2], playing: [], gain: 0)])
        rig.engine.apply([rig.plan(app, [2, 3], playing: [3], gain: 0)])
        XCTAssertEqual(tries, 2)
        XCTAssertEqual(rig.live.count, 1)
        XCTAssertTrue(rig.live.first?.tapped.contains(3) == true)
    }
}

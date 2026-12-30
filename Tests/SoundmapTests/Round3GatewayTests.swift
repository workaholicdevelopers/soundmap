import Foundation
@testable import SoundmapCore
import XCTest

/// Fix round 3 (25 Dec), B5: a look at the sound system that took too long is thrown away (as before), and the next
/// one WAITS (1, 2, 4 … 30 s) instead of being asked again at once. (The tester saw looks of 39 s and 24 s in a row
/// on a saturated sound service, each asked the moment the last came back.)
@MainActor
final class Round3GatewayTests: XCTestCase {
    func testTheWaitsAreOneTwoFourUpToThirtySeconds() {
        XCTAssertEqual((0...9).map { AudioGateway.defaultSlowLookWait($0) }, [0, 1, 2, 4, 8, 16, 30, 30, 30, 30])
        XCTAssertEqual(AudioGateway.defaultSlowLookWait(1_000_000), 30)
        XCTAssertEqual(AudioGateway.defaultSlowLookWait(-3), 0)
    }

    func testASlowLookIsNotAskedAgainAtOnce() throws {
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let audio = SlowAudio(fx.makeAudioSystem())
        let g = AudioGateway(audio: audio, displays: fx.makeDisplays())
        XCTAssertFalse(g.inline)
        g.staleAfter = 0.05
        audio.delay = 0.02                      // every question takes 20 ms: a whole look takes far longer than 50 ms
        // the real waits, 20 times quicker: 0.05, 0.1, 0.2, 0.4 … s
        g.slowLookWait = { AudioGateway.defaultSlowLookWait($0) / 20 }
        var updates = 0
        g.onUpdate = { _ in updates += 1 }
        g.start(listen: true)

        // 1. the first look comes back slow: thrown away, and the next one is not started at once
        settle(3) { g.looksDiscarded >= 1 }
        XCTAssertEqual(g.looksDiscarded, 1)
        XCTAssertEqual(g.slowLooks, 1)
        XCTAssertEqual(g.looksStarted, 1, "the look after a slow one waits; it is not asked at once")
        XCTAssertTrue(g.waitingAfterSlowLook)

        // 2. while it waits nothing is asked, however many requests come in (they join the look that follows)
        let calls = audio.calls
        for _ in 0..<200 { g.refresh(.all); g.pollPlaying() }
        XCTAssertEqual(audio.calls, calls, "no question to the sound service during the wait")
        XCTAssertEqual(g.looksStarted, 1)

        // 3. the service stays slow for a while: the looks get rarer (0.05, 0.1, 0.2, 0.4, 0.8 s apart), they do
        //    not come one after the other. Before this fix 2.5 s of this were a dozen looks back to back.
        var starts: [(Int, TimeInterval)] = [(1, ProcessInfo.processInfo.systemUptime)]
        let end = Date().addingTimeInterval(2.5)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            if g.looksStarted != starts.last!.0 { starts.append((g.looksStarted, ProcessInfo.processInfo.systemUptime)) }
        }
        XCTAssertGreaterThanOrEqual(g.looksStarted, 3, "it does keep asking")
        XCTAssertLessThanOrEqual(g.looksStarted, 6, "but ever more rarely (\(g.looksStarted) looks in 2.5 s)")
        XCTAssertEqual(updates, 0, "none of the slow looks was used")
        XCTAssertFalse(g.snapshot.loaded)
        let gaps = zip(starts, starts.dropFirst()).map { $1.1 - $0.1 }
        for (a, b) in zip(gaps, gaps.dropFirst()) { XCTAssertGreaterThan(b, a * 1.2, "each wait is longer than the one before: \(gaps)") }

        // 4. the service is quick again: the next look is used and the waiting is over
        audio.delay = 0
        settle(5) { g.snapshot.loaded }
        XCTAssertTrue(g.snapshot.loaded)
        XCTAssertEqual(g.slowLooks, 0)
        XCTAssertFalse(g.waitingAfterSlowLook)
        XCTAssertGreaterThan(updates, 0)
        let started = g.looksStarted
        g.refresh(.all)
        settle(2) { g.looksFinished >= 1 && g.looksStarted == started + 1 && !g.waitingAfterSlowLook }
        XCTAssertEqual(g.looksStarted, started + 1, "and a look is asked at once again")
        g.stop()
    }

    /// The pulse says the sound service answers again: one look at once, whatever wait was running.
    func testResumeEndsTheWait() throws {
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let audio = SlowAudio(fx.makeAudioSystem())
        let g = AudioGateway(audio: audio, displays: fx.makeDisplays())
        g.staleAfter = 0.05
        audio.delay = 0.02
        g.slowLookWait = { _ in 30 }
        g.start(listen: false)
        settle(3) { g.looksDiscarded >= 1 }
        XCTAssertTrue(g.waitingAfterSlowLook)
        settle(0.3)
        XCTAssertEqual(g.looksStarted, 1, "30 s to wait: nothing is asked")
        audio.delay = 0
        g.resume()
        settle(3) { g.snapshot.loaded }
        XCTAssertTrue(g.snapshot.loaded)
        XCTAssertEqual(g.looksStarted, 2)
        g.stop()
    }
}

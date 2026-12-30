import Foundation
@testable import SoundmapCore
import XCTest

@MainActor
final class MutedHelperTests: XCTestCase {
    private func watching() throws -> (AudioGateway, SlowAudio) {
        let desk = try DeskFixture.load(fixtureURL("demo-desk"))
        let audio = SlowAudio(desk.makeAudioSystem())
        audio.delay = 0
        let g = AudioGateway(audio: audio, displays: desk.makeDisplays())
        g.processLookGap = 10
        g.start(listen: true)
        settle { g.snapshot.loaded }
        // Enter the gap between ordinary looks.
        audio.setProcesses([])
        settle { g.looksFinished == 2 }
        XCTAssertEqual(g.looksFinished, 2)
        return (g, audio)
    }

    func testOnlyANewMutedClientCanBringALookForwardAndOnlyOnce() throws {
        let (g, audio) = try watching()
        defer { g.stop() }
        var checked: [Int32] = []
        g.needsEarlyLook = { pid in checked.append(pid); return pid == 22 || pid == 33 }
        audio.setProcesses([AudioProcess(id: 1, pid: 11, bundleID: "other", isRunningOutput: true)])
        settle(1) { !checked.isEmpty }
        XCTAssertEqual(checked, [11])
        XCTAssertEqual(g.looksStarted, 2)
        audio.setProcesses([AudioProcess(id: 1, pid: 11, bundleID: "other", isRunningOutput: true),
                            AudioProcess(id: 2, pid: 22, bundleID: "muted", isRunningOutput: true)])
        settle(1) { g.looksFinished == 3 }
        XCTAssertEqual(checked, [11, 22])
        XCTAssertEqual(g.snapshot.processes.map(\.pid), [11, 22])
        let calls = audio.calls
        audio.setProcesses([AudioProcess(id: 3, pid: 33, bundleID: "muted", isRunningOutput: true)])
        for _ in 0..<250 { audio.fire(.processes) }
        settle(0.35)
        XCTAssertEqual(audio.calls, calls)
        XCTAssertEqual(g.looksStarted, 3)
        XCTAssertEqual(audio.mainThreadCalls, 0)
    }

    func testNoHintsWhenUnneededOrUnhealthyAndAStaleHintDoesNothing() throws {
        let (g, audio) = try watching()
        defer { audio.gate.open(); g.stop() }
        let before = audio.calls
        audio.setProcesses([AudioProcess(id: 1, pid: 22, bundleID: "muted", isRunningOutput: true)])
        settle(0.18)
        XCTAssertEqual(audio.calls, before)
        g.mayAsk = { false }
        g.needsEarlyLook = { _ in XCTFail("a stale answer was used"); return true }
        audio.fire(.processes)
        settle(0.18)
        XCTAssertEqual(audio.calls, before)
        g.staleAfter = 0.05
        g.mayAsk = { true }
        audio.gate.close()
        audio.fire(.processes)
        settle(1) { audio.gate.waiting == 1 }
        XCTAssertEqual(audio.gate.waiting, 1)
        for _ in 0..<250 { audio.fire(.processes) }
        settle(0.2)
        XCTAssertEqual(audio.calls, before + 1)
        audio.gate.open()
        settle(0.25)
        XCTAssertEqual(g.looksStarted, 2)
        XCTAssertEqual(audio.mainThreadCalls, 0)
    }

    func testHintBelongsToAQuietMutedParentAndStopsWithTheEngine() throws {
        let desk = try DeskFixture.load(fixtureURL("demo-desk"))
        let audio = desk.makeAudioSystem()
        let info = FakeProcessInfo()
        info.responsible[22] = 33
        info.bundles[33] = "muted"
        info.bundles[44] = "other"
        let c = SoundmapController(audio: audio, displays: desk.makeDisplays(), processInfo: info,
                                   windows: FakeWindowList(), engine: FakeEngine(), store: nil, repair: FakeRepairService())
        c.start(live: false)
        c.setMuted("muted", true)
        XCTAssertNil(c.gateway.needsEarlyLook)
        for i in 0..<15 {
            audio.processList = [AudioProcess(id: UInt32(100 + i), pid: 44, bundleID: "other", isRunningOutput: false)]
        }
        XCTAssertTrue(c.processChurn)
        XCTAssertEqual(c.gateway.needsEarlyLook?(33), false)
        info.responsible[33] = 33
        XCTAssertEqual(c.gateway.needsEarlyLook?(33), false)
        XCTAssertEqual(c.gateway.needsEarlyLook?(22), true)
        XCTAssertEqual(c.gateway.needsEarlyLook?(44), false)
        c.routeStatus["muted"] = .setAside(until: Date().addingTimeInterval(90), reason: "test")
        XCTAssertEqual(c.gateway.needsEarlyLook?(22), false)
        c.applyPlans()
        XCTAssertNil(c.gateway.needsEarlyLook)
        c.routeStatus["muted"] = nil
        c.applyPlans()
        XCTAssertEqual(c.gateway.needsEarlyLook?(22), true)
        audio.processList = [AudioProcess(id: 10, pid: 22, bundleID: "", isRunningOutput: true)]
        XCTAssertEqual(c.gateway.needsEarlyLook?(22), false)
        c.settings.engineEnabled = false
        c.applyPlans()
        XCTAssertNil(c.gateway.needsEarlyLook)
    }
}

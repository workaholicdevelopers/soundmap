import XCTest
@testable import SoundmapCore

/// Round 4 (R4-1): a stopped app was woken (its tap swapped) every 3 s for as long as it stayed stopped.
final class StoppedAppTests: XCTestCase {
    /// The kernel's view of a real child process: running, stopped with SIGSTOP, running again.
    func testAStoppedProcessIsSeenAsStoppedAndUsesNoCPU() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while :; do :; done"]   // busy, so its CPU time moves while it runs
        try p.run()
        defer { p.terminate() }
        let pid = p.processIdentifier
        func wait(_ cond: () -> Bool) -> Bool {
            for _ in 0..<100 { if cond() { return true }; usleep(10_000) }
            return cond()
        }
        XCTAssertFalse(SourceProcess.isStopped(pid: pid))
        let c0 = SourceProcess.cpuTime(pid: pid)
        XCTAssertTrue(wait { SourceProcess.cpuTime(pid: pid) > c0 }, "a running process uses CPU")

        kill(pid, SIGSTOP)
        XCTAssertTrue(wait { SourceProcess.isStopped(pid: pid) }, "SIGSTOP: the kernel has it stopped")
        let c1 = SourceProcess.cpuTime(pid: pid)
        usleep(200_000)
        XCTAssertEqual(SourceProcess.cpuTime(pid: pid), c1, "a stopped process uses no CPU")

        kill(pid, SIGCONT)
        XCTAssertTrue(wait { !SourceProcess.isStopped(pid: pid) }, "SIGCONT: running again")
        XCTAssertFalse(SourceProcess.isStopped(pid: 999_999), "a process that is gone is not 'stopped'")
    }

    /// The tracker: stopped at once when the kernel says so; stopped after a second without any CPU time; running
    /// again as soon as either changes.
    func testTrackerTellsStoppedFromRunning() {
        var t = SourceProcess.Tracker()
        let t0 = Date()
        XCTAssertFalse(t.update(allStopped: false, cpu: 100, at: t0))
        XCTAssertTrue(t.update(allStopped: true, cpu: 100, at: t0 + 0.1), "SIGSTOP counts at once")
        XCTAssertFalse(t.update(allStopped: false, cpu: 100, at: t0 + 0.2), "SIGCONT: running again")
        XCTAssertFalse(t.update(allStopped: false, cpu: 100, at: t0 + 0.9))
        XCTAssertTrue(t.update(allStopped: false, cpu: 100, at: t0 + 1.25), "no CPU for a second: not running")
        XCTAssertFalse(t.update(allStopped: false, cpu: 140, at: t0 + 1.5), "CPU moves again: running")
        var unreadable = SourceProcess.Tracker()
        XCTAssertFalse(unreadable.update(allStopped: false, cpu: 0, at: t0))
        XCTAssertFalse(unreadable.update(allStopped: false, cpu: 0, at: t0 + 9), "unreadable CPU time is no evidence")
    }

    /// The slow-path schedule: two quick wakes, then backing off. A silent app that keeps its output running gets
    /// 3 wakes in a minute and 4 in the tester's 156 s (it was 55), a stopped one none at all.
    func testSilentAppsAreWokenRarely() {
        XCTAssertEqual(TapEngine.slowWakeDue(0), 0.1)
        XCTAssertEqual(TapEngine.slowWakeDue(1), 1.0)
        func wakes(within s: Double) -> Int { (0..<100).filter { TapEngine.slowWakeDue($0) <= s }.count }
        XCTAssertEqual(wakes(within: 60), 3)
        XCTAssertEqual(wakes(within: 156), 4)
        XCTAssertLessThanOrEqual(wakes(within: 3600), 16)
        for n in 1..<50 { XCTAssertGreaterThan(TapEngine.slowWakeDue(n), TapEngine.slowWakeDue(n - 1)) }
    }
}

import Foundation
@testable import SoundmapCore
import XCTest

/// Fix round 3 (builder A, E5): found in the VM with the tester's `remote_attack.py flip`, which closes its
/// connection right after the last message. Uses builder B's test harness (`Round3RemoteTests`).
extension Round3RemoteTests {
    /// A paired phone sends route changes faster than they may be carried out and then goes away. The wish that was
    /// still waiting for its turn is carried out all the same: the Mac ends on the LAST wish, not on the one before.
    func testAWishThatWaitedWhenThePhoneWentAwayIsStillCarriedOut() async throws {
        let (ws, _) = try await pairedSocket()
        let state = server.buildState()
        let app = try XCTUnwrap(state.apps.first { $0.bundleId == "com.apple.Safari" } ?? state.apps.first).bundleId
        let outs = state.devices.map(\.uid)
        XCTAssertGreaterThanOrEqual(outs.count, 2)
        let a = outs[0], b = outs[1]
        server.uptime = { [unowned self] in self.up }
        applied = []
        var last = ""
        for i in 0..<42 {
            last = i % 2 == 0 ? a : b
            let n = server.messagesReceived
            fire(ws, .setAppOutputs(bundleId: app, outputs: [last]))
            try await wait(3, "message \(i) arrived") { self.server.messagesReceived > n }
            up += 0.2
            server.pump()
        }
        // the phone goes away with its last wish still waiting
        let before = applied.count
        ws.cancel(with: .goingAway, reason: nil)
        try await wait(3, "the Mac noticed") { self.c.remote.connected.isEmpty }
        for _ in 0..<40 { up += 0.2; server.pump() }
        XCTAssertGreaterThan(applied.count, before, "the waiting wish was carried out after the phone had gone")
        guard case .setAppOutputs(_, let final)? = applied.last?.m else { return XCTFail("no route change applied") }
        XCTAssertEqual(final, [last], "the Mac ends on the last wish")
        XCTAssertEqual(c.settings.app(app).outputs, [last])
        // and nothing goes on for ever
        let n = applied.count
        for _ in 0..<100 { up += 0.2; server.pump() }
        XCTAssertEqual(applied.count, n)
    }
}

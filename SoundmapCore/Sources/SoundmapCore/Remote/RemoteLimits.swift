import Foundation
import SoundmapProtocol

// Fix round 3 (25 Dec), B1: limits on what the network may ask of Soundmap.
//
// The tester sent 594 `setAppOutputs` in 120 s from a paired peer: 594 taps and 594 aggregates were made and
// destroyed (each is a "change by hand" for the engine and passed every budget). The remote had no limit at all.
// The limits live HERE, before a command reaches the controller, and do not rely on the engine's own allowance:
//
//   per connection   at most 5 commands a second reach the controller; commands of the same kind for the same app
//                    are merged while they wait (the latest wins); more than 50 messages a second for 2 seconds in
//                    a row closes the connection;
//   whole server     at most 10 commands a second from all phones together;
//   route changes    (`setAppOutputs`, `activateScene`: the ones that make the engine build) at most 6 in any 30 s
//                    from all phones together, further ones one every 5 s, the latest wish per app wins.
//
// All of it is plain bookkeeping on a clock that is handed in, so the tests run two minutes of attack in no time.

/// Which commands replace each other while they wait.
enum CommandKind {
    static func key(_ m: ClientMessage) -> String? {
        switch m {
        case .setMaster: return "master"
        case .setMasterMute: return "masterMute"
        case .setAppVolume(let b, _): return "volume:" + b
        case .setAppMute(let b, _): return "mute:" + b
        case .setAppOutputs(let b, _): return "outputs:" + b
        case .activateScene: return "scene"
        case .hello, .pair: return nil
        }
    }
    /// Commands that make the engine build routes.
    static func changesRoutes(_ m: ClientMessage) -> Bool {
        switch m {
        case .setAppOutputs, .activateScene: return true
        default: return false
        }
    }
}

/// At most `limit` events in any `window` seconds.
struct RollingLimit {
    let limit: Int
    let window: TimeInterval
    private(set) var times: [TimeInterval] = []
    init(limit: Int, window: TimeInterval) { self.limit = limit; self.window = window }
    mutating func mayPass(at t: TimeInterval) -> Bool {
        times.removeAll { t - $0 >= window || $0 > t }
        return times.count < limit
    }
    mutating func passed(at t: TimeInterval) { times.append(t) }
    var last: TimeInterval? { times.last }
}

/// Route changes from all phones together: 6 in any 30 s, then one every 5 s.
struct RouteAllowance {
    static let burst = 6
    static let window: TimeInterval = 30
    static let trickle: TimeInterval = 5
    private var recent = RollingLimit(limit: RouteAllowance.burst, window: RouteAllowance.window)
    private var lastPass: TimeInterval?
    mutating func mayPass(at t: TimeInterval) -> Bool {
        if recent.mayPass(at: t) { return true }
        guard let l = lastPass else { return true }
        return t - l >= Self.trickle || t < l
    }
    mutating func passed(at t: TimeInterval) { recent.passed(at: t); lastPass = t }
}

/// What all connections share.
struct ServerGate {
    static let commandsPerSecond = 10
    var commands = RollingLimit(limit: ServerGate.commandsPerSecond, window: 1)
    var routes = RouteAllowance()
}

/// One paired connection's commands on their way to the controller.
struct CommandGate {
    static let perSecond = 5
    static let floodPerSecond = 50
    static let floodSeconds = 2
    /// The most wishes that wait (one per kind and app); more than this is not a phone.
    static let mostWaiting = 256

    /// waiting commands, oldest wish first; one per key, the latest message of that key
    private(set) var waiting: [(key: String, message: ClientMessage)] = []
    private var passed = RollingLimit(limit: CommandGate.perSecond, window: 1)
    // flood: whole seconds on the clock, and how many of the last ones in a row were over the limit
    private var second = Int.min
    private var inSecond = 0
    private var overInARow = 0

    var hasWaiting: Bool { !waiting.isEmpty }

    /// Counts a message. False = this connection floods (over 50 a second for 2 seconds): close it.
    mutating func count(at t: TimeInterval) -> Bool {
        let s = Int(t.rounded(.down))
        if s != second {
            // the second that just ended: was it over the limit, and was the one before it too?
            if inSecond > Self.floodPerSecond, s == second + 1 { overInARow += 1 } else { overInARow = 0 }
            second = s; inSecond = 0
        }
        inSecond += 1
        return !(inSecond > Self.floodPerSecond && overInARow >= Self.floodSeconds - 1)
    }

    /// A command arrived: it waits its turn; an earlier one of the same kind for the same app is replaced.
    mutating func add(_ m: ClientMessage) {
        guard let key = CommandKind.key(m) else { return }
        if let i = waiting.firstIndex(where: { $0.key == key }) { waiting[i].message = m; return }
        if waiting.count >= Self.mostWaiting { waiting.removeFirst() }
        waiting.append((key, m))
    }

    /// The commands that may go to the controller now, oldest wish first. A route change that has to wait does not
    /// hold up a volume change behind it.
    mutating func take(at t: TimeInterval, server: inout ServerGate) -> [ClientMessage] {
        var out: [ClientMessage] = []
        var i = 0
        while i < waiting.count {
            guard passed.mayPass(at: t), server.commands.mayPass(at: t) else { break }
            let m = waiting[i].message
            if CommandKind.changesRoutes(m) {
                guard server.routes.mayPass(at: t) else { i += 1; continue }
                server.routes.passed(at: t)
            }
            passed.passed(at: t); server.commands.passed(at: t)
            out.append(m)
            waiting.remove(at: i)
        }
        return out
    }

    /// A waiting command turned out to change nothing: it is dropped without using any allowance.
    mutating func drop(where unneeded: (ClientMessage) -> Bool) { waiting.removeAll { unneeded($0.message) } }
}

/// Messages from a connection that is not paired: at most 10 a second.
struct UnpairedMeter {
    static let perSecond = 10
    private var recent = RollingLimit(limit: UnpairedMeter.perSecond, window: 1)
    /// False = over the limit: close the connection.
    mutating func count(at t: TimeInterval) -> Bool {
        guard recent.mayPass(at: t) else { return false }
        recent.passed(at: t)
        return true
    }
}

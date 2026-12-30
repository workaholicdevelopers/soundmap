import Foundation
import Network
import dnssd
import Security
import SoundmapProtocol

/// The Mac side of the remote protocol (SPEC section 2): a WebSocket server on port 7655,
/// advertised over Bonjour as `_soundmap._tcp` (TXT v=1, name=<Mac name>).
///
/// - A phone pairs once with a 6-digit code shown on the Mac and gets a token (kept in settings.pairedPhones).
/// - Later connections say `hello` with that token.
/// - Paired phones get `state` (at most 10 per second, on change and after each command) and `levels` (15 Hz).
/// - Icons go out once per app per connection.
/// - WebSocket pings are answered automatically (`autoReplyPing`): the phone pings every 3 s and treats
///   10 s of silence as "Mac asleep".
///
/// Fix round 3 (25 Dec), B1 — what the network may and may not do (the numbers are in `RemoteLimits.swift` and
/// `RemoteLimits.swift`; the pairing lock of that round is gone, see F2 below):
/// - WHAT A PAIRED PHONE PROVES: on every new connection it says `hello` with the token it was given when it was
///   paired (48 hex characters = 192 random bits, one per phone, kept in the iPhone's keychain and in settings.json
///   on the Mac). Nothing else is checked. The connection is plain WebSocket, not encrypted: someone who can read
///   the traffic between the phone and the Mac (same Wi-Fi) can read the token and use it until the phone is removed
///   in Settings. Someone who cannot read that traffic cannot send commands.
/// - A connection that is not paired can do two things, `hello` and `pair`. Every other message from it is answered
///   "Pair this iPhone first." and goes nowhere near the controller.
/// - Paired: at most 5 commands a second per connection reach the controller, the latest wish of a kind wins; route
///   changes at most 6 in 30 s, then one every 5 s; over 50 messages a second for 2 s closes the connection.
///
/// Fix round 4 (26 Dec), F2 — pairing starts at the Mac, and the port is closed when it is not needed:
/// - A code is shown ONLY when the person presses "Pair an iPhone" in Soundmap on the Mac (`startPairing()`): for
///   2 minutes, for at most 5 wrong codes; then pairing is closed and the person can press again. Nothing that
///   arrives over the network can open a pairing window. A `pair` message while no code is showing gets one fixed
///   answer and its connection is closed: no window, no counter, no lock. (The lock of round 3, 10 minutes doubling
///   to 24 hours, is gone with it: the re-tester kept pairing locked for good with ten small messages a day, and a
///   window popped up at every lock end. An old `pairing.json` is never read.)
/// - Soundmap does not listen on the network at all unless (a) the remote is switched on AND at least one phone is
///   paired, or (b) a code is showing (`wantsToListen`, `sync()`). Not listening also means not advertised.
/// - Connections that are not paired: at most 3 per source address and 12 in all (one more closes the oldest of
///   them, so a connection that brings a valid token is never turned away because of them); each must say a valid
///   `hello` or `pair` within 5 s or is closed (while a code is showing, a phone that waits for its person to type
///   the code may wait as long as the code lasts); at most 10 messages a second, at most 64 KB a message.
///   Connections that have not even finished the WebSocket greeting are counted apart: at most 256, each for 2 s
///   (found in the VM under the tester's flood: with 64, a burst of the stranger's connections pushed a real phone
///   out twice in 110 tries before it had finished its greeting).
/// - (F1) A command may only change what the Mac already knows; see `refusal(for:)`.
@MainActor
public final class RemoteServer {
    public let controller: SoundmapController
    /// bundle ID -> base64 PNG (64 px). Set by the app (AppKit lives there).
    public var iconProvider: (String) -> String? = { _ in nil }
    public var macName: String
    /// Bonjour advertising (off in unit tests so nothing is published on the network).
    public var advertise = true
    /// Accept connections over loopback only (unit tests).
    public var loopbackOnly = false
    public var pairingLifetime: TimeInterval = 120
    public var onPaired: ((String) -> Void)?
    /// The code that was showing is gone without a phone having been paired (it ran out, five wrong codes were
    /// typed, the person closed the window). The app's pairing window shows why.
    public var onPairingEnded: ((PairingEnd) -> Void)?
    public enum PairingEnd: Equatable, Sendable { case expired, wrongCodes, cancelled }
    /// F2: a connection that is not paired must say a valid `hello` or `pair` within this long, or it is closed.
    public var unpairedLifetime: TimeInterval = 5
    /// F2: a connection that has not finished the WebSocket greeting within this long is closed.
    public var halfOpenLifetime: TimeInterval = 2
    /// F2: how many connections may be unpaired at one time, from one source address and in all.
    public static let mostUnpairedPerAddress = 3
    public static let mostUnpaired = 12
    /// F2: how many connections that have not finished the WebSocket greeting there may be.
    public static let mostHalfOpen = 256
    /// How many paired connections there may be (ten phones; a phone that reconnects may briefly hold two).
    public static let mostPaired = 20
    /// Wrong codes one code takes before pairing closes.
    public static let wrongCodesPerCode = 5
    public static let mostMessageBytes = 64 * 1024
    /// The clock for the rate limits (seconds, only forward). Tests hand in their own and call `pump()`.
    public var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Every command that reaches the controller (tests count them; nothing else listens).
    public var onApply: ((ClientMessage) -> Void)?
    /// Messages taken off the network so far (tests wait on it).
    public private(set) var messagesReceived = 0
    /// Connections this server closed for breaking a limit, by reason (tests; the log has them too).
    public private(set) var closedFor: [String: Int] = [:]
    /// Tests: listen on this port instead of the one in the settings (0 = any free port).
    public var portOverride: UInt16?

    private var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]
    private var timer: Timer?
    /// wrong codes against the code that is showing now
    private var wrongCodes = 0
    private var ticks = 0
    private var requestedPort: UInt16 = 0
    private var serverGate = ServerGate()
    /// `sync()` has been called: the listener follows the rule "only when needed" from then on (tests that call
    /// `start(port:)` themselves keep it open)
    private var followsTheRule = false
    private var pairingTimeout: DispatchWorkItem?

    final class Client {
        let conn: NWConnection
        var authed = false
        var token: String?
        var device = ""
        var sentIcons = Set<String>()
        var lastStateAt = Date.distantPast
        var lastPlainState: Data?
        var stateScheduled = false
        var zeroLevelsSent = false
        let connectedAt = Date()
        var saidHello = false
        /// B1
        let since: TimeInterval
        /// F2: where it comes from (the caps on unpaired connections are per source address)
        let address: String
        /// F2: the WebSocket greeting is done (until then it is "half open")
        var ready = false
        var readySince: TimeInterval = 0
        var meter = UnpairedMeter()
        var gate = CommandGate()
        /// F1: commands refused because they named something this Mac does not know (30 in a minute close it)
        var refusals = RollingLimit(limit: 30, window: 60)
        var lastRefusalSent: TimeInterval = -.infinity
        init(_ c: NWConnection, since: TimeInterval, address: String) { conn = c; self.since = since; self.address = address }
    }

    /// Round 5: is the remote part of this build at all? The app passes `RemoteFeature.available` (false in this
    /// version); the unit tests pass true. With false this server never listens, never advertises and never shows a
    /// pairing code: `start`, `sync` and `startPairing` do nothing.
    public let available: Bool

    public init(controller: SoundmapController, macName: String? = nil, available: Bool) {
        self.available = available
        self.controller = controller
        self.macName = macName ?? (Host.current().localizedName ?? "Mac")
    }

    // MARK: listening only when it is needed (F2)

    /// Is there a reason to listen on the network right now? (a) the remote is on and a phone is paired, or (b) a
    /// pairing code is showing. On a Mac with the remote on and no phone paired the port is closed.
    public static func shouldListen(remoteOn: Bool, pairedPhones: Int, pairingOpen: Bool) -> Bool {
        pairingOpen || (remoteOn && pairedPhones > 0)
    }
    public var wantsToListen: Bool {
        Self.shouldListen(remoteOn: controller.settings.remoteEnabled, pairedPhones: controller.settings.pairedPhones.count, pairingOpen: pairingOpen)
    }
    /// Opens or closes the port to match `wantsToListen` (and moves it when the port in the settings changed).
    /// The app calls this at start and whenever the remote's settings change; the server calls it itself when a
    /// code starts or stops showing and when the last phone is removed.
    public func sync() {
        guard available else { return }
        followsTheRule = true
        let port = portOverride ?? controller.settings.remotePort
        if wantsToListen {
            if !isRunning || requestedPort != port { start(port: port) }
        } else {
            if isRunning { stop(); Log.info("remote: nothing to listen for (no phone is paired and no code is showing); the port is closed") }
            controller.remote.lastError = nil
        }
    }

    public var isRunning: Bool { listener != nil }
    /// Connections open right now, paired or not.
    public var connectionCount: Int { clients.count }
    /// Of those: the ones that finished the WebSocket greeting and are not paired.
    public var unpairedCount: Int { clients.values.filter { $0.ready && !$0.authed }.count }
    /// The port actually bound (useful when started on port 0).
    public var boundPort: UInt16? { listener?.port?.rawValue }
    /// Round 5: is this Mac advertised on the network by this server right now?
    public var isAdvertising: Bool { listener?.service != nil }

    // MARK: lifecycle

    public func start(port: UInt16) {
        guard available else { return }
        stop()
        requestedPort = port
        controller.remote.macName = macName
        let params = NWParameters.tcp
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = Self.mostMessageBytes
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.allowLocalEndpointReuse = true
        if loopbackOnly { params.requiredInterfaceType = .loopback }
        let l: NWListener
        do {
            l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port) ?? .any)
        } catch {
            controller.remote.running = false
            controller.remote.lastError = "Couldn't open port \(port): \(error.localizedDescription)"
            return
        }
        if advertise {
            var txt = NWTXTRecord()
            txt["v"] = "\(RemoteProtocol.version)"
            txt["name"] = macName
            l.service = NWListener.Service(name: macName, type: RemoteProtocol.bonjourType, domain: nil, txtRecord: txt)
        }
        l.stateUpdateHandler = { [weak self] st in MainActor.assumeIsolated { self?.listenerChanged(st) } }
        l.serviceRegistrationUpdateHandler = { [weak self] change in
            MainActor.assumeIsolated {
                if case .add = change { self?.controller.remote.localNetwork = true; self?.controller.remote.lastError = nil; Log.info("remote: advertised on the local network") }
            }
        }
        l.newConnectionHandler = { [weak self] c in MainActor.assumeIsolated { self?.accept(c) } }
        listener = l
        l.start(queue: .main)
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / RemoteProtocol.maxLevelsRate, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    /// Local Network was refused (or not answered yet): macOS does not tell us when the user allows it, and the
    /// listener only retries on its own after a while, so the onboarding card said "Open System Settings" for some
    /// seconds after Allow. Start the listener again soon (1.5 s, backing off to 30 s) until it is advertised.
    private var deniedRetry: Timer?
    private var deniedRetries = 0
    private func retryAfterDenied() {
        guard deniedRetry == nil else { return }
        let wait = min(30, 1.5 * pow(1.5, Double(min(deniedRetries, 10))))
        deniedRetries += 1
        deniedRetry = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.deniedRetry = nil
                guard self.listener != nil, self.controller.remote.localNetwork != true else { return }
                Log.info("remote: Local Network not allowed yet; trying again")
                let retries = self.deniedRetries
                self.start(port: self.requestedPort)
                self.deniedRetries = retries
            }
        }
    }

    public func stop() {
        deniedRetry?.invalidate(); deniedRetry = nil; deniedRetries = 0
        timer?.invalidate(); timer = nil
        for c in clients.values { c.conn.cancel() }
        clients = [:]
        listener?.cancel(); listener = nil
        controller.remote.running = false
        controller.remote.connected = []
    }

    private func listenerChanged(_ st: NWListener.State) {
        switch st {
        case .ready:
            controller.remote.running = true
            controller.remote.port = boundPort ?? requestedPort
            controller.remote.lastError = nil
            Log.info("remote: listening on \(boundPort ?? 0)")
        case .failed(let e):
            controller.remote.running = false
            if case .posix(let code) = e, code == .EADDRINUSE {
                controller.remote.lastError = "Port \(requestedPort) is used by another app. Pick another port in Settings."
            } else {
                controller.remote.lastError = "The remote stopped: \(e.localizedDescription)"
            }
            Log.info("remote: listener failed \(e)")
            listener?.cancel(); listener = nil
        case .waiting(let e):
            if case .dns(let code) = e, code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) {
                controller.remote.localNetwork = false
                controller.remote.lastError = "macOS blocks Local Network for Soundmap, so your iPhone can't find this Mac. Turn it on in System Settings › Privacy & Security › Local Network."
                retryAfterDenied()
            } else {
                controller.remote.lastError = "Waiting for the network: \(e.localizedDescription)"
            }
        case .cancelled:
            controller.remote.running = false
        default: break
        }
    }

    // MARK: pairing

    /// "Pair an iPhone", pressed by the person at the Mac: shows a fresh 6-digit code for `pairingLifetime` seconds
    /// and opens the port for that time if it is closed. The ONLY way a code comes to be shown.
    @discardableResult
    public func startPairing() -> String {
        guard available else { return "" }
        var n: UInt32 = 0
        _ = SecRandomCopyBytes(kSecRandomDefault, 4, &n)
        let code = String(format: "%06u", n % 1_000_000)
        controller.remote.pairingCode = code
        controller.remote.pairingExpires = controller.now().addingTimeInterval(pairingLifetime)
        wrongCodes = 0
        // the code runs out by itself, also when the port could not be opened (the listener's own timer may not run)
        pairingTimeout?.cancel()
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { if let self, self.controller.remote.pairingCode == code { self.endPairing(.expired) } }
        }
        pairingTimeout = w
        DispatchQueue.main.asyncAfter(deadline: .now() + pairingLifetime + 0.5, execute: w)
        if followsTheRule { sync() }
        return code
    }

    /// The person closed the pairing window.
    public func cancelPairing() { endPairing(.cancelled) }

    /// The code goes away. `why` nil = a phone was paired with it.
    private func endPairing(_ why: PairingEnd?) {
        let was = controller.remote.pairingCode != nil
        controller.remote.pairingCode = nil
        controller.remote.pairingExpires = nil
        pairingTimeout?.cancel(); pairingTimeout = nil
        if was, let why { onPairingEnded?(why) }
        // (connections that only waited for the code are closed by the next tick, once their 5 s are over; when
        // nothing is left to listen for, the port closes right here and they go with it)
        if followsTheRule { sync() }
    }

    /// A code is showing and has not run out.
    public var pairingOpen: Bool {
        guard controller.remote.pairingCode != nil, let e = controller.remote.pairingExpires else { return false }
        return controller.now() < e
    }

    private static func newToken() -> String {
        var b = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        return b.map { String(format: "%02x", $0) }.joined()
    }

    /// Compares two codes without stopping at the first different character.
    private static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var d: UInt8 = 0
        for i in x.indices { d |= x[i] ^ y[i] }
        return d == 0
    }

    /// What a phone is told when it asks to pair while no code is showing (the one fixed answer), and when its token
    /// is not known.
    public static let pairAtTheMacLine = "Pairing starts on the Mac: open Soundmap's Settings there, press Pair an iPhone, and type the code it shows."
    public static let notPairedLine = "This iPhone isn't paired with this Mac. On the Mac, open Soundmap's Settings, press Pair an iPhone, and type the code it shows."

    // MARK: connections

    /// The source address of a connection ("192.0.2.20"; the port and the interface are left out).
    static func address(of e: NWEndpoint) -> String {
        guard case let .hostPort(host, _) = e else { return "\(e)" }
        let text = "\(host)"
        return text.split(separator: "%").first.map(String.init) ?? text
    }

    private func accept(_ c: NWConnection) {
        // F2: a new connection is always taken in (it may be a paired phone; that is only known once it has said
        // hello), and the caps are kept by closing the oldest of those that have not got anywhere:
        // first among the ones that have not even finished the WebSocket greeting (at most 256) …
        let half = clients.values.filter { !$0.ready && !$0.authed }.sorted { $0.since < $1.since }
        if half.count >= Self.mostHalfOpen, let oldest = half.first { close(oldest, why: "more than \(Self.mostHalfOpen) connections without a greeting") }
        let client = Client(c, since: uptime(), address: Self.address(of: c.endpoint))
        let id = ObjectIdentifier(client)
        clients[id] = client
        c.stateUpdateHandler = { [weak self, weak client] st in
            MainActor.assumeIsolated {
                switch st {
                case .ready: if let self, let client { self.greeted(client) }
                case .failed, .cancelled: self?.drop(id)
                default: break
                }
            }
        }
        c.start(queue: .main)
        receive(client)
    }

    /// The WebSocket greeting is done: from here on it is an unpaired connection until it says a valid hello.
    /// … and then among the unpaired ones: at most 3 from one source address, at most 12 in all.
    private func greeted(_ client: Client) {
        guard clients[ObjectIdentifier(client)] != nil, !client.ready else { return }
        client.ready = true
        client.readySince = uptime()
        let unpaired = clients.values.filter { $0.ready && !$0.authed }.sorted { $0.readySince < $1.readySince }
        let mine = unpaired.filter { $0.address == client.address }
        if mine.count > Self.mostUnpairedPerAddress, let oldest = mine.first {
            close(oldest, why: "more than \(Self.mostUnpairedPerAddress) unpaired connections from one address")
        } else if unpaired.count > Self.mostUnpaired, let oldest = unpaired.first {
            close(oldest, why: "more than \(Self.mostUnpaired) unpaired connections")
        }
    }

    /// Builder A, round 3 (E5, found in the VM with the tester's `remote_attack.py flip`): a paired phone's last
    /// wishes were still waiting for their turn when its connection closed, and went with it: the Mac stayed on the
    /// wish before the last. A paired connection that goes away leaves its waiting wishes here; they are carried
    /// out at the same pace, through the same limits. (A connection THIS server closed for breaking a limit leaves
    /// nothing.)
    private var leftBehind: [Client] = []

    private func drop(_ id: ObjectIdentifier) {
        guard let c = clients.removeValue(forKey: id) else { return }
        c.conn.cancel()
        if c.authed, c.gate.hasWaiting {
            leftBehind.append(c)
            if leftBehind.count > 8 { leftBehind.removeFirst(leftBehind.count - 8) }
        }
        updateConnected()
    }

    private func note(_ why: String) {
        closedFor[why, default: 0] += 1
        Log.info("remote: connection closed: \(why)")
    }

    /// B1: this server ends a connection (a limit was broken). `saying` is sent first, if there is something to say.
    private func close(_ client: Client, why: String, saying: ServerMessage? = nil) {
        let id = ObjectIdentifier(client)
        guard clients.removeValue(forKey: id) != nil else { return }
        note(why)
        updateConnected()
        let conn = client.conn
        if let saying, let data = try? RemoteCodec.encode(saying) {
            let meta = NWProtocolWebSocket.Metadata(opcode: .text)
            let ctx = NWConnection.ContentContext(identifier: "soundmap", metadata: [meta])
            conn.send(content: data, contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
            // the answer may never be taken (a peer that only sends): the connection goes all the same
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { conn.cancel() }
        } else {
            conn.cancel()
        }
    }

    private func updateConnected() {
        controller.remote.connected = clients.values.filter(\.authed).map(\.device).sorted()
    }

    private func receive(_ client: Client) {
        client.conn.receiveMessage { [weak self] data, ctx, _, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                let id = ObjectIdentifier(client)
                if error != nil { self.drop(id); return }
                if let meta = ctx?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata,
                   meta.opcode == .close {
                    self.drop(id); return
                }
                // a connection this server has closed gets no more say, whatever is still on its way in
                guard self.clients[id] != nil else { return }
                if let data, !data.isEmpty { self.handle(data, from: client) }
                if self.clients[id] != nil { self.receive(client) }
            }
        }
    }

    private func send(_ m: ServerMessage, to client: Client) {
        guard let data = try? RemoteCodec.encode(m) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "soundmap", metadata: [meta])
        client.conn.send(content: data, contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in })
    }

    // MARK: messages

    func handle(_ data: Data, from client: Client) {
        messagesReceived += 1
        let t = uptime()
        guard data.count <= Self.mostMessageBytes else { close(client, why: "message over 64 KB"); return }
        if client.authed {
            // B1: over 50 messages a second for 2 seconds is not a phone
            guard client.gate.count(at: t) else { close(client, why: "flood from a paired connection"); return }
        } else {
            // B1: at most 10 messages a second from a connection that is not paired
            guard client.meter.count(at: t) else { close(client, why: "over \(UnpairedMeter.perSecond) messages a second, not paired"); return }
        }
        guard let msg = try? RemoteCodec.decodeClient(data) else {
            if !client.authed { send(.denied(reason: "Soundmap didn't understand that message."), to: client) }
            return
        }
        switch msg {
        case let .hello(v, token):
            guard !client.authed else { return }
            client.saidHello = true
            guard v == RemoteProtocol.version else {
                close(client, why: "another protocol version", saying: .denied(reason: "This version of Soundmap Remote doesn't match Soundmap on the Mac. Update both.")); return
            }
            // (a token is never shorter than this; an empty or made-up short one is nobody's, whatever the file says)
            guard token.count >= SoundmapSettings.minTokenLength, token.utf8.count <= SettingsLimits.remoteTextBytes,
                  let name = controller.settings.pairedPhones[token] else {
                // F2: nothing on the Mac's screen changes. While a code is showing the phone may stay and send it;
                // otherwise this connection has nothing more to do here.
                let reply = ServerMessage.denied(reason: Self.notPairedLine)
                if pairingOpen { send(reply, to: client) } else { close(client, why: "hello with a token this Mac does not know", saying: reply) }
                return
            }
            client.authed = true; client.token = token; client.device = name
            // (never more than a handful of paired connections: a phone that reconnects takes the oldest one's place)
            let paired = clients.values.filter(\.authed).sorted { $0.since < $1.since }
            if paired.count > Self.mostPaired, let oldest = paired.first(where: { $0 !== client }) { close(oldest, why: "more than \(Self.mostPaired) paired connections") }
            updateConnected()
            sendState(client)

        case let .pair(code, device):
            guard !client.authed else { return }
            // F2: pairing starts at the Mac. No code is showing: one fixed answer, and that is all. No window opens,
            // nothing is counted, nothing is locked.
            guard pairingOpen else {
                close(client, why: "pair while no code is showing", saying: .denied(reason: Self.pairAtTheMacLine))
                return
            }
            guard code.utf8.count <= 16, Self.same(code, controller.remote.pairingCode ?? "") else {
                wrongCodes += 1
                if wrongCodes >= Self.wrongCodesPerCode {
                    // this code has had its five guesses: pairing closes; the person can press Pair an iPhone again
                    Log.error("remote: \(Self.wrongCodesPerCode) wrong pairing codes; the code is withdrawn")
                    close(client, why: "\(Self.wrongCodesPerCode) wrong codes", saying: .denied(reason: "Too many wrong codes. Press Pair an iPhone on the Mac again for a new code."))
                    endPairing(.wrongCodes)
                } else {
                    send(.denied(reason: "That code doesn't match. Check the code on the Mac."), to: client)
                }
                return
            }
            // F1: a name is taken as it is or not at all (at most 128 bytes), and there is room for 10 phones
            guard device.utf8.count <= SettingsLimits.remoteTextBytes else {
                send(.denied(reason: "This iPhone's name is too long for Soundmap. Shorten it in Settings › General › About on the iPhone and try again."), to: client); return
            }
            guard controller.settings.pairedPhones.count < SettingsLimits.pairedPhones else {
                send(.denied(reason: "Ten iPhones are already paired with this Mac. Remove one in Soundmap's Settings on the Mac first."), to: client); return
            }
            let token = Self.newToken()
            let name = device.isEmpty ? "iPhone" : device
            controller.settings.pairedPhones[token] = name
            controller.saveNow()
            client.authed = true; client.token = token; client.device = name
            endPairing(nil)
            updateConnected()
            controller.addHistory("**\(name)** is now paired as a remote.", .info)
            send(.paired(token: token), to: client)
            sendState(client)
            onPaired?(name)

        default:
            // Everything else needs a paired connection: from anyone else it is refused here and goes no further.
            guard client.authed else { send(.denied(reason: "Pair this iPhone first."), to: client); return }
            // Round 4 (F1): a command may only CHANGE what this Mac already knows. One that names an app, an output or
            // a scene the Mac does not know, or carries a text that is too long, is refused here: nothing is stored,
            // nothing waits, nothing reaches the controller. One plain answer a second at most; a connection that
            // keeps sending such commands is not a phone and is closed.
            if let why = refusal(for: msg) {
                commandsRefused += 1
                guard client.refusals.mayPass(at: t) else { close(client, why: "too many commands for things this Mac does not know"); return }
                client.refusals.passed(at: t)
                if t - client.lastRefusalSent >= 1 {
                    client.lastRefusalSent = t
                    send(.refused(reason: why), to: client)
                    scheduleState(client)
                }
                return
            }
            // B1: the command waits its turn (5 a second, the latest wish of a kind wins) instead of going straight in
            client.gate.add(msg)
            pump(client)
        }
    }

    /// Round 4 (F1): why a command is not carried out (nil = it may be). A phone can change an app that runs or is
    /// already in the settings, send it to outputs that exist, and pick a scene that exists; every identifier it
    /// sends is at most 128 bytes long. It can never make the Mac remember something new.
    public func refusal(for msg: ClientMessage) -> String? {
        let c = controller
        let most = SettingsLimits.remoteTextBytes
        func app(_ b: String) -> String? {
            guard SettingsLimits.isID(b, max: most) else { return Self.refusedTooLong }
            guard c.settings.apps[b] != nil || c.apps.contains(where: { $0.bundleID == b }) else { return Self.refusedUnknownApp }
            return nil
        }
        switch msg {
        case .setMaster, .setMasterMute, .hello, .pair: return nil
        case let .setAppVolume(b, _): return app(b)
        case let .setAppMute(b, _): return app(b)
        case let .setAppOutputs(b, outs):
            if let no = app(b) { return no }
            guard outs.count <= SettingsLimits.outputsPerApp else { return Self.refusedTooManyOutputs }
            guard outs.allSatisfy({ SettingsLimits.isID($0, max: most) }) else { return Self.refusedTooLong }
            // (an output that went away a moment ago is left out, as before; a list with nothing known in it is refused)
            if !outs.isEmpty {
                let known = Set(c.outputDevices.map(\.uid))
                guard outs.contains(where: { known.contains($0) }) else { return Self.refusedUnknownOutput }
            }
            return nil
        case let .activateScene(id):
            guard SettingsLimits.isID(id, max: most) else { return Self.refusedTooLong }
            return c.settings.scenes.contains(where: { $0.id == id }) ? nil : Self.refusedUnknownScene
        }
    }
    public static let refusedUnknownApp = "Soundmap on the Mac does not know that app, so nothing was changed."
    public static let refusedUnknownOutput = "That speaker is not on this Mac right now, so nothing was changed."
    public static let refusedUnknownScene = "That scene is not on this Mac, so nothing was changed."
    public static let refusedTooLong = "That name is too long, so nothing was changed."
    public static let refusedTooManyOutputs = "An app can play on at most 16 speakers at once, so nothing was changed."
    /// Commands refused so far (tests and the VM proofs read it).
    public private(set) var commandsRefused = 0

    /// B1: hands the commands that may go now to the controller. Called when one arrives and 15 times a second.
    public func pump() {
        for c in clients.values where c.authed && c.gate.hasWaiting { pump(c) }
        guard !leftBehind.isEmpty else { return }
        for c in leftBehind where c.gate.hasWaiting { pump(c) }
        leftBehind.removeAll { !$0.gate.hasWaiting }
    }

    private func pump(_ client: Client) {
        // a wish that changes nothing (the outputs are already those) is dropped without using any allowance
        client.gate.drop { [controller] m in
            if case let .setAppOutputs(b, outs) = m {
                let known = Set(controller.outputDevices.map(\.uid))
                return controller.settings.app(b).outputs == outs.filter { known.contains($0) }
            }
            return false
        }
        let ready = client.gate.take(at: uptime(), server: &serverGate)
        guard !ready.isEmpty else { return }
        for m in ready { apply(m); onApply?(m) }
        for c in clients.values where c.authed { scheduleState(c) }
    }

    private func apply(_ msg: ClientMessage) {
        let c = controller
        // (F1: what waited for its turn is looked at again: the app may have gone meanwhile)
        guard refusal(for: msg) == nil else { commandsRefused += 1; return }
        switch msg {
        case let .setMaster(v): c.setMasterMuted(false); c.setMaster(Safe.number(v, in: 0...1, or: c.settings.masterVolume))
        case let .setMasterMute(m): c.setMasterMuted(m)
        case let .setAppVolume(b, v): c.setVolume(b, Safe.number(v, in: 0...4, or: c.settings.app(b).volume))
        case let .setAppMute(b, m): c.setMuted(b, m)
        case let .setAppOutputs(b, outs):
            let known = Set(c.outputDevices.map(\.uid))
            c.setOutputs(b, outs.filter { known.contains($0) })
        case let .activateScene(id):
            if c.settings.scenes.contains(where: { $0.id == id }) { c.activateScene(id, reason: "from the iPhone") }
        case .hello, .pair: break
        }
    }

    // MARK: state

    private func scheduleState(_ client: Client) {
        let gap = Date().timeIntervalSince(client.lastStateAt)
        let minGap = 1.0 / RemoteProtocol.maxStateRate
        if gap >= minGap { sendState(client); return }
        guard !client.stateScheduled else { return }
        client.stateScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + (minGap - gap)) { [weak self, weak client] in
            MainActor.assumeIsolated {
                guard let self, let client, self.clients[ObjectIdentifier(client)] != nil else { return }
                client.stateScheduled = false
                self.sendState(client)
            }
        }
    }

    private func sendState(_ client: Client) {
        var s = buildState()
        client.lastPlainState = try? RemoteCodec.encode(.state(s))
        for i in s.apps.indices where !client.sentIcons.contains(s.apps[i].bundleId) {
            if let icon = iconProvider(s.apps[i].bundleId) { s.apps[i].icon = icon }
            client.sentIcons.insert(s.apps[i].bundleId)
        }
        client.lastStateAt = Date()
        send(.state(s), to: client)
    }

    /// The state without icons.
    public func buildState() -> RemoteState {
        let c = controller
        let main = c.mainOutputUID
        let rows = remoteApps()
        let used = Set(rows.flatMap(\.outputs))
        let master = RemoteMaster(volume: c.settings.masterVolume, muted: c.settings.masterMuted,
                                  deviceUID: main ?? "", deviceName: main.map(c.deviceName) ?? "No output",
                                  via: main.map { c.deviceSubtitle($0, short: true) } ?? "")
        let devices = c.outputDevices.map {
            RemoteDevice(uid: $0.uid, name: c.deviceName($0.uid), kind: Self.kindString(c.kind(of: $0)),
                         active: $0.uid == main || used.contains($0.uid))
        }
        let apps = rows.map {
            RemoteApp(bundleId: $0.bundleID, name: $0.name, icon: nil, volume: $0.volume, muted: $0.muted, outputs: $0.outputs, playing: $0.playing)
        }
        let scenes = c.settings.scenes.map { RemoteScene(id: $0.id, name: $0.name, subtitle: $0.subtitle) }
        return RemoteState(mac: macName, master: master, devices: devices, apps: apps, scenes: scenes,
                           activeScene: c.settings.activeSceneID, doctor: RemoteDoctor(ok: c.doctor.ok, summary: c.doctor.summary))
    }

    /// Apps playing now (or a moment ago), plus running apps the user muted or changed, so the phone can undo that.
    private func remoteApps() -> [AppRow] {
        let c = controller
        var rows = c.playingApps
        let seen = Set(rows.map(\.bundleID))
        let r = c.router
        for a in c.apps where !seen.contains(a.bundleID) {
            let s = c.settings.app(a.bundleID)
            if s.muted || abs(s.volume - 1) > 0.001 { rows.append(c.row(for: a, router: r)) }
        }
        return rows
    }

    static func kindString(_ k: DeviceKind) -> String {
        switch k {
        case .screen: return "screen"
        case .tv: return "tv"
        case .usb, .other: return "usb"
        case .bluetooth: return "bluetooth"
        case .builtin: return "builtin"
        case .virtual, .aggregate: return "virtual"
        case .airplay: return "airplay"
        }
    }

    // MARK: timer

    private func tick() {
        ticks += 1
        if controller.remote.pairingCode != nil, !pairingOpen { endPairing(.expired) }
        // F2: nothing left to listen for (the last phone was removed, the remote was switched off): the port closes
        if followsTheRule, !wantsToListen { sync(); return }
        let up = uptime()
        // F2: a connection without a WebSocket greeting after 2 s, and one without a valid hello or pair after 5 s,
        // is closed. (While a code is showing, a phone waits for its person to type it: it may wait as long as the
        // code lasts; when the code goes, `endPairing` closes what waited.)
        for c in clients.values where !c.authed {
            if !c.ready { if up - c.since >= halfOpenLifetime { close(c, why: "no WebSocket greeting in time") } }
            else if !pairingOpen, up - c.readySince >= unpairedLifetime { close(c, why: "not paired in time") }
        }
        // B1: commands that had to wait their turn
        pump()
        let authed = clients.values.filter(\.authed)
        guard !authed.isEmpty else { return }

        // A phone removed in Settings is disconnected.
        for c in authed where c.token.map({ controller.settings.pairedPhones[$0] == nil }) ?? true {
            send(.denied(reason: "This iPhone was removed on the Mac."), to: c)
            let id = ObjectIdentifier(c)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in MainActor.assumeIsolated { self?.drop(id) } }
            c.authed = false
        }

        // Levels, 15 Hz (one all-zero message when sound stops, then quiet until something plays).
        let lv = controller.levels
        var apps: [String: [Double]] = [:]
        for (k, v) in lv.apps where v.count >= 2 { apps[k] = [Double(v[0]), Double(v[1])] }
        let master = lv.master.count >= 2 ? [Double(lv.master[0]), Double(lv.master[1])] : [0, 0]
        let silent = apps.values.allSatisfy { $0[0] < 0.001 && $0[1] < 0.001 } && master[0] < 0.001 && master[1] < 0.001
        for c in authed where c.authed {
            if silent && c.zeroLevelsSent { continue }
            c.zeroLevelsSent = silent
            send(.levels(RemoteLevels(apps: apps, master: master)), to: c)
        }

        // State on change, checked ~3 times a second.
        if ticks % 5 == 0 {
            let plain = try? RemoteCodec.encode(.state(buildState()))
            for c in authed where c.authed && c.lastPlainState != plain { scheduleState(c) }
        }
    }
}

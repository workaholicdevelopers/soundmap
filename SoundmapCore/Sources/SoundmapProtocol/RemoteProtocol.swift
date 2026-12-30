// Soundmap remote protocol, version 1 (SPEC section 2).
//
// Transport: WebSocket over TCP. The Mac listens on port 7655 (configurable) and advertises
// Bonjour `_soundmap._tcp` with TXT `v=1` and `name=<Mac name>`.
// Every message is one JSON object with a `"t"` (type) field. Volumes are 0.0–4.0 (1.0 = 100 %).
//
// Swift API, shared by the Mac server and the iPhone app:
//   - `ClientMessage`  phone -> Mac (hello, pair, and the six commands)
//   - `ServerMessage`  Mac -> phone (paired, denied, state, levels)
//   - `RemoteCodec`    encode / decode helpers for both directions
// Both enums are Codable in both directions, so either side can encode and decode them.

import Foundation

public enum RemoteProtocol {
    public static let version = 1
    public static let defaultPort: UInt16 = 7655
    public static let bonjourType = "_soundmap._tcp"
    /// Maximum rate of `levels` messages (Hz).
    public static let maxLevelsRate: Double = 15
    /// Maximum rate of `state` answers after commands (per second).
    public static let maxStateRate: Double = 10
}

// MARK: - State payload

public struct RemoteMaster: Codable, Equatable, Sendable {
    public var volume: Double
    public var muted: Bool
    public var deviceUID: String
    public var deviceName: String
    public var via: String
    public init(volume: Double, muted: Bool, deviceUID: String, deviceName: String, via: String) {
        self.volume = volume; self.muted = muted; self.deviceUID = deviceUID; self.deviceName = deviceName; self.via = via
    }
}

public struct RemoteDevice: Codable, Equatable, Sendable {
    /// One of: screen, tv, usb, bluetooth, builtin, virtual, airplay
    public var uid: String
    public var name: String
    public var kind: String
    public var active: Bool
    public init(uid: String, name: String, kind: String, active: Bool) {
        self.uid = uid; self.name = name; self.kind = kind; self.active = active
    }
}

public struct RemoteApp: Codable, Equatable, Sendable {
    public var bundleId: String
    public var name: String
    /// Base64 PNG, 64 px. Sent once per app per connection; `nil` (absent) afterwards.
    public var icon: String?
    public var volume: Double
    public var muted: Bool
    public var outputs: [String]
    public var playing: Bool
    public init(bundleId: String, name: String, icon: String?, volume: Double, muted: Bool, outputs: [String], playing: Bool) {
        self.bundleId = bundleId; self.name = name; self.icon = icon; self.volume = volume
        self.muted = muted; self.outputs = outputs; self.playing = playing
    }
}

public struct RemoteScene: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var subtitle: String
    public init(id: String, name: String, subtitle: String) { self.id = id; self.name = name; self.subtitle = subtitle }
}

public struct RemoteDoctor: Codable, Equatable, Sendable {
    public var ok: Bool
    public var summary: String
    public init(ok: Bool, summary: String) { self.ok = ok; self.summary = summary }
}

public struct RemoteState: Codable, Equatable, Sendable {
    public var mac: String
    public var master: RemoteMaster
    public var devices: [RemoteDevice]
    public var apps: [RemoteApp]
    public var scenes: [RemoteScene]
    public var activeScene: String?
    public var doctor: RemoteDoctor
    public init(mac: String, master: RemoteMaster, devices: [RemoteDevice], apps: [RemoteApp],
                scenes: [RemoteScene], activeScene: String?, doctor: RemoteDoctor) {
        self.mac = mac; self.master = master; self.devices = devices; self.apps = apps
        self.scenes = scenes; self.activeScene = activeScene; self.doctor = doctor
    }
}

public struct RemoteLevels: Codable, Equatable, Sendable {
    /// bundleId -> [left, right], each 0...1
    public var apps: [String: [Double]]
    public var master: [Double]
    public init(apps: [String: [Double]], master: [Double]) { self.apps = apps; self.master = master }
}

// MARK: - Messages

/// Phone -> Mac
public enum ClientMessage: Equatable, Sendable {
    case hello(v: Int, token: String)
    case pair(code: String, device: String)
    case setMaster(volume: Double)
    case setMasterMute(muted: Bool)
    case setAppVolume(bundleId: String, volume: Double)
    case setAppMute(bundleId: String, muted: Bool)
    case setAppOutputs(bundleId: String, outputs: [String])
    case activateScene(id: String)
}

/// Mac -> Phone
public enum ServerMessage: Equatable, Sendable {
    case paired(token: String)
    case denied(reason: String)
    /// Fix round 4 (F1): ONE command of a paired phone was not carried out (it named an app, an output or a scene
    /// this Mac does not know, or a text that is too long). The phone stays paired and connected; a fresh `state`
    /// follows. (`denied` is about pairing: the iPhone app forgets its token when it gets one after `hello`.
    /// Phones that do not know `refused` ignore it.)
    case refused(reason: String)
    case state(RemoteState)
    case levels(RemoteLevels)
}

public enum RemoteProtocolError: Error, Equatable, Sendable {
    case missingType
    case unknownType(String)
}

private enum MsgKeys: String, CodingKey {
    case t, v, token, code, device, volume, muted, bundleId, outputs, id, reason
    case mac, master, devices, apps, scenes, activeScene, doctor
}

extension ClientMessage: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: MsgKeys.self)
        guard let t = try c.decodeIfPresent(String.self, forKey: .t) else { throw RemoteProtocolError.missingType }
        switch t {
        case "hello": self = .hello(v: try c.decodeIfPresent(Int.self, forKey: .v) ?? 1, token: try c.decode(String.self, forKey: .token))
        case "pair": self = .pair(code: try c.decode(String.self, forKey: .code), device: try c.decodeIfPresent(String.self, forKey: .device) ?? "iPhone")
        case "setMaster": self = .setMaster(volume: try c.decode(Double.self, forKey: .volume))
        case "setMasterMute": self = .setMasterMute(muted: try c.decode(Bool.self, forKey: .muted))
        case "setAppVolume": self = .setAppVolume(bundleId: try c.decode(String.self, forKey: .bundleId), volume: try c.decode(Double.self, forKey: .volume))
        case "setAppMute": self = .setAppMute(bundleId: try c.decode(String.self, forKey: .bundleId), muted: try c.decode(Bool.self, forKey: .muted))
        case "setAppOutputs": self = .setAppOutputs(bundleId: try c.decode(String.self, forKey: .bundleId), outputs: try c.decode([String].self, forKey: .outputs))
        case "activateScene": self = .activateScene(id: try c.decode(String.self, forKey: .id))
        default: throw RemoteProtocolError.unknownType(t)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: MsgKeys.self)
        switch self {
        case let .hello(v, token): try c.encode("hello", forKey: .t); try c.encode(v, forKey: .v); try c.encode(token, forKey: .token)
        case let .pair(code, device): try c.encode("pair", forKey: .t); try c.encode(code, forKey: .code); try c.encode(device, forKey: .device)
        case let .setMaster(volume): try c.encode("setMaster", forKey: .t); try c.encode(volume, forKey: .volume)
        case let .setMasterMute(muted): try c.encode("setMasterMute", forKey: .t); try c.encode(muted, forKey: .muted)
        case let .setAppVolume(b, v): try c.encode("setAppVolume", forKey: .t); try c.encode(b, forKey: .bundleId); try c.encode(v, forKey: .volume)
        case let .setAppMute(b, m): try c.encode("setAppMute", forKey: .t); try c.encode(b, forKey: .bundleId); try c.encode(m, forKey: .muted)
        case let .setAppOutputs(b, o): try c.encode("setAppOutputs", forKey: .t); try c.encode(b, forKey: .bundleId); try c.encode(o, forKey: .outputs)
        case let .activateScene(id): try c.encode("activateScene", forKey: .t); try c.encode(id, forKey: .id)
        }
    }
}

extension ServerMessage: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: MsgKeys.self)
        guard let t = try c.decodeIfPresent(String.self, forKey: .t) else { throw RemoteProtocolError.missingType }
        switch t {
        case "paired": self = .paired(token: try c.decode(String.self, forKey: .token))
        case "denied": self = .denied(reason: try c.decodeIfPresent(String.self, forKey: .reason) ?? "")
        case "refused": self = .refused(reason: try c.decodeIfPresent(String.self, forKey: .reason) ?? "")
        case "state":
            self = .state(RemoteState(
                mac: try c.decode(String.self, forKey: .mac),
                master: try c.decode(RemoteMaster.self, forKey: .master),
                devices: try c.decodeIfPresent([RemoteDevice].self, forKey: .devices) ?? [],
                apps: try c.decodeIfPresent([RemoteApp].self, forKey: .apps) ?? [],
                scenes: try c.decodeIfPresent([RemoteScene].self, forKey: .scenes) ?? [],
                activeScene: try c.decodeIfPresent(String.self, forKey: .activeScene),
                doctor: try c.decode(RemoteDoctor.self, forKey: .doctor)))
        case "levels":
            self = .levels(RemoteLevels(apps: try c.decodeIfPresent([String: [Double]].self, forKey: .apps) ?? [:],
                                        master: try c.decodeIfPresent([Double].self, forKey: .master) ?? [0, 0]))
        default: throw RemoteProtocolError.unknownType(t)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: MsgKeys.self)
        switch self {
        case let .paired(token): try c.encode("paired", forKey: .t); try c.encode(token, forKey: .token)
        case let .denied(reason): try c.encode("denied", forKey: .t); try c.encode(reason, forKey: .reason)
        case let .refused(reason): try c.encode("refused", forKey: .t); try c.encode(reason, forKey: .reason)
        case let .state(s):
            try c.encode("state", forKey: .t)
            try c.encode(s.mac, forKey: .mac)
            try c.encode(s.master, forKey: .master)
            try c.encode(s.devices, forKey: .devices)
            try c.encode(s.apps, forKey: .apps)
            try c.encode(s.scenes, forKey: .scenes)
            if let a = s.activeScene { try c.encode(a, forKey: .activeScene) } else { try c.encodeNil(forKey: .activeScene) }
            try c.encode(s.doctor, forKey: .doctor)
        case let .levels(l):
            try c.encode("levels", forKey: .t)
            try c.encode(l.apps, forKey: .apps)
            try c.encode(l.master, forKey: .master)
        }
    }
}

public enum RemoteCodec {
    public static func encode(_ m: ServerMessage) throws -> Data { try encoder.encode(m) }
    public static func encode(_ m: ClientMessage) throws -> Data { try encoder.encode(m) }
    public static func decodeServer(_ d: Data) throws -> ServerMessage { try JSONDecoder().decode(ServerMessage.self, from: d) }
    public static func decodeClient(_ d: Data) throws -> ClientMessage { try JSONDecoder().decode(ClientMessage.self, from: d) }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }
}

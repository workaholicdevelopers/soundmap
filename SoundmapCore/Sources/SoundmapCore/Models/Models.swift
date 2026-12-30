import Foundation

public typealias AudioObjectIDValue = UInt32

// MARK: - Devices

public enum DeviceKind: String, Codable, CaseIterable, Sendable {
    case screen, tv, usb, bluetooth, builtin, virtual, airplay, aggregate, other

    public var label: String {
        switch self {
        case .screen: return "Screen"
        case .tv: return "TV"
        case .usb: return "USB"
        case .bluetooth: return "Bluetooth"
        case .builtin: return "Built-in"
        case .virtual: return "Virtual"
        case .airplay: return "AirPlay"
        case .aggregate: return "Aggregate"
        case .other: return "Other"
        }
    }

    /// Kind string of the remote protocol (screen|tv|usb|bluetooth|builtin|virtual|airplay).
    public var protocolKind: String {
        switch self {
        case .aggregate, .other: return "virtual"
        default: return rawValue
        }
    }
}

public enum TransportType: String, Codable, Sendable {
    case hdmi, displayPort, usb, bluetooth, bluetoothLE, builtIn, virtual, airPlay, aggregate, thunderbolt, pci, firewire, unknown

    public var isScreenLink: Bool { self == .hdmi || self == .displayPort }
    public var label: String {
        switch self {
        case .hdmi: return "HDMI"
        case .displayPort: return "DisplayPort"
        case .usb: return "USB"
        case .bluetooth, .bluetoothLE: return "Bluetooth"
        case .builtIn: return "Built-in"
        case .virtual: return "Virtual"
        case .airPlay: return "AirPlay"
        case .aggregate: return "Aggregate"
        case .thunderbolt: return "Thunderbolt"
        case .pci: return "PCI"
        case .firewire: return "FireWire"
        case .unknown: return "Audio"
        }
    }
}

/// One Core Audio device as discovered (no user naming applied).
public struct AudioDevice: Codable, Hashable, Identifiable, Sendable {
    public var id: AudioObjectIDValue
    public var uid: String
    public var name: String
    public var manufacturer: String
    public var transport: TransportType
    public var outputChannels: Int
    public var inputChannels: Int
    public var sampleRate: Double
    public var hasHardwareVolume: Bool
    public var isAlive: Bool
    public var isHidden: Bool
    /// A Multi-Output Device (a stacked aggregate: every sub-device plays the same sound).
    public var isMultiOutput: Bool?
    /// v2: the built-in output currently plays on its headphone jack (data source 'hdpn')
    public var headphoneJack: Bool?

    /// v2: looks like headphones (Soundmap Space renders binaural only for these). The user can override per device.
    public var looksLikeHeadphones: Bool { looksLikeHeadphones(bluetoothMinorType: nil) }

    /// Fix round v2-1 (M5): speakers never get binaural. In order: the jack, the Bluetooth class of device as macOS
    /// reports it (system_profiler's minor type: "Headphones", "Headset", "Loudspeaker", "Portable Audio", ...), the
    /// name (known speakers first, then known headphones), and otherwise **not** headphones: a Bluetooth speaker with an
    /// unknown name plays plain stereo until its class is read or the person says it's headphones.
    public func looksLikeHeadphones(bluetoothMinorType minor: String?) -> Bool {
        if headphoneJack == true { return true }
        if let h = Self.headphones(bluetoothMinorType: minor) { return h }
        let n = name.lowercased()
        if Self.speakerWords.contains(where: n.contains) { return false }
        if Self.headphoneWords.contains(where: n.contains) { return true }
        return false
    }
    /// Bluetooth class of device (minor type) -> headphones / speaker / unknown.
    public static func headphones(bluetoothMinorType minor: String?) -> Bool? {
        guard let m = minor?.lowercased(), !m.isEmpty else { return nil }
        if ["headphone", "headset", "hands-free", "handsfree", "wearable"].contains(where: m.contains) { return true }
        if ["speaker", "portable audio", "hifi", "hi-fi", "car", "set-top", "video", "display", "television", "vcr", "camcorder", "amplifier"].contains(where: m.contains) { return false }
        return nil
    }
    static let speakerWords = ["speaker", "soundbar", "sound bar", "homepod", "boombox", "tv", "car ", "jbl flip", "jbl charge", "jbl go", "jbl clip",
                               "jbl xtreme", "jbl pulse", "partybox", "ue boom", "megaboom", "wonderboom", "hyperboom", "soundlink flex", "soundlink mini",
                               "soundlink revolve", "soundlink color", "soundlink micro", "sonos", "roam", "emberton", "stanmore", "acton", "woburn",
                               "middleton", "willen", "kilburn", "pill", "srs-", "soundcore motion", "soundcore flare", "echo", "nest audio", "nest mini"]
    static let headphoneWords = ["airpods", "headphone", "headset", "buds", "beats", "earphone", "earbud", "wh-", "wf-", "qc", "quietcomfort",
                                 "bose 700", "momentum", "jabra", "elite", "sennheiser", "major iv", "motif"]
    /// v2: the Bluetooth address in a Bluetooth device's UID ("02-00-00-AA-BB-01:output"), normalised "02:00:00:aa:bb:01"
    public var bluetoothAddress: String? {
        guard transport == .bluetooth || transport == .bluetoothLE else { return nil }
        let head = uid.split(separator: ":").first.map(String.init) ?? uid
        let parts = head.split(separator: "-")
        guard parts.count == 6, parts.allSatisfy({ $0.count == 2 }) else { return nil }
        return parts.joined(separator: ":").lowercased()
    }

    public init(id: AudioObjectIDValue, uid: String, name: String, manufacturer: String = "", transport: TransportType,
                outputChannels: Int, inputChannels: Int = 0, sampleRate: Double = 48_000, hasHardwareVolume: Bool = false,
                isAlive: Bool = true, isHidden: Bool = false) {
        self.id = id; self.uid = uid; self.name = name; self.manufacturer = manufacturer; self.transport = transport
        self.outputChannels = outputChannels; self.inputChannels = inputChannels; self.sampleRate = sampleRate
        self.hasHardwareVolume = hasHardwareVolume; self.isAlive = isAlive; self.isHidden = isHidden
    }

    public var isOutput: Bool { outputChannels > 0 }
    /// "Multi-Output" for a Multi-Output Device, else the connection ("USB", "HDMI", "Aggregate", …).
    public var typeLabel: String { isMultiOutput == true ? "Multi-Output" : transport.label }
    public var isInput: Bool { inputChannels > 0 }

    /// Kind guessed from transport and name. A display match (TV) can refine it later.
    public var guessedKind: DeviceKind {
        switch transport {
        case .hdmi, .displayPort:
            let n = name.lowercased()
            return (n.contains("tv") || n.contains("smart")) ? .tv : .screen
        case .usb, .thunderbolt, .firewire, .pci: return .usb
        case .bluetooth, .bluetoothLE: return .bluetooth
        case .builtIn: return .builtin
        case .virtual: return .virtual
        case .airPlay: return .airplay
        case .aggregate: return .aggregate
        case .unknown: return .other
        }
    }
}

// MARK: - Processes / apps

/// One Core Audio process object.
public struct AudioProcess: Codable, Hashable, Identifiable, Sendable {
    public var id: AudioObjectIDValue
    public var pid: Int32
    public var bundleID: String
    public var isRunningOutput: Bool
    public var isRunningInput: Bool
    public var outputDeviceIDs: [AudioObjectIDValue]
    /// v2: devices the process records from (Hi-Fi Guard: who holds the headset mic)
    public var inputDeviceIDs: [AudioObjectIDValue]?
    public init(id: AudioObjectIDValue, pid: Int32, bundleID: String, isRunningOutput: Bool, isRunningInput: Bool = false,
                outputDeviceIDs: [AudioObjectIDValue] = [], inputDeviceIDs: [AudioObjectIDValue]? = nil) {
        self.id = id; self.pid = pid; self.bundleID = bundleID; self.isRunningOutput = isRunningOutput
        self.isRunningInput = isRunningInput; self.outputDeviceIDs = outputDeviceIDs; self.inputDeviceIDs = inputDeviceIDs
    }
}

/// An app (grouped from one or more processes, e.g. a browser and its web-content helpers).
public struct AppAudio: Codable, Hashable, Identifiable, Sendable {
    public var id: String { bundleID }
    public var bundleID: String
    public var name: String
    public var pids: [Int32]
    public var processObjectIDs: [AudioObjectIDValue]
    public var isPlaying: Bool
    /// Fix round 24 Dec: which of `processObjectIDs` play right now (a new process that already plays goes into the
    /// app's tap at once; silent helpers are gathered).
    public var playingObjectIDs: [AudioObjectIDValue] = []
    public init(bundleID: String, name: String, pids: [Int32], processObjectIDs: [AudioObjectIDValue], isPlaying: Bool,
                playingObjectIDs: [AudioObjectIDValue] = []) {
        self.bundleID = bundleID; self.name = name; self.pids = pids; self.processObjectIDs = processObjectIDs; self.isPlaying = isPlaying
        self.playingObjectIDs = playingObjectIDs
    }
    private enum CodingKeys: String, CodingKey { case bundleID, name, pids, processObjectIDs, isPlaying }
}

// MARK: - Displays

public struct Rect: Codable, Hashable, Sendable {
    public var x: Double, y: Double, width: Double, height: Double
    public init(x: Double, y: Double, width: Double, height: Double) { self.x = x; self.y = y; self.width = width; self.height = height }
    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
    public var area: Double { max(0, width) * max(0, height) }
    public func intersection(_ o: Rect) -> Rect? {
        let x0 = max(minX, o.minX), y0 = max(minY, o.minY), x1 = min(maxX, o.maxX), y1 = min(maxY, o.maxY)
        guard x1 > x0, y1 > y0 else { return nil }
        return Rect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }
    public func contains(x px: Double, y py: Double) -> Bool { px >= minX && px < maxX && py >= minY && py < maxY }
    public static func union(_ rs: [Rect]) -> Rect? {
        guard let f = rs.first else { return nil }
        var x0 = f.minX, y0 = f.minY, x1 = f.maxX, y1 = f.maxY
        for r in rs.dropFirst() { x0 = min(x0, r.minX); y0 = min(y0, r.minY); x1 = max(x1, r.maxX); y1 = max(y1, r.maxY) }
        return Rect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }
}

/// One screen, from CoreGraphics + IORegistry. `frame` is in global display coordinates (top-left origin, like CGDisplayBounds).
public struct DisplayInfo: Codable, Hashable, Identifiable, Sendable {
    public var id: UInt32
    public var name: String
    public var vendorID: UInt32
    public var productID: UInt32
    public var serialNumber: UInt32
    public var alphanumericSerial: String?
    public var weekOfManufacture: Int?
    public var yearOfManufacture: Int?
    public var frame: Rect
    public var rotation: Double
    public var isMain: Bool
    public var isBuiltin: Bool
    /// "EDID UUID" as macOS reports it (IORegistry DisplayHints), or computed from the EDID fields.
    public var edidUUID: String?
    /// true when the screen is known to carry audio (audio driver present now, or EDID says so).
    public var supportsAudio: Bool
    /// diagonal size in inches when known
    public var diagonalInches: Double?

    public init(id: UInt32, name: String, vendorID: UInt32 = 0, productID: UInt32 = 0, serialNumber: UInt32 = 0,
                alphanumericSerial: String? = nil, weekOfManufacture: Int? = nil, yearOfManufacture: Int? = nil,
                frame: Rect, rotation: Double = 0, isMain: Bool = false, isBuiltin: Bool = false, edidUUID: String? = nil,
                supportsAudio: Bool = true, diagonalInches: Double? = nil) {
        self.id = id; self.name = name; self.vendorID = vendorID; self.productID = productID; self.serialNumber = serialNumber
        self.alphanumericSerial = alphanumericSerial; self.weekOfManufacture = weekOfManufacture; self.yearOfManufacture = yearOfManufacture
        self.frame = frame; self.rotation = rotation; self.isMain = isMain; self.isBuiltin = isBuiltin; self.edidUUID = edidUUID
        self.supportsAudio = supportsAudio; self.diagonalInches = diagonalInches
    }

    /// Stable key across reconnects (EDID UUID when known; vendor/product/serial otherwise).
    public var stableKey: String { edidUUID ?? "\(vendorID)-\(productID)-\(serialNumber)" }
    public var looksLikeTV: Bool {
        let n = name.lowercased()
        return n.contains("tv") || n.contains("smart") || (diagonalInches ?? 0) >= 40
    }
}

/// A window as seen by the window tracker.
public struct WindowInfo: Codable, Hashable, Sendable {
    public var windowID: UInt32
    public var pid: Int32
    public var bounds: Rect
    public var layer: Int
    public var isOnScreen: Bool
    /// order in the window list (0 = frontmost)
    public var order: Int
    public init(windowID: UInt32, pid: Int32, bounds: Rect, layer: Int = 0, isOnScreen: Bool = true, order: Int) {
        self.windowID = windowID; self.pid = pid; self.bounds = bounds; self.layer = layer; self.isOnScreen = isOnScreen; self.order = order
    }
}

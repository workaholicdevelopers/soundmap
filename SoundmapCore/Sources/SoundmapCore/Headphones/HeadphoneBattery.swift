import Foundation

/// Battery and model of a connected pair of Bluetooth headphones (AirPods card, SPEC v2 V7).
public struct HeadphoneInfo: Equatable, Sendable, Codable {
    public var name: String
    /// "02:00:00:aa:bb:01" (matches AudioDevice.bluetoothAddress)
    public var address: String
    public var productID: Int?
    public var left: Int?
    public var right: Int?
    public var caseLevel: Int?
    /// one battery (headphones that are not split in two buds)
    public var main: Int?
    /// in-ear state, only if macOS reports it (nil = not reported)
    public var inEar: Bool?
    public var firmware: String?
    /// Bluetooth class of device minor type as macOS reports it ("Headphones", "Headset", "Loudspeaker", ...)
    public var minorType: String?

    public init(name: String, address: String, productID: Int? = nil, left: Int? = nil, right: Int? = nil, caseLevel: Int? = nil,
                main: Int? = nil, inEar: Bool? = nil, firmware: String? = nil, minorType: String? = nil) {
        self.name = name; self.address = address; self.productID = productID; self.left = left; self.right = right
        self.caseLevel = caseLevel; self.main = main; self.inEar = inEar; self.firmware = firmware; self.minorType = minorType
    }

    /// Headphones (not a speaker, keyboard or mouse that also reports a battery): its class says so, else split buds or a
    /// known Apple headphone model.
    public var isHeadphones: Bool { AudioDevice.headphones(bluetoothMinorType: minorType) ?? (left != nil || right != nil || model != nil) }

    /// Apple model from the Bluetooth product ID (Apple vendor 0x004C).
    public var model: AppleHeadphoneModel? { productID.flatMap(AppleHeadphoneModel.init(productID:)) }
    /// lowest bud level (case not counted)
    public var lowest: Int? { [left, right, main].compactMap { $0 }.min() }
}

public struct AppleHeadphoneModel: Equatable, Sendable, Codable {
    public var name: String
    /// has head-motion sensors (Apple head tracking works)
    public var hasMotion: Bool
    public init?(productID: Int) {
        switch productID {
        case 0x2002: name = "AirPods (1st generation)"; hasMotion = false
        case 0x200F: name = "AirPods (2nd generation)"; hasMotion = false
        case 0x2013: name = "AirPods (3rd generation)"; hasMotion = true
        case 0x2019, 0x201B: name = "AirPods 4"; hasMotion = true
        case 0x200E: name = "AirPods Pro"; hasMotion = true
        case 0x2014, 0x2024: name = "AirPods Pro 2"; hasMotion = true
        case 0x200A, 0x201F: name = "AirPods Max"; hasMotion = true
        default: return nil
        }
    }
}

/// Reads connected headphones. The real one asks `system_profiler SPBluetoothDataType -json` (macOS has no public
/// battery API for AirPods; IOBluetooth's battery fields are private), off the main thread.
public protocol HeadphoneBatteryProviding: AnyObject {
    /// Calls back on the main queue.
    func read(_ done: @escaping ([HeadphoneInfo]) -> Void)
}

public final class SystemProfilerBattery: HeadphoneBatteryProviding {
    private let queue = DispatchQueue(label: "soundmap.bluetooth-battery", qos: .utility)
    private var busy = false
    public init() {}
    public func read(_ done: @escaping ([HeadphoneInfo]) -> Void) {
        guard !busy else { return }
        busy = true
        queue.async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
            p.arguments = ["SPBluetoothDataType", "-json", "-detailLevel", "basic"]
            let pipe = Pipe()
            p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
            var list: [HeadphoneInfo] = []
            if (try? p.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()   // read before wait: a full pipe would block
                // a time limit: system_profiler normally answers in well under a second
                let deadline = Date().addingTimeInterval(10)
                while p.isRunning && Date() < deadline { usleep(20_000) }
                if p.isRunning { p.terminate() }
                list = HeadphoneBatteryParser.parse(data)
            }
            DispatchQueue.main.async { self.busy = false; done(list) }
        }
    }
}

public final class FakeHeadphoneBattery: HeadphoneBatteryProviding {
    public var list: [HeadphoneInfo]
    public init(_ list: [HeadphoneInfo] = []) { self.list = list }
    public func read(_ done: @escaping ([HeadphoneInfo]) -> Void) { done(list) }
}

public enum HeadphoneBatteryParser {
    /// Connected devices with any battery field, from `system_profiler SPBluetoothDataType -json`.
    public static func parse(_ data: Data) -> [HeadphoneInfo] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sections = root["SPBluetoothDataType"] as? [[String: Any]] else { return [] }
        var out: [HeadphoneInfo] = []
        for sec in sections {
            guard let connected = sec["device_connected"] as? [[String: Any]] else { continue }
            for entry in connected {
                for (name, v) in entry {
                    guard let info = v as? [String: Any] else { continue }
                    func level(_ k: String) -> Int? { (info[k] as? String).flatMap { Int($0.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)) } }
                    let l = level("device_batteryLevelLeft"), r = level("device_batteryLevelRight"), c = level("device_batteryLevelCase"),
                        m = level("device_batteryLevelMain") ?? level("device_batteryLevel")
                    let minorRaw = info["device_minorType"] as? String
                    // every device with a battery or a class: the controller keeps headphones for the card and the class of
                    // every audio device for "speakers never get binaural"
                    guard l != nil || r != nil || m != nil || !(minorRaw ?? "").isEmpty else { continue }
                    let pid = (info["device_productID"] as? String).flatMap { Int($0.replacingOccurrences(of: "0x", with: ""), radix: 16) }
                    let addr = ((info["device_address"] as? String) ?? "").replacingOccurrences(of: "-", with: ":").lowercased()
                    var inEar: Bool?
                    for k in ["device_inEar", "device_inEarDetection", "device_wearing"] {
                        if let s = info[k] as? String { inEar = ["yes", "true", "attrib_yes", "1"].contains(s.lowercased()) }
                    }
                    out.append(HeadphoneInfo(name: name, address: addr, productID: pid, left: l, right: r, caseLevel: c, main: m,
                                             inEar: inEar, firmware: info["device_firmwareVersion"] as? String, minorType: minorRaw))
                }
            }
        }
        return out
    }
}

/// Low-battery alerts at 20 % and 10 %, once per crossing; re-armed when the bud is charged above 25 %.
public struct BatteryAlerts: Sendable {
    public struct Alert: Equatable, Sendable {
        public var name: String
        public var part: String   // "Left", "Right", "Battery"
        public var level: Int
        public var threshold: Int
    }
    public static let thresholds = [20, 10]
    private var fired: [String: Set<Int>] = [:]
    public init() {}

    public mutating func update(_ list: [HeadphoneInfo]) -> [Alert] {
        var out: [Alert] = []
        for h in list {
            for (part, lv) in [("Left", h.left), ("Right", h.right), ("Battery", h.main)] {
                guard let lv else { continue }
                let key = "\(h.address)|\(part)"
                if lv > 25 { fired[key] = []; continue }
                var f = fired[key] ?? []
                // the lowest threshold crossed that has not fired yet (a jump from 30 to 8 gives one 10 % alert)
                if let t = Self.thresholds.filter({ lv <= $0 && !f.contains($0) }).min() {
                    for th in Self.thresholds where th >= t { f.insert(th) }
                    out.append(Alert(name: h.name, part: part, level: lv, threshold: t))
                }
                fired[key] = f
            }
        }
        return out
    }
}

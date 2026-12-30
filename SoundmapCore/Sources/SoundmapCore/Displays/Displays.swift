import CoreGraphics
import Foundation
import IOKit

public protocol DisplayProviding: AnyObject {
    func displays() -> [DisplayInfo]
    /// Audio device UIDs that macOS display-audio drivers currently publish (DCPAVAudioDriver "device UID").
    func displayAudioDriverUIDs() -> [String]
    var onChange: (() -> Void)? { get set }
    func startListening()
    func stopListening()
}

/// EDID UUID as macOS builds it for display-audio devices:
/// vendor(2 bytes, big endian) + product(2 bytes, little endian) - 0000-0000 - week + year-1990 - EDID bytes 0x12…0x17.
public enum EDIDUUID {
    public static func make(vendor: UInt32, product: UInt32, week: Int, year: Int,
                            version: UInt8 = 1, revision: UInt8 = 3, videoInput: UInt8 = 0x80,
                            hSizeCm: Int, vSizeCm: Int, gamma: Double) -> String {
        let p = UInt16(truncatingIfNeeded: product)
        let yearByte = UInt8(clamping: max(0, year - 1990))
        let gammaByte = UInt8(clamping: Int((gamma * 100).rounded()) - 100)
        return String(format: "%04X%02X%02X-0000-0000-%02X%02X-%02X%02X%02X%02X%02X%02X",
                      UInt16(truncatingIfNeeded: vendor), p & 0xff, p >> 8, UInt8(clamping: week), yearByte,
                      version, revision, videoInput, UInt8(clamping: hSizeCm), UInt8(clamping: vSizeCm), gammaByte)
    }

    public struct Parts: Equatable {
        public var vendor: UInt32, product: UInt32, week: Int, year: Int
    }

    public static func parse(_ uuid: String) -> Parts? {
        let s = uuid.replacingOccurrences(of: "-", with: "")
        guard s.count == 32, s.allSatisfy(\.isHexDigit) else { return nil }
        func byte(_ i: Int) -> UInt32? { UInt32(s.dropFirst(i * 2).prefix(2), radix: 16) }
        guard let v0 = byte(0), let v1 = byte(1), let p0 = byte(2), let p1 = byte(3), let w = byte(8), let y = byte(9) else { return nil }
        return Parts(vendor: v0 << 8 | v1, product: p1 << 8 | p0, week: Int(w), year: Int(y) + 1990)
    }

    /// Same vendor, product, week and year (ignores the size/gamma bytes).
    public static func looselyEqual(_ a: String, _ b: String) -> Bool {
        guard let pa = parse(a), let pb = parse(b) else { return false }
        return pa == pb
    }
}

/// Matches screens to their Core Audio devices.
public enum ScreenAudioMatcher {
    /// displayID -> device UID
    public static func match(displays: [DisplayInfo], devices: [AudioDevice]) -> [UInt32: String] {
        var result: [UInt32: String] = [:]
        var free = devices.filter { $0.transport.isScreenLink && $0.isOutput }
        // 1. exact EDID UUID
        for d in displays {
            guard let e = d.edidUUID, let i = free.firstIndex(where: { $0.uid.caseInsensitiveCompare(e) == .orderedSame }) else { continue }
            result[d.id] = free[i].uid; free.remove(at: i)
        }
        // 2. same vendor/product/week/year
        for d in displays where result[d.id] == nil {
            guard let e = d.edidUUID, let i = free.firstIndex(where: { EDIDUUID.looselyEqual($0.uid, e) }) else { continue }
            result[d.id] = free[i].uid; free.remove(at: i)
        }
        // 3. product name (audio devices of screens are usually named after the screen) — only when unambiguous
        for d in displays where result[d.id] == nil && !d.isBuiltin {
            let sameName = displays.filter { $0.name == d.name && result[$0.id] == nil }
            let cands = free.filter { $0.name.localizedCaseInsensitiveContains(d.name) || d.name.localizedCaseInsensitiveContains($0.name) }
            if sameName.count == 1, cands.count == 1, let i = free.firstIndex(of: cands[0]) {
                result[d.id] = free[i].uid; free.remove(at: i)
            }
        }
        return result
    }
}

/// Real displays from CoreGraphics + IORegistry (Apple silicon DCP drivers).
public final class SystemDisplays: DisplayProviding {
    public var onChange: (() -> Void)?
    private var registered = false

    public init() {}

    struct FramebufferAttrs {
        var vendor: UInt32, product: UInt32, serial: UInt32, week: Int, year: Int, name: String, alnum: String?
        var hSize: Int, vSize: Int, gamma: Double, hdmiLegacy: Bool
    }

    public func displays() -> [DisplayInfo] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let attrs = Self.framebufferAttributes()
        let hints = Self.displayHintUUIDs()
        let audioUIDs = Set(displayAudioDriverUIDs().map { $0.uppercased() })
        var used = Set<Int>()
        return ids.sorted().compactMap { id -> DisplayInfo? in
            if CGDisplayIsInMirrorSet(id) != 0 && CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay { return nil }
            let b = CGDisplayBounds(id)
            let vendor = CGDisplayVendorNumber(id), model = CGDisplayModelNumber(id), serial = CGDisplaySerialNumber(id)
            let size = CGDisplayScreenSize(id)
            let diag: Double? = size.width > 0 ? Double(sqrt(size.width * size.width + size.height * size.height) / 25.4) : nil
            var info = DisplayInfo(id: id, name: CGDisplayIsBuiltin(id) != 0 ? "Built-in Display" : "Display \(id)",
                                   vendorID: vendor, productID: model, serialNumber: serial,
                                   frame: Rect(x: b.origin.x, y: b.origin.y, width: b.width, height: b.height),
                                   rotation: CGDisplayRotation(id), isMain: CGDisplayIsMain(id) != 0,
                                   isBuiltin: CGDisplayIsBuiltin(id) != 0, supportsAudio: false, diagonalInches: diag)
            let made = Self.manufactured(id)
            if let idx = Self.pick(attrs, vendor: vendor, product: model, serial: serial, week: made?.week, year: made?.year, used: used) {
                used.insert(idx)
                let a = attrs[idx]
                info.name = a.name; info.alphanumericSerial = a.alnum; info.weekOfManufacture = a.week; info.yearOfManufacture = a.year
                let computed = EDIDUUID.make(vendor: a.vendor, product: a.product, week: a.week, year: a.year,
                                             hSizeCm: a.hSize, vSizeCm: a.vSize, gamma: a.gamma)
                info.edidUUID = hints.first(where: { $0.caseInsensitiveCompare(computed) == .orderedSame })
                    ?? hints.first(where: { EDIDUUID.looselyEqual($0, computed) }) ?? computed
                let hasDriver = info.edidUUID.map { audioUIDs.contains($0.uppercased()) } ?? false
                info.supportsAudio = !info.isBuiltin && (hasDriver || a.hdmiLegacy || info.looksLikeTV)
            }
            return info
        }
    }

    /// The framebuffer that drives a display. Two screens of one model can report the same serial number.
    /// The week and year they were made tell them apart. Order alone could swap them, so
    /// "lower" played on the upper screen.
    static func pick(_ attrs: [FramebufferAttrs], vendor: UInt32, product: UInt32, serial: UInt32, week: Int?, year: Int?, used: Set<Int>) -> Int? {
        let same = attrs.indices.filter { !used.contains($0) && attrs[$0].vendor == vendor && attrs[$0].product == product }
        let exact = same.filter { attrs[$0].serial == serial }
        if let week, let year {
            func made(_ i: Int) -> Bool { attrs[i].week == week && attrs[i].year == year }
            if let i = exact.first(where: made) ?? same.first(where: made) { return i }
        }
        return exact.first ?? same.first
    }

    private typealias InfoFn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?
    private static let infoFn: InfoFn? = {
        guard let h = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_NOW),
              let s = dlsym(h, "CoreDisplay_DisplayCreateInfoDictionary") else { return nil }
        return unsafeBitCast(s, to: InfoFn.self)
    }()
    /// Week and year of manufacture of the screen behind a display ID (nil = macOS does not say).
    static func manufactured(_ id: CGDirectDisplayID) -> (week: Int, year: Int)? {
        guard let d = infoFn?(id)?.takeRetainedValue() as? [String: Any],
              let w = (d["DisplayWeekManufacture"] as? NSNumber)?.intValue,
              let y = (d["DisplayYearManufacture"] as? NSNumber)?.intValue else { return nil }
        return (w, y)
    }

    public func displayAudioDriverUIDs() -> [String] {
        Self.services(matching: IOServiceMatching("DCPAVAudioDriver")).compactMap { Self.prop($0, "device UID") as? String }
    }

    // MARK: IORegistry

    static func services(matching dict: CFDictionary?) -> [io_service_t] {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, dict, &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        var out: [io_service_t] = []
        while case let s = IOIteratorNext(it), s != 0 { out.append(s) }
        return out
    }

    static func prop(_ s: io_service_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    static func framebufferAttributes() -> [FramebufferAttrs] {
        var result: [FramebufferAttrs] = []
        for cls in ["IOMobileFramebufferShim", "IOMobileFramebufferAP"] {
            for s in services(matching: IOServiceMatching(cls)) {
                defer { IOObjectRelease(s) }
                guard let da = prop(s, "DisplayAttributes") as? [String: Any],
                      let pa = da["ProductAttributes"] as? [String: Any] else { continue }
                let wp = da["DefaultWhitePoint"] as? [String: Any]
                let gammaRaw = (wp?["Gamma"] as? NSNumber)?.doubleValue ?? 144179
                result.append(FramebufferAttrs(
                    vendor: (pa["LegacyManufacturerID"] as? NSNumber)?.uint32Value ?? 0,
                    product: (pa["ProductID"] as? NSNumber)?.uint32Value ?? 0,
                    serial: (pa["SerialNumber"] as? NSNumber)?.uint32Value ?? 0,
                    week: (pa["WeekOfManufacture"] as? NSNumber)?.intValue ?? 0,
                    year: (pa["YearOfManufacture"] as? NSNumber)?.intValue ?? 1990,
                    name: pa["ProductName"] as? String ?? "Display",
                    alnum: pa["AlphanumericSerialNumber"] as? String,
                    hSize: (da["MaxHorizontalImageSize"] as? NSNumber)?.intValue ?? 0,
                    vSize: (da["MaxVerticalImageSize"] as? NSNumber)?.intValue ?? 0,
                    gamma: gammaRaw / 65536.0,
                    hdmiLegacy: (da["HasHDMILegacyEDID"] as? Bool) ?? false))
            }
            if !result.isEmpty { break }
        }
        return result
    }

    /// "EDID UUID" values from DisplayHints on the display ports (one per connected screen, sound or not).
    static func displayHintUUIDs() -> [String] {
        let match = ["IOPropertyExistsMatch": "DisplayHints"] as CFDictionary
        return services(matching: match).compactMap { s in
            defer { IOObjectRelease(s) }
            return (prop(s, "DisplayHints") as? [String: Any])?["EDID UUID"] as? String
        }
    }

    // MARK: listening

    public func startListening() {
        guard !registered else { return }
        registered = true
        CGDisplayRegisterReconfigurationCallback(displayCallback, Unmanaged.passUnretained(self).toOpaque())
    }

    public func stopListening() {
        guard registered else { return }
        registered = false
        CGDisplayRemoveReconfigurationCallback(displayCallback, Unmanaged.passUnretained(self).toOpaque())
    }

    fileprivate func fire() { DispatchQueue.main.async { self.onChange?() } }
}

private func displayCallback(_ display: CGDirectDisplayID, _ flags: CGDisplayChangeSummaryFlags, _ ctx: UnsafeMutableRawPointer?) {
    guard let ctx, !flags.contains(.beginConfigurationFlag) else { return }
    Unmanaged<SystemDisplays>.fromOpaque(ctx).takeUnretainedValue().fire()
}

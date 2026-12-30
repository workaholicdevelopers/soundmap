import CoreAudio
import Foundation

/// Thin, typed wrappers around AudioObjectGetPropertyData & friends.
///
/// Fix round 24 Dec (D2): no call into the Mac's sound service may run on the main thread. On 23 Dec that service stopped
/// answering and Soundmap's window waited with it. Every helper here that talks to the sound service checks where it
/// runs: in Debug builds always, in any build when `SOUNDMAP_ASSERT_OFF_MAIN` is set (the unit suite and the VM runs).
enum CA {
    /// Debug builds, or SOUNDMAP_ASSERT_OFF_MAIN=1 (also read as TEST_RUNNER_… by xcodebuild's test runner).
    static let assertsOffMain: Bool = {
        let e = ProcessInfo.processInfo.environment
        if let v = e["SOUNDMAP_ASSERT_OFF_MAIN"] { return v != "0" }
        #if DEBUG
        return true
        #else
        return false
        #endif
    }()

    /// Stops the process when a sound-service call is about to run on the main thread (only where `assertsOffMain`).
    @inline(__always)
    static func offMain(_ what: StaticString = #function) {
        if assertsOffMain && Thread.isMainThread { mainThreadViolation("\(what)") }
    }

    /// Tests set this to count instead of stopping.
    nonisolated(unsafe) static var onMainThreadViolation: ((String) -> Void)?
    @inline(never)
    static func mainThreadViolation(_ what: String) {
        if let h = onMainThreadViolation { h(what); return }
        fatalError("Soundmap: sound-service call on the main thread (\(what))")
    }

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func has(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                    _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> Bool {
        offMain()
        var a = address(selector, scope, element)
        return AudioObjectHasProperty(id, &a)
    }

    static func isSettable(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope,
                           _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> Bool {
        offMain()
        var a = address(selector, scope, element)
        guard AudioObjectHasProperty(id, &a) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(id, &a, &settable) == noErr && settable.boolValue
    }

    static func get<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                       _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain, default def: T) -> T {
        offMain()
        var a = address(selector, scope, element)
        guard AudioObjectHasProperty(id, &a) else { return def }
        var value = def
        var size = UInt32(MemoryLayout<T>.size)
        let st = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &a, 0, nil, &size, $0) }
        return st == noErr ? value : def
    }

    /// One 32-bit value in a single round trip (no "has property" question first); 0 when it cannot be read.
    static func quick(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        offMain()
        var a = address(selector), value: UInt32 = 0, size = UInt32(4)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr ? value : 0
    }

    @discardableResult
    static func set<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                       _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain, _ value: T) -> OSStatus {
        offMain()
        var a = address(selector, scope, element)
        var v = value
        return withUnsafePointer(to: &v) { AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<T>.size), $0) }
    }

    static func array<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                         _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain, of: T.Type) -> [T] {
        offMain()
        var a = address(selector, scope, element)
        guard AudioObjectHasProperty(id, &a) else { return [] }
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        let buf = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<T>.alignment)
        defer { buf.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, buf) == noErr else { return [] }
        let typed = buf.bindMemory(to: T.self, capacity: count)
        return Array(UnsafeBufferPointer(start: typed, count: Int(size) / MemoryLayout<T>.stride))
    }

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> String? {
        offMain()
        var a = address(selector, scope)
        guard AudioObjectHasProperty(id, &a) else { return nil }
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        let st = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &a, 0, nil, &size, $0) }
        guard st == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }

    /// Number of channels in a device's stream configuration for a scope.
    static func channelCount(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        offMain()
        var a = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    /// Channel counts of each stream of a device for a scope, in order.
    static func streamChannelCounts(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> [Int] {
        offMain()
        var a = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return [] }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.map { Int($0.mNumberChannels) }
    }

    /// The device with this UID. One question to the sound service (it used to be one per device in the list, and
    /// the watchdog asks this for every route four times a second).
    static func deviceID(forUID uid: String) -> AudioObjectID? {
        offMain()
        var a = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var cf = uid as CFString
        var dev = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = withUnsafeMutablePointer(to: &cf) { p in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<CFString>.size), p, &size, &dev)
        }
        if st == noErr { return dev == kAudioObjectUnknown ? nil : dev }
        // the question itself failed: look through the list as before
        for id in array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, of: AudioObjectID.self)
        where string(id, kAudioDevicePropertyDeviceUID) == uid { return id }
        return nil
    }

    /// True when the device is in the device list and alive.
    static func isAlive(uid: String) -> Bool {
        guard let id = deviceID(forUID: uid) else { return false }
        return get(id, kAudioDevicePropertyDeviceIsAlive, default: UInt32(1)) != 0
    }

    /// The real devices behind an output. Core Audio cannot put an aggregate (or a Multi-Output Device) inside
    /// another aggregate, so routes use its sub-devices: every sub-device of a Multi-Output Device (they all play
    /// the same sound), or the first sub-device with outputs of an ordinary aggregate (its channels 1–2 live there).
    /// Any other device is returned unchanged.
    /// A Multi-Output Device is an aggregate whose sub-devices are stacked (all play the same channels).
    static func isStackedAggregate(_ id: AudioObjectID) -> Bool {
        offMain()
        var size = UInt32(MemoryLayout<CFDictionary?>.size)
        var a = address(kAudioAggregateDevicePropertyComposition)
        var comp: Unmanaged<CFDictionary>?
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &comp) == noErr, let d = comp?.takeRetainedValue() as? [String: Any] else { return false }
        return ((d[kAudioAggregateDeviceIsStackedKey] as? NSNumber)?.boolValue) ?? false
    }

    static func realOutputs(forUID uid: String) -> [String] {
        guard let id = deviceID(forUID: uid),
              get(id, kAudioDevicePropertyTransportType, default: UInt32(0)) == kAudioDeviceTransportTypeAggregate else { return [uid] }
        let stacked = isStackedAggregate(id)
        let subs = array(id, kAudioAggregateDevicePropertyActiveSubDeviceList, of: AudioObjectID.self)
            .filter { channelCount($0, scope: kAudioObjectPropertyScopeOutput) > 0 }
            .compactMap { string($0, kAudioDevicePropertyDeviceUID) }
        if subs.isEmpty { return [uid] }
        return stacked ? subs : [subs[0]]
    }

    static func transport(_ raw: UInt32) -> TransportType {
        switch raw {
        case kAudioDeviceTransportTypeHDMI: return .hdmi
        case kAudioDeviceTransportTypeDisplayPort: return .displayPort
        case kAudioDeviceTransportTypeUSB: return .usb
        case kAudioDeviceTransportTypeBluetooth: return .bluetooth
        case kAudioDeviceTransportTypeBluetoothLE: return .bluetoothLE
        case kAudioDeviceTransportTypeBuiltIn: return .builtIn
        case kAudioDeviceTransportTypeVirtual: return .virtual
        case kAudioDeviceTransportTypeAirPlay: return .airPlay
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate: return .aggregate
        case kAudioDeviceTransportTypeThunderbolt: return .thunderbolt
        case kAudioDeviceTransportTypePCI: return .pci
        case kAudioDeviceTransportTypeFireWire: return .firewire
        default: return .unknown
        }
    }

    static func fourCC(_ s: OSStatus) -> String {
        let n = UInt32(bitPattern: s)
        let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((n >> UInt32($0)) & 0xff))) }
        return chars.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == " " || $0 == "!" || $0 == "?") } ? "'\(String(chars))'" : "\(s)"
    }
}

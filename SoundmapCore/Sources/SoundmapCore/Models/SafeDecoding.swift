import Foundation

// Fix round 3 (25 Dec), B2: reading Soundmap's own files so that nothing in them can crash the app or be lost.
//
// The tester put `"delayMs": 1e300` into settings.json: Soundmap crashed at every start (an `Int(...)` of that number
// in the engine). And one entry of the wrong shape made a whole list (all apps, all devices, all scenes) fall back
// to nothing. The rules now:
//   - every number that comes out of a file goes through `Safe.number` (not finite → the usual value, outside its
//     range → the nearest end of the range) before anything else sees it;
//   - a key or an entry that cannot be read is skipped on its own, its neighbours are kept, and it is written down
//     in `DecodeLosses` so the store can keep a copy of the file before anything is saved over it.

/// Numbers from files (and from the network), made safe before use.
public enum Safe {
    /// Not a real number → `def`; outside `range` → the nearest end of it.
    public static func number(_ v: Double, in range: ClosedRange<Double>, or def: Double) -> Double {
        guard v.isFinite else { return def }
        return min(max(v, range.lowerBound), range.upperBound)
    }

    /// A whole number for showing ("35 ms", "30%"), cut off towards zero like `Int(_:)`, but it never traps:
    /// not a real number → `def`, a huge one → ± 1,000,000,000,000.
    public static func int(_ v: Double, or def: Int = 0) -> Int {
        guard v.isFinite else { return def }
        return Int(min(max(v, -1e12), 1e12))
    }

    /// Ten EQ bands, each within ± 24 dB.
    public static func gains(_ g: [Double], count: Int = 10) -> [Double] {
        var out = g.prefix(count).map { number($0, in: -24...24, or: 0) }
        if out.count < count { out += Array(repeating: 0, count: count - out.count) }
        return out
    }

    /// A text of a sensible length (names from files; never megabytes on a screen).
    public static func text(_ s: String, max: Int = 200) -> String { s.count > max ? String(s.prefix(max)) : s }
}

/// What could not be read while a file was decoded ("devices.BuiltInSpeaker.delayMs"), in the order found.
public final class DecodeLosses: @unchecked Sendable {
    private let lock = NSLock()
    private var found: [String] = []
    public init() {}
    public var paths: [String] { lock.lock(); defer { lock.unlock() }; return found }
    public var isEmpty: Bool { paths.isEmpty }
    func add(_ path: String) {
        lock.lock(); defer { lock.unlock() }
        if found.count < 200 { found.append(path) }
    }
}

public extension CodingUserInfoKey {
    /// A `DecodeLosses` put here collects every key and entry that was skipped.
    static let soundmapLosses = CodingUserInfoKey(rawValue: "soundmap.decode-losses")!
}

/// Decoding that keeps what it can.
enum Lossy {
    static func note(_ d: Decoder, _ key: CodingKey?) {
        guard let l = d.userInfo[.soundmapLosses] as? DecodeLosses else { return }
        l.add((d.codingPath + (key.map { [$0] } ?? [])).map(\.stringValue).joined(separator: "."))
    }

    /// A loss that is not one key ("apps: 329500 of 330000 entries").
    static func note(_ d: Decoder, text: String) {
        (d.userInfo[.soundmapLosses] as? DecodeLosses)?.add(text)
    }

    /// The value at `k`; the default when the key is missing or null; the default, written down, when it is there
    /// but cannot be read.
    static func get<K: CodingKey, T: Decodable>(_ d: Decoder, _ c: KeyedDecodingContainer<K>, _ k: K, _ def: T) -> T {
        guard c.contains(k) else { return def }
        do { return try c.decodeIfPresent(T.self, forKey: k) ?? def } catch { note(d, k); return def }
    }

    /// A map whose entries are read one by one: a bad entry is skipped (and written down), the others are kept.
    static func map<K: CodingKey, V: Decodable>(_ d: Decoder, _ c: KeyedDecodingContainer<K>, _ k: K, _ def: [String: V]) -> [String: V] {
        guard c.contains(k) else { return def }
        do {
            guard let raw = try c.decodeIfPresent([String: Entry<V>].self, forKey: k) else { return def }
            return raw.compactMapValues(\.value)
        } catch { note(d, k); return def }
    }

    /// A list whose entries are read one by one, the same way.
    static func list<K: CodingKey, V: Decodable>(_ d: Decoder, _ c: KeyedDecodingContainer<K>, _ k: K, _ def: [V]) -> [V] {
        guard c.contains(k) else { return def }
        do {
            guard let raw = try c.decodeIfPresent([Entry<V>].self, forKey: k) else { return def }
            return raw.compactMap(\.value)
        } catch { note(d, k); return def }
    }

    /// A list read one by one, with how many entries the file had; nil when the key is missing, null or not a list.
    static func counted<K: CodingKey, V: Decodable>(_ d: Decoder, _ c: KeyedDecodingContainer<K>, _ k: K) -> ([V], Int)? {
        guard c.contains(k) else { return nil }
        do {
            guard let raw = try c.decodeIfPresent([Entry<V>].self, forKey: k) else { return nil }
            return (raw.compactMap(\.value), raw.count)
        } catch { note(d, k); return nil }
    }

    /// One entry of a map or list: nil when it could not be read.
    struct Entry<V: Decodable>: Decodable {
        var value: V?
        init(from decoder: Decoder) throws {
            do { value = try decoder.singleValueContainer().decode(V.self) } catch { value = nil; Lossy.note(decoder, nil) }
        }
    }
}

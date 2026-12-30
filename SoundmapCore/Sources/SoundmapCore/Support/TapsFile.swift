import Foundation

/// The list of apps Soundmap holds a tap on (`taps.json`), kept for the guardian process (fix round v2-1): if
/// Soundmap dies without letting go, the guardian un-mutes these apps.
public struct TapsState: Codable, Equatable, Sendable {
    public var parent: Int32
    public var clean: Bool
    public var pids: [Int32]
    public init(parent: Int32, clean: Bool, pids: [Int32]) { self.parent = parent; self.clean = clean; self.pids = pids }
}

/// Fix round 3 (25 Dec), B2: reading taps.json like every other file of Soundmap's: every number made safe, and a
/// file that cannot be read is kept beside itself before a new one is written.
public enum TapsFile {
    /// More apps than this are never tapped at once; a longer list is cut here.
    public static let mostPids = 1000
    public static let mostBytes = 1 << 20

    /// The list as it is in the file: only real process numbers (above 1), never more than `mostPids`.
    /// nil = no file, or one that cannot be read.
    public static func read(_ url: URL) -> TapsState? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber, size.intValue <= mostBytes,
              let d = try? Data(contentsOf: url), var s = try? JSONDecoder().decode(TapsState.self, from: d) else { return nil }
        s.pids = Array(s.pids.filter { $0 > 1 }.prefix(mostPids))
        return s
    }

    /// Before a new list is written: if something is there that cannot be read, it is kept as
    /// `taps.damaged-<date>.json`. Returns where it was kept (nil = there was nothing to keep, or it could not be).
    @discardableResult
    public static func keepIfDamaged(_ url: URL, store: SettingsStore) -> URL? {
        guard FileManager.default.fileExists(atPath: url.path), read(url) == nil else { return nil }
        return store.keepDamaged(url)
    }
}

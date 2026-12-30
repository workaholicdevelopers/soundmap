import CoreGraphics
import Foundation

public protocol WindowListProviding: AnyObject {
    /// On-screen windows, frontmost first.
    func windows() -> [WindowInfo]
}

/// Real window list (CGWindowList: bounds + owner PID; needs no permission).
public final class SystemWindowList: WindowListProviding {
    public init() {}
    public func windows() -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var out: [WindowInfo] = []
        for (i, w) in list.enumerated() {
            guard let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: b as CFDictionary) else { continue }
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let id = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0
            let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            guard alpha > 0.05 else { continue }
            out.append(WindowInfo(windowID: id, pid: pid, bounds: Rect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height),
                                  layer: layer, isOnScreen: true, order: i))
        }
        return out
    }
}

public final class FakeWindowList: WindowListProviding {
    public var list: [WindowInfo]
    public init(_ list: [WindowInfo] = []) { self.list = list }
    public func windows() -> [WindowInfo] { list }
}

public enum WindowTracker {
    /// The display that holds the app's frontmost normal window (ties: the largest). nil when the app has no visible window.
    public static func display(forPIDs pids: Set<Int32>, windows: [WindowInfo], displays: [DisplayInfo]) -> UInt32? {
        let mine = windows.filter { pids.contains($0.pid) && $0.layer == 0 && $0.bounds.width >= 160 && $0.bounds.height >= 120 }
        guard !mine.isEmpty else { return nil }
        let front = mine.min { a, b in a.order != b.order ? a.order < b.order : a.bounds.area > b.bounds.area }!
        return display(for: front.bounds, displays: displays)
    }

    /// The display with the biggest overlap with `r`.
    public static func display(for r: Rect, displays: [DisplayInfo]) -> UInt32? {
        var best: (UInt32, Double)? = nil
        for d in displays {
            let a = d.frame.intersection(r)?.area ?? 0
            if a > (best?.1 ?? 0) { best = (d.id, a) }
        }
        return best?.0
    }
}

/// Keeps follow-window targets stable: a new display must be seen twice in a row before it counts (no flapping while dragging).
public struct FollowDebouncer {
    private var confirmed: [String: UInt32] = [:]
    private var pending: [String: UInt32] = [:]
    public init() {}

    /// Returns the apps whose confirmed display changed: (bundleID, old, new).
    public mutating func update(_ observed: [String: UInt32]) -> [(String, UInt32?, UInt32)] {
        var changes: [(String, UInt32?, UInt32)] = []
        for (b, d) in observed {
            if confirmed[b] == d { pending[b] = nil; continue }
            if confirmed[b] == nil { confirmed[b] = d; continue }   // first sighting: adopt silently
            if pending[b] == d {
                changes.append((b, confirmed[b], d))
                confirmed[b] = d; pending[b] = nil
            } else {
                pending[b] = d
            }
        }
        for b in confirmed.keys where observed[b] == nil { pending[b] = nil }
        return changes
    }

    public var current: [String: UInt32] { confirmed }
    public mutating func reset() { confirmed = [:]; pending = [:] }
}

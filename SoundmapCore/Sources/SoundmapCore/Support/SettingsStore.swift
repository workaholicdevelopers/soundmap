import CryptoKit
import Foundation

/// Loads and saves `SoundmapSettings` and the history as JSON in a folder
/// (default `~/Library/Application Support/Soundmap/`).
public final class SettingsStore {
    public let folder: URL
    public var settingsURL: URL { folder.appendingPathComponent("settings.json") }
    public var historyURL: URL { folder.appendingPathComponent("history.json") }
    /// The apps' repaired sound losses of the last hour (round 4): the Doctor's "lost its sound 3 times in the last
    /// hour" must survive a restart of Soundmap within that hour.
    public var repairsURL: URL { folder.appendingPathComponent("repairs.json") }
    // (Round 3 kept wrong pairing codes and a pairing lock in "pairing.json". Fix round 4, F2: pairing starts at the
    // Mac only and there is no lock; that file is never read or written again. One left by build 6 is not touched.)
    public static let repairsKeep: TimeInterval = 3600
    public static let historyLimit = 50

    public init(folder: URL? = nil) {
        if let folder {
            self.folder = folder
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.folder = base.appendingPathComponent("Soundmap", isDirectory: true)
        }
    }

    // MARK: files that cannot be read (fix round 3, B2)

    /// What was wrong with one of Soundmap's files when it was read.
    public struct FileProblem: Equatable, Sendable {
        /// "settings.json"
        public var file: String
        /// the name the old file was kept under, beside it (nil = no copy could be kept; the file is then not written)
        public var keptAs: String?
        /// true = most of the file was read, some keys or entries were skipped; false = nothing could be read
        public var partial: Bool
        /// what was skipped ("devices.Speaker.delayMs")
        public var skipped: [String]
        /// one plain line for the person
        public var line: String
    }

    /// Problems found so far, oldest first.
    public private(set) var problems: [FileProblem] = []
    /// The one line about the settings file, if there is something to say (it could not be read, it grew too large
    /// to save, or something else changed it while Soundmap ran); nil = nothing. The newest line wins.
    public var settingsLine: String? { problems.last { $0.file == settingsURL.lastPathComponent }?.line }
    /// The person has seen the line (the panel's "OK"): it is not shown again in this run.
    public var settingsLineSeen = false
    /// Files that are not written in this run: they could not be read AND no copy of them could be kept.
    public private(set) var notWritten: Set<String> = []
    /// Files this store has read (or looked at before its first write to them).
    private var looked: Set<String> = []
    private var linesForHistory: [String] = []
    public var now: () -> Date = Date.init
    /// Nothing bigger than this is read as one of Soundmap's files (the tester's 20 MB settings file loads).
    public static let maxFileBytes = 64 << 20

    private enum Found { case nothing, data(Data), unreadable(tooBig: Bool) }

    private func find(_ url: URL) -> Found {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { marks[url.lastPathComponent] = .some(nil); return .nothing }
        if isDir.boolValue { return .unreadable(tooBig: false) }
        let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
        if size > Self.maxFileBytes { return .unreadable(tooBig: true) }
        guard let d = try? Data(contentsOf: url) else { return .unreadable(tooBig: false) }
        marks[url.lastPathComponent] = .some(Mark(url: url, data: d))
        return .data(d)
    }

    /// Keeps a file that could not be read, beside it, as `<name>.damaged-<date>.json`, BEFORE anything is written
    /// in its place. A readable file is copied; a file that cannot be opened, a folder in its place or a huge file is
    /// moved there (nothing of it is lost either way). The same bytes are kept once, however often Soundmap starts.
    /// nil = it could not be kept.
    @discardableResult
    public func keepDamaged(_ url: URL, move: Bool = false) -> URL? { keepAside(url, tag: "damaged", move: move) }

    /// The same for any reason: `<name>.<tag>-<date>.json` ("damaged": it could not be read; "changed": something
    /// else changed it while Soundmap ran, fix round 4).
    @discardableResult
    public func keepAside(_ url: URL, tag: String, move: Bool = false) -> URL? {
        let fm = FileManager.default
        let stem = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
        let readable = !isDir.boolValue && fm.isReadableFile(atPath: url.path) && !move
        if readable, let data = try? Data(contentsOf: url),
           let names = try? fm.contentsOfDirectory(atPath: folder.path) {
            for n in names.sorted() where n.hasPrefix("\(stem).\(tag)-") {
                let u = folder.appendingPathComponent(n)
                if let d = try? Data(contentsOf: u), d == data { return u }
            }
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd-HHmmss"
        let base = "\(stem).\(tag)-\(f.string(from: now()))"
        var name = ext.isEmpty ? base : "\(base).\(ext)", n = 2
        while fm.fileExists(atPath: folder.appendingPathComponent(name).path) {
            name = ext.isEmpty ? "\(base)-\(n)" : "\(base)-\(n).\(ext)"; n += 1
        }
        let dest = folder.appendingPathComponent(name)
        if readable, (try? fm.copyItem(at: url, to: dest)) != nil { return dest }
        // no copy possible (not readable, a folder, too big, the disk is full): moving it aside keeps it as well
        if (try? fm.moveItem(at: url, to: dest)) != nil { return dest }
        return nil
    }

    /// Writes the problem down, keeps the file, and builds the line. `what` = "settings", "history" …
    private func damaged(_ url: URL, what: String, fresh: String, partial: Bool = false, skipped: [String] = [], move: Bool = false) {
        let file = url.lastPathComponent
        let kept = keepDamaged(url, move: move)
        var line: String
        if partial {
            let n = skipped.count
            line = "Soundmap could not read part of its \(what) (\(n == 1 ? "1 entry" : "\(n) entries")) and used the usual values there."
        } else {
            line = "Soundmap could not read its \(what) and \(fresh)."
        }
        if let kept {
            line += " The old file was kept as \(kept.lastPathComponent)."
        } else {
            notWritten.insert(file)
            line += " It could not keep a copy of the old file, so it is not saving \(what) until \(file) is moved out of Soundmap's folder."
        }
        problems.removeAll { $0.file == file }
        problems.append(FileProblem(file: file, keptAs: kept?.lastPathComponent, partial: partial, skipped: skipped, line: line))
        Log.error("\(file): \(line)\(skipped.isEmpty ? "" : " Skipped: " + skipped.prefix(20).joined(separator: ", "))")
    }

    /// Reads one of Soundmap's files. nil = there is no file, or it could not be read (then it has been kept and
    /// written down). Entries that could not be read are skipped and written down too.
    // MARK: links (fix round 5, 26 Dec: the second re-tester's LOW 8, and the builder's own open point O8)

    /// Is the thing at this path a symbolic link? (looked at without following it)
    public static func isLink(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }
    /// May Soundmap read or write this file of its own? Not when the file, or the settings folder it sits in, is a
    /// symbolic link: Soundmap never reads or writes through a link there (a link can point at any file of the
    /// person; a linked `settings.json` used to be replaced by a plain file at the first save).
    public static func isBehindALink(_ url: URL) -> Bool { isLink(url) || isLink(url.deletingLastPathComponent()) }

    /// One plain line, once per file, and the file counts as "not to be written".
    private func refuseLink(_ url: URL) {
        let file = url.lastPathComponent
        let line = Self.isLink(url.deletingLastPathComponent())
            ? "Soundmap's settings folder is a link to another place. Soundmap does not read or write through a link: it uses the usual settings and saves nothing. Put a real folder in its place (Library › Application Support › Soundmap)."
            : "\(file) is a link to another file. Soundmap does not read or write through a link: nothing was read from it and nothing is saved to it. Put the real file in its place."
        notWritten.insert(file)
        guard !problems.contains(where: { $0.file == file && $0.line == line }) else { return }
        problems.append(FileProblem(file: file, keptAs: nil, partial: false, skipped: [], line: line))
        if url == settingsURL { settingsLineSeen = false }
        Log.error("\(file): \(line)")
    }

    private func load<T: Decodable>(_ type: T.Type, from url: URL, what: String, fresh: String) -> T? {
        if Self.isBehindALink(url) { refuseLink(url); return nil }
        looked.insert(url.lastPathComponent)
        switch find(url) {
        case .nothing: return nil
        case .unreadable(let tooBig): damaged(url, what: what, fresh: fresh, move: tooBig); return nil
        case .data(let data):
            // dates are written as ISO 8601 text (see `write`); the settings had none before fix round 24 Dec
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            let losses = DecodeLosses()
            dec.userInfo[.soundmapLosses] = losses
            guard !data.isEmpty, let v = try? dec.decode(T.self, from: data) else { damaged(url, what: what, fresh: fresh); return nil }
            loadedData = data
            if !losses.isEmpty { damaged(url, what: what, fresh: fresh, partial: true, skipped: losses.paths) }
            return v
        }
    }

    /// The settings. A file that cannot be read is NEVER written over: it is kept beside itself as
    /// `settings.damaged-<date>.json` first, Soundmap starts with the usual settings, and `settingsLine` says so.
    /// Every number in the file is made safe on the way in (`Safe`, in the models' own decoding).
    public func loadSettings() -> SoundmapSettings {
        let before = problems.count
        loadedData = nil
        let s = load(SoundmapSettings.self, from: settingsURL, what: "settings", fresh: "started fresh") ?? SoundmapSettings()
        linesForHistory += problems.dropFirst(before).map(\.line)
        // when each app's entry was last touched (kept in the same file; older files have none: "now" at the next save)
        struct Touched: Decodable { var appsTouched: [String: Date]? }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        touched = (loadedData.flatMap { try? dec.decode(Touched.self, from: $0) }?.appsTouched ?? [:]).filter { s.apps[$0.key] != nil }
        loadedData = nil
        lastSavedApps = s.apps
        droppedDefaults = []
        return s
    }

    /// Saves the settings. Fix round 4 (F1): inside every cap (`SettingsLimits`), without the entries nobody has
    /// used for 30 days, never bigger than 2 MB, and at most once in `minWriteGap` seconds (a save that comes sooner
    /// waits; the latest one wins). true = written, or waiting to be written.
    @discardableResult
    public func save(_ settings: SoundmapSettings) -> Bool {
        gathered(settingsURL) { [self] in writeSettings(settings) }
    }

    private func writeSettings(_ settings: SoundmapSettings) -> Bool {
        var s = settings
        let dropped = s.enforceLimits(keepFirst: isRunning)
        if !dropped.isEmpty { Log.error("settings.json: over a limit, not saved: \(dropped.prefix(10).joined(separator: "; "))") }
        // when each entry was last touched: it changed, it is new, or its app runs now
        let t = now()
        for (k, a) in s.apps {
            if a.isDefault, droppedDefaults.contains(k), !isRunning(k) { s.apps[k] = nil; continue }   // dropped before; still nothing in it
            droppedDefaults.remove(k)
            // (an app that simply keeps running is stamped once a day, not at every save: the file's bytes stay the
            // same from one save to the next, and the same bytes are not written twice)
            if touched[k] == nil || lastSavedApps[k] != a || (isRunning(k) && t.timeIntervalSince(touched[k] ?? .distantPast) >= 86_400) { touched[k] = t }
        }
        // an entry for an app that is not running, has only the usual values and was not touched for 30 days goes
        for (k, a) in s.apps where a.isDefault && !isRunning(k) && t.timeIntervalSince(touched[k] ?? t) >= SettingsLimits.unusedAfter {
            s.apps[k] = nil
            droppedDefaults.insert(k)
        }
        touched = touched.filter { s.apps[$0.key] != nil }
        guard write(SettingsFile(settings: s, appsTouched: touched), to: settingsURL) else { return false }
        lastSavedApps = s.apps
        return true
    }

    /// The settings as they are written: the settings' own keys, and "appsTouched" beside them.
    private struct SettingsFile: Encodable {
        var settings: SoundmapSettings
        var appsTouched: [String: Date]
        enum Extra: String, CodingKey { case appsTouched }
        func encode(to encoder: Encoder) throws {
            try settings.encode(to: encoder)
            var c = encoder.container(keyedBy: Extra.self)
            try c.encode(appsTouched, forKey: .appsTouched)
        }
    }

    public func loadHistory() -> [HistoryEvent] {
        let before = problems.count
        let wrapped = load([Lossy.Entry<HistoryEvent>].self, from: historyURL, what: "history", fresh: "started a new one")
        var h = Array((wrapped ?? []).compactMap(\.value).prefix(Self.historyLimit))
        // only a file that could not be read at all is worth a line (a skipped line or two is in the log)
        linesForHistory += problems.dropFirst(before).filter { !$0.partial }.map(\.line)
        // what the person should know about the files goes to the top of History, once
        for line in linesForHistory.reversed() { h.insert(HistoryEvent(date: now(), text: line, kind: .info), at: 0) }
        linesForHistory = []
        return h
    }

    @discardableResult
    public func save(history: [HistoryEvent]) -> Bool {
        // (round 4: at most 50 lines of at most 2,000 characters, as they are read)
        let h = history.prefix(Self.historyLimit).map { e -> HistoryEvent in
            guard e.text.count > Self.historyTextLimit else { return e }
            var c = e; c.text = String(e.text.prefix(Self.historyTextLimit)); return c
        }
        return gathered(historyURL) { [self] in write(h, to: historyURL) }
    }
    public static let historyTextLimit = 2000

    /// Losses of the last hour only (older ones, and any dated in the future, are dropped).
    public func loadRepairs(now: Date = Date()) -> [AppSoundProblem] {
        let wrapped = load([Lossy.Entry<AppSoundProblem>].self, from: repairsURL, what: "list of repaired sound losses", fresh: "started a new one")
        return Self.lastHour(Array((wrapped ?? []).compactMap(\.value).prefix(500)), now: now)
    }

    @discardableResult
    public func save(repairs: [AppSoundProblem], now: Date = Date()) -> Bool {
        let r = Array(Self.lastHour(repairs, now: now).suffix(Self.repairsLimit))
        return gathered(repairsURL) { [self] in write(r, to: repairsURL) }
    }
    public static let repairsLimit = 500

    static func lastHour(_ r: [AppSoundProblem], now: Date) -> [AppSoundProblem] {
        r.filter { now.timeIntervalSince($0.date) < repairsKeep && $0.date <= now.addingTimeInterval(60) }
    }

    /// Deletes everything Soundmap stored.
    public func reset() {
        // (round 5: a link, or anything behind a linked folder, is left alone)
        for url in [settingsURL, historyURL, repairsURL] where !Self.isBehindALink(url) { try? FileManager.default.removeItem(at: url) }
        for w in pendingTimers.values { w.cancel() }
        pending = [:]; pendingTimers = [:]; marks = [:]; touched = [:]; lastSavedApps = [:]; droppedDefaults = []
    }

    // MARK: writing (fix round 4, F1 and F5)

    /// At most one write of each file in this many seconds; a save that comes sooner waits and the latest one wins
    /// (`flush()` writes what waits, at quit). 0 = every save is written at once (tests). The app sets 2.
    public var minWriteGap: TimeInterval = 0
    /// Does this app (bundle ID) run right now? Its entry is then never dropped as unused. Set by the app.
    public var isRunning: (String) -> Bool = { _ in false }
    /// The clock for `minWriteGap` (seconds, only forward).
    public var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// When each app's entry was last touched (written into settings.json as "appsTouched").
    public private(set) var touched: [String: Date] = [:]
    /// How often each file was really written (tests and the VM proofs count these).
    public private(set) var writes: [String: Int] = [:]
    /// The biggest file this store writes. It reads up to 64 MB, so what it wrote it can always read back.
    public static let maxWriteBytes = SettingsLimits.writeBytes

    private var lastSavedApps: [String: AppSettings] = [:]
    private var droppedDefaults: Set<String> = []
    private var loadedData: Data?
    private var lastWriteAt: [String: TimeInterval] = [:]
    private var pending: [String: () -> Bool] = [:]
    private var pendingTimers: [String: DispatchWorkItem] = [:]

    /// What a file looked like when Soundmap last read or wrote it (nil inside = there was no file).
    private struct Mark: Equatable {
        var size: Int
        var mtime: Double
        var hash: Data
        init?(statOf url: URL) {
            var st = stat()
            guard stat(url.path, &st) == 0 else { return nil }
            size = Int(st.st_size); mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9; hash = Data()
        }
        init(url: URL, data: Data) {
            let m = Mark(statOf: url)
            size = m?.size ?? data.count; mtime = m?.mtime ?? 0
            hash = Data(SHA256.hash(data: data))
        }
    }
    private var marks: [String: Mark?] = [:]

    /// Runs `job` now, or (inside the gap since the file's last write) once the gap is over; a later job for the
    /// same file takes the earlier one's place.
    private func gathered(_ url: URL, _ job: @escaping () -> Bool) -> Bool {
        let file = url.lastPathComponent
        let since = uptime() - (lastWriteAt[file] ?? -.infinity)
        guard minWriteGap > 0, since < minWriteGap else {
            pendingTimers[file]?.cancel(); pendingTimers[file] = nil; pending[file] = nil
            lastWriteAt[file] = uptime()
            return job()
        }
        pending[file] = job
        if pendingTimers[file] == nil {
            let w = DispatchWorkItem { [weak self] in self?.runPending(file) }
            pendingTimers[file] = w
            DispatchQueue.main.asyncAfter(deadline: .now() + (minWriteGap - since), execute: w)
        }
        return true
    }

    private func runPending(_ file: String) {
        pendingTimers[file]?.cancel(); pendingTimers[file] = nil
        guard let job = pending.removeValue(forKey: file) else { return }
        lastWriteAt[file] = uptime()
        _ = job()
    }

    /// Writes whatever is waiting, now (quit, uninstall, tests).
    public func flush() { for file in pending.keys.sorted() { runPending(file) } }
    /// Saves that wait for their turn (tests).
    public var waiting: [String] { pending.keys.sorted() }

    /// F5: a file that something else changed while Soundmap ran (it is not what Soundmap last read or wrote) is
    /// kept beside itself as `<name>.changed-<date>.json` before Soundmap writes over it.
    private func keepIfChangedByOthers(_ url: URL, what: String) {
        let file = url.lastPathComponent
        guard let known = marks[file] else { return }       // never read or written by this store: `lookBeforeFirstWrite`
        guard let cur = Mark(statOf: url) else { return }    // gone: nothing to keep
        if let k = known, k.size == cur.size, k.mtime == cur.mtime { return }
        var isDir: ObjCBool = false
        let folderThere = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        if !folderThere, let k = known, cur.size <= Self.maxFileBytes, let d = try? Data(contentsOf: url), Data(SHA256.hash(data: d)) == k.hash {
            marks[file] = .some(Mark(url: url, data: d))     // the same bytes, only touched
            return
        }
        let kept = keepAside(url, tag: "changed", move: folderThere || cur.size > Self.maxFileBytes)
        var line = "Something else changed \(file) while Soundmap was running."
        if let kept {
            line += " That version was kept as \(kept.lastPathComponent); Soundmap saved its own \(what) over it."
        } else {
            notWritten.insert(file)
            line += " Soundmap could not keep a copy of that version, so it is not saving \(what) until \(file) is moved out of its folder."
        }
        problems.append(FileProblem(file: file, keptAs: kept?.lastPathComponent, partial: false, skipped: [], line: line))
        if url == settingsURL { settingsLineSeen = false }
        Log.error("\(file): \(line)")
    }

    /// Before this store writes a file for the first time without having read it: is what is there now readable?
    /// If not, it is kept first (so no path, a test tool or a future caller, can write over a damaged file).
    private func lookBeforeFirstWrite(_ url: URL, what: String) {
        guard looked.insert(url.lastPathComponent).inserted else { return }
        switch find(url) {
        case .nothing: return
        case .unreadable(let tooBig): damaged(url, what: what, fresh: "started fresh", move: tooBig)
        case .data(let d):
            if d.isEmpty || (try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed])) == nil {
                damaged(url, what: what, fresh: "started fresh")
            }
        }
    }

    private func write<T: Encodable>(_ value: T, to url: URL) -> Bool {
        let file = url.lastPathComponent
        let what = url.deletingPathExtension().lastPathComponent
        if Self.isBehindALink(url) { refuseLink(url); return false }       // round 5: never through a link
        lookBeforeFirstWrite(url, what: what)
        keepIfChangedByOthers(url, what: what)
        guard !notWritten.contains(file) else { return false }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            enc.dateEncodingStrategy = .iso8601
            let data = try enc.encode(value)
            // F1: Soundmap never writes a file it could not read back, and never a big one. The file on disk stays.
            guard data.count <= Self.maxWriteBytes else {
                let line = "Soundmap's \(what) have grown too large to save (\(data.count / 1024) KB; the most is \(Self.maxWriteBytes / 1024) KB), so the file on disk was kept as it was. Changes made since then are lost when Soundmap quits."
                if !problems.contains(where: { $0.file == file && $0.line == line }) {
                    problems.removeAll { $0.file == file && $0.line.contains("grown too large to save") }
                    problems.append(FileProblem(file: file, keptAs: nil, partial: false, skipped: [], line: line))
                    if url == settingsURL { settingsLineSeen = false }
                    Log.error("\(file): \(line)")
                }
                return false
            }
            // the same bytes as are there already: nothing to write
            let hash = Data(SHA256.hash(data: data))
            if let known = marks[file], let k = known, k.hash == hash, let cur = Mark(statOf: url), cur.size == k.size, cur.mtime == k.mtime { return true }
            // Written beside the file and moved into place in one step, readable by this person only: settings.json
            // holds the paired phones' tokens (fix round 3, B1: other accounts on this Mac could read them).
            let tmp = folder.appendingPathComponent(".\(file).\(UUID().uuidString).tmp")
            guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            guard rename(tmp.path, url.path) == 0 else {
                let why = String(cString: strerror(errno))
                try? FileManager.default.removeItem(at: tmp)
                throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: why])
            }
            marks[file] = .some(Mark(url: url, data: data))
            writes[file, default: 0] += 1
            return true
        } catch {
            Log.error("settings write failed: \(error)")
            return false
        }
    }
}

public enum Log {
    public static var verbose = ProcessInfo.processInfo.environment["SOUNDMAP_VERBOSE"] != nil
    public static func info(_ s: @autoclosure () -> String) { if verbose { FileHandle.standardError.write(Data(("[soundmap \(stamp())] " + s() + "\n").utf8)) } }
    public static func error(_ s: @autoclosure () -> String) { FileHandle.standardError.write(Data(("[soundmap \(stamp())] ERROR " + s() + "\n").utf8)) }
    private static func stamp() -> String { String(format: "%.2f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 100_000)) }
}

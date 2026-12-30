import Foundation

// Fix round 4 (26 Dec), F1: Soundmap's settings cannot grow without limit, whoever writes them.
//
// The re-tester, with a paired phone's token: `setAppVolume` for made-up app names of 60 KB each, 5 a second. Every
// one became an entry in the settings; the file went from 9 KB to 81.7 MB and Soundmap's memory to 2.9 GB in five
// minutes, and at the next start the file was over the reading limit, so Soundmap "started fresh". The same from a
// file alone: a valid 50 MB file came back as 113 MB.
//
// Three locks, each on its own:
//   1. the remote can only CHANGE what the Mac already knows (`RemoteServer.refusal`), never create an entry;
//   2. the model itself has hard caps (`SettingsLimits`, enforced when a file is read, when the controller's
//      settings change, and again when they are written);
//   3. the store never writes a file it could not read back, and never more than 2 MB (`SettingsStore`).

public enum SettingsLimits {
    public static let apps = 500
    public static let scenes = 100
    public static let outputsPerApp = 16
    public static let pairedPhones = 10
    public static let devices = 500
    /// screen names, screens with / without sound, call apps, restart notes: each list or map
    public static let listEntries = 500
    public static let outputOrder = 64
    public static let triggersPerScene = 32
    /// Every text in the settings, in bytes (UTF-8). A NAME that is longer is shortened; an IDENTIFIER that is
    /// longer (an app, an output, a scene, a token) is not a real one, and its entry is dropped.
    public static let stringBytes = 256
    /// Every text a phone sends that is stored or shown. Longer → the message is refused, nothing is cut.
    public static let remoteTextBytes = 128
    /// An entry for an app that is not running, has only the usual values and was not touched for this long is
    /// dropped when the settings are saved.
    public static let unusedAfter: TimeInterval = 30 * 24 * 60 * 60
    /// The store refuses to write a settings file bigger than this (it reads up to 64 MB).
    public static let writeBytes = 2 << 20

    /// A name of at most `stringBytes` bytes (cut at a character, never in the middle of one).
    public static func name(_ s: String, max: Int = stringBytes) -> String {
        guard s.utf8.count > max else { return s }
        var out = s
        // (whole characters off the end; a 60 KB name is cut in one step first)
        if out.count > max { out = String(out.prefix(max)) }
        while out.utf8.count > max { out.removeLast() }
        return out
    }
    /// Is this a usable identifier? (not empty, at most `stringBytes` bytes)
    public static func isID(_ s: String, max: Int = stringBytes) -> Bool { !s.isEmpty && s.utf8.count <= max }
}

public extension AppSettings {
    /// Only the usual values (a remembered name does not count): nothing is lost when such an entry goes.
    var isDefault: Bool { var a = self; a.lastName = nil; return a == AppSettings() }
}

public extension SoundmapSettings {
    /// O(1): do the counts alone already break a cap? (the controller asks this on every change)
    var overCounts: Bool {
        apps.count > SettingsLimits.apps || scenes.count > SettingsLimits.scenes || pairedPhones.count > SettingsLimits.pairedPhones
            || devices.count > SettingsLimits.devices
    }

    /// Puts the settings inside every cap. `keepFirst`: which app entries matter most when there are more than 500
    /// (true = keep before the others; e.g. the apps that run now). Returns what was dropped, in plain words for the
    /// log ("apps: 329,500 of 330,000 entries").
    @discardableResult
    mutating func enforceLimits(keepFirst: (String) -> Bool = { _ in false }) -> [String] {
        typealias L = SettingsLimits
        var dropped: [String] = []
        func note(_ what: String, _ before: Int, _ after: Int) { if after < before { dropped.append("\(what): \(before - after) of \(before) entries") } }

        // apps
        var n = apps.count
        if apps.keys.contains(where: { !L.isID($0) }) { apps = apps.filter { L.isID($0.key) } }
        if apps.count > L.apps {
            // the ones that matter first: running now, then changed by the person, then real apps before "pid:" ones
            func rank(_ k: String, _ a: AppSettings) -> Int { (keepFirst(k) ? 0 : 4) + (a.isDefault ? 2 : 0) + (k.hasPrefix("pid:") ? 1 : 0) }
            let keep = apps.sorted { (rank($0.key, $0.value), $0.key) < (rank($1.key, $1.value), $1.key) }.prefix(L.apps)
            apps = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        note("apps", n, apps.count)
        for (k, a) in apps where a.outputs.count > L.outputsPerApp || a.outputs.contains(where: { !L.isID($0) })
            || (a.lastName?.utf8.count ?? 0) > L.stringBytes {
            var b = a
            b.outputs = Array(a.outputs.filter { L.isID($0) }.prefix(L.outputsPerApp))
            b.lastName = a.lastName.map { L.name($0) }
            apps[k] = b
            if b.outputs.count < a.outputs.count { dropped.append("apps.\(L.name(k, max: 60)).outputs: \(a.outputs.count - b.outputs.count) of \(a.outputs.count) entries") }
        }

        // devices
        n = devices.count
        if devices.count > L.devices || devices.keys.contains(where: { !L.isID($0) }) {
            let keep = devices.filter { L.isID($0.key) }.sorted { $0.key < $1.key }.prefix(L.devices)
            devices = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        note("devices", n, devices.count)
        for (k, d) in devices where (d.friendlyName?.utf8.count ?? 0) > L.stringBytes || (d.lastSeenName?.utf8.count ?? 0) > L.stringBytes {
            var e = d; e.friendlyName = d.friendlyName.map { L.name($0) }; e.lastSeenName = d.lastSeenName.map { L.name($0) }; devices[k] = e
        }

        // scenes (the built-in ones first, then in their order)
        n = scenes.count
        if scenes.count > L.scenes || scenes.contains(where: { !L.isID($0.id) }) {
            let ok = scenes.filter { L.isID($0.id) }
            scenes = Array((ok.filter(\.builtIn) + ok.filter { !$0.builtIn }).prefix(L.scenes))
        }
        note("scenes", n, scenes.count)
        for i in scenes.indices {
            var s = scenes[i]
            s.name = L.name(s.name); s.subtitle = L.name(s.subtitle); s.symbol = L.name(s.symbol, max: 64)
            if let u = s.defaultOutputUID, !L.isID(u) { s.defaultOutputUID = nil }
            if s.apps.count > L.apps || s.apps.keys.contains(where: { !L.isID($0) }) {
                let keep = s.apps.filter { L.isID($0.key) }.sorted { $0.key < $1.key }.prefix(L.apps)
                s.apps = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
            }
            for (k, a) in s.apps {
                guard let o = a.outputs, o.count > L.outputsPerApp || o.contains(where: { !L.isID($0) }) else { continue }
                var b = a; b.outputs = Array(o.filter { L.isID($0) }.prefix(L.outputsPerApp)); s.apps[k] = b
            }
            if s.triggers.count > L.triggersPerScene { s.triggers = Array(s.triggers.prefix(L.triggersPerScene)) }
            s.triggers = s.triggers.filter {
                switch $0 {
                case .appStarts(let b): return L.isID(b)
                case .deviceConnects(let u): return L.isID(u)
                case .timeWindow: return true
                }
            }
            if s != scenes[i] { scenes[i] = s }
        }

        // paired phones
        n = pairedPhones.count
        if pairedPhones.count > L.pairedPhones || pairedPhones.contains(where: { !L.isID($0.key) || $0.value.utf8.count > L.stringBytes }) {
            let keep = pairedPhones.filter { L.isID($0.key) }.sorted { ($0.value, $0.key) < ($1.value, $1.key) }.prefix(L.pairedPhones)
            pairedPhones = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, L.name($0.value)) })
        }
        note("paired phones", n, pairedPhones.count)

        // the plain lists and maps
        func list(_ a: inout [String], _ max: Int, _ what: String) {
            guard a.count > max || a.contains(where: { !L.isID($0) }) else { return }
            let before = a.count
            a = Array(a.filter { L.isID($0) }.prefix(max))
            note(what, before, a.count)
        }
        list(&preferredOutputOrder, L.outputOrder, "output order")
        list(&screensWithAudio, L.listEntries, "screens with sound")
        list(&screensWithoutSpeakers, L.listEntries, "screens without speakers")
        list(&callApps, L.listEntries, "call apps")
        list(&hiFiGuard.preferredMics, L.outputOrder, "preferred microphones")
        if screenNames.count > L.listEntries || screenNames.contains(where: { !L.isID($0.key) || $0.value.utf8.count > L.stringBytes }) {
            let before = screenNames.count
            let keep = screenNames.filter { L.isID($0.key) }.sorted { $0.key < $1.key }.prefix(L.listEntries)
            screenNames = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, L.name($0.value)) })
            note("screen names", before, screenNames.count)
        }
        if restartDidNotHelp.count > L.listEntries || restartDidNotHelp.keys.contains(where: { !L.isID($0) }) {
            let before = restartDidNotHelp.count
            let keep = restartDidNotHelp.filter { L.isID($0.key) }.sorted { $0.key < $1.key }.prefix(L.listEntries)
            restartDidNotHelp = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
            note("restart notes", before, restartDidNotHelp.count)
        }
        for kp in [\SoundmapSettings.mainOutputUID, \.alertDeviceUID, \.inputDeviceUID, \.activeSceneID] {
            if let v = self[keyPath: kp], !L.isID(v) { self[keyPath: kp] = nil }
        }
        return dropped
    }
}

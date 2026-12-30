import Darwin
import Foundation

public struct DoctorCompare: Hashable, Sendable {
    public var title: String
    public var picture: Bool
    public var sound: Bool
    public var serial: String?
}

public struct DoctorIssue: Hashable, Identifiable, Sendable {
    public enum Kind: String, Sendable { case screenWithoutSound, sampleRate, alertDevice, fallback, service, appSound }
    public var id: String
    public var kind: Kind
    public var title: String
    public var detail: String
    public var compare: [DoctorCompare]
    /// "Repair now" restarts the sound service
    public var repairable: Bool
    public var foundAt: Date
}

/// Something worth knowing that Soundmap cannot repair (fix round 24 Dec, A4): no Repair button, no alarm.
public struct DoctorNote: Hashable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var detail: String
    public var date: Date
}

public struct DoctorCheck: Hashable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var detail: String
    public var ok: Bool
}

public struct DoctorReport: Hashable, Sendable {
    public var screensWithSound: Int
    public var screensExpected: Int
    public var issues: [DoctorIssue]
    public var checks: [DoctorCheck]
    public var date: Date
    public var notes: [DoctorNote] = []

    public var ok: Bool { issues.isEmpty }
    public var needsRepair: Bool { issues.contains { $0.repairable } }
    public var summary: String {
        if let i = issues.first(where: { $0.kind == .screenWithoutSound }) { return i.title }
        if let i = issues.first { return i.title }
        if !notes.isEmpty { return "\(screensWithSound) of \(screensExpected) screens have sound" }
        switch screensExpected {
        case 0: return "Every output is working"
        case 1: return "Your screen has sound"
        case 2: return "Both screens have sound"
        default: return "All \(screensExpected) screens have sound"
        }
    }
    public var headline: String {
        let missing = issues.filter { $0.kind == .screenWithoutSound }.count
        if missing == 1 { return "One screen needs a repair" }
        if missing > 1 { return "\(missing) screens need a repair" }
        if issues.isEmpty, !notes.isEmpty { return notes.count == 1 ? "One screen has no sound" : "\(notes.count) screens have no sound" }
        return issues.isEmpty ? "Everything sounds right" : "\(issues.count == 1 ? "One thing" : "\(issues.count) things") to look at"
    }
    /// Fix round 3 (B6): the checks as the page shows them. The report is from the last look; while the sound service
    /// is not answering, its "Running since …, no errors" is no longer true and is replaced by what is known now.
    public func checksShown(soundServiceWaiting: Bool) -> [DoctorCheck] {
        guard soundServiceWaiting else { return checks }
        var out = checks.filter { $0.id != SoundDoctor.serviceNotAnsweringCheck.id }
        out.append(SoundDoctor.serviceNotAnsweringCheck)
        return out
    }

    public static let empty = DoctorReport(screensWithSound: 0, screensExpected: 0, issues: [], checks: [], date: .distantPast)
    public init(screensWithSound: Int, screensExpected: Int, issues: [DoctorIssue], checks: [DoctorCheck], date: Date, notes: [DoctorNote] = []) {
        self.screensWithSound = screensWithSound; self.screensExpected = screensExpected; self.issues = issues; self.checks = checks
        self.date = date; self.notes = notes
    }
}

/// Everything the doctor looks at (gathered by the controller; built by hand in tests).
public struct DoctorInput {
    public var displays: [DisplayInfo]
    public var outputs: [AudioDevice]
    public var settings: SoundmapSettings
    public var screenAudio: [UInt32: String]
    public var systemAlertUID: String?
    public var systemDefaultUID: String?
    /// device UIDs used together right now (multi-output routes + main)
    public var usedTogether: [[String]]
    public var serviceStart: Date?
    public var now: Date
    public var firstSeenMissing: [String: Date]
    public var nameOfDevice: (String) -> String
    public var nameOfScreen: (DisplayInfo) -> String
    /// Apps whose route has no sound right now (the engine's watchdog is setting them up again)
    public var brokenApps: [AppSoundProblem] = []
    /// Routes the watchdog set up again recently, newest last
    public var recentFixes: [AppSoundProblem] = []
    /// How many apps play through Soundmap right now
    public var appsCarried = 0
}

public struct AppSoundProblem: Hashable, Sendable, Codable {
    public var id: String
    public var name: String
    public var problem: String
    public var date: Date
    public init(id: String, name: String, problem: String, date: Date) { self.id = id; self.name = name; self.problem = problem; self.date = date }
}

public enum SoundDoctor {
    /// This many repairs of one app within an hour make it an issue, not a passing note.
    public static let repeatedLossLimit = 3

    public static func run(_ i: DoctorInput) -> DoctorReport {
        var issues: [DoctorIssue] = []
        var checks: [DoctorCheck] = []
        var notes: [DoctorNote] = []

        // 1. every external screen that carries audio has its sound device
        let expected = i.displays.filter { d in
            !d.isBuiltin && !i.settings.screensWithoutSpeakers.contains(d.stableKey)
                && (d.supportsAudio || i.settings.screensWithAudio.contains(d.stableKey) || i.screenAudio[d.id] != nil)
        }
        let withSound = expected.filter { i.screenAudio[$0.id] != nil }
        let missing = expected.filter { i.screenAudio[$0.id] == nil }
        for d in missing {
            let name = i.nameOfScreen(d)
            // A4: a restart was tried for this screen and did not bring its sound back. Another one will not either
            // (and each restart is a risk): a note, not something to repair.
            if let tried = i.settings.restartDidNotHelp[d.stableKey] {
                notes.append(DoctorNote(id: "screen-\(d.stableKey)", title: "\(name) has a picture but no sound",
                                        detail: Self.restartDidNotHelpText, date: tried))
                continue
            }
            let twins = i.displays.filter { $0.id != d.id && $0.vendorID == d.vendorID && $0.productID == d.productID && $0.serialNumber == d.serialNumber }
            var detail: String
            var compare: [DoctorCompare] = []
            if let twin = twins.first {
                let model = d.name
                detail = "Your two \(brand(d.vendorID)) \(model) screens give the Mac the same serial number, so macOS kept sound for only one of them."
                compare = [DoctorCompare(title: i.nameOfScreen(twin), picture: true, sound: i.screenAudio[twin.id] != nil, serial: String(twin.serialNumber)),
                           DoctorCompare(title: name, picture: true, sound: false, serial: String(d.serialNumber))]
            } else {
                detail = "macOS shows its picture but did not make a sound device for it. Restarting the Mac's sound service usually brings it back."
            }
            // name the user's own speakers if they live on this screen
            let named = i.settings.devices.first { uid, ds in
                ds.friendlyName != nil && (d.edidUUID.map { EDIDUUID.looselyEqual(uid, $0) || uid == $0 } ?? false)
            }
            if let fn = named?.value.friendlyName, fn != name {
                detail += " Your \(fn.lowercasingFirst) \(fn.hasSuffix("s") ? "are" : "is") on the one that lost it."
            }
            issues.append(DoctorIssue(id: "screen-\(d.stableKey)", kind: .screenWithoutSound, title: "\(name) has a picture but no sound",
                                      detail: detail, compare: compare, repairable: true,
                                      foundAt: i.firstSeenMissing[d.stableKey] ?? i.now))
        }
        if !withSound.isEmpty {
            let names = withSound.map(i.nameOfScreen)
            checks.append(DoctorCheck(id: "screens", title: listJoin(names), detail: "Picture and sound both working", ok: true))
        }

        // 2. sample rates of devices used together
        var mismatch: (String, Double, String, Double)? = nil
        for group in i.usedTogether where group.count > 1 {
            let devs = group.compactMap { uid in i.outputs.first { $0.uid == uid } }
            if let a = devs.first, let b = devs.dropFirst().first(where: { abs($0.sampleRate - a.sampleRate) > 1 }) {
                mismatch = (a.uid, a.sampleRate, b.uid, b.sampleRate); break
            }
        }
        if let (a, ra, b, rb) = mismatch {
            issues.append(DoctorIssue(id: "rate", kind: .sampleRate, title: "Crackle risk",
                                      detail: "\(i.nameOfDevice(a)) runs at \(khz(ra)) and \(i.nameOfDevice(b)) at \(khz(rb)). Playing the same app on both can crackle; set both to the same rate in Audio MIDI Setup.",
                                      compare: [], repairable: false, foundAt: i.now))
        } else {
            let rates = Set(i.outputs.filter { $0.transport != .virtual }.map { Int($0.sampleRate) })
            checks.append(DoctorCheck(id: "rate", title: "No crackle risk",
                                      detail: rates.count == 1 ? "All outputs run at \(khz(Double(rates.first!)))" : "Outputs used together share one rate", ok: true))
        }

        // 3. alert sounds go where the user chose
        if let want = i.settings.alertDeviceUID, i.outputs.contains(where: { $0.uid == want }), i.systemAlertUID != want {
            issues.append(DoctorIssue(id: "alert", kind: .alertDevice, title: "Alert sounds moved",
                                      detail: "Alert sounds play on \(i.systemAlertUID.map(i.nameOfDevice) ?? "another device") instead of \(i.nameOfDevice(want)).",
                                      compare: [], repairable: false, foundAt: i.now))
        } else {
            let to = i.systemAlertUID.map(i.nameOfDevice) ?? "the main output"
            checks.append(DoctorCheck(id: "alert", title: "Alert sounds", detail: i.settings.alertDeviceUID == nil ? "Go to \(to)" : "Go to \(to), as you chose", ok: true))
        }

        // 4. preferred output present (or the fallback is in use)
        if let pref = i.settings.preferredOutputOrder.first {
            if !i.outputs.contains(where: { $0.uid == pref }) {
                let using = i.systemDefaultUID.map(i.nameOfDevice) ?? "another output"
                issues.append(DoctorIssue(id: "fallback", kind: .fallback, title: "Backup speaker in use",
                                          detail: "\(i.nameOfDevice(pref)) \(i.nameOfDevice(pref).hasSuffix("s") ? "are" : "is") missing, so sound plays on \(using) until \(i.nameOfDevice(pref).hasSuffix("s") ? "they return" : "it returns").",
                                          compare: [], repairable: false, foundAt: i.now))
            } else {
                let backup = i.settings.preferredOutputOrder.dropFirst().first { uid in i.outputs.contains { $0.uid == uid } }
                checks.append(DoctorCheck(id: "fallback", title: "Backup speaker ready",
                                          detail: backup.map { "\(i.nameOfDevice($0)) takes over if \(i.nameOfDevice(pref).lowercasingFirst) drop\(i.nameOfDevice(pref).hasSuffix("s") ? "" : "s") out" } ?? "Add a second output to the order in Outputs",
                                          ok: true))
            }
        } else if let main = i.systemDefaultUID {
            checks.append(DoctorCheck(id: "fallback", title: "Main output", detail: "\(i.nameOfDevice(main)) is playing", ok: true))
        }

        // headset (input + output on one USB/Bluetooth device)
        if let h = i.outputs.first(where: { ($0.transport == .usb || $0.transport == .bluetooth || $0.transport == .bluetoothLE) && $0.isInput }) {
            checks.append(DoctorCheck(id: "headset", title: "Headset", detail: "\(i.nameOfDevice(h.uid)) mic and output connected", ok: true))
        }

        // 5. every app Soundmap carries still gets its sound out (the engine watchdog)
        for a in i.brokenApps {
            issues.append(DoctorIssue(id: "app-\(a.id)", kind: .appSound, title: "\(a.name) has no sound right now",
                                      detail: "Soundmap noticed that \(a.problem.hasPrefix("its") ? a.problem : "it " + a.problem) and is setting it up again. If it stays silent, press Try again on the panel.",
                                      compare: [], repairable: false, foundAt: a.date))
        }
        // an app that keeps losing its sound is a problem even though each loss was repaired
        let lastHour = i.recentFixes.filter { i.now.timeIntervalSince($0.date) < 3600 && i.now >= $0.date }
        var repeated: Set<String> = []
        for (id, fixes) in Dictionary(grouping: lastHour, by: \.id).sorted(by: { $0.key < $1.key })
        where fixes.count >= repeatedLossLimit && !i.brokenApps.contains(where: { $0.id == id }) {
            repeated.insert(id)
            let name = fixes.last!.name
            issues.append(DoctorIssue(id: "app-\(id)-repeat", kind: .appSound, title: "\(name) lost its sound \(fixes.count) times in the last hour",
                                      detail: "Soundmap set it up again each time, so the gaps were short, but this should not happen. If it goes on, quit and reopen \(name), or press Try again on the panel.",
                                      compare: [], repairable: false, foundAt: fixes.first!.date))
        }
        if i.brokenApps.isEmpty && repeated.isEmpty {
            // fix round 3 (B6): times the way the person's Mac shows them (`PlainTime`)
            if let fix = lastHour.last {
                let n = lastHour.filter { $0.id == fix.id }.count
                checks.append(DoctorCheck(id: "apps", title: "App sound",
                                          detail: n == 1 ? "\(fix.name) lost its sound at \(PlainTime.clock(fix.date)) (\(fix.problem)); Soundmap set it up again"
                                                         : "\(fix.name) lost its sound twice in the last hour, last at \(PlainTime.clock(fix.date)); Soundmap set it up again", ok: true))
            } else if i.appsCarried > 0 {
                checks.append(DoctorCheck(id: "apps", title: "App sound",
                                          detail: i.appsCarried == 1 ? "The app playing through Soundmap has sound" : "All \(i.appsCarried) apps playing through Soundmap have sound", ok: true))
            }
        }

        // 6. the sound service
        if let s = i.serviceStart {
            checks.append(DoctorCheck(id: "service", title: "Sound service", detail: "Running since \(PlainTime.stamp(s, now: i.now)), no errors", ok: true))
        } else {
            issues.append(DoctorIssue(id: "service", kind: .service, title: "Sound service not running",
                                      detail: "The Mac's sound service is not running. Repair starts it again.",
                                      compare: [], repairable: true, foundAt: i.now))
        }

        return DoctorReport(screensWithSound: withSound.count, screensExpected: expected.count, issues: issues, checks: checks, date: i.now, notes: notes)
    }

    /// Fix round 3 (B6): what the "Sound service" check says while the service is not answering. (The page said
    /// "Running since 20:07, no errors" under a banner that said it was not answering.)
    public static let serviceNotAnsweringCheck = DoctorCheck(id: "service", title: "Sound service",
                                                             detail: "Not answering right now. Soundmap is waiting.", ok: false)

    public static let restartDidNotHelpText = "Restarting did not help. The screen is probably asleep, on another input, or its sound is switched off."
    /// What "Repair now" does, in plain words (shown under every Repair button).
    public static let repairExplained = "Restarts the Mac's sound service. All sound stops for a few seconds."

    static func khz(_ r: Double) -> String {
        let k = r / 1000
        return k == k.rounded() ? "\(Int(k)) kHz" : String(format: "%.1f kHz", k)
    }

    static func brand(_ vendor: UInt32) -> String {
        switch vendor {
        case 19501: return "Samsung"
        case 12462: return "Lenovo"
        case 7789: return "LG"
        case 4268: return "Dell"
        case 1552: return "Apple"
        case 1129: return "BenQ"
        case 19762: return "LG"
        default: return ""
        }
    }

    static func listJoin(_ names: [String]) -> String {
        names.count <= 1 ? (names.first ?? "") : names.dropLast().joined(separator: ", ") + ", " + names.last!
    }

    /// One process as any user may see it in the process table.
    public struct ProcessSeen: Equatable, Sendable {
        public var pid: Int32
        public var start: Date
        /// stopped by SIGSTOP right now (shown as state T)
        public var stopped: Bool
    }

    /// Fix round 4 (F3): the processes with that name, with their start time and whether they are stopped. Reads the
    /// process table only (no question to any process); works for other users' processes too.
    public static func processes(named wanted: String) -> [ProcessSeen] {
        var size = 0
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        let count = size / MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count + 16)
        size = procs.count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 3, &procs, &size, nil, 0) == 0 else { return [] }
        var out: [ProcessSeen] = []
        for p in procs.prefix(size / MemoryLayout<kinfo_proc>.stride) {
            var comm = p.kp_proc.p_comm
            let name = withUnsafePointer(to: &comm) { $0.withMemoryRebound(to: CChar.self, capacity: 17) { String(cString: $0) } }
            guard name == wanted else { continue }
            let tv = p.kp_proc.p_starttime
            out.append(ProcessSeen(pid: p.kp_proc.p_pid, start: Date(timeIntervalSince1970: Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6),
                                   stopped: p.kp_proc.p_stat == 4 /* SSTOP */))
        }
        return out
    }

    /// Start time of coreaudiod (nil if it is not running).
    public static func coreaudiodStart() -> Date? {
        var size = 0
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        let count = size / MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count + 16)
        size = procs.count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 3, &procs, &size, nil, 0) == 0 else { return nil }
        for p in procs.prefix(size / MemoryLayout<kinfo_proc>.stride) {
            var comm = p.kp_proc.p_comm
            let name = withUnsafePointer(to: &comm) { $0.withMemoryRebound(to: CChar.self, capacity: 17) { String(cString: $0) } }
            if name == "coreaudiod" {
                let tv = p.kp_proc.p_starttime
                return Date(timeIntervalSince1970: Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6)
            }
        }
        return nil
    }
}

extension String {
    var lowercasingFirst: String {
        // Keep brand names and all-caps words as they are.
        guard let f = first, f.isUppercase, dropFirst().first?.isLowercase == true,
              !["Mac", "Samsung", "Lenovo", "Living", "Apple", "BlackHole"].contains(where: { hasPrefix($0) }) else { return self }
        return f.lowercased() + dropFirst()
    }
}

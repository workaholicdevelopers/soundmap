import Foundation

/// Fix round 4 (26 Dec), F5: what the person is told when "Update helper" did not get the new helper running.
public enum HelperWords {
    /// macOS has the new helper registered but has not started it: the one step that makes it write a new record.
    public static let switchOffAndOn = "macOS has not started the new helper yet. One more step, once: in System Settings › General › Login Items & Extensions, under “Allow in the Background”, switch Soundmap off and then on again. Soundmap notices by itself."
    /// The re-tester's mixed-up state (the helper's registration taken apart and put back several times): after
    /// the switch macOS still refused to start the helper, with a code-signing reason, until the Mac was restarted;
    /// and nothing on screen said so.
    public static let restartTheMac = "macOS still refuses to start the new helper. Restart the Mac: that is what it takes now, and nothing else is needed. Until then Repair stays off, and the old helper is not used."

    /// Does launchd's own description of the helper's job say that macOS refuses to start it for a code-signing
    /// reason? (`launchctl print system/<job>`: "last exit code = 78: EX_CONFIG", "last exit reason =
    /// OS_REASON_CODESIGNING", "job state = spawn failed", "needs LWCR update".)
    public static func refusedBySigning(_ launchctlPrint: String) -> Bool {
        let t = launchctlPrint
        return t.contains("OS_REASON_CODESIGNING") || t.contains("needs LWCR update")
            || (t.contains("last exit code = 78") && (t.contains("spawn scheduled") || t.contains("spawn failed")))
    }

    /// Found in the VM on the final build (27.2): Soundmap lies in the Trash, the same build is installed again, and
    /// macOS starts the helper from the copy in the TRASH (it keeps one record per app and follows the old copy
    /// there). That helper serves nothing and gives the registration back (F4), so "Install" seemed to do nothing.
    /// With the Trash emptied the same press started the helper from the installed app. So the app reads the end of
    /// the helper's own log (anybody may read it) and says what is in the way.
    public static let copyInTrash = "A copy of Soundmap in the Trash is in the way: macOS started the repair helper from there, where it does nothing. Empty the Trash, then press Install again."
    /// The helper's words in its log when it goes because of where its file is (`HelperPlace.Verdict.inTrash.why`).
    public static let trashMark = "its app is in the Trash"

    /// Did a helper say, in the last `within` seconds, that it was started from the Trash? `log`: the end of the
    /// helper's log; every line begins with its time, "yyyy-MM-dd HH:mm:ss.SSS".
    public static func startedFromTrash(log: String, now: Date = Date(), within: TimeInterval = 300) -> Bool {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        for line in log.split(separator: "\n").suffix(4) where line.contains(trashMark) && line.count > 23 {
            guard let at = f.date(from: String(line.prefix(23))) else { continue }
            let age = now.timeIntervalSince(at)
            if age >= -5, age <= within { return true }
        }
        return false
    }

    /// Found in the VM on the final build (27.2): Soundmap is replaced by a newer one while the OLD helper's process
    /// is not running. The next knock starts the NEW helper's file, but under the terms launchd took from the old
    /// registration: build 6's had no start at load, no restart after a kill, and 5 s to finish after SIGTERM
    /// (`launchctl print`: "parent bundle version = 6", "exit timeout = 5", no "runatload"), so F3's clean-up
    /// would not hold. The app compares the build launchd names with its own; another build reads as "the repair
    /// helper is from an older version", and "Update helper" registers it again (measured: one press, then
    /// "parent bundle version = 7", "exit timeout = 20", "runatload").
    public static func jobBuild(_ launchctlPrint: String) -> String? {
        for line in launchctlPrint.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("parent bundle version = ") else { continue }
            let v = t.dropFirst("parent bundle version = ".count).trimmingCharacters(in: .whitespaces)
            return v.isEmpty ? nil : v
        }
        return nil
    }
    /// false when launchd does not say (nothing is held against the helper then).
    public static func jobIsFromAnotherBuild(_ launchctlPrint: String, mine: String) -> Bool {
        guard let b = jobBuild(launchctlPrint), !mine.isEmpty else { return false }
        return b != mine
    }

    /// The line after a try that left the helper registered but silent. `triedBefore`: the person has already been
    /// shown the switch-off-and-on step in this run of Soundmap.
    public static func stuck(launchctlPrint: String, triedBefore: Bool) -> String {
        triedBefore && refusedBySigning(launchctlPrint) ? restartTheMac : switchOffAndOn
    }
}

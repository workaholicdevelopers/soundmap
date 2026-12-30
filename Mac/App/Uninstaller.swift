import AppKit
import ServiceManagement
import SoundmapCore

/// Fix round 24 Dec, part 2 (4): the documented way to uninstall Soundmap (Settings › Uninstall Soundmap, or
/// `Soundmap --uninstall` for the VM tests).
///
/// After an uninstall of 2.0.2 the helper could stay registered and running as root. The helper is
/// a launchd job of its own and does not go with the app's folder. This removes everything Soundmap registered with
/// macOS (the repair helper, the login item), then moves the app to the Trash. The settings stay.
/// (Second line of defence, for an app that was dragged to the Trash anyway: the helper itself exits within half a
/// minute once its app is gone or has been replaced, see Helper/main.swift.)
enum Uninstaller {
    struct Outcome {
        var lines: [String] = []
        /// false: something Soundmap registered is still there; `whatToDo` says how to remove it by hand
        var clean = true
        static let whatToDo = "macOS did not let go of Soundmap's repair helper. Open System Settings › General › Login Items & Extensions and switch Soundmap off under “Allow in the Background”. After the next restart of the Mac it is gone."
    }

    /// Removes the helper and the login item. `done` on the main queue.
    static func removeBackgroundItems(done: @escaping (Outcome) -> Void) {
        var out = Outcome()
        // also one that still waits for the person's approval (found in the VM: it was left behind)
        switch SMAppService.mainApp.status {
        case .enabled, .requiresApproval:
            do { try SMAppService.mainApp.unregister(); out.lines.append("login item removed") }
            catch { out.lines.append("the login item could not be removed: \(error.localizedDescription)") }
        default:
            out.lines.append("no login item was registered")
        }
        HelperRepairService().removeHelper { line, clean in
            out.lines.append(line)
            if !clean { out.clean = false }
            done(out)
        }
    }

    /// Fix round 4 (F4): every other process of Soundmap quits (the running app first, which lets go of every app's
    /// sound on its way out; its guardian goes with it; a second copy too, also one that runs from the Trash).
    /// Asked nicely first; what is still there after 5 s is ended. `done` on the main queue with what was done.
    static func quitOthers(done: @escaping ([String]) -> Void) {
        // (not this process's own children: its guardian goes by itself the moment this process has gone)
        let found = SoundmapProcesses.others().filter { $0.parent != getpid() }
            .filter { ParentProof.isSignedSoundmap($0.pid) || $0.path == HelperPlace.currentPath() }
        guard !found.isEmpty else { done([]); return }
        // the app (and any second copy): SIGTERM is its clean way out (taps released, settings saved, guardian told)
        for p in found where p.isApp { kill(p.pid, SIGTERM) }
        DispatchQueue.global(qos: .userInitiated).async {
            let pids = Set(found.map(\.pid))
            func left() -> [pid_t] { SoundmapProcesses.others().map(\.pid).filter(pids.contains) }
            var end = Date().addingTimeInterval(5)
            while !left().isEmpty && Date() < end { Thread.sleep(forTimeInterval: 0.1) }
            // a guardian goes by itself when its app has gone; whatever is left now is ended
            let stuck = left()
            for pid in stuck { kill(pid, SIGKILL) }
            end = Date().addingTimeInterval(1)
            while !left().isEmpty && Date() < end { Thread.sleep(forTimeInterval: 0.05) }
            let still = left()
            var lines = ["Soundmap that was running quit (\(found.filter(\.isApp).count) app, \(found.filter { !$0.isApp }.count) helper process)"]
            if !stuck.isEmpty { lines.append("\(stuck.count) did not quit by itself and was ended") }
            if !still.isEmpty { lines.append("still running: \(still.map(String.init).joined(separator: ", "))") }
            DispatchQueue.main.async { done(lines) }
        }
    }

    /// Everything: (the other processes of Soundmap,) background items, then the app itself into the Trash.
    /// `done` on the main queue.
    static func run(moveToTrash: Bool, quitOthers quit: Bool = false, done: @escaping (Outcome) -> Void) {
        guard quit else { run(moveToTrash: moveToTrash, done: done); return }
        quitOthers { lines in
            run(moveToTrash: moveToTrash) { out in
                var out = out
                out.lines = lines + out.lines
                done(out)
            }
        }
    }

    /// Everything: background items, then the app itself into the Trash. `done` on the main queue.
    static func run(moveToTrash: Bool, done: @escaping (Outcome) -> Void) {
        removeBackgroundItems { out in
            var out = out
            if moveToTrash {
                do {
                    try FileManager.default.trashItem(at: Bundle.main.bundleURL, resultingItemURL: nil)
                    out.lines.append("Soundmap moved to the Trash")
                } catch {
                    out.lines.append("Soundmap could not be moved to the Trash (\(error.localizedDescription)): move it there by hand")
                }
            }
            done(out)
        }
    }
}

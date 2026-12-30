import AppKit
import ServiceManagement
import SoundmapCore

/// Hidden test mode for the VM: `Soundmap --helper status|install|repair|allowance|replace|uninstall` prints one line and exits.
/// `repair` restarts the sound service of the machine it runs on: for disposable test VMs only.
enum HelperCLI {
    static func run(_ cmd: String) -> Never {
        let svc = HelperRepairService()
        func out(_ s: String) { print(s); fflush(stdout) }
        switch cmd {
        case "status":
            out("helper: \(svc.statusText) (ready=\(svc.isReady)); launchd: job \(HelperRepairService.jobLoaded() ? "loaded" : "not loaded"), process \(HelperRepairService.helperPID().map { "pid \($0)" } ?? "not running"); login item \(SMAppService.mainApp.status == .enabled ? "on" : "off")")
            exit(0)
        case "install":
            let ok = svc.install()
            out("install: ready=\(ok) — \(svc.statusText)")
            exit(ok ? 0 : 2)
        case "repair":
            let before = SoundDoctor.coreaudiodStart()
            // as the app does it: the helper is asked first whether a restart is allowed; a helper that cannot say
            // (one left behind by an older Soundmap) is never asked to restart anything
            svc.allowance { a in
                guard let a else { out("repair: not done. \(SoundmapController.oldHelperText)"); exit(6) }
                guard a.allowed else { out("repair: not done. \(a.reason)"); exit(3) }
              svc.restartSoundService { ok, msg in
                // give launchd a moment to start coreaudiod again
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    let after = SoundDoctor.coreaudiodStart()
                    out("repair: ok=\(ok) msg=\(msg) sound service start before=\(before.map { "\($0)" } ?? "?") after=\(after.map { "\($0)" } ?? "?")")
                    exit(ok ? 0 : 3)
                }
            }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 25) { out("repair: timed out"); exit(4) }
            RunLoop.main.run()
            exit(5)
        case "allowance":
            svc.allowance { a in
                if let a { out("allowance: allowed=\(a.allowed) until=\(a.until.map { "\($0)" } ?? "now") reason=\(a.reason)") } else { out("allowance: the helper could not be asked") }
                exit(0)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { out("allowance: timed out"); exit(4) }
            RunLoop.main.run()
            exit(5)
        case "login":
            // "Open at login" as the Settings switch does it (to prove that uninstalling removes it)
            do { try SMAppService.mainApp.register() } catch { out("login item: \(error.localizedDescription)") }
            out("login item: \(SMAppService.mainApp.status == .enabled ? "on" : "not on (status \(SMAppService.mainApp.status.rawValue))")")
            exit(0)
        case "replace-as-app":
            // exactly what the "Update helper" button runs: the app starts `--helper replace` as a second process
            svc.replaceHelper { ok, msg in out("replace-as-app: ready=\(ok) \(msg.isEmpty ? svc.statusText : msg)"); exit(ok ? 0 : 2) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 170) { out("replace-as-app: timed out"); exit(4) }
            RunLoop.main.run()
            exit(5)
        case "replace":
            // what "Update helper" does: unregister, register again (the helper inside this copy of the app)
            svc.replaceHelperHere { ok, msg in out("replace: ready=\(ok) \(msg.isEmpty ? svc.statusText : msg)"); exit(ok ? 0 : 2) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 150) { out("replace: timed out"); exit(4) }
            RunLoop.main.run()
            exit(5)
        case "uninstall":
            // what Settings › Uninstall does, without moving the app to the Trash
            Uninstaller.run(moveToTrash: false) { o in out("uninstall: " + o.lines.joined(separator: "; ") + (o.clean ? "" : " — " + Uninstaller.Outcome.whatToDo)); exit(o.clean ? 0 : 7) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { out("uninstall: timed out"); exit(4) }
            RunLoop.main.run()
            exit(5)
        default:
            out("usage: --helper status|install|repair|allowance|replace|uninstall|login"); exit(1)
        }
    }
}

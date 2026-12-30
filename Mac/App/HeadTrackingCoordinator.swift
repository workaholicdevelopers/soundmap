import Foundation
import SoundmapCore
import UserNotifications

/// Runs head tracking when the person asked for it and Space is playing on headphones (SPEC v2 V4): the headphones'
/// own motion sensors when they have them, else the camera if allowed; nothing otherwise. Checked once a second.
@MainActor
final class HeadTrackingCoordinator {
    let c: SoundmapController
    let camera = CameraHeadTracker()
    let motion = HeadphoneMotionWatcher()
    private var timer: Timer?

    init(controller: SoundmapController) {
        c = controller
        camera.onPose = { [weak self] pose, seen in
            MainActor.assumeIsolated {
                guard let self, self.camera.state == .running else { return }
                self.c.setHeadPose(yaw: pose.yaw, pitch: pose.pitch, roll: pose.roll)
                var h = self.c.headTracking
                h.yaw = pose.yaw; h.pitch = pose.pitch; h.roll = pose.roll; h.faceSeen = seen
                if h != self.c.headTracking { self.c.headTracking = h }
            }
        }
        camera.onState = { [weak self] st in MainActor.assumeIsolated { self?.cameraState(st) } }
        motion.onChange = { [weak self] _ in MainActor.assumeIsolated { self?.evaluate() } }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.evaluate() } }
    }

    func stop() { timer?.invalidate(); camera.stop(); motion.stop() }
    func recentre() { camera.recentre() }

    private func cameraState(_ st: CameraHeadTracker.State) {
        var h = c.headTracking
        h.cameraOn = st == .running || st == .starting
        h.permissionDenied = st == .denied
        switch st {
        case .denied: h.problem = "Soundmap may not use the camera. Allow it in System Settings › Privacy & Security › Camera."; h.problemShort = "Camera not allowed"
        case .noCamera: h.problem = "No camera found. Connect a webcam (or use a Continuity Camera) for head tracking."; h.problemShort = "No camera found"
        case .failed(let why): h.problem = "The camera did not start (\(why))."; h.problemShort = "Camera didn't start"
        case .waitingForPermission:
            h.problem = "macOS is asking whether Soundmap may use the camera. Head tracking starts when you allow it."
            h.problemShort = "Waiting for camera permission"
        default: h.problem = nil; h.problemShort = nil
        }
        if st != .running { h.faceSeen = false }
        // "camera" only while it really runs or starts (M4): with no camera the UI says so instead of "looking for your face"
        if h.source == .camera && !h.cameraOn { h.source = .none; h.yaw = 0; h.pitch = 0; h.roll = 0; c.setHeadPose(yaw: 0, pitch: 0, roll: 0) }
        if h != c.headTracking { c.headTracking = h }
    }

    func evaluate() {
        let s = c.settings.space
        let wanted = s.headTracking && c.spaceRendering
        // headphones with motion sensors: known Apple models say so; others are asked only while tracking is wanted
        let known = HeadphoneMotionWatcher.modelHasMotion(c.cardHeadphones?.info)
        if wanted && known == nil { motion.watch() } else if !wanted { motion.stop() }
        let hpMotion = known ?? motion.connected
        if c.headphoneMotion != hpMotion { c.headphoneMotion = hpMotion }
        var h = c.headTracking
        if wanted && hpMotion {
            // the headphones track the head themselves: the camera's last pose must not stay in the mixer (L4)
            if camera.state != .off || h.source == .camera { camera.stop(); c.setHeadPose(yaw: 0, pitch: 0, roll: 0) }
            h.source = .headphones; h.cameraOn = false; h.faceSeen = false; h.yaw = 0; h.pitch = 0; h.roll = 0; h.problem = nil; h.problemShort = nil
        } else if wanted && s.cameraAllowed {
            if camera.state == .off { camera.start() }
            let runs = camera.state == .running || camera.state == .starting
            h.source = runs ? .camera : .none
            h.cameraOn = runs
            if !runs { h.faceSeen = false; h.yaw = 0; h.pitch = 0; h.roll = 0 }
        } else {
            if camera.state != .off || h.source == .camera { camera.stop(); c.setHeadPose(yaw: 0, pitch: 0, roll: 0) }
            h.source = .none; h.cameraOn = false; h.faceSeen = false; h.yaw = 0; h.pitch = 0; h.roll = 0
            h.problem = nil; h.problemShort = nil; h.permissionDenied = false
        }
        if h != c.headTracking { c.headTracking = h }
    }
}

/// Low-battery alerts as notifications (asks for permission the first time one is due).
enum BatteryNotifier {
    static func post(_ a: BatteryAlerts.Alert) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { ok, _ in
            guard ok else { return }
            let n = UNMutableNotificationContent()
            n.title = "\(a.name): \(a.level) % left"
            n.body = a.part == "Battery" ? "Charge them soon." : "The \(a.part.lowercased()) AirPod is at \(a.level) %. Put it in its case soon."
            center.add(UNNotificationRequest(identifier: "battery-\(a.part)-\(a.threshold)", content: n, trigger: nil))
        }
    }
}

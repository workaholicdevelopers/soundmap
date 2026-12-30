import AVFoundation
import CoreMotion
import Foundation
import Vision

/// Listener head rotation in degrees, in the spatial mixer's sense: yaw > 0 = the head turned to the listener's right
/// (a sound straight ahead then moves to the left ear), pitch > 0 = looking up, roll > 0 = tilted to the right.
public struct HeadPose: Equatable, Sendable {
    public var yaw: Double, pitch: Double, roll: Double
    public init(yaw: Double = 0, pitch: Double = 0, roll: Double = 0) { self.yaw = yaw; self.pitch = pitch; self.roll = roll }
    public static let zero = HeadPose()
    var magnitude: Double { max(abs(yaw), abs(pitch), abs(roll)) }
}

/// Vision face pose (radians, camera frame) -> listener head pose.
/// A Mac camera hands over unmirrored frames: a face turned to the person's own right points to the image's left, and
/// Vision reports a negative yaw for it (Tests/Fixtures/faces: both paintings face image-left, yaw < 0; their mirror
/// images give yaw > 0). So head yaw = −Vision yaw. Rotating a frame clockwise gives a negative Vision roll; a head
/// tilted to the person's right shows as a counter-clockwise turn in an unmirrored frame, so head roll = +Vision roll.
public enum FacePoseMapper {
    public static func headPose(visionYaw: Double, visionPitch: Double, visionRoll: Double, mirrored: Bool = false) -> HeadPose {
        let d = 180 / Double.pi
        let yaw = -visionYaw * d * (mirrored ? -1 : 1)
        let roll = visionRoll * d * (mirrored ? -1 : 1)
        return HeadPose(yaw: yaw, pitch: visionPitch * d, roll: roll)
    }
}

/// Smooths raw camera poses for the spatial mixer (SPEC v2 V4):
///  - exponential smoothing (~0.12 s) and a small dead zone, so a still head gives a still image;
///  - pose relative to the centre (`recentre()` makes the current direction the front);
///  - auto re-centre: a head held off-centre (> 8°) and still (moving < 2.5°) for 6 s becomes the new front, glided in
///    over about a second (looking at another screen for a while moves "front" there, like AirPods do);
///  - no face for 1 s: the output glides back to the front and `faceSeen` is false; the centre is kept for when the face returns.
public struct HeadPoseFilter: Sendable {
    public static let smoothing = 0.12, deadZone = 1.0, stillLimit = 2.5, autoAfter = 6.0, offCentre = 8.0, lostAfter = 1.0
    public static let maxYaw = 80.0, maxPitch = 45.0, maxRoll = 45.0

    public private(set) var output = HeadPose.zero
    public private(set) var faceSeen = false
    public private(set) var autoRecentres = 0
    private var smoothed: HeadPose?
    private var centre = HeadPose.zero
    private var centreTarget: HeadPose?
    private var lastFace: Double = -1e9
    private var lastTime: Double?
    private var stillSince: Double?
    private var stillRef = HeadPose.zero
    public init() {}

    /// Makes the current head direction the front.
    public mutating func recentre() {
        if let s = smoothed { centre = s; centreTarget = nil }
        output = .zero; stillSince = nil
    }

    /// Feeds one camera frame (nil = no face in it) taken at `t` seconds. Returns the pose for the mixer.
    @discardableResult
    public mutating func update(_ raw: HeadPose?, at t: Double) -> HeadPose {
        let dt = max(0, min(0.5, t - (lastTime ?? t)))
        lastTime = t
        let a = dt > 0 ? 1 - exp(-dt / Self.smoothing) : 1
        if let raw {
            lastFace = t
            if !faceSeen { faceSeen = true }
            guard var s = smoothed else {
                smoothed = raw
                if centre == .zero { centre = raw }   // the first face seen is the front
                output = clampRelative(raw); return output
            }
            s.yaw += (raw.yaw - s.yaw) * a; s.pitch += (raw.pitch - s.pitch) * a; s.roll += (raw.roll - s.roll) * a
            smoothed = s
            // auto re-centre
            let rel = HeadPose(yaw: s.yaw - centre.yaw, pitch: s.pitch - centre.pitch, roll: s.roll - centre.roll)
            if rel.magnitude > Self.offCentre {
                let moved = HeadPose(yaw: s.yaw - stillRef.yaw, pitch: s.pitch - stillRef.pitch, roll: s.roll - stillRef.roll).magnitude
                if stillSince == nil || moved > Self.stillLimit { stillSince = t; stillRef = s }
                else if t - stillSince! >= Self.autoAfter, centreTarget == nil {
                    centreTarget = s; autoRecentres += 1; stillSince = nil
                }
            } else { stillSince = nil }
            if let target = centreTarget {
                let g = dt > 0 ? 1 - exp(-dt / 0.35) : 1
                centre.yaw += (target.yaw - centre.yaw) * g; centre.pitch += (target.pitch - centre.pitch) * g; centre.roll += (target.roll - centre.roll) * g
                if HeadPose(yaw: target.yaw - centre.yaw, pitch: target.pitch - centre.pitch, roll: target.roll - centre.roll).magnitude < 0.5 { centre = target; centreTarget = nil }
            }
            let next = clampRelative(s)
            // dead zone: tiny changes do not move the image
            if abs(next.yaw - output.yaw) > Self.deadZone || abs(next.pitch - output.pitch) > Self.deadZone || abs(next.roll - output.roll) > Self.deadZone
                || centreTarget != nil || next.magnitude < Self.deadZone {
                output = next
            }
        } else if t - lastFace >= Self.lostAfter {
            faceSeen = false
            let g = dt > 0 ? 1 - exp(-dt / 0.4) : 1
            output.yaw -= output.yaw * g; output.pitch -= output.pitch * g; output.roll -= output.roll * g
            if output.magnitude < 0.05 { output = .zero }
            stillSince = nil
        }
        return output
    }

    private func clampRelative(_ s: HeadPose) -> HeadPose {
        HeadPose(yaw: max(-Self.maxYaw, min(Self.maxYaw, s.yaw - centre.yaw)),
                 pitch: max(-Self.maxPitch, min(Self.maxPitch, s.pitch - centre.pitch)),
                 roll: max(-Self.maxRoll, min(Self.maxRoll, s.roll - centre.roll)))
    }
}

/// One frame -> the largest face's head pose (Vision face rectangles, revision 3: yaw, pitch and roll).
public enum VisionPoseEstimator {
    public static func pose(in image: CGImage, mirrored: Bool = false) -> HeadPose? {
        run(VNImageRequestHandler(cgImage: image, options: [:]), mirrored: mirrored)
    }
    public static func pose(in buffer: CVPixelBuffer, mirrored: Bool = false) -> HeadPose? {
        run(VNImageRequestHandler(cvPixelBuffer: buffer, options: [:]), mirrored: mirrored)
    }
    private static func run(_ h: VNImageRequestHandler, mirrored: Bool) -> HeadPose? {
        let req = VNDetectFaceRectanglesRequest()
        req.revision = VNDetectFaceRectanglesRequestRevision3
        guard (try? h.perform([req])) != nil,
              let face = req.results?.filter({ $0.confidence > 0.5 }).max(by: { $0.boundingBox.width < $1.boundingBox.width }),
              let yaw = face.yaw?.doubleValue else { return nil }
        return FacePoseMapper.headPose(visionYaw: yaw, visionPitch: face.pitch?.doubleValue ?? 0, visionRoll: face.roll?.doubleValue ?? 0, mirrored: mirrored)
    }
}

/// Camera head tracking: a webcam at 15 frames a second, Vision on a background queue, the filter, and the pose
/// delivered on the main queue. Nothing is saved or sent anywhere. Start it only after the user opted in.
public final class CameraHeadTracker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    /// `waitingForPermission`: macOS is asking whether Soundmap may use the camera (fix round v2-2: not "camera on")
    public enum State: Equatable { case off, waitingForPermission, starting, running, denied, noCamera, failed(String) }
    public private(set) var state: State = .off
    /// main queue: (pose for the mixer, face seen)
    public var onPose: ((HeadPose, Bool) -> Void)?
    public var onState: ((State) -> Void)?
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "soundmap.head-tracking", qos: .userInitiated)
    private var filter = HeadPoseFilter()
    private var configured = false
    private var recentreWanted = false

    public override init() { super.init() }

    /// Bumped by every start and stop: a late answer from the permission prompt or a late camera start that belongs to an
    /// earlier request is ignored (L4: Space turned off while the prompt was up must leave the camera off).
    private var generation = 0

    public func start() {
        guard state == .off || state == .denied || state == .noCamera || { if case .failed = state { return true }; return false }() else { return }
        generation += 1
        let g = generation
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: begin(g)
        case .notDetermined:
            set(.waitingForPermission)
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async {
                    guard g == self.generation else { return }   // stopped while the prompt was up
                    ok ? self.begin(g) : self.set(.denied)
                }
            }
        default: set(.denied)
        }
    }

    public func stop() {
        generation += 1
        queue.async { if self.session.isRunning { self.session.stopRunning() } }
        filter = HeadPoseFilter()
        set(.off)
    }

    public func recentre() { queue.async { self.filter.recentre() } }

    private func set(_ s: State) { state = s; onState?(s) }

    private func begin(_ g: Int) {
        set(.starting)
        queue.async {
            if !self.configured {
                guard let cam = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                        ?? AVCaptureDevice.default(for: .video) else { DispatchQueue.main.async { if g == self.generation { self.set(.noCamera) } }; return }
                do {
                    let input = try AVCaptureDeviceInput(device: cam)
                    self.session.beginConfiguration()
                    self.session.sessionPreset = .vga640x480
                    if self.session.canAddInput(input) { self.session.addInput(input) }
                    let out = AVCaptureVideoDataOutput()
                    out.alwaysDiscardsLateVideoFrames = true
                    out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                    out.setSampleBufferDelegate(self, queue: self.queue)
                    if self.session.canAddOutput(out) { self.session.addOutput(out) }
                    self.session.commitConfiguration()
                    try cam.lockForConfiguration()
                    cam.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 15)
                    cam.unlockForConfiguration()
                    self.configured = true
                } catch {
                    DispatchQueue.main.async { if g == self.generation { self.set(.failed("\(error.localizedDescription)")) } }; return
                }
            }
            self.session.startRunning()
            let running = self.session.isRunning
            DispatchQueue.main.async {
                // stopped meanwhile: the late start is undone at once instead of running until the next check
                guard g == self.generation else { self.queue.async { if self.session.isRunning { self.session.stopRunning() } }; return }
                self.set(running ? .running : .failed("the camera did not start"))
            }
        }
    }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let px = CMSampleBufferGetImageBuffer(sb) else { return }
        let t = CMSampleBufferGetPresentationTimeStamp(sb).seconds
        let raw = VisionPoseEstimator.pose(in: px, mirrored: connection.isVideoMirrored)
        let out = filter.update(raw, at: t)
        let seen = filter.faceSeen
        DispatchQueue.main.async { self.onPose?(out, seen) }
    }
}

/// Headphones with motion sensors: the spatial mixer tracks the head itself (kAudioUnitProperty_SpatialMixerEnableHeadTracking).
/// Known Apple models say it from their product ID; for others CMHeadphoneMotionManager is asked (only once the user
/// turned head tracking on: it may ask for Motion permission).
public final class HeadphoneMotionWatcher: NSObject, CMHeadphoneMotionManagerDelegate {
    private let manager = CMHeadphoneMotionManager()
    public private(set) var connected = false
    public var onChange: ((Bool) -> Void)?
    private var watching = false
    public override init() { super.init() }

    public static func modelHasMotion(_ info: HeadphoneInfo?) -> Bool? { info?.model?.hasMotion }

    public func watch() {
        guard !watching, manager.isDeviceMotionAvailable else { return }
        watching = true
        manager.delegate = self
        manager.startDeviceMotionUpdates(to: .main) { [weak self] m, _ in
            guard let self, m != nil, !self.connected else { return }
            self.connected = true; self.onChange?(true)
        }
    }
    public func stop() { guard watching else { return }; manager.stopDeviceMotionUpdates(); watching = false; if connected { connected = false; onChange?(false) } }
    public func headphoneMotionManagerDidConnect(_ manager: CMHeadphoneMotionManager) { connected = true; onChange?(true) }
    public func headphoneMotionManagerDidDisconnect(_ manager: CMHeadphoneMotionManager) { connected = false; onChange?(false) }
}

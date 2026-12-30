import CoreAudio
import Foundation
import Observation

/// Live input level of a microphone (only runs while the Microphone page is open).
///
/// Fix round 24 Dec (D1): opening and closing the device are calls into the Mac's sound service, so they run on the
/// meter's own queue; `start`, `stop` and `isRunning` never wait.
public final class MicMeter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "soundmap.mic-meter", qos: .userInitiated)
    // queue only
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let peak = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    private let lock = NSLock()
    private var wanted = false
    public init() { peak.initialize(to: 0) }
    deinit {
        // the IO proc (if any) is taken off on the queue; the peak cell is freed after it
        let pk = peak, dev = deviceID, pid = procID
        queue.async {
            if let pid { AudioDeviceStop(dev, pid); AudioDeviceDestroyIOProcID(dev, pid) }
            pk.deallocate()
        }
    }

    public func start(uid: String) {
        lock.lock(); wanted = true; lock.unlock()
        queue.async { [self] in
            CA.offMain()
            close()
            guard isRunning, let id = CA.deviceID(forUID: uid) else { return }
            deviceID = id
            let pk = peak
            let block: AudioDeviceIOBlock = { _, inInput, _, _, _ in
                let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput))
                var m: Float = 0
                for b in list {
                    guard let d = b.mData else { continue }
                    let n = Int(b.mDataByteSize) / 4
                    let f = d.assumingMemoryBound(to: Float.self)
                    for i in 0..<n { m = max(m, abs(f[i])) }
                }
                pk.pointee = max(pk.pointee, m)
            }
            var pid: AudioDeviceIOProcID?
            guard AudioDeviceCreateIOProcIDWithBlock(&pid, id, nil, block) == noErr, let pid else { return }
            procID = pid
            AudioDeviceStart(id, pid)
        }
    }

    public func stop() {
        lock.lock(); wanted = false; lock.unlock()
        queue.async { [self] in close() }
    }

    private func close() {
        if let pid = procID { CA.offMain(); AudioDeviceStop(deviceID, pid); AudioDeviceDestroyIOProcID(deviceID, pid) }
        procID = nil
    }

    /// The meter is meant to run (it may still be opening its device).
    public var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return wanted }
    public func takePeak() -> Float { let v = peak.pointee; peak.pointee = 0; return v }
}

/// What the remote server shows in the UI (pairing code, connected phones).
@Observable
public final class RemoteStatus {
    public var running = false
    public var port: UInt16 = 7655
    public var connected: [String] = []
    public var pairingCode: String?
    /// The name phones see over Bonjour.
    public var macName = ""
    public var pairingExpires: Date?
    public var lastError: String?
    /// nil = not known yet; true = the Mac is advertised on the network; false = macOS blocks Local Network for Soundmap
    public var localNetwork: Bool?
    public init() {}
}

import XCTest
@testable import SoundmapCore

/// Read-only probe of the real displays (CoreGraphics + IORegistry). Never touches audio.
/// Opt in only from a separate test environment. The standard test script keeps this off.
final class ProbeTests: XCTestCase {
    func testProbeRealDisplays() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SOUNDMAP_PROBE"] == "1")
        let p = SystemDisplays()
        let drivers = Set(p.displayAudioDriverUIDs())
        for d in p.displays() {
            // each screen got its own framebuffer: the week it was made is the week in its sound device's name
            if let made = SystemDisplays.manufactured(d.id), let e = d.edidUUID.flatMap(EDIDUUID.parse) {
                XCTAssertEqual(e.week, made.week, "\(d.name) at \(d.frame) is matched to the wrong sound device")
            } else { XCTFail("no manufacture date for \(d.name)") }
            print("PROBE display \(d.name) frame=\(d.frame) rot=\(d.rotation) main=\(d.isMain) edid=\(d.edidUUID ?? "-") audioDriver=\(d.edidUUID.map { drivers.contains($0) } ?? false) supportsAudio=\(d.supportsAudio)")
        }
        print("PROBE hints=\(SystemDisplays.displayHintUUIDs()) drivers=\(drivers.sorted())")
    }
}

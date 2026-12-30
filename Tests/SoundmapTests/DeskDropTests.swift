import AppKit
import SoundmapCore
@testable import SoundmapUI
import SwiftUI
import XCTest

/// Round 2: every drop on the Desk Map went to the last output chip. Drops now land by point; these tests pin the
/// mapping from a point to the chip or screen under it, on the demo-desk fixture and at the widths the tester used.
@MainActor
final class DeskDropTests: XCTestCase {
    func makeController(extraOutputs: Int = 0) throws -> SoundmapController {
        var fx = try DeskFixture.load(fixtureURL("demo-desk"))
        for i in 0..<extraOutputs {
            fx.devices.append(AudioDevice(id: 900 + UInt32(i), uid: "extra-\(i)", name: "Extra Output \(i + 1)", transport: .usb,
                                          outputChannels: 2, inputChannels: 0, sampleRate: 48_000, hasHardwareVolume: true, isAlive: true, isHidden: false))
        }
        let audio = fx.makeAudioSystem(missingAudio: false)
        let c = SoundmapController(audio: audio, displays: fx.makeDisplays(missingAudio: false), processInfo: fx.makeProcessInfo(),
                                   windows: FakeWindowList(), engine: FakeEngine(), store: nil, repair: FakeRepairService())
        var s = c.settings
        s.onboardingDone = true
        c.settings = s
        c.start(live: false)
        return c
    }

    func testEveryChipAndScreenGetsItsOwnDrops() throws {
        for extra in [0, 3] {
            let c = try makeController(extraOutputs: extra)
            let canvas = DeskMapCanvas(c: c)
            for width in [700.0, 1000.0, 1600.0] {
                let size = CGSize(width: width, height: 640)
                let placed = canvas.layout(in: DeskMapCanvas.mapRect(size: size, chipRows: canvas.chipRows(width: size.width)))
                let chips = canvas.chipLayout(size: size, placed: placed)
                XCTAssertGreaterThanOrEqual(chips.count, 3, "need first, middle and last chips")
                let map = canvas.dropMap(chips: chips, placed: placed)
                for ch in chips {
                    XCTAssertEqual(map.target(at: ch.center), .chip(ch.uid), "chip \(ch.name) at width \(width)")
                    // the icon at the chip's left and the end of its label belong to it too
                    XCTAssertEqual(map.target(at: CGPoint(x: ch.center.x - canvas.chipHalfWidth(ch) + 5, y: ch.center.y)), .chip(ch.uid))
                    XCTAssertEqual(map.target(at: CGPoint(x: ch.center.x + canvas.chipHalfWidth(ch) - 5, y: ch.center.y + 12)), .chip(ch.uid))
                }
                // neighbours never overlap, so the first chip is never the last
                for (a, b) in zip(chips, chips.dropFirst()) where a.center.y == b.center.y {
                    let mid = CGPoint(x: (a.center.x + b.center.x) / 2, y: a.center.y)
                    let t = map.target(at: mid)
                    XCTAssert(t == nil || t == .chip(a.uid) || t == .chip(b.uid), "between \(a.name) and \(b.name): \(String(describing: t))")
                }
                for pl in placed {
                    XCTAssertEqual(map.target(at: CGPoint(x: pl.rect.midX, y: pl.rect.midY)), .screen(pl.display.id))
                }
                XCTAssertNil(map.target(at: CGPoint(x: 2, y: 2)), "the header is not a drop target")
            }
        }
    }

    /// Round 2: at 1024 wide the "Display 1 · main" caption sat on the output chips.
    func testScreenCaptionsStayClearOfTheChips() throws {
        for extra in [0, 3, 6] {
            let c = try makeController(extraOutputs: extra)
            let canvas = DeskMapCanvas(c: c)
            for size in [CGSize(width: 700, height: 560), CGSize(width: 760, height: 640), CGSize(width: 1000, height: 700)] {
                let placed = canvas.layout(in: DeskMapCanvas.mapRect(size: size, chipRows: canvas.chipRows(width: size.width)))
                let chips = canvas.chipLayout(size: size, placed: placed)
                let topChip = chips.map { $0.center.y - 17 }.min() ?? .infinity
                for pl in placed where !canvas.captionAbove(pl, placed) {
                    XCTAssertLessThanOrEqual(pl.rect.maxY + 44, topChip, "caption of \(pl.display.name) at \(size), \(chips.count) chips")
                }
            }
        }
    }

    func testDroppingOnAChipRoutesThatApp() throws {
        let c = try makeController()
        let canvas = DeskMapCanvas(c: c)
        let size = CGSize(width: 1000, height: 640)
        let placed = canvas.layout(in: DeskMapCanvas.mapRect(size: size, chipRows: canvas.chipRows(width: size.width)))
        let chips = canvas.chipLayout(size: size, placed: placed)
        let app = try XCTUnwrap(c.playingApps.first)
        let map = canvas.dropMap(chips: chips, placed: placed)
        var hover: String?
        for ch in [chips.first!, chips[chips.count / 2], chips.last!] {
            guard case .chip(let uid)? = map.target(at: ch.center) else { return XCTFail("no chip at \(ch.center)") }
            let delegate = DeskDropDelegate(map: map, hover: Binding(get: { hover }, set: { hover = $0 }),
                                            perform: { b, t in if case .chip(let u) = t { c.setOutputs(b, [u]) } })
            delegate.perform(app.bundleID, .chip(uid))
            XCTAssertEqual(uid, ch.uid)
            XCTAssertEqual(c.playingApps.first { $0.bundleID == app.bundleID }?.outputs, [ch.uid])
        }
    }

    /// Round 3 (R3-3): on a one-screen Mac the orbs of apps without a window sat on the screen's caption, and with
    /// 9 such apps one orb was hidden behind another. They now float in their own band under the caption.
    func testWindowlessOrbsNeverCoverTheCaptionOrEachOther() throws {
        for count in [1, 2, 9] {
            var fx = try DeskFixture.load(fixtureURL("demo-desk"))
            fx.displays = [fx.displays[0]]
            fx.devices.append(AudioDevice(id: 990, uid: "extra-a", name: "Studio Headphones", transport: .usb, outputChannels: 2, inputChannels: 0,
                                          sampleRate: 48_000, hasHardwareVolume: true, isAlive: true, isHidden: false))
            fx.apps = fx.apps.map { var a = $0; a.windowOnDisplay = nil; a.playing = false; return a }
            for i in 0..<count {
                fx.apps.append(.init(bundleID: "pid:\(7200 + i)", name: "afplay · \(7200 + i)", pid: 7200 + Int32(i), playing: true, volume: 1,
                                     outputs: [i % 2 == 0 ? "extra-a" : fx.defaultOutput], level: 0.5))
            }
            let c = SoundmapController(audio: fx.makeAudioSystem(missingAudio: false), displays: fx.makeDisplays(missingAudio: false),
                                       processInfo: fx.makeProcessInfo(), windows: FakeWindowList(), engine: FakeEngine(), store: nil,
                                       repair: FakeRepairService())
            var st = c.settings; st.onboardingDone = true; c.settings = st
            c.start(live: false)
            let canvas = DeskMapCanvas(c: c)
            for (w, h) in [(760.0, 600.0), (1000.0, 640.0), (1500.0, 900.0)] {
                let size = CGSize(width: w, height: h)
                let orbRows = canvas.floatingOrbRows(width: w)
                let placed = canvas.layout(in: DeskMapCanvas.mapRect(size: size, chipRows: canvas.chipRows(width: w), orbRows: orbRows))
                let chips = canvas.chipLayout(size: size, placed: placed, orbRows: orbRows)
                let orbs = canvas.orbLayout(placed: placed, chips: chips, mapWidth: w)
                let mine = orbs.filter { $0.bundleID.hasPrefix("pid:72") }
                XCTAssertEqual(mine.count, count, "every app has an orb (\(count) apps, \(w) wide)")
                func frame(_ o: DeskMapCanvas.Orb) -> CGRect { CGRect(x: o.center.x - o.size * 0.75, y: o.center.y - o.size * 0.75, width: o.size * 1.5, height: o.size * 1.5) }
                for o in mine {
                    let f = frame(o)
                    XCTAssertGreaterThanOrEqual(f.minX, 28); XCTAssertLessThanOrEqual(f.maxX, w - 28)
                    for pl in placed {
                        let caption = CGRect(x: pl.rect.minX, y: pl.rect.maxY + 8, width: pl.rect.width, height: 32)
                        XCTAssertFalse(f.intersects(caption), "orb on the caption (\(count) apps, \(w) wide)")
                    }
                    for (_, r) in canvas.dropMap(chips: chips, placed: placed).chips {
                        XCTAssertFalse(f.insetBy(dx: 4, dy: 4).intersects(r), "orb on a chip (\(count) apps, \(w) wide)")
                    }
                    XCTAssertFalse(o.targets.isEmpty, "every orb shows where its sound goes")
                }
                for (i, a) in mine.enumerated() {
                    for b in mine[(i + 1)...] { XCTAssertFalse(frame(a).insetBy(dx: 1, dy: 1).intersects(frame(b)), "orbs overlap (\(count) apps, \(w) wide)") }
                }
            }
        }
    }
}

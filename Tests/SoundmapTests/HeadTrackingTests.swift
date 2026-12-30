import AppKit
import XCTest
@testable import SoundmapCore

/// Camera head tracking without a camera: synthetic pose sequences through the filter, still frames (public-domain
/// paintings, mirrored and rotated) through Vision, and the resulting pose through the spatial renderer.
final class HeadTrackingTests: XCTestCase {
    func frame(_ name: String) throws -> CGImage {
        let b = Bundle(for: FixtureAnchor.self)
        let url = b.url(forResource: name, withExtension: "jpg", subdirectory: "Fixtures/faces")
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/faces/\(name).jpg")
        return try XCTUnwrap(NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
    }

    func transformed(_ img: CGImage, mirror: Bool = false, rotate degrees: Double = 0) -> CGImage {
        let w = img.width, h = img.height
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(gray: 0.5, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.translateBy(x: CGFloat(w) / 2, y: CGFloat(h) / 2)
        if mirror { ctx.scaleBy(x: -1, y: 1) }
        ctx.rotate(by: CGFloat(-degrees * .pi / 180))   // positive = clockwise on screen
        ctx.draw(img, in: CGRect(x: -CGFloat(w) / 2, y: -CGFloat(h) / 2, width: CGFloat(w), height: CGFloat(h)))
        return ctx.makeImage()!
    }

    // MARK: Vision stage

    func testVisionPoseFromRecordedFrames() throws {
        let mona = try frame("mona-lisa"), pearl = try frame("pearl-earring")
        let m = try XCTUnwrap(VisionPoseEstimator.pose(in: mona), "a face is found")
        let mm = try XCTUnwrap(VisionPoseEstimator.pose(in: transformed(mona, mirror: true)))
        let p = try XCTUnwrap(VisionPoseEstimator.pose(in: pearl))
        let pm = try XCTUnwrap(VisionPoseEstimator.pose(in: transformed(pearl, mirror: true)))
        print(String(format: "Vision head yaw: Mona Lisa %.1f° (mirrored %.1f°), Pearl Earring %.1f° (mirrored %.1f°)", m.yaw, mm.yaw, p.yaw, pm.yaw))
        // both sitters face the image's left = turned to their own right: positive head yaw; mirrors flip it
        XCTAssertGreaterThan(m.yaw, 10); XCTAssertLessThan(mm.yaw, -10)
        XCTAssertGreaterThan(p.yaw, m.yaw + 10, "the Pearl Earring girl is turned further")
        XCTAssertEqual(m.yaw, -mm.yaw, accuracy: 6)
        // a frame rotated clockwise = head tilted to the person's left = negative roll (and the reverse)
        let cw = try XCTUnwrap(VisionPoseEstimator.pose(in: transformed(mona, rotate: 20)))
        let ccw = try XCTUnwrap(VisionPoseEstimator.pose(in: transformed(mona, rotate: -20)))
        print(String(format: "Vision head roll: rotated +20° -> %.1f°, −20° -> %.1f°", cw.roll, ccw.roll))
        XCTAssertLessThan(cw.roll, -10); XCTAssertGreaterThan(ccw.roll, 10)
        // the camera's mirror flag flips yaw back
        XCTAssertEqual(try XCTUnwrap(VisionPoseEstimator.pose(in: transformed(mona, mirror: true), mirrored: true)).yaw, m.yaw, accuracy: 6)
        // no face: nil
        let blank = CGContext(data: nil, width: 320, height: 240, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        blank.setFillColor(gray: 0.4, alpha: 1); blank.fill(CGRect(x: 0, y: 0, width: 320, height: 240))
        XCTAssertNil(VisionPoseEstimator.pose(in: blank.makeImage()!))
    }

    // MARK: filter

    func testFilterSmoothsRecentresAndHoldsStill() {
        var f = HeadPoseFilter()
        var t = 0.0
        // looking straight ahead at a slightly turned camera: the first face is the front
        for _ in 0..<30 { f.update(HeadPose(yaw: 12, pitch: -5, roll: 0), at: t); t += 1 / 15 }
        XCTAssertEqual(f.output, .zero)
        // a quick turn to the right by 30°: followed within ~0.4 s, no overshoot
        var outs: [Double] = []
        for _ in 0..<15 { outs.append(f.update(HeadPose(yaw: 42, pitch: -5, roll: 0), at: t).yaw); t += 1 / 15 }
        XCTAssertEqual(outs.last!, 30, accuracy: 1.5)
        XCTAssertGreaterThan(outs[6], 20, "follows within 0.4 s")
        XCTAssertLessThanOrEqual(outs.max()!, 30.01, "no overshoot")
        // camera noise of ±0.6° around a still head: the output does not move
        let held = f.output.yaw
        for i in 0..<30 { f.update(HeadPose(yaw: 42 + (i % 2 == 0 ? 0.6 : -0.6), pitch: -5, roll: 0), at: t); t += 1 / 15 }
        XCTAssertEqual(f.output.yaw, held, accuracy: 1.0)
        // Re-centre: the current direction becomes the front
        f.recentre()
        XCTAssertEqual(f.update(HeadPose(yaw: 42, pitch: -5, roll: 0), at: t).yaw, 0, accuracy: 0.5)
        t += 1 / 15
        // limits
        for _ in 0..<60 { f.update(HeadPose(yaw: 200, pitch: 90, roll: -90), at: t); t += 1 / 15 }
        XCTAssertEqual(f.output.yaw, HeadPoseFilter.maxYaw); XCTAssertEqual(f.output.pitch, HeadPoseFilter.maxPitch)
    }

    func testAutoRecentreAfterAStillPeriod() {
        var f = HeadPoseFilter()
        var t = 0.0
        for _ in 0..<15 { f.update(HeadPose(), at: t); t += 1 / 15 }
        // the listener turns to the TV on the left (−40°) and stays there
        var at5 = 0.0
        while t < 12 {
            let y = f.update(HeadPose(yaw: -40, pitch: 0, roll: 0), at: t).yaw
            if abs(t - 5) < 0.04 { at5 = y }
            t += 1 / 15
        }
        XCTAssertEqual(at5, -40, accuracy: 1.5, "still turned after 5 s")
        XCTAssertEqual(f.output.yaw, 0, accuracy: 1, "after 6 s still, that direction became the front")
        XCTAssertEqual(f.autoRecentres, 1)
        // a head that keeps moving is never re-centred
        var g = HeadPoseFilter()
        var u = 0.0
        while u < 20 { g.update(HeadPose(yaw: 20 + 10 * sin(u), pitch: 0, roll: 0), at: u); u += 1 / 15 }
        XCTAssertEqual(g.autoRecentres, 0)
    }

    func testNoFaceGlidesToTheFrontAndKeepsTheCentre() {
        var f = HeadPoseFilter()
        var t = 0.0
        for _ in 0..<15 { f.update(HeadPose(yaw: 5, pitch: 0, roll: 0), at: t); t += 1 / 15 }
        for _ in 0..<15 { f.update(HeadPose(yaw: 35, pitch: 0, roll: 0), at: t); t += 1 / 15 }
        XCTAssertEqual(f.output.yaw, 30, accuracy: 2)
        // the listener walks away: 0.5 s still holds, after 1 s it glides home and says "no face"
        for _ in 0..<7 { f.update(nil, at: t); t += 1 / 15 }
        XCTAssertTrue(f.faceSeen); XCTAssertEqual(f.output.yaw, 30, accuracy: 2)
        for _ in 0..<45 { f.update(nil, at: t); t += 1 / 15 }
        XCTAssertFalse(f.faceSeen)
        XCTAssertEqual(f.output.yaw, 0, accuracy: 0.5)
        // back again, same seat: the old front still holds
        for _ in 0..<30 { f.update(HeadPose(yaw: 5, pitch: 0, roll: 0), at: t); t += 1 / 15 }
        XCTAssertTrue(f.faceSeen); XCTAssertEqual(f.output.yaw, 0, accuracy: 1)
    }

    // MARK: into the renderer

    func testFramePoseTurnsTheSoundImage() throws {
        // the Pearl Earring frame (head turned right) fed as the listener's pose: a sound ahead moves to the left ear
        let pose = try XCTUnwrap(VisionPoseEstimator.pose(in: try frame("pearl-earring")))
        let r = try SpatialRenderer(config: SpatialRenderConfig(layout: .surround51), sampleRate: 48_000)
        func ild(_ p: HeadPose) -> Double {
            r.setHeadPose(yaw: Float(p.yaw), pitch: Float(p.pitch), roll: Float(p.roll))
            let n = 2048
            let bed = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: 6)
            for c in 0..<6 { let b = UnsafeMutablePointer<Float>.allocate(capacity: n); b.initialize(repeating: 0, count: n); (bed + c).initialize(to: b) }
            let l = UnsafeMutablePointer<Float>.allocate(capacity: n), rr = UnsafeMutablePointer<Float>.allocate(capacity: n)
            defer { for c in 0..<6 { bed[c].deallocate() }; bed.deallocate(); l.deallocate(); rr.deallocate() }
            for _ in 0..<8 { _ = r.render(bed: bed, frames: n, outL: l, outR: rr) }
            bed[2][100] = 1
            _ = r.render(bed: bed, frames: n, outL: l, outR: rr)
            var el = 0.0, er = 0.0
            for f in 0..<n { el += Double(l[f] * l[f]); er += Double(rr[f] * rr[f]) }
            bed[2][100] = 0
            for _ in 0..<2 { _ = r.render(bed: bed, frames: n, outL: l, outR: rr) }
            return 10 * log10(el / er)
        }
        let ahead = ild(.zero), turned = ild(pose), other = ild(HeadPose(yaw: -pose.yaw, pitch: pose.pitch, roll: -pose.roll))
        print(String(format: "centre speaker ILD: head ahead %.1f dB, head as in the frame (yaw %.0f°) %.1f dB, mirrored %.1f dB", ahead, pose.yaw, turned, other))
        XCTAssertLessThan(abs(ahead), 1.5)
        XCTAssertGreaterThan(turned, 4, "head turned right: the front sound is now on the left")
        XCTAssertLessThan(other, -4)
    }
}

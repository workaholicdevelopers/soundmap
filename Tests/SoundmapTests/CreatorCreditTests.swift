import AppKit
@testable import SoundmapUI
import SwiftUI
import XCTest

@MainActor
final class CreatorCreditTests: XCTestCase {
    func testLocalMarksForBothThemes() throws {
        XCTAssertEqual(CreatorCredit.website.absoluteString, "https://workaholicdevelopers.com/")
        var files = Set<URL>()
        for dark in [false, true] {
            let name = CreatorCredit.mark(dark: dark)
            let path = try XCTUnwrap(CreatorCredit.resources.url(forResource: name, withExtension: "png"))
            let image = try XCTUnwrap(NSImage(contentsOf: path))
            XCTAssertGreaterThan(image.size.width, 0)
            XCTAssertGreaterThan(image.size.height, 0)
            files.insert(path)
        }
        XCTAssertEqual(files.count, 2)
    }

    func testCreditFitsBothLayouts() {
        for showVersion in [false, true] {
            let host = NSHostingView(rootView: CreatorCredit(showVersion: showVersion).themed())
            let size = host.fittingSize
            XCTAssertGreaterThan(size.width, 100)
            XCTAssertGreaterThanOrEqual(size.height, 27)
            XCTAssertLessThanOrEqual(size.width, showVersion ? 180 : 300)
            XCTAssertLessThanOrEqual(size.height, 36)
        }
    }

    // A file can be present in the framework while a named SwiftUI image draws nothing.
    func testCreditDrawsTheLogoInBothThemes() throws {
        for dark in [true, false] {
            let view = CreatorCredit().themed().environment(\.colorScheme, dark ? .dark : .light)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 200, height: 38),
                                  styleMask: [.borderless], backing: .buffered, defer: true)
            defer { window.contentView = nil }
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            let size = host.fittingSize
            window.setContentSize(size)
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)

            // The first 28 points contain only the local mark. Both variants have teal artwork.
            let end = min(rep.pixelsWide, Int(28 * CGFloat(rep.pixelsWide) / size.width))
            var tealPixels = 0
            for y in 0..<rep.pixelsHigh {
                for x in 0..<end {
                    guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                    if color.alphaComponent > 0.4 && color.greenComponent > color.redComponent + 0.12 {
                        tealPixels += 1
                    }
                }
            }
            XCTAssertGreaterThan(tealPixels, 12, "Credit mark missing in \(dark ? "dark" : "light") mode")
            XCTAssertFalse(window.isVisible)
        }
    }
}

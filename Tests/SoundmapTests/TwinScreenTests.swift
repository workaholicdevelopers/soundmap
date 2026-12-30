import XCTest
@testable import SoundmapCore

/// 22 Dec: two screens of one model with the same serial number were swapped, so "lower" played on the upper one.
final class TwinScreenTests: XCTestCase {
    func fb(week: Int) -> SystemDisplays.FramebufferAttrs {
        .init(vendor: 0x2222, product: 0x3402, serial: 7, week: week, year: 2022, name: "Studio 24", alnum: nil, hSize: 52, vSize: 29, gamma: 2.2, hdmiLegacy: true)
    }
    func testManufactureWeekTellsTwinsApart() {
        let a = [fb(week: 15), fb(week: 28)]
        XCTAssertEqual(SystemDisplays.pick(a, vendor: 0x2222, product: 0x3402, serial: 7, week: 28, year: 2022, used: []), 1)
        XCTAssertEqual(SystemDisplays.pick(a, vendor: 0x2222, product: 0x3402, serial: 7, week: 15, year: 2022, used: [1]), 0)
        XCTAssertEqual(SystemDisplays.pick(a, vendor: 0x2222, product: 0x3402, serial: 7, week: nil, year: nil, used: []), 0)
        XCTAssertNil(SystemDisplays.pick(a, vendor: 1, product: 1, serial: 7, week: 28, year: 2022, used: []))
    }
}

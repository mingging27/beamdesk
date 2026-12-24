import XCTest
@testable import BeamCore

/// iPadOS only says which buttons are down at the moment. The Mac wants to hear about each press and release.
final class MouseButtonsTests: XCTestCase {
    private var buttons = MouseButtons()

    func testAPressIsReportedOnceAndSoIsTheRelease() {
        XCTAssertEqual(buttons.update(mask: 0b1), .init(pressed: [0]))
        XCTAssertEqual(buttons.update(mask: 0b1), .init(), "누른 채 움직이는 동안 다시 누른 것으로 치면 안 됩니다.")
        XCTAssertEqual(buttons.update(mask: 0), .init(released: [0]))
        XCTAssertEqual(buttons.update(mask: 0), .init())
    }

    func testButtonsAreIndependent() {
        XCTAssertEqual(buttons.update(mask: 0b10), .init(pressed: [1]))
        XCTAssertEqual(buttons.update(mask: 0b11), .init(pressed: [0]))
        XCTAssertEqual(buttons.update(mask: 0b01), .init(released: [1]))
        XCTAssertEqual(buttons.update(mask: 0b100), .init(pressed: [2], released: [0]))
        XCTAssertEqual(buttons.update(mask: 0), .init(released: [2]))
    }

    /// The Mac would take a button that it does not know for the left one.
    func testFurtherButtonsAreLeftOut() {
        XCTAssertEqual(buttons.update(mask: 0b11000), .init())
        XCTAssertEqual(buttons.update(mask: 0b11001), .init(pressed: [0]))
    }
}

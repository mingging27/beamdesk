import XCTest
@testable import BeamHostKit

/// Somebody closes a window and clicks again because the iPad still shows it.
final class ClosedWindowFilterTests: XCTestCase {
    private let dialog = 7
    private let closeButton = CGPoint(x: 100, y: 100)
    private let filter = ClosedWindowFilter()

    /// At 10 s, with the left button, in the dialog.
    private func click(at place: CGPoint? = nil, releasedAt end: CGPoint? = nil) {
        let number = filter.pressed(0, at: place ?? closeButton)
        filter.click(number, wentTo: dialog)
        filter.released(0, at: end ?? place ?? closeButton, at: 10)
    }

    private func ignores(_ button: UInt8 = 0, at place: CGPoint? = nil, after wait: TimeInterval, roundTrip: TimeInterval = 0.07, isDialogOpen: Bool = false) -> Bool {
        filter.ignores(button, at: place ?? closeButton, at: 10 + wait, roundTrip: roundTrip) { $0 != dialog || isDialogOpen }
    }

    func testAnotherClickOnAWindowThatHasJustClosedIsIgnored() {
        click()
        XCTAssertTrue(ignores(after: 0.2))
        XCTAssertTrue(ignores(at: CGPoint(x: 110, y: 95), after: 0.3), "손은 똑같은 점을 다시 누르지 못합니다.")
    }

    func testFastClicksInAWindowThatStaysAllCount() {
        for _ in 1...20 {
            click()
            XCTAssertFalse(ignores(after: 0.12, isDialogOpen: true))
        }
    }

    /// What is behind the window may well be meant once the person has seen it.
    func testAClickCountsAsSoonAsTheIPadHasShownThatTheWindowIsGone() {
        click()
        XCTAssertFalse(ignores(after: 0.4))
        XCTAssertTrue(ignores(after: 0.4, roundTrip: 0.8), "신호가 밀리면 iPad에도 그만큼 늦게 보입니다.")
        XCTAssertFalse(ignores(after: 1.2, roundTrip: 0.8))
    }

    func testAClickSomewhereElseOrWithAnotherButtonCounts() {
        click()
        XCTAssertFalse(ignores(at: CGPoint(x: 100, y: 160), after: 0.2))
        XCTAssertFalse(ignores(1, after: 0.2))
    }

    /// The person has moved the window away and wants what it uncovered.
    func testAClickWhereADraggedWindowWasCounts() {
        let target = CGPoint(x: 500, y: 100)
        click(releasedAt: target)
        XCTAssertFalse(ignores(after: 0.2))
        XCTAssertFalse(ignores(at: target, after: 0.2))
    }

    func testAClickCountsWhileTheMacHasNotSaidWhichWindowItWas() {
        XCTAssertFalse(ignores(after: 0.2))
        let first = filter.pressed(0, at: closeButton)
        filter.released(0, at: closeButton, at: 10)
        XCTAssertFalse(ignores(after: 0.2))
        _ = filter.pressed(0, at: closeButton)
        filter.released(0, at: closeButton, at: 10)
        filter.click(first, wentTo: dialog)
        XCTAssertFalse(ignores(after: 0.2), "늦게 온 답은 그 클릭의 것으로만 쳐야 합니다.")
    }
}

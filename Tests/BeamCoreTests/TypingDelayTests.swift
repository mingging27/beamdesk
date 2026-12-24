import XCTest

/// What somebody who works over a phone's hotspot has to wait for. The networks are made up, so the numbers only show
/// whether a change made it better or worse.
final class TypingDelayTests: XCTestCase {
    private func check(_ result: TypingSimulation.Result, p95: Double, p99: Double, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(result.delays.count, result.keysPressed, "모든 변화가 결국 보여야 합니다.", file: file, line: line)
        XCTAssertLessThan(result.percentile(0.95), p95, result.summary, file: file, line: line)
        XCTAssertLessThan(result.percentile(0.99), p99, result.summary, file: file, line: line)
        XCTAssertLessThanOrEqual(result.keyframes, 2, "잃은 조각은 키프레임 없이 되찾아야 합니다. \(result.summary)", file: file, line: line)
    }

    func testTypingOverAGoodConnection() {
        check(TypingSimulation(.typing, on: .init(), seconds: 40).run(), p95: 160, p99: 170)
    }

    /// By way of a relay in another country. Little gets through while somebody types, but only because little is sent.
    func testLittleTrafficDoesNotPassForASlowLine() {
        let relay = TypingSimulation.Network(oneWay: 0.055, jitter: 0.02, lossRate: 0.006, outageRate: 0.004)
        check(TypingSimulation(.typing, on: relay, seconds: 120).run(), p95: 250, p99: 300)
    }

    /// Radio links lose everything for a few hundredths of a second now and then.
    func testShortOutagesAreHardlyNoticedWhileTyping() {
        check(TypingSimulation(.typing, on: .init(lossRate: 0.003, outageRate: 0.01), seconds: 120).run(), p95: 180, p99: 260)
    }

    func testShortOutagesAreHardlyNoticedWhileScrolling() {
        check(TypingSimulation(.scrolling, on: .init(lossRate: 0.003, outageRate: 0.01), seconds: 40).run(), p95: 250, p99: 350)
    }

    /// Measured on a phone hotspot: about one packet in 200 got lost, and scrolling showed only 18 pictures a second.
    func testAFewLostPacketsDoNotMakeScrollingChoppy() {
        let hotspot = TypingSimulation.Network(oneWay: 0.021, jitter: 0.01, lossRate: 0.006, outageRate: 0.004)
        let result = TypingSimulation(.scrolling, on: hotspot, fps: 60, seconds: 40).run()
        check(result, p95: 120, p99: 160)
        XCTAssertGreaterThan(result.picturesPerSecond, 50, result.summary)
    }

    /// Nothing can be shown during a stall, but nothing should be added to it either.
    func testStallsAddNothingButTheirOwnLength() {
        let stalls = TypingSimulation.Network(stallEvery: 4, stallLength: 0.4)
        check(TypingSimulation(.typing, on: stalls, seconds: 80).run(), p95: 480, p99: 700)
        check(TypingSimulation(.scrolling, on: stalls, seconds: 40).run(), p95: 550, p99: 750)
    }

    /// The longer the way, the more frames are on it, and the more arrive at once after a stall.
    func testNothingIsThrownAwayAfterAStallOnALongWay() {
        let stalls = TypingSimulation.Network(oneWay: 0.06, stallEvery: 4, stallLength: 0.4)
        let result = TypingSimulation(.scrolling, on: stalls, seconds: 40).run()
        check(result, p95: 600, p99: 800)
        XCTAssertEqual(result.keyframes, 1, "멈췄다 몰려온 프레임은 모두 디코딩하면 됩니다. 새로 받을 것은 없습니다.")
    }
}

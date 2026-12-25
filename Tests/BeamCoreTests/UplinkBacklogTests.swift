import XCTest
@testable import BeamCore

/// The iPad sends less while its packets wait in line on the way to the Mac, and exactly as before while they do not.
final class UplinkBacklogTests: XCTestCase {
    private var backlog = UplinkBacklog()
    private var now: TimeInterval = 1_000.000_000_7
    /// The two devices were not switched on at the same time.
    private var macClockIsAheadBy: TimeInterval = -5_000

    /// Sends a ping and waits for the answer. Without waiting, it takes 0.04 s to the Mac and as long to come back.
    private func ping(waiting: TimeInterval = 0, back: TimeInterval = 0.04) {
        let sentAt = now
        backlog.pingSent(at: sentAt)
        now += 0.04 + waiting
        let reachedMacAt = now + macClockIsAheadBy
        now += back
        // What comes back was counted in whole microseconds.
        backlog.pingAnswered(sentAt: (sentAt * 1_000_000).rounded(.down) / 1_000_000, reachedMacAt: reachedMacAt, at: now)
    }

    private var pause: TimeInterval { backlog.pause(at: now) }

    func testAnOrdinaryHotspotChangesNothing() {
        for waiting in [0, 0.03, 0.1, 0.14, 0.02, 0, 0.12, 0.149, 0.06] {
            ping(waiting: waiting)
            XCTAssertEqual(pause, 0, "\(waiting)초 기다린 뒤")
        }
    }

    func testTheLongerPacketsWaitTheLongerThePause() {
        ping()
        for waiting in [0.2, 0.3, 0.45] {
            ping(waiting: waiting)
            XCTAssertEqual(pause, waiting, accuracy: 0.001)
        }
        ping(waiting: 14)
        XCTAssertEqual(pause, 0.5, "아무리 밀려도 0.5초마다는 보내야 합니다.")
    }

    /// If it sent everything again at once, the line would be back at once.
    func testAfterwardsThePauseGetsShorterStepByStep() {
        ping()
        ping(waiting: 3)
        var pauses: [TimeInterval] = []
        while pause > 0, pauses.count < 100 {
            pauses.append(pause)
            ping()
        }
        XCTAssertEqual(pauses, pauses.sorted(by: >))
        XCTAssertGreaterThan(pauses.dropFirst(5).first ?? 0, 0.25)
        XCTAssertTrue((20...40).contains(pauses.count), "\(pauses.count)번 만에 끝났습니다.")
    }

    func testVideoOnTheWayBackDoesNotCount() {
        ping()
        for _ in 0..<20 {
            ping(back: 0.4)
            XCTAssertEqual(pause, 0)
        }
    }

    /// The clock of an iPad that was locked stood still, so afterwards every ping seems to have taken that much longer.
    func testAnIPadThatSleptIsNotSlow() {
        ping()
        macClockIsAheadBy += 300
        ping()
        XCTAssertEqual(pause, 0)
        macClockIsAheadBy -= 7_200
        ping()
        XCTAssertEqual(pause, 0, "맥이 잠들었다 깬 뒤에도 마찬가지입니다.")
        ping(waiting: 0.3)
        XCTAssertEqual(pause, 0.3, accuracy: 0.001)
    }

    func testAWayThatAlwaysTakesLongerBecomesTheUsualOne() {
        ping()
        ping(waiting: 0.25)
        XCTAssertGreaterThan(pause, 0)
        for _ in 0..<120 { ping(waiting: 0.25) }
        XCTAssertEqual(pause, 0, "더 먼 길로 바뀐 것은 밀린 것이 아닙니다.")
        ping(waiting: 0.5)
        XCTAssertEqual(pause, 0.25, accuracy: 0.001)
    }

    /// A lost ping is not a sign of anything, and sending nothing during an outage would only delay its end.
    func testWithoutAnswersItKeepsSending() {
        ping()
        backlog.pingSent(at: now)
        XCTAssertEqual(backlog.pause(at: now + 0.45), 0)
        XCTAssertEqual(backlog.pause(at: now + 0.55), 0.1)
        XCTAssertEqual(backlog.pause(at: now + 30), 0.1)
        now += 30
        ping()
        XCTAssertEqual(pause, 0, "나중 것에 답이 왔으면 그 전 것은 기다리지 않습니다.")
        XCTAssertEqual(backlog.pause(at: now + 30), 0, "보낸 것이 없으면 답이 없는 것도 당연합니다.")
    }
}

/// Movements that may not be sent yet become one.
final class HeldMovementTests: XCTestCase {
    private var held = HeldMovement()

    func testOnlyTheNewestPositionCounts() {
        XCTAssertNil(held.hold(.mouseMove(x: 0.1, y: 0.1, seq: 1)))
        XCTAssertNil(held.hold(.mouseMove(x: 0.2, y: 0.3, seq: 2)))
        XCTAssertEqual(held.take(at: 10, pause: 0), .mouseMove(x: 0.2, y: 0.3, seq: 2))
        XCTAssertNil(held.take(at: 11, pause: 0), "한 번 보낸 것을 또 보내면 안 됩니다.")
    }

    func testAmountsAddUp() {
        XCTAssertNil(held.hold(.mouseMoveDelta(dx: 3, dy: -1, seq: 1)))
        XCTAssertNil(held.hold(.mouseMoveDelta(dx: 2, dy: 4, seq: 2)))
        XCTAssertEqual(held.take(at: 10, pause: 0), .mouseMoveDelta(dx: 5, dy: 3, seq: 2))

        XCTAssertNil(held.hold(.scroll(dx: 0, dy: 8, isPrecise: true, x: 0.5, y: 0.5)))
        XCTAssertNil(held.hold(.scroll(dx: 1, dy: 7, isPrecise: true, x: 0.5, y: 0.6)))
        XCTAssertEqual(held.take(at: 11, pause: 0), .scroll(dx: 1, dy: 15, isPrecise: true, x: 0.5, y: 0.6))
    }

    func testDifferentMovementsKeepTheirOrder() {
        let kinds: [InputEvent] = [
            .mouseMove(x: 0.1, y: 0.1, seq: 1), .scroll(dx: 0, dy: 1, isPrecise: false), .scroll(dx: 0, dy: 9, isPrecise: true),
            .scroll(dx: 0, dy: 9, isPrecise: true, x: 0.5, y: 0.5), .mouseMoveDelta(dx: 1, dy: 1, seq: 2)
        ]
        XCTAssertNil(held.hold(kinds[0]))
        for (earlier, later) in zip(kinds, kinds.dropFirst()) {
            XCTAssertEqual(held.hold(later), earlier)
        }
        XCTAssertEqual(held.take(at: 10, pause: 0), kinds.last)
    }

    func testThePauseIsBetweenTwoOfThem() {
        XCTAssertNil(held.hold(.mouseMove(x: 0.1, y: 0.1, seq: 1)))
        XCTAssertNotNil(held.take(at: 10, pause: 0.3), "한참 만에 처음 움직인 것은 기다릴 이유가 없습니다.")
        XCTAssertNil(held.hold(.mouseMove(x: 0.2, y: 0.1, seq: 2)))
        XCTAssertNil(held.take(at: 10.29, pause: 0.3))
        XCTAssertNotNil(held.take(at: 10.31, pause: 0.3))
    }
}

import XCTest
@testable import BeamCore
@testable import BeamHostKit

final class ActivityLogTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    /// Anybody in the same Wi-Fi can connect as often as they like.
    func testKnockingAgainAndAgainDoesNotPushAnythingOut() {
        var log = ActivityLog()
        log.add("로그인함", level: .success, at: start)
        for attempt in 0..<5_000 {
            let now = start.addingTimeInterval(1 + Double(attempt) / 10)
            log.add("192.168.35.66이 접속함", level: .info, at: now)
            log.add("192.168.35.66의 접속을 거절함", level: .warn, at: now)
        }
        XCTAssertEqual(log.entries.map(\.message), ["192.168.35.66의 접속을 거절함", "192.168.35.66이 접속함", "로그인함"])
        XCTAssertEqual(log.entries.map(\.count), [5_000, 5_000, 1])
        XCTAssertEqual(log.entries.map(\.firstAt), [1, 1, 0].map(start.addingTimeInterval))
        XCTAssertEqual(log.entries[0].latestAt, start.addingTimeInterval(500.9))
    }

    func testSomebodyWhoIsLockedOutOnlyTakesOneLine() {
        var log = ActivityLog()
        for second in 0..<900 {
            log.add(LoginRefusal.tooManyAttempts(retryAfter: 900 - second).reason, level: .warn, at: start.addingTimeInterval(Double(second)))
        }
        XCTAssertEqual(log.entries.map(\.count), [900])
    }

    func testTheSameThingLaterIsANewLine() {
        var log = ActivityLog()
        for (message, seconds) in [("연결됨", 0.0), ("끊김", 10), ("연결됨", 20), ("연결됨", 200)] {
            log.add(message, level: .info, at: start.addingTimeInterval(seconds))
        }
        XCTAssertEqual(log.entries.map(\.message), ["연결됨", "끊김", "연결됨"])
        XCTAssertEqual(log.entries.map(\.count), [1, 1, 2])
        log.add("끊김", level: .error, at: start.addingTimeInterval(201))
        XCTAssertEqual(log.entries.count, 4, "중요도가 다르면 다른 줄입니다.")
    }

    func testOnlyTheNewestLinesAreKept() {
        var log = ActivityLog()
        for number in 0..<1_000 { log.add("\(number)", level: .info, at: start) }
        XCTAssertEqual(log.entries.count, 300)
        XCTAssertEqual(log.entries.first?.message, "999")
    }
}

import XCTest
@testable import BeamCore

final class LinkPingTests: XCTestCase {

    func testPingAndPongSurviveTheWire() {
        let ping = LinkPing(sentAtUs: 9_876_543_210, lastRTTUs: 52_000)
        XCTAssertEqual(LinkPing(body: ping.encodeInner().dropFirst()), ping)
        XCTAssertEqual(ping.encodeInner().first, InnerPayloadType.linkPing.rawValue)

        let pong = LinkPong(echoedSentAtUs: 9_876_543_210, hostTimeUs: 123, inFlightFrames: 7)
        XCTAssertEqual(LinkPong(body: pong.encodeInner().dropFirst()), pong)
        XCTAssertEqual(pong.encodeInner().first, InnerPayloadType.linkPong.rawValue)
    }

    func testTruncatedPacketsAreRejected() {
        let ping = LinkPing(sentAtUs: 1, lastRTTUs: 2).encodeInner().dropFirst()
        let pong = LinkPong(echoedSentAtUs: 1, hostTimeUs: 2, inFlightFrames: 3).encodeInner().dropFirst()
        XCTAssertNil(LinkPing(body: ping.dropLast()))
        XCTAssertNil(LinkPong(body: pong.dropLast()))
        XCTAssertNil(LinkPing(body: Data()))
    }

    // MARK: - Is the iPad still there?

    func testMeasuredHotspotStallsDoNotLookLikeLeaving() {
        var presence = ClientPresence(at: 0)
        var now: TimeInterval = 0
        for stall in [0.4, 0.8, 1.4, 0.7] {
            now += stall
            XCTAssertFalse(presence.check(at: now))
            XCTAssertEqual(presence.status, .here, "\(stall)초 멈춤")
            presence.heard(at: now)
        }
    }

    func testThreeSecondsOfSilenceHoldTheStreamAndAnyPacketBringsItBack() {
        var presence = ClientPresence(at: 0)
        XCTAssertFalse(presence.check(at: 2.9))
        XCTAssertEqual(presence.status, .here)
        XCTAssertFalse(presence.check(at: 3.0))
        XCTAssertEqual(presence.status, .silent)
        presence.heard(at: 3.4)
        XCTAssertEqual(presence.status, .here)
        XCTAssertFalse(presence.check(at: 6.3))
        XCTAssertEqual(presence.status, .here)
    }

    func testOneMinuteOfSilenceEndsTheSession() {
        var presence = ClientPresence(at: 0)
        XCTAssertFalse(presence.check(at: 59.9))
        XCTAssertTrue(presence.check(at: 60))
    }

    func testAPausedIPadIsKeptUntilItWouldNeedTouchIDAnyway() {
        var presence = ClientPresence(at: 0)
        presence.pause(at: 1)
        XCTAssertEqual(presence.status, .paused)
        // A ping that was already on its way must not start the stream again.
        presence.heard(at: 1.05)
        XCTAssertEqual(presence.status, .paused)
        XCTAssertFalse(presence.check(at: 1 + 10 * 60), "10분 안에 돌아오면 같은 연결을 써야 합니다.")
        XCTAssertTrue(presence.check(at: 1 + 11 * 60))
    }

    func testResumingCountsAsBeingHeard() {
        var presence = ClientPresence(at: 0)
        presence.pause(at: 1)
        presence.resume(at: 400)
        XCTAssertEqual(presence.status, .here)
        XCTAssertFalse(presence.check(at: 402))
        XCTAssertEqual(presence.status, .here)
    }
}

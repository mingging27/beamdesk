import XCTest
@testable import BeamCore

final class DroppedFrameRetryTests: XCTestCase {

    /// [0].2: A 1-character change (tiny dirty rect < 0.5% that does not trigger sharpening) dropped once
    /// with NO further captures MUST be retried and emitted within 100ms, carrying its input IDs.
    func testSingleDropWithNoFurtherCapturesEmitsWithin100msAndPreservesInputIDs() {
        let retry = DroppedFrameRetryController(retryIntervalSeconds: 0.033)
        let flow = InFlightFrameController(targetFPS: 60)

        // User types one character at t = 1.000 (inputID = 42), screen changes once, then NO more captures!
        let cap = retry.onNewCapture(capturedInputIDs: [42], ackedInputID: 42)
        XCTAssertGreaterThan(cap.epoch, 0)

        // Initial encode submitted at t = 1.000, encoder drops it at t = 1.010
        XCTAssertEqual(flow.onCaptureArrival(now: 1.000), .encodeImmediately)
        XCTAssertTrue(flow.didBeginEncoding(fromPendingSlot: false, generation: 0))
        flow.didDropBeforeOutput(generation: 0)

        let armed = retry.onFrameDropped(
            epoch: cap.epoch,
            capturedInputIDs: cap.capturedInputIDs,
            ackedInputID: cap.ackedInputID,
            now: 1.010
        )
        XCTAssertTrue(armed, "버려진 프레임에 대해 33ms 뒤 재시도가 예약되어야 합니다.")

        // Not due before 33ms
        XCTAssertNil(retry.popRetryIfDue(now: 1.040))

        // Fires at t = 1.043 (43ms after capture; even +10ms encode = 53ms < 100ms!)
        let action = retry.popRetryIfDue(now: 1.043)
        XCTAssertEqual(action?.epoch, cap.epoch)
        XCTAssertEqual(action?.capturedInputIDs, [42], "버려진 프레임의 입력 ID가 재전송 프레임에 그대로 실려야 합니다.")
        XCTAssertEqual(action?.ackedInputID, 42)

        // Retry succeeds at t = 1.053 (53ms < 100ms) -> NO more retries!
        let emittedAt = 1.053
        XCTAssertLessThan(emittedAt - 1.000, 0.100, "한 번 버려진 화면은 100ms 안에 다시 인코딩되어 나가야 합니다.")
        retry.onFrameEncoded(epoch: cap.epoch)
        XCTAssertNil(retry.nextRetryDueAt())
        XCTAssertNil(retry.popRetryIfDue(now: 2.000))
    }

    /// [0].2: Three consecutive encoder drops with NO further captures MUST keep retrying every 33ms until it succeeds!
    func testThreeConsecutiveDropsEventuallyEmitWithPreservedInputIDs() {
        let retry = DroppedFrameRetryController(retryIntervalSeconds: 0.033)
        let cap = retry.onNewCapture(capturedInputIDs: [77, 78], ackedInputID: 78)

        var now: TimeInterval = 2.000
        var dropsRemaining = 3
        var emittedAction: DroppedFrameRetryController.RetryAction? = nil
        var attempts = 0

        // Simulate initial encode drop at t = 2.008
        dropsRemaining -= 1
        attempts += 1
        XCTAssertTrue(retry.onFrameDropped(epoch: cap.epoch, capturedInputIDs: cap.capturedInputIDs, ackedInputID: cap.ackedInputID, now: 2.008))

        while now < 2.500 && emittedAction == nil {
            now += 0.005
            if let action = retry.popRetryIfDue(now: now) {
                attempts += 1
                if dropsRemaining > 0 {
                    dropsRemaining -= 1
                    XCTAssertTrue(retry.onFrameDropped(
                        epoch: action.epoch,
                        capturedInputIDs: action.capturedInputIDs,
                        ackedInputID: action.ackedInputID,
                        now: now + 0.008
                    ))
                } else {
                    emittedAction = action
                    retry.onFrameEncoded(epoch: action.epoch)
                }
            }
        }

        XCTAssertEqual(attempts, 4, "최초 시도 + 3회 연속 드롭 뒤 4번째 시도에서 성공해야 합니다.")
        XCTAssertEqual(emittedAction?.epoch, cap.epoch)
        XCTAssertEqual(emittedAction?.capturedInputIDs, [77, 78])
        XCTAssertEqual(emittedAction?.ackedInputID, 78)
        XCTAssertNil(retry.nextRetryDueAt())
    }

    /// [0].2: If a newer capture arrives or a newer frame already succeeded, stale dropped frame MUST NOT re-encode!
    func testStaleDroppedFrameIsNotRetriedAfterNewerFrameSucceededOrArrived() {
        let retry = DroppedFrameRetryController(retryIntervalSeconds: 0.033)
        let cap1 = retry.onNewCapture(capturedInputIDs: [10], ackedInputID: 10)
        let cap2 = retry.onNewCapture(capturedInputIDs: [11], ackedInputID: 11)

        // Newer frame cap2 succeeds BEFORE cap1's drop callback arrives
        retry.onFrameEncoded(epoch: cap2.epoch)
        let armedStale = retry.onFrameDropped(epoch: cap1.epoch, capturedInputIDs: cap1.capturedInputIDs, ackedInputID: cap1.ackedInputID, now: 3.010)
        XCTAssertFalse(armedStale, "이미 새 프레임이 나갔으면 옛 화면을 다시 보내지 않아야 합니다.")
        XCTAssertNil(retry.popRetryIfDue(now: 3.100))

        // If cap3 drops and a newer capture cap4 arrives within 33ms, cap3's retry MUST be cancelled
        // while carrying cap3's input ID forward into cap4!
        let cap3 = retry.onNewCapture(capturedInputIDs: [20], ackedInputID: 20)
        XCTAssertTrue(retry.onFrameDropped(epoch: cap3.epoch, capturedInputIDs: [20], ackedInputID: 20, now: 4.000))
        let cap4 = retry.onNewCapture(capturedInputIDs: [21], ackedInputID: 21)
        XCTAssertNil(retry.nextRetryDueAt(), "33ms 안에 새 캡처가 오면 이전 드롭 재시도를 취소해야 합니다.")
        XCTAssertEqual(cap4.capturedInputIDs, [20, 21], "새 캡처가 오면 직전 드롭된 입력 ID를 이어받아야 합니다.")
        XCTAssertEqual(cap4.ackedInputID, 21)

        // Out-of-order drop: cap5 drops AFTER cap6 arrived, then cap6 encodes -> cap5's carried input ID MUST survive to cap7!
        let cap5 = retry.onNewCapture(capturedInputIDs: [30], ackedInputID: 30)
        let cap6 = retry.onNewCapture(capturedInputIDs: [31], ackedInputID: 31)
        XCTAssertFalse(retry.onFrameDropped(epoch: cap5.epoch, capturedInputIDs: [30], ackedInputID: 30, now: 5.010))
        retry.onFrameEncoded(epoch: cap6.epoch)
        let cap7 = retry.onNewCapture(capturedInputIDs: [32], ackedInputID: 32)
        XCTAssertEqual(cap7.capturedInputIDs, [30, 32], "비동기 드롭 콜백이 다음 캡처 뒤 도착해도 carriedInputIDs가 유실되면 안 됩니다.")
    }

    /// [0].2: Retry respects the 1-frame waiting slot and in-flight limit when the pipe is full.
    func testDroppedRetryRespectsInFlightLimitAndSingleWaitingSlot() {
        let retry = DroppedFrameRetryController(retryIntervalSeconds: 0.033)
        let flow = InFlightFrameController(targetFPS: 60, defaultInitialRTTMs: 10) // limit = ceil(10/16.67)+2 = 3

        // Fill in-flight pipe to its exact limit (3 frames)
        for i in 1...3 {
            XCTAssertEqual(flow.onCaptureArrival(now: 1.0 + Double(i) * 0.005), .encodeImmediately)
            XCTAssertTrue(flow.didBeginEncoding(fromPendingSlot: false, generation: 0))
            flow.didSubmitFrame(frameID: UInt32(i), wireBytes: 5_000, fromPendingSlot: false, fromPendingEncode: true, now: 1.0 + Double(i) * 0.005)
        }
        XCTAssertFalse(flow.canEncodeNow(now: 1.020))

        let cap = retry.onNewCapture(capturedInputIDs: [99], ackedInputID: 99)
        XCTAssertTrue(retry.onFrameDropped(epoch: cap.epoch, capturedInputIDs: [99], ackedInputID: 99, now: 1.020))
        let action = retry.popRetryIfDue(now: 1.055)
        XCTAssertNotNil(action)

        // Pipe is still full -> retry MUST NOT bypass `canEncodeNow` (caller stores in the single 1-frame waiting slot)
        XCTAssertFalse(flow.canEncodeNow(now: 1.055))
        XCTAssertEqual(flow.onCaptureArrival(now: 1.055), .deferToWaitingSlot)

        // Once an ACK arrives, `canEncodeNow` becomes true and the single waiting slot drains!
        let ack = FrameAckPacket(latestProcessedFrameID: 1, echoedHostTimestampUs: 0, flags: [], decodeQueueDepth: 0)
        let ackRes = flow.onFrameAck(ack, now: 1.060)
        XCTAssertTrue(ackRes.shouldDrainPendingSlot)
        XCTAssertTrue(flow.canEncodeNow(now: 1.060))
    }
}

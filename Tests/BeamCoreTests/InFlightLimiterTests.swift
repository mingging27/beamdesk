import XCTest
@testable import BeamCore

/// Tests verifying monotonic frame numbering, p10 RTT in-flight bounding, PTS monotonicity, and decode queue recovery.
/// Each test reproduces a specific bug/gap in before the fix is applied.
final class InFlightLimiterTests: XCTestCase {

    /// Mid-session settings change after 600 frames MUST keep frameIDs monotonic
    /// so iPad's FrameReassembler & ClientAckAccumulator immediately accept the next frame
    /// and late ACKs from pre-reconfigure frames do not block new ACKs.
    func testMidSessionReconfigureAfter600FramesContinuesMonotonicallyWithoutStaleAckBlocking() {
        let frameSeq = MonotonicFrameSequence()
        let reassembler = FrameReassembler()
        let clientAck = ClientAckAccumulator()
        let hostFlow = InFlightFrameController(targetFPS: 60, linkEstimator: LinkEstimator(defaultInitialRTTMs: 20))

        // Simulate 600 frames in an active session (frames 1..600 sent, ACKed through 598; 599 & 600 still in flight)
        for _ in 1...600 {
            let fid = frameSeq.next()
            let t = Double(fid) * 0.016
            hostFlow.didSubmitFrame(frameID: fid, wireBytes: 500, now: t)
            let frame = EncodedVideoFrame(
                frameID: fid,
                timestampUs: UInt64(t * 1_000_000),
                codec: .hevc,
                isKeyframe: fid == 1,
                width: 2360,
                height: 1534,
                payload: Data(repeating: 0xAA, count: 400)
            )
            for shard in FrameChunker.chunk(frame: frame, fecEnabled: false) {
                let res = reassembler.ingest(shard, now: t + 0.010)
                if let done = res.completedFrame, done.frameID <= 598 {
                    if let ack = clientAck.markProcessed(frameID: done.frameID) {
                        _ = hostFlow.onFrameAck(ack, now: t + 0.020)
                    }
                }
            }
        }
        XCTAssertEqual(frameSeq.current, 600)

        // Mid-session settings change: encoder reconfigures WITHOUT resetting frameSeq; host keeps highestAckedFrameID
        hostFlow.onPipelineReconfigured(targetFPS: 30)
        let nextFrameID = frameSeq.next()
        XCTAssertEqual(nextFrameID, 601, "설정 변경 후에도 프레임 번호가 601로 계속 증가해야 합니다.")

        hostFlow.didSubmitFrame(frameID: nextFrameID, wireBytes: 500, now: 10.000)
        let fAfter = EncodedVideoFrame(
            frameID: nextFrameID,
            timestampUs: 20_000_000,
            codec: .hevc,
            isKeyframe: true,
            width: 1920,
            height: 1248,
            payload: Data(repeating: 0xBB, count: 400)
        )
        let res = reassembler.ingest(FrameChunker.chunk(frame: fAfter, fecEnabled: false)[0], now: 10.010)
        XCTAssertEqual(res.completedFrame?.frameID, 601, "설정 변경 직후 첫 새 프레임(601)이 즉시 조립·표시되어야 합니다.")

        // Late ACK for pre-reconfigure frame #599 arrives BEFORE new ACK #601
        let lateAck599 = hostFlow.onFrameAck(FrameAckPacket(latestProcessedFrameID: 599), now: 10.015)
        XCTAssertTrue(lateAck599.accepted)

        // Client finishes frame #601 and sends cumulative ACK #601 -> MUST NOT be blocked by late ACK #599/#600!
        let ack601 = clientAck.markProcessed(frameID: 601)
        XCTAssertEqual(ack601?.latestProcessedFrameID, 601)
        let hostAck601 = hostFlow.onFrameAck(ack601!, now: 10.020)
        XCTAssertTrue(hostAck601.accepted, "옛 회신(599)이 새 프레임 회신(601)을 막으면 안 됩니다.")
        XCTAssertEqual(hostFlow.inFlightCount, 0)

        // Even if an even later stale ACK #600 arrives after #601, it is cleanly ignored
        let staleAck600 = hostFlow.onFrameAck(FrameAckPacket(latestProcessedFrameID: 600), now: 10.025)
        XCTAssertFalse(staleAck600.accepted)
    }

    /// After 5s static screen -> burst transmit -> first ACK arrives 400ms later:
    /// MUST NOT trigger ACK stall recovery!
    func testStaticScreen5SecondsThenFirstAckAt400msIsNotTreatedAsAckStall() {
        let ctrl = InFlightFrameController(
            targetFPS: 60,
            linkEstimator: LinkEstimator(defaultInitialRTTMs: 10), // limit = 3
            ackStallTimeoutSeconds: 1.0,
            recoveryKeyframeIntervalSeconds: 1.0
        )

        // Last ACK received at t = 1.0s; all frames acknowledged
        ctrl.didSubmitFrame(frameID: 1, now: 0.98)
        _ = ctrl.onFrameAck(FrameAckPacket(latestProcessedFrameID: 1), now: 1.00)
        XCTAssertEqual(ctrl.inFlightCount, 0)

        // 5 seconds of completely static screen (t = 1.0 -> 6.0)
        // Continuous transmission resumes at t = 6.000, filling the window (limit = 4 at 20ms RTT)
        ctrl.didSubmitFrame(frameID: 2, now: 6.000)
        ctrl.didSubmitFrame(frameID: 3, now: 6.017)
        ctrl.didSubmitFrame(frameID: 4, now: 6.033)
        ctrl.didSubmitFrame(frameID: 5, now: 6.050)
        XCTAssertEqual(ctrl.inFlightCount, ctrl.currentLimit(now: 6.050))

        // 350ms later (t = 6.350), before first ACK arrives at t = 6.400:
        // Only 350ms have passed since the oldest unacked frame was sent!
        XCTAssertFalse(
            ctrl.shouldSendRecoveryKeyframe(now: 6.350),
            "5초 정지 후 새 전송 시작 350ms 만에 끊김으로 오판하면 안 됩니다."
        )
        XCTAssertFalse(
            ctrl.shouldSendRecoveryKeyframe(now: 6.400),
            "첫 회신이 400ms 뒤 도착하는 상황은 회신 끊김이 아닙니다."
        )
    }

    /// a: In-flight limit must use 10th-percentile (lower 10%) RTT over last 10s,
    /// NOT median RTT, so self-induced queueing spikes do not inflate the window to 14 frames.
    func testInFlightLimitUsesLower10PercentRTTNotMedian() {
        let link = LinkEstimator()
        let ctrl = InFlightFrameController(targetFPS: 60, linkEstimator: link)

        // 20 low-queue baseline samples at 30ms + 80 queue-inflated samples at 200ms within 10s
        for i in 0..<20 {
            link.recordAck(rttMs: 30.0, now: 1.0 + Double(i) * 0.02)
        }
        for i in 0..<80 {
            link.recordAck(rttMs: 200.0, now: 2.0 + Double(i) * 0.02)
        }

        // Median is 200ms (limit = 14), whereas lower 10% (p10) is 30ms (limit = ceil(30/16.67)+2 = 4)!
        XCTAssertLessThanOrEqual(
            ctrl.currentLimit(now: 5.0),
            5,
            "최근 10초 하위 10% RTT(30ms) 기준 한도여야 합니다. 중앙값(200ms)을 쓰면 14장까지 커집니다."
        )
    }

    /// Re-encoding a stored/buffered frame with the same old PTS MUST produce a strictly newer PTS.
    func testMonotonicPTSAdjusterAlwaysAdvancesPTSOnReencode() {
        let adjuster = MonotonicPTSAdjuster()
        let pts1 = adjuster.nextPTSUs(candidatePTSUs: 1_000_000, now: 10.000)
        XCTAssertEqual(pts1, 1_000_000)

        // Normal newer frame passes through
        let pts2 = adjuster.nextPTSUs(candidatePTSUs: 1_016_667, now: 10.017)
        XCTAssertEqual(pts2, 1_016_667)

        // Re-encoding stored buffer with identical PTS 250ms later -> MUST advance strictly past pts2!
        let pts3 = adjuster.nextPTSUs(candidatePTSUs: 1_016_667, now: 10.267)
        XCTAssertGreaterThan(pts3, pts2, "보관한 화면을 재인코딩할 때는 직전보다 큰 새 PTS를 써야 합니다.")
        XCTAssertEqual(pts3 - pts2, 250_000, accuracy: 2_000)

        // Immediate re-encode with older PTS and zero elapsed wall time -> still strictly > pts3 (at least +1ms)
        let pts4 = adjuster.nextPTSUs(candidatePTSUs: 900_000, now: 10.267)
        XCTAssertGreaterThan(pts4, pts3)
    }

    /// b: In-flight bytes must be capped at `measuredThroughput * (baseRTT + 60ms)` while always allowing >= 2 frames.
    func testInFlightByteCapRestrictsQueueWhileAlwaysAllowingTwoFrames() {
        let ctrl = InFlightFrameController(targetFPS: 60, linkEstimator: LinkEstimator(defaultInitialRTTMs: 40)) // frameLimit = 5

        // Simulate back-to-back frames crossing a 2 Mbps (250 KB/s) link with 40ms base RTT:
        // Each 20 KB frame takes 80ms to cross 2 Mbps -> byte budget ≈ 250_000 * (0.040 + 0.060) = 25,000 bytes.
        let frameSize = 20_000
        ctrl.didSubmitFrame(frameID: 1, wireBytes: frameSize, now: 0.000)
        ctrl.didSubmitFrame(frameID: 2, wireBytes: frameSize, now: 0.017)
        _ = ctrl.onFrameAck(FrameAckPacket(latestProcessedFrameID: 1), now: 0.040)
        ctrl.didSubmitFrame(frameID: 3, wireBytes: frameSize, now: 0.041)
        _ = ctrl.onFrameAck(FrameAckPacket(latestProcessedFrameID: 2), now: 0.120)
        ctrl.didSubmitFrame(frameID: 4, wireBytes: frameSize, now: 0.121)
        _ = ctrl.onFrameAck(FrameAckPacket(latestProcessedFrameID: 3), now: 0.200)
        _ = ctrl.onFrameAck(FrameAckPacket(latestProcessedFrameID: 4), now: 0.280)

        XCTAssertNotNil(ctrl.linkEstimator.measuredThroughputBytesPerSec)
        XCTAssertEqual(ctrl.inFlightCount, 0)

        // Now send 2 large frames (20 KB each = 40 KB > ~25 KB budget):
        // Rule: ALWAYS allow up to 2 frames even if bytes exceed budget!
        XCTAssertEqual(ctrl.onCaptureArrival(now: 0.285), .encodeImmediately)
        ctrl.didSubmitFrame(frameID: 5, wireBytes: frameSize, now: 0.285)
        XCTAssertEqual(ctrl.onCaptureArrival(now: 0.302), .encodeImmediately, "항상 최소 2장까지는 허용해야 합니다.")
        ctrl.didSubmitFrame(frameID: 6, wireBytes: frameSize, now: 0.302)

        // 3rd frame (inFlightCount = 2 < frameLimit 5, but inFlightBytes = 40 KB >= byteLimit) MUST defer!
        XCTAssertEqual(
            ctrl.onCaptureArrival(now: 0.319),
            .deferToWaitingSlot,
            "전송 중 바이트 한도(전송 속도 × (기본 RTT + 60ms))를 넘으면 3번째 프레임부터 대기 칸으로 보류해야 합니다."
        )
    }

    /// When DecodeQueueGate exceeds 3 frames and a keyframe is inside the queue,
    /// it MUST keep the most recent keyframe and all subsequent frames (not drop them and request a new keyframe).
    func testDecodeQueueGatePreservesMostRecentKeyframeAndTrailingFramesOnOverflow() {
        let gate = DecodeQueueGate<String>(maxPendingFrames: 3)

        _ = gate.enqueue(frameID: 1, isKeyframe: false, item: "P1")
        _ = gate.enqueue(frameID: 2, isKeyframe: false, item: "P2")
        _ = gate.enqueue(frameID: 3, isKeyframe: true, item: "K3") // Most recent keyframe!
        let outcome = gate.enqueue(frameID: 4, isKeyframe: false, item: "P4")

        XCTAssertEqual(outcome.flushedFrameIDs, [1, 2], "가장 최근 키프레임(K3) 이전 프레임만 비워야 합니다.")
        XCTAssertFalse(outcome.shouldRequestKeyframe, "대기열에 키프레임(K3)이 남아 있으므로 불필요한 키프레임 요청을 보내면 안 됩니다.")
        XCTAssertEqual(gate.pendingCount, 2, "K3와 P4 2장이 대기열에 남아야 합니다.")
        XCTAssertEqual(gate.popNext()?.item, "K3")
        XCTAssertEqual(gate.popNext()?.item, "P4")
    }

    /// Client re-sends latest cumulative ACK every 0.1s so a lost final ACK recovers in ~0.1s
    /// instead of waiting 1s for ACK stall recovery, without polluting RTT/throughput.
    func testPeriodic0_1sAckRetransmitRecoversLostFinalAckWithoutSkewingRTT() {
        let clientAck = ClientAckAccumulator()
        let hostFlow = InFlightFrameController(targetFPS: 60, linkEstimator: LinkEstimator(defaultInitialRTTMs: 20))

        // Frame 1 delivered cleanly -> RTT = 20ms
        hostFlow.didSubmitFrame(frameID: 1, wireBytes: 5_000, now: 1.000)
        let ack1 = clientAck.markProcessed(frameID: 1)!
        let r1 = hostFlow.onFrameAck(ack1, now: 1.020)
        XCTAssertEqual(r1.measuredRTTMs ?? 0, 20.0, accuracy: 0.5)

        // Frame 2 delivered, client creates ACK #2, BUT ACK #2 is lost on UDP!
        hostFlow.didSubmitFrame(frameID: 2, wireBytes: 5_000, now: 1.040)
        let lostAck2 = clientAck.markProcessed(frameID: 2)!
        XCTAssertEqual(lostAck2.latestProcessedFrameID, 2)
        XCTAssertEqual(hostFlow.inFlightCount, 1)

        // 0.1s later, iPad retransmits latest cumulative ACK #2 (tagged .retransmit)
        let retransmitAck = clientAck.latestAckForRetransmit()
        XCTAssertNotNil(retransmitAck)
        XCTAssertEqual(retransmitAck?.latestProcessedFrameID, 2)
        XCTAssertTrue(retransmitAck!.flags.contains(.retransmit))

        // Host receives retransmitted ACK at t = 1.160 (only ~0.1s later, well before 1.0s stall timeout!)
        let r2 = hostFlow.onFrameAck(retransmitAck!, now: 1.160)
        XCTAssertTrue(r2.accepted, "0.1초 재전송 회신으로 유실된 마지막 회신이 즉시 복구되어야 합니다.")
        XCTAssertNil(r2.measuredRTTMs, "재전송 회신은 0.1초 대기 시간이 섞여 있으므로 RTT 샘플에 넣지 않아야 합니다.")
        XCTAssertEqual(hostFlow.inFlightCount, 0)
        XCTAssertEqual(hostFlow.linkEstimator.baseRTTMs(now: 1.160), 20.0, accuracy: 0.5)
    }

    /// While packets wait in line on the way to the Mac, repeating one would only make the line longer.
    func testARepeatedAckWaitsAsLongAsItIsAskedTo() {
        let clientAck = ClientAckAccumulator()
        XCTAssertNil(clientAck.latestAckForRetransmit(at: 1, pause: 0))
        _ = clientAck.markProcessed(frameID: 1, at: 10)
        XCTAssertNil(clientAck.latestAckForRetransmit(at: 10.2, pause: 0.3))
        XCTAssertEqual(clientAck.latestAckForRetransmit(at: 10.3, pause: 0.3)?.latestProcessedFrameID, 1)
        XCTAssertNil(clientAck.latestAckForRetransmit(at: 10.5, pause: 0.3), "되풀이한 것끼리도 그만큼 떨어져야 합니다.")
        XCTAssertNotNil(clientAck.latestAckForRetransmit(at: 10.5, pause: 0))

        XCTAssertEqual(clientAck.markProcessed(frameID: 2, at: 10.51)?.latestProcessedFrameID, 2, "새 회신은 기다리지 않습니다.")
        XCTAssertNil(clientAck.latestAckForRetransmit(at: 10.7, pause: 0.3))
    }
}

import XCTest
import CryptoKit
@testable import BeamCore

final class FlowControlTests: XCTestCase {

    // MARK: - 1. FrameAckPacket Binary Round-Trip

    func testFrameAckPacketBinaryRoundTrip() {
        let ack = FrameAckPacket(
            latestProcessedFrameID: 42_199,
            echoedHostTimestampUs: 9_876_543_210,
            flags: [.abandoned, .decodeError],
            decodeQueueDepth: 2
        )
        let inner = ack.encodeInner()
        XCTAssertEqual(inner.count, FrameAckPacket.encodedSize)
        XCTAssertEqual(inner.first, InnerPayloadType.frameAck.rawValue)

        let decodedFull = FrameAckPacket.decodeInner(inner)
        XCTAssertEqual(decodedFull, ack)

        let body = inner.subdata(in: 1..<inner.count)
        let decodedBody = FrameAckPacket.decodeBody(body)
        XCTAssertEqual(decodedBody, ack)
    }

    // MARK: - 2. In-Flight Formula, 10s Median, and 200ms Cap

    func testInFlightLimitFormulaAnd200msCapAnd10sMedian() {
        // At 60fps (16.667ms interval): ceil(RTT / 16.667) + 2
        XCTAssertEqual(InFlightFrameController.computeInFlightLimit(baseRTTMs: 10, targetFPS: 60), 3)
        XCTAssertEqual(InFlightFrameController.computeInFlightLimit(baseRTTMs: 50, targetFPS: 60), 5)
        XCTAssertEqual(InFlightFrameController.computeInFlightLimit(baseRTTMs: 130, targetFPS: 60), 10)
        XCTAssertEqual(InFlightFrameController.computeInFlightLimit(baseRTTMs: 200, targetFPS: 60), 14)
        // RTT above 200ms MUST be clamped to 200ms
        XCTAssertEqual(InFlightFrameController.computeInFlightLimit(baseRTTMs: 450, targetFPS: 60), 14)
        XCTAssertEqual(InFlightFrameController.computeInFlightLimit(baseRTTMs: 1_500, targetFPS: 60), 14)

        // 10-second rolling median window expires old samples
        let ctrl = InFlightFrameController(targetFPS: 60, defaultInitialRTTMs: 30)
        ctrl.recordRTTSample(rttMs: 180, now: 1.0)
        ctrl.recordRTTSample(rttMs: 180, now: 2.0)
        ctrl.recordRTTSample(rttMs: 180, now: 3.0)
        XCTAssertEqual(ctrl.medianRTTMs(now: 5.0), 180.0, accuracy: 0.1)
        XCTAssertEqual(ctrl.currentLimit(now: 5.0), 13)

        // After t = 14.0, old 180ms samples are > 10s old and pruned
        ctrl.recordRTTSample(rttMs: 20, now: 13.5)
        ctrl.recordRTTSample(rttMs: 24, now: 13.8)
        ctrl.recordRTTSample(rttMs: 22, now: 14.0)
        XCTAssertEqual(ctrl.medianRTTMs(now: 14.0), 22.0, accuracy: 0.1)
        XCTAssertEqual(ctrl.currentLimit(now: 14.0), 4)
    }

    // MARK: - 3. Unacked Set & Reconnect Safety (No Frame-ID Subtraction Bug)

    func testInFlightCountUsesUnackedSetAndResetsCleanlyOnReconnect() {
        let ctrl = InFlightFrameController(targetFPS: 60, defaultInitialRTTMs: 20) // limit = 4

        // Session 1: send 2,500 frames and ACK up to 2,498
        for id: UInt32 in 1...2_500 {
            ctrl.didSubmitFrame(frameID: id, now: Double(id) * 0.016)
            if id >= 3 {
                _ = ctrl.onFrameAck(FrameAckPacket(latestProcessedFrameID: id - 2), now: Double(id) * 0.016 + 0.020)
            }
        }
        XCTAssertEqual(ctrl.inFlightCount, 2)

        // Disconnect & reconnect -> reset MUST clear unacked list and highestAckedFrameID
        ctrl.reset()
        XCTAssertEqual(ctrl.inFlightCount, 0)
        XCTAssertEqual(ctrl.onCaptureArrival(now: 100.0), .encodeImmediately)

        // Session 2 starts cleanly at frame 1
        ctrl.didSubmitFrame(frameID: 1, now: 100.0)
        XCTAssertEqual(ctrl.inFlightCount, 1)
        let ack1 = ctrl.onFrameAck(FrameAckPacket(latestProcessedFrameID: 1), now: 100.020)
        XCTAssertTrue(ack1.accepted)
        XCTAssertEqual(ctrl.inFlightCount, 0)

        // Even if an encoder ever emitted a non-zero starting frameID (e.g. 5001 after reconnect),
        // inFlightCount MUST be 1 (explicit unacked set), NEVER 5001 - 0 = 5001!
        ctrl.reset()
        ctrl.didSubmitFrame(frameID: 5_001, now: 200.0)
        XCTAssertEqual(ctrl.inFlightCount, 1, "프레임 번호 뺄셈이 아닌 미회신 목록 개수로 세야 합니다.")
        XCTAssertEqual(ctrl.onCaptureArrival(now: 200.016), .encodeImmediately)
        let ack5001 = ctrl.onFrameAck(FrameAckPacket(latestProcessedFrameID: 5_001), now: 200.025)
        XCTAssertTrue(ack5001.accepted)
        XCTAssertEqual(ctrl.inFlightCount, 0)
    }

    // MARK: - 4. Pre-Encode Waiting Slot Overwrite & Final Static Scene Delivery

    func testPreEncodeWaitingSlotOverwritesAndDeliversFinalStaticScene() {
        let ctrl = InFlightFrameController(targetFPS: 60, defaultInitialRTTMs: 10) // limit = 3
        var encodedFrames: [UInt32] = []
        var waitingSlotFrameTag: Int? = nil

        // Frames 1..3 encode immediately (fills limit = 3)
        for i in 1...3 {
            let t = Double(i) * 0.016
            XCTAssertEqual(ctrl.onCaptureArrival(now: t), .encodeImmediately)
            let fid = UInt32(i)
            ctrl.didSubmitFrame(frameID: fid, now: t)
            encodedFrames.append(fid)
        }
        XCTAssertEqual(ctrl.inFlightCount, 3)

        // Frames 4, 5, 6 arrive while window is full -> MUST NOT encode; overwrite single waiting slot
        for tag in 4...6 {
            let t = Double(tag) * 0.016
            XCTAssertEqual(ctrl.onCaptureArrival(now: t), .deferToWaitingSlot)
            waitingSlotFrameTag = tag
        }
        XCTAssertEqual(encodedFrames.count, 3, "한도를 넘은 동안 추가 인코딩이 일어나면 안 됩니다.")
        XCTAssertEqual(waitingSlotFrameTag, 6, "대기 칸에는 가장 최신 화면 1장만 덮어써야 합니다.")
        XCTAssertTrue(ctrl.pendingFrameWaiting)

        // Screen now becomes completely STATIC (no more captures arrive).
        // UDP ACK for frame 1 arrives -> MUST immediately signal draining waiting slot so final scene (tag 6) is sent!
        let ack = ctrl.onFrameAck(FrameAckPacket(latestProcessedFrameID: 1), now: 0.120)
        XCTAssertTrue(ack.accepted)
        XCTAssertTrue(ack.shouldDrainPendingSlot, "화면이 멈춘 뒤 회신이 오면 대기 칸의 마지막 장면을 즉시 전송해야 합니다.")
        XCTAssertEqual(ack.inFlightCount, 2)

        // Drain waiting slot as frameID 4 (carrying final scene tag 6)
        ctrl.didSubmitFrame(frameID: 4, fromPendingSlot: true, now: 0.120)
        XCTAssertFalse(ctrl.pendingFrameWaiting)
        XCTAssertEqual(ctrl.inFlightCount, 3)
    }

    // MARK: - 5. Abandoned Frames Advance Cumulative UDP ACK Without Stalling Sender

    func testAbandonedFramesAdvanceCumulativeUDPAccWithoutStalling() {
        let reassembler = FrameReassembler(maxBufferedFrames: 20)
        let clientAck = ClientAckAccumulator()
        let hostFlow = InFlightFrameController(targetFPS: 60, defaultInitialRTTMs: 10) // limit = 3

        // Host sends frames 1, 2, 3
        for fid: UInt32 in 1...3 {
            hostFlow.didSubmitFrame(frameID: fid, now: 1.0 + Double(fid) * 0.016)
        }
        XCTAssertEqual(hostFlow.inFlightCount, 3)

        // Frame 1 loses shard 1 (only shard 0 arrives at t=1.020)
        let f1 = EncodedVideoFrame(frameID: 1, timestampUs: 1000, codec: .hevc, isKeyframe: true, width: 2360, height: 1534, payload: Data(repeating: 0x11, count: 1800))
        let f1Shards = FrameChunker.chunk(frame: f1, fecEnabled: false)
        clientAck.noteFrameObserved(1)
        _ = reassembler.ingest(f1Shards[0], now: 1.020)

        // Frame 2 arrives completely at t=1.040 -> Frame 1 is abandoned and reported in droppedFrameIDs!
        let f2 = EncodedVideoFrame(frameID: 2, timestampUs: 2000, codec: .hevc, isKeyframe: false, width: 2360, height: 1534, payload: Data(repeating: 0x22, count: 500))
        let f2Shards = FrameChunker.chunk(frame: f2, fecEnabled: false)
        clientAck.noteFrameObserved(2)
        let res2 = reassembler.ingest(f2Shards[0], now: 1.040)
        XCTAssertEqual(res2.droppedFrameIDs, [1], "포기한 프레임 번호가 droppedFrameIDs로 반환되어야 합니다.")

        // Client sends cumulative UDP ACK for abandoned frame 1
        let dropAck = clientAck.markProcessed(frameID: 1, hostTimestampUs: 0, flags: [.abandoned])
        XCTAssertNotNil(dropAck)
        let hostRes = hostFlow.onFrameAck(dropAck!, now: 1.050)
        XCTAssertTrue(hostRes.accepted)
        XCTAssertNil(hostRes.measuredRTTMs, "포기된 프레임의 ACK는 RTT 샘플을 오염시키지 않아야 합니다.")
        XCTAssertEqual(hostFlow.inFlightCount, 2, "포기된 프레임도 처리 완료로 회신되어 전송 한도가 열려야 합니다.")
        XCTAssertEqual(hostFlow.onCaptureArrival(now: 1.051), .encodeImmediately)
    }

    // MARK: - 6. ACK Blackout Low-Frequency Recovery Keyframes & Recovery

    func testAckBlackoutEmitsLowFrequencyRecoveryKeyframesAndRecovers() {
        let ctrl = InFlightFrameController(
            targetFPS: 60,
            defaultInitialRTTMs: 10, // limit = 3
            ackStallTimeoutSeconds: 1.0,
            recoveryKeyframeIntervalSeconds: 1.0
        )

        // Fill window at t = 0.00..0.04
        ctrl.didSubmitFrame(frameID: 1, now: 0.00)
        ctrl.didSubmitFrame(frameID: 2, now: 0.02)
        ctrl.didSubmitFrame(frameID: 3, now: 0.04)
        XCTAssertEqual(ctrl.onCaptureArrival(now: 0.06), .deferToWaitingSlot)

        // Before 1.0s stall timeout: no recovery keyframe yet
        XCTAssertFalse(ctrl.shouldSendRecoveryKeyframe(now: 0.50))
        XCTAssertFalse(ctrl.shouldSendRecoveryKeyframe(now: 0.95))

        // At t = 1.05s (> 1.0s without ACK): triggers 1st recovery keyframe
        XCTAssertTrue(ctrl.shouldSendRecoveryKeyframe(now: 1.05))
        ctrl.didSubmitFrame(frameID: 4, fromPendingSlot: true, isRecoveryKeyframe: true, now: 1.05)
        XCTAssertTrue(ctrl.inAckStallRecovery)

        // Immediately after (t = 1.50s): suppressed because recovery keyframes must be low frequency
        XCTAssertFalse(ctrl.shouldSendRecoveryKeyframe(now: 1.50))
        // Normal captures still stay deferred during ACK stall recovery
        XCTAssertEqual(ctrl.onCaptureArrival(now: 1.52), .deferToWaitingSlot)

        // At t = 2.10s (>= 1.0s after previous recovery keyframe): triggers 2nd recovery keyframe
        XCTAssertTrue(ctrl.shouldSendRecoveryKeyframe(now: 2.10))
        ctrl.didSubmitFrame(frameID: 5, fromPendingSlot: true, isRecoveryKeyframe: true, now: 2.10)

        // Now link recovers and client ACKs frame 5 at t = 2.15s!
        let ack = ctrl.onFrameAck(FrameAckPacket(latestProcessedFrameID: 5), now: 2.15)
        XCTAssertTrue(ack.accepted)
        XCTAssertTrue(ack.recoveredFromAckStall)
        XCTAssertFalse(ctrl.inAckStallRecovery)
        XCTAssertEqual(ctrl.inFlightCount, 0)
        XCTAssertEqual(ctrl.onCaptureArrival(now: 2.16), .encodeImmediately)
    }

    // MARK: - 7. Decode Queue Gate (> 3 Frames Flush + Keyframe Request)

    func testDecodeQueueGateFlushesWhenExceedingThreePendingFrames() {
        let gate = DecodeQueueGate<Int>(maxPendingFrames: 3)

        let r1 = gate.enqueue(frameID: 1, hostTimestampUs: 100, item: 1)
        XCTAssertTrue(r1.flushedFrameIDs.isEmpty)
        XCTAssertFalse(r1.shouldRequestKeyframe)
        XCTAssertTrue(r1.shouldScheduleDrain)
        XCTAssertEqual(gate.pendingCount, 1)

        let r2 = gate.enqueue(frameID: 2, hostTimestampUs: 200, item: 2)
        XCTAssertTrue(r2.flushedFrameIDs.isEmpty)
        XCTAssertFalse(r2.shouldScheduleDrain)
        XCTAssertEqual(gate.pendingCount, 2)

        let r3 = gate.enqueue(frameID: 3, hostTimestampUs: 300, item: 3)
        XCTAssertTrue(r3.flushedFrameIDs.isEmpty)
        XCTAssertFalse(r3.shouldRequestKeyframe)
        XCTAssertEqual(gate.pendingCount, 3)

        // 4th pending frame exceeds limit of 3 -> MUST flush queue and request keyframe!
        let r4 = gate.enqueue(frameID: 4, hostTimestampUs: 400, item: 4)
        XCTAssertEqual(r4.flushedFrameIDs, [1, 2, 3, 4])
        XCTAssertTrue(r4.shouldRequestKeyframe)
        XCTAssertEqual(gate.pendingCount, 0)
        XCTAssertNil(gate.popNext())
    }

    // MARK: - 8. Coalescing Draw Gate (Max 1 Pending Draw, Always Latest Frame)

    func testDroppingThePendingFrameKeepsThePictureOnScreenRedrawable() {
        let gate = CoalescingDrawGate<String>()
        _ = gate.submit(payload: "shown", frameID: 1, hostTimestampUs: 0, ackedInputID: 0)
        XCTAssertEqual(gate.consumeForDraw().freshSlot?.payload, "shown")
        _ = gate.submit(payload: "from the old session", frameID: 2, hostTimestampUs: 0, ackedInputID: 0)

        gate.dropPending()

        let draw = gate.consumeForDraw()
        XCTAssertNil(draw.freshSlot, "이전 세션의 프레임을 새 세션의 회신으로 세면 안 됩니다.")
        XCTAssertEqual(draw.fallbackPayload, "shown", "재연결하는 동안에도 마지막 화면을 다시 그릴 수 있어야 합니다.")
        XCTAssertTrue(gate.submit(payload: "new", frameID: 1, hostTimestampUs: 0, ackedInputID: 0).shouldScheduleDraw)
    }

    func testCoalescingDrawGateLimitsPendingDrawToOneAndPreservesClickID() {
        let gate = CoalescingDrawGate<String>()

        let s1 = gate.submit(payload: "frame-1", frameID: 1, hostTimestampUs: 1000, ackedInputID: 7)
        XCTAssertTrue(s1.shouldScheduleDraw)
        XCTAssertNil(s1.supersededFrameID)
        XCTAssertEqual(s1.effectiveAckedInputID, 7)

        // Frame 2 arrives before main thread runs draw -> must NOT schedule a 2nd draw; supersedes Frame 1 and keeps ackedInputID 7
        let s2 = gate.submit(payload: "frame-2", frameID: 2, hostTimestampUs: 2000, ackedInputID: 0)
        XCTAssertFalse(s2.shouldScheduleDraw, "그리기 요청은 최대 1개만 대기시켜야 합니다.")
        XCTAssertEqual(s2.supersededFrameID, 1)
        XCTAssertEqual(s2.effectiveAckedInputID, 7)

        // Frame 3 arrives before draw -> supersedes Frame 2 and keeps latest ackedInputID 9
        let s3 = gate.submit(payload: "frame-3", frameID: 3, hostTimestampUs: 3000, ackedInputID: 9)
        XCTAssertFalse(s3.shouldScheduleDraw)
        XCTAssertEqual(s3.supersededFrameID, 2)
        XCTAssertEqual(s3.effectiveAckedInputID, 9)

        // Redraw request while draw is already scheduled -> coalesced (false)
        XCTAssertFalse(gate.requestRedraw())

        // Main thread draws -> MUST get Frame 3 (latest) with ackedInputID 9
        let consumed = gate.consumeForDraw()
        XCTAssertEqual(consumed.freshSlot?.payload, "frame-3")
        XCTAssertEqual(consumed.freshSlot?.frameID, 3)
        XCTAssertEqual(consumed.freshSlot?.ackedInputID, 9)
        XCTAssertFalse(gate.isDrawScheduled)

        // Next frame after draw schedules exactly 1 new draw
        let s4 = gate.submit(payload: "frame-4", frameID: 4, hostTimestampUs: 4000, ackedInputID: 0)
        XCTAssertTrue(s4.shouldScheduleDraw)
    }

    // MARK: - 9. Touch-Down Timestamp Measurement Includes Pre-Recognition Delay

    func testTouchDownTimestampIncludesDoubleTapRecognitionWait() {
        let metrics = LatencyMetricsTracker()

        // Finger touched screen at t = 10.000 (UITouch.timestamp)
        // singleTap waited 320ms for doubleTap to fail and fired at t = 10.320
        let resolvedTouchAt = TouchTimestampResolver.resolve(touchTimestamp: 10.000, fallbackNow: 10.320)
        XCTAssertEqual(resolvedTouchAt, 10.000, accuracy: 0.0001)

        metrics.recordInputSent(inputID: 1, at: resolvedTouchAt)
        metrics.onInputCaptureResult(inputID: 1, captured: true, frameID: 20)
        metrics.onFramePresented(
            frameID: 20,
            ackedInputID: 1,
            encodeMs: 4.0,
            reassemblyMs: 2.0,
            decodeMs: 2.0,
            presentWaitMs: 5.0,
            hostTimestampUs: 0,
            frameCompletedAt: 10.360,
            presentedAt: 10.370
        )

        let snap = metrics.snapshot(
            now: 10.370,
            pathKind: .homeWiFi,
            inFlightFrames: 0,
            fps: 60,
            bitrateMbps: 8.0,
            codec: .hevc,
            width: 2360,
            height: 1534
        )
        // Must measure ~370ms (from finger-down), NOT 50ms (from gesture recognition)
        XCTAssertEqual(snap.clickToDisplayP50Ms ?? 0, 370.0, accuracy: 1.0)
    }

    // MARK: - 10. Fake Link: 10Mbps -> 2Mbps Drop (Actual 12Mbps App Default & 10Mbps Start)

    func testFakeLinkBandwidthDrop12MbpsDefaultStartOn10MbpsTo2Mbps() throws {
        // Exact app default: 12 Mbps target bitrate on a 10 Mbps link -> abrupt drop to 2 Mbps
        let sim = try SimulatedStreamingScenario(
            initialBandwidthMbps: 10.0,
            initialRTTSeconds: 0.040,
            fps: 60,
            initialBitrateKbps: 12_000
        )

        sim.run(duration: 3.0)
        let baselineMax = sim.recentMaxDisplayLatencySeconds(since: 0.5)
        XCTAssertLessThan(
            baselineMax,
            0.15,
            "[12Mbps 시작] 10Mbps 정상 구간 지연이 낮아야 합니다 (실측: \(String(format: "%.3f", baselineMax))s)."
        )

        let dropTime = sim.now
        sim.link.setDownlinkBandwidthMbps(2.0)
        sim.run(duration: 4.0)

        let peakAfterDrop = sim.maxDisplayLatencySeconds(from: dropTime, to: dropTime + 4.0)
        XCTAssertLessThanOrEqual(
            peakAfterDrop,
            1.0,
            "[12Mbps 시작] 10Mbps → 2Mbps 급감 시 최대 화면 지연이 1.0초 이하여야 합니다 (실측: \(String(format: "%.3f", peakAfterDrop))s)."
        )

        let recoveredMax = sim.maxDisplayLatencySeconds(from: dropTime + 3.0, to: dropTime + 4.0)
        XCTAssertLessThanOrEqual(
            recoveredMax,
            0.30,
            "[12Mbps 시작] 급감 3초 안에 화면 지연이 0.3초 이하로 회복되어야 합니다 (실측: \(String(format: "%.3f", recoveredMax))s)."
        )
        XCTAssertGreaterThan(sim.presentedFrameCount(from: dropTime + 3.0, to: dropTime + 4.0), 15)
    }

    func testFakeLinkBandwidthDrop10MbpsTo2MbpsStaysBoundedAndRecovers() throws {
        // Exact 10 Mbps start on a 10 Mbps link -> abrupt drop to 2 Mbps
        let sim = try SimulatedStreamingScenario(
            initialBandwidthMbps: 10.0,
            initialRTTSeconds: 0.040,
            fps: 60,
            initialBitrateKbps: 10_000
        )

        sim.run(duration: 3.0)
        let baselineMax = sim.recentMaxDisplayLatencySeconds(since: 0.5)
        XCTAssertLessThan(
            baselineMax,
            0.15,
            "[10Mbps 시작] 10Mbps 정상 구간 지연이 낮아야 합니다 (실측: \(String(format: "%.3f", baselineMax))s)."
        )

        let dropTime = sim.now
        sim.link.setDownlinkBandwidthMbps(2.0)
        sim.run(duration: 4.0)

        let peakAfterDrop = sim.maxDisplayLatencySeconds(from: dropTime, to: dropTime + 4.0)
        XCTAssertLessThanOrEqual(
            peakAfterDrop,
            1.0,
            "[10Mbps 시작] 10Mbps → 2Mbps 급감 시 최대 화면 지연이 1.0초 이하여야 합니다 (실측: \(String(format: "%.3f", peakAfterDrop))s)."
        )

        let recoveredMax = sim.maxDisplayLatencySeconds(from: dropTime + 3.0, to: dropTime + 4.0)
        XCTAssertLessThanOrEqual(
            recoveredMax,
            0.30,
            "[10Mbps 시작] 급감 3초 안에 화면 지연이 0.3초 이하로 회복되어야 합니다 (실측: \(String(format: "%.3f", recoveredMax))s)."
        )
        XCTAssertGreaterThan(sim.presentedFrameCount(from: dropTime + 3.0, to: dropTime + 4.0), 15)
    }

    // MARK: - 11. Fake Link: RTT 300ms <-> 130ms Oscillation (Required Test #6)

    func testFakeLinkRTTOscillation300msAnd130msDoesNotGrowUnboundedly() throws {
        let sim = try SimulatedStreamingScenario(
            initialBandwidthMbps: 10.0,
            initialRTTSeconds: 0.300,
            fps: 60,
            initialBitrateKbps: 8_000
        )

        // 4s at 300ms RTT
        sim.run(duration: 4.0)
        let tSwitch1 = sim.now
        let late300Max = sim.maxDisplayLatencySeconds(from: 2.0, to: 4.0)
        XCTAssertLessThan(late300Max, 0.35, "300ms RTT 구간에서 지연이 누적되면 안 됩니다.")

        // Switch to 130ms RTT for 4s
        sim.link.setRTTSeconds(0.130)
        sim.run(duration: 4.0)
        let stable130Max = sim.maxDisplayLatencySeconds(from: tSwitch1 + 2.5, to: tSwitch1 + 4.0)
        XCTAssertLessThan(stable130Max, 0.22, "130ms RTT 전환 후 3초 내 안정되어야 합니다.")

        // Switch back to 300ms RTT for 4s
        let tSwitch2 = sim.now
        sim.link.setRTTSeconds(0.300)
        sim.run(duration: 4.0)
        let stable300AgainMax = sim.maxDisplayLatencySeconds(from: tSwitch2 + 2.5, to: tSwitch2 + 4.0)
        XCTAssertLessThan(stable300AgainMax, 0.35, "다시 300ms RTT로 바뀌어도 지연이 계속 늘지 않고 안정되어야 합니다.")

        // Switch back to 130ms RTT for 4s
        let tSwitch3 = sim.now
        sim.link.setRTTSeconds(0.130)
        sim.run(duration: 4.0)
        let stable130AgainMax = sim.maxDisplayLatencySeconds(from: tSwitch3 + 2.5, to: tSwitch3 + 4.0)
        XCTAssertLessThan(stable130AgainMax, 0.22, "300ms ↔ 130ms 반복 전환 후에도 3초 내 안정되어야 합니다.")
    }

    // MARK: - 12. ClientTransportLayer Protocol Abstraction Smoke Test

    func testFakeClientTransportConformsToProtocolAndDeliversEncryptedPackets() throws {
        final class Collector: @unchecked Sendable {
            let lock = NSLock()
            var receivedUDP: [OuterPacket] = []
            var totalRx = 0
            var totalTx = 0
        }
        let collector = Collector()
        let link = SimulatedNetworkLink(downlinkMbps: 10.0, uplinkMbps: 10.0, rttSeconds: 0.040)
        var clock: TimeInterval = 0.0
        let fakeTransport = FakeClientTransport(link: link, nowProvider: { clock })
        let transport: any ClientTransportLayer = fakeTransport

        transport.onUDPDatagram = { pkt in
            collector.lock.withLock { collector.receivedUDP.append(pkt) }
        }
        transport.onBytesTransferred = { rx, tx in
            collector.lock.withLock {
                collector.totalRx += rx
                collector.totalTx += tx
            }
        }

        transport.connect(link: 1, address: "100.64.0.1", port: BeamWire.defaultDirectPort)
        transport.startUDP(address: "100.64.0.1", port: BeamWire.defaultDirectPort)

        // Client sends UDP ACK -> Host receives via link
        let ackInner = FrameAckPacket(latestProcessedFrameID: 9, echoedHostTimestampUs: 12345).encodeInner()
        transport.sendUDP(OuterPacket(type: .encryptedMedia, payload: ackInner))
        XCTAssertGreaterThan(collector.lock.withLock { collector.totalTx }, 0)

        clock = 0.030
        let hostReceived = link.clientToHostUDP.drainArrivals(upTo: clock)
        XCTAssertEqual(hostReceived.count, 1)

        // Host sends UDP video packet -> Client receives via FakeClientTransport
        let replyPkt = OuterPacket(type: .encryptedMedia, payload: Data(repeating: 0xAB, count: 600))
        link.hostToClientUDP.enqueue(replyPkt, sizeBytes: replyPkt.encode().count, at: clock)

        clock = 0.060
        fakeTransport.pumpIncoming(upTo: clock)
        let received = collector.lock.withLock { collector.receivedUDP }
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received[0], replyPkt)
        XCTAssertGreaterThan(collector.lock.withLock { collector.totalRx }, 0)
    }
}

// MARK: - End-to-End Encrypted UDP Pipeline Simulation Harness

private final class SimulatedStreamingScenario {
    struct PresentedSample {
        let frameID: UInt32
        let capturedAt: TimeInterval
        let presentedAt: TimeInterval
        var displayLatencySeconds: TimeInterval { presentedAt - capturedAt }
    }

    let link: SimulatedNetworkLink
    let hostSession: E2EESession
    let clientSession: E2EESession
    let flowController: InFlightFrameController
    let qualityController: CodingQualityController
    let orderedSendQueue: OrderedVideoSendQueue
    let reassembler: FrameReassembler
    let clientAck: ClientAckAccumulator
    let decodeGate: DecodeQueueGate<EncodedVideoFrame>
    let drawGate: CoalescingDrawGate<EncodedVideoFrame>

    let initialFPS: Int
    var now: TimeInterval = 0
    private var nextFrameID: UInt32 = 0
    private var nextCaptureAt: TimeInterval = 0
    private var nextAckRetransmitAt: TimeInterval = 0.1
    private var pendingCapturedAt: TimeInterval? = nil
    private var captureTimesByFrameID: [UInt32: TimeInterval] = [:]
    private var forceNextKeyframe: Bool = true
    private var samples: [PresentedSample] = []

    init(
        initialBandwidthMbps: Double,
        initialRTTSeconds: TimeInterval,
        fps: Int,
        initialBitrateKbps: Int
    ) throws {
        self.link = SimulatedNetworkLink(
            downlinkMbps: initialBandwidthMbps,
            uplinkMbps: 10.0,
            rttSeconds: initialRTTSeconds,
            udpLossRate: 0.0
        )
        let hostPriv = Curve25519.KeyAgreement.PrivateKey()
        let clientPriv = Curve25519.KeyAgreement.PrivateKey()
        let hostSecret = try hostPriv.sharedSecretFromKeyAgreement(with: clientPriv.publicKey)
        let clientSecret = try clientPriv.sharedSecretFromKeyAgreement(with: hostPriv.publicKey)
        let salt = Data("step2-sim-salt".utf8)
        self.hostSession = E2EESession(role: .host, sharedSecret: hostSecret, transcriptSalt: salt)
        self.clientSession = E2EESession(role: .client, sharedSecret: clientSecret, transcriptSalt: salt)

        self.initialFPS = fps
        self.flowController = InFlightFrameController(targetFPS: fps, defaultInitialRTTMs: initialRTTSeconds * 1_000.0)
        self.qualityController = CodingQualityController(
            initialFPS: fps,
            initialBitrateKbps: initialBitrateKbps,
            minBitrateKbps: 1_200,
            maxBitrateKbps: initialBitrateKbps,
            nativeLongEdge: 2360,
            fecEnabled: false
        )
        self.orderedSendQueue = OrderedVideoSendQueue()
        self.reassembler = FrameReassembler(maxBufferedFrames: 24)
        self.clientAck = ClientAckAccumulator()
        self.decodeGate = DecodeQueueGate<EncodedVideoFrame>(maxPendingFrames: 3)
        self.drawGate = CoalescingDrawGate<EncodedVideoFrame>()
    }

    func run(duration: TimeInterval, step: TimeInterval = 0.002) {
        let end = now + duration

        while now < end {
            now += step
            let frameInterval = 1.0 / Double(max(15, qualityController.currentFPS))

            // 1. Capture tick at current Coding FPS
            while nextCaptureAt <= now {
                let capTime = nextCaptureAt
                nextCaptureAt += frameInterval
                let sendingKey = orderedSendQueue.isSendingKeyframe(at: capTime)
                switch flowController.onCaptureArrival(now: capTime, isSendingKeyframe: sendingKey) {
                case .encodeImmediately:
                    pendingCapturedAt = nil
                    encodeAndSend(capturedAt: capTime, fromPending: false, at: now)
                case .deferToWaitingSlot:
                    pendingCapturedAt = capTime
                }
            }

            // 1b. Pump HostServer's shared OrderedVideoSendQueue
            let pop = orderedSendQueue.popDueShards(upTo: now)
            for item in pop.shards {
                link.hostToClientUDP.enqueue(item.packet, sizeBytes: item.sizeBytes, at: item.sendAt)
            }
            if !pop.completedKeyframeFrameIDs.isEmpty,
               let pendingCap = pendingCapturedAt,
               flowController.canEncodeNow(now: now, isSendingKeyframe: orderedSendQueue.isSendingKeyframe(at: now)) {
                pendingCapturedAt = nil
                encodeAndSend(capturedAt: pendingCap, fromPending: true, at: now)
            }

            // 2. Host -> Client UDP delivery
            for arrived in link.hostToClientUDP.drainArrivals(upTo: now) {
                handleClientUDP(arrived.packet, at: arrived.deliverAt)
            }

            // 3. Client decode + draw (2ms decode + 2ms display pipeline modeled cleanly)
            while let entry = decodeGate.popNext() {
                let frame = entry.item
                let drawOut = drawGate.submit(
                    payload: frame,
                    frameID: frame.frameID,
                    hostTimestampUs: frame.timestampUs,
                    ackedInputID: frame.ackedInputID
                )
                if let supersededID = drawOut.supersededFrameID {
                    sendClientAck(frameID: supersededID, hostTimestampUs: drawOut.supersededHostTimestampUs, flags: [.superseded], at: now)
                }
            }
            if let slot = drawGate.consumeForDraw().freshSlot {
                let frame = slot.payload
                let presentedAt = now + 0.004
                if let capAt = captureTimesByFrameID.removeValue(forKey: frame.frameID) {
                    samples.append(PresentedSample(frameID: frame.frameID, capturedAt: capAt, presentedAt: presentedAt))
                }
                sendClientAck(frameID: frame.frameID, hostTimestampUs: frame.timestampUs, flags: [], at: presentedAt)
            }

            // 4. Client -> Host 0.1s periodic ACK retransmit & UDP ACK delivery
            if now >= nextAckRetransmitAt {
                nextAckRetransmitAt += 0.1
                if let reAck = clientAck.latestAckForRetransmit(),
                   let enc = try? clientSession.encryptMedia(reAck.encodeInner()) {
                    let outer = OuterPacket(type: .encryptedMedia, payload: enc)
                    link.clientToHostUDP.enqueue(outer, sizeBytes: outer.encode().count, at: now)
                }
            }
            for arrived in link.clientToHostUDP.drainArrivals(upTo: now) {
                handleHostUDP(arrived.packet, at: arrived.deliverAt)
            }
        }
    }

    private func encodeAndSend(capturedAt: TimeInterval, fromPending: Bool, at sendTime: TimeInterval) {
        nextFrameID &+= 1
        let fid = nextFrameID
        let isKey = forceNextKeyframe
        forceNextKeyframe = false

        // Frame payload matches current Coding quality bitrate at current FPS
        let curFPS = max(15, qualityController.currentFPS)
        let pBytes = max(1_200, (qualityController.currentBitrateKbps * 1_000 / 8) / curFPS)
        let bytes = isKey ? min(40_000, pBytes * 2) : pBytes
        let frame = EncodedVideoFrame(
            frameID: fid,
            timestampUs: UInt64(sendTime * 1_000_000.0),
            codec: .hevc,
            isKeyframe: isKey,
            width: 2360,
            height: 1534,
            payload: Data(repeating: 0x5A, count: bytes)
        )
        let shards = FrameChunker.chunk(frame: frame, fecEnabled: false)
        var wireTotal = 0
        var packets: [(packet: OuterPacket, sizeBytes: Int)] = []
        packets.reserveCapacity(shards.count)
        for shard in shards {
            if let enc = try? hostSession.encryptMedia(shard.encodeInner()) {
                let outer = OuterPacket(type: .encryptedMedia, payload: enc)
                let size = outer.encode().count
                wireTotal += size
                packets.append((outer, size))
            }
        }
        flowController.didSubmitFrame(frameID: fid, wireBytes: wireTotal, fromPendingSlot: fromPending, isRecoveryKeyframe: false, now: sendTime)
        captureTimesByFrameID[fid] = capturedAt
        let pacingBps = flowController.pacingBandwidthBytesPerSec(
            isCongested: qualityController.isCurrentlyCongested,
            fallbackKbps: qualityController.currentBitrateKbps,
            now: sendTime
        )
        _ = orderedSendQueue.enqueueFrame(
            frameID: fid,
            isKeyframe: isKey,
            packets: packets,
            bandwidthBytesPerSec: pacingBps,
            now: sendTime
        )
        let pop = orderedSendQueue.popDueShards(upTo: sendTime)
        for item in pop.shards {
            link.hostToClientUDP.enqueue(item.packet, sizeBytes: item.sizeBytes, at: item.sendAt)
        }
    }

    private func handleClientUDP(_ packet: OuterPacket, at arrivalTime: TimeInterval) {
        guard packet.type == .encryptedMedia,
              let plain = try? clientSession.decryptMedia(packet.payload),
              let first = plain.first,
              InnerPayloadType(rawValue: first) == .videoShard,
              let shard = VideoShardPacket.decodeInner(plain) else {
            return
        }
        clientAck.noteFrameObserved(shard.frameID)
        let res = reassembler.ingest(shard, now: arrivalTime)
        if let maxDropped = res.allAbandonedFrameIDs.max() {
            sendClientAck(frameID: maxDropped, hostTimestampUs: 0, flags: [.abandoned], at: arrivalTime)
        }
        if let frame = res.completedFrame {
            let outcome = decodeGate.enqueue(frameID: frame.frameID, hostTimestampUs: frame.timestampUs, isKeyframe: frame.isKeyframe, item: frame)
            if let maxFlushed = outcome.flushedFrameIDs.max() {
                sendClientAck(frameID: maxFlushed, hostTimestampUs: frame.timestampUs, flags: [.abandoned, .decodeQueueOverflow], at: arrivalTime)
            }
            if outcome.shouldRequestKeyframe {
                forceNextKeyframe = true
            }
        }
        if res.shouldRequestKeyframe {
            forceNextKeyframe = true
        }
    }

    private func sendClientAck(frameID: UInt32, hostTimestampUs: UInt64, flags: FrameAckFlags, at time: TimeInterval) {
        guard let ack = clientAck.markProcessed(frameID: frameID, hostTimestampUs: hostTimestampUs, flags: flags) else {
            return
        }
        if let enc = try? clientSession.encryptMedia(ack.encodeInner()) {
            let outer = OuterPacket(type: .encryptedMedia, payload: enc)
            link.clientToHostUDP.enqueue(outer, sizeBytes: outer.encode().count, at: time)
        }
    }

    private func handleHostUDP(_ packet: OuterPacket, at arrivalTime: TimeInterval) {
        guard packet.type == .encryptedMedia,
              let plain = try? hostSession.decryptMedia(packet.payload),
              let first = plain.first,
              InnerPayloadType(rawValue: first) == .frameAck,
              let ack = FrameAckPacket.decodeInner(plain) else {
            return
        }
        let res = flowController.onFrameAck(ack, now: arrivalTime)
        if res.accepted {
            if let rtt = res.measuredRTTMs, let sentAt = res.ackedFrameSentAt {
                qualityController.recordUDPAck(
                    rttMs: rtt,
                    frameSentAt: sentAt,
                    throughputBytesPerSec: res.measuredThroughputBytesPerSec,
                    now: arrivalTime
                )
            }
            let lossStats = reassembler.recentLossStats(now: arrivalTime)
            let dec = qualityController.evaluate(
                now: arrivalTime,
                lossRate1s: lossStats.lossRate,
                lossSampleCount1s: lossStats.sampleCount,
                deferredCaptureRatio1s: flowController.deferredCaptureRatio1s(now: arrivalTime),
                throughputBytesPerSec: res.measuredThroughputBytesPerSec,
                isAckStalled: false
            )
            if dec.fpsChanged {
                flowController.updateTargetFPS(dec.targetFPS)
            }
            let lim = flowController.currentLimit(now: arrivalTime)
            reassembler.updateMaxBufferedFrames(forInFlightLimit: lim)

            if res.shouldDrainPendingSlot,
               let pendingCap = pendingCapturedAt,
               flowController.canEncodeNow(now: arrivalTime, isSendingKeyframe: orderedSendQueue.isSendingKeyframe(at: arrivalTime)) {
                pendingCapturedAt = nil
                encodeAndSend(capturedAt: pendingCap, fromPending: true, at: arrivalTime)
            }
        }
    }

    func recentMaxDisplayLatencySeconds(since start: TimeInterval) -> TimeInterval {
        samples.filter { $0.presentedAt >= start }.map(\.displayLatencySeconds).max() ?? 0
    }

    func maxDisplayLatencySeconds(from start: TimeInterval, to end: TimeInterval) -> TimeInterval {
        samples.filter { $0.presentedAt >= start && $0.presentedAt <= end }.map(\.displayLatencySeconds).max() ?? 0
    }

    func presentedFrameCount(from start: TimeInterval, to end: TimeInterval) -> Int {
        samples.filter { $0.presentedAt >= start && $0.presentedAt <= end }.count
    }
}

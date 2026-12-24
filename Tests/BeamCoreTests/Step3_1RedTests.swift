import XCTest
import CryptoKit
@testable import BeamCore

/// Comprehensive Step 3.1 tests covering review items [A]#1~#10 and [A] Tests #1~#4.
final class Step3_1RedTests: XCTestCase {

    // MARK: - [A] Test #1: SimulatedPipe Strict Chronological sendAt Ordering

    func testSimulatedPipeOvertakesFutureScheduledPacketInSendTimeOrder() {
        let pipe = SimulatedPipe<String>(bandwidthMbps: 10.0, oneWayLatencySeconds: 0.010)
        // Enqueue keyframe tail shard scheduled at t = 1.100 FIRST
        pipe.enqueue("KEY_TAIL", sizeBytes: 1_000, at: 1.100)
        // Enqueue P-frame sent at t = 1.017 SECOND
        pipe.enqueue("P_FRAME", sizeBytes: 1_000, at: 1.017)

        let earlyArrivals = pipe.drainArrivals(upTo: 1.050)
        XCTAssertEqual(earlyArrivals.map(\.packet), ["P_FRAME"], "실제 전송 시각(1.017s)이 앞선 P-프레임이 미래(1.100s) 키프레임 조각을 앞질러 도착해야 합니다.")

        let lateArrivals = pipe.drainArrivals(upTo: 1.200)
        XCTAssertEqual(lateArrivals.map(\.packet), ["KEY_TAIL"])
    }

    // MARK: - [A]#1 & [A] Test #2: OrderedVideoSendQueue Prevents P-Frames Overtaking Keyframe

    func testOrderedVideoSendQueuePreventsPFrameOvertakingKeyframe() {
        let pipe = SimulatedPipe<VideoShardPacket>(bandwidthMbps: 10.0, oneWayLatencySeconds: 0.020)
        let sendQueue = OrderedVideoSendQueue()
        let reassembler = FrameReassembler(maxBufferedFrames: 24)

        let keyframe = EncodedVideoFrame(frameID: 1, timestampUs: 1_000, codec: .hevc, isKeyframe: true, width: 2360, height: 1534, payload: Data(repeating: 0xAA, count: 150_000))
        let kShards = FrameChunker.chunk(frame: keyframe, fecEnabled: false)
        let kPrepared = kShards.map { s -> (packet: OuterPacket, sizeBytes: Int) in
            let inner = s.encodeInner()
            return (OuterPacket(type: .encryptedMedia, payload: inner), inner.count + 28)
        }

        // Enqueue 150KB keyframe at t = 1.000
        _ = sendQueue.enqueueFrame(frameID: 1, isKeyframe: true, packets: kPrepared, bandwidthBytesPerSec: 1_000_000, now: 1.000)
        XCTAssertTrue(sendQueue.isSendingKeyframe(at: 1.000))

        // Enqueue P-frame #2 at t = 1.017 (while keyframe is STILL being paced!)
        let pFrame = EncodedVideoFrame(frameID: 2, timestampUs: 17_000, codec: .hevc, isKeyframe: false, width: 2360, height: 1534, payload: Data(repeating: 0xBB, count: 2_000))
        let pPrepared = FrameChunker.chunk(frame: pFrame, fecEnabled: false).map { s -> (packet: OuterPacket, sizeBytes: Int) in
            let inner = s.encodeInner()
            return (OuterPacket(type: .encryptedMedia, payload: inner), inner.count + 28)
        }
        _ = sendQueue.enqueueFrame(frameID: 2, isKeyframe: false, packets: pPrepared, bandwidthBytesPerSec: 1_000_000, now: 1.017)

        var completedOrder: [UInt32] = []
        var now = 1.000
        while now < 1.500 {
            let pop = sendQueue.popDueShards(upTo: now)
            for item in pop.shards {
                if let shard = VideoShardPacket.decodeInner(item.packet.payload) {
                    pipe.enqueue(shard, sizeBytes: item.sizeBytes, at: item.sendAt)
                }
            }
            for arrived in pipe.drainArrivals(upTo: now) {
                let res = reassembler.ingest(arrived.packet, now: arrived.deliverAt)
                if let done = res.completedFrame {
                    completedOrder.append(done.frameID)
                }
            }
            now += 0.005
        }

        XCTAssertFalse(sendQueue.isSendingKeyframe(at: now))
        XCTAssertEqual(completedOrder, [1, 2], "OrderedVideoSendQueue는 키프레임 마지막 조각 이후에만 P-프레임을 보내므로 키프레임이 버려지지 않고 순서대로 완성되어야 합니다.")
    }

    /// [A]#1: Captures arriving while `isSendingKeyframe == true` must defer into waiting slot without encoding.
    func testCaptureArrivalDefersToWaitingSlotWhileSendingKeyframe() {
        let flow = InFlightFrameController(targetFPS: 60, defaultInitialRTTMs: 20)
        XCTAssertEqual(flow.onCaptureArrival(now: 1.000, isSendingKeyframe: true), .deferToWaitingSlot)
        XCTAssertTrue(flow.pendingFrameWaiting)
        XCTAssertFalse(flow.canEncodeNow(now: 1.010, isSendingKeyframe: true))
        XCTAssertTrue(flow.canEncodeNow(now: 1.050, isSendingKeyframe: false))
    }

    // MARK: - [A] Test #3: 100Mbps, 0% Loss, FEC ON, 60/150/300/566KB Keyframes, 10s Continuous Scroll (< 0.3s max stall)

    func test100MbpsZeroLossFECONLargeKeyframes10SecondsContinuousScrollNoStallOver0_3s() throws {
        let keyframeSizes = [60_000, 150_000, 300_000, 566_000]
        let (hostE2EE, clientE2EE) = try makeE2EEPair()

        for keyBytes in keyframeSizes {
            let link = SimulatedNetworkLink(downlinkMbps: 100.0, uplinkMbps: 100.0, rttSeconds: 0.020, udpLossRate: 0.0)
            let flow = InFlightFrameController(targetFPS: 60, defaultInitialRTTMs: 20)
            let qc = CodingQualityController(initialFPS: 60, initialBitrateKbps: 12_000, maxBitrateKbps: 12_000, nativeLongEdge: 2360, fecEnabled: true)
            let sendQueue = OrderedVideoSendQueue()
            let reassembler = FrameReassembler(maxBufferedFrames: 24)
            let clientAck = ClientAckAccumulator()
            let seq = MonotonicFrameSequence()

            var now: TimeInterval = 0.0
            var nextCap: TimeInterval = 0.0
            var pendingCap: TimeInterval? = nil
            var presentedTimes: [TimeInterval] = []
            var keyframeRequested = true

            func sendFrame(capturedAt: TimeInterval, fromPending: Bool, at t: TimeInterval) throws {
                let fid = seq.next()
                let isKey = keyframeRequested
                keyframeRequested = false
                let pBytes = max(1_500, (qc.currentBitrateKbps * 1_000 / 8) / max(1, qc.currentFPS))
                let frame = EncodedVideoFrame(
                    frameID: fid,
                    timestampUs: UInt64(t * 1_000_000),
                    codec: .hevc,
                    isKeyframe: isKey,
                    width: 2360,
                    height: 1534,
                    payload: Data(repeating: isKey ? 0x99 : 0x44, count: isKey ? keyBytes : pBytes)
                )
                let shards = FrameChunker.chunk(frame: frame, fecEnabled: true, fecGroupSize: qc.fecGroupSize)
                var prepared: [(packet: OuterPacket, sizeBytes: Int)] = []
                prepared.reserveCapacity(shards.count)
                var wireTotal = 0
                for s in shards {
                    let enc = try hostE2EE.encryptMedia(s.encodeInner())
                    let outer = OuterPacket(type: .encryptedMedia, payload: enc)
                    let sz = outer.encode().count
                    wireTotal += sz
                    prepared.append((outer, sz))
                }
                flow.didSubmitFrame(frameID: fid, wireBytes: wireTotal, fromPendingSlot: fromPending, now: t)
                let pacingBps = flow.pacingBandwidthBytesPerSec(
                    isCongested: qc.isCurrentlyCongested,
                    fallbackKbps: qc.currentBitrateKbps,
                    now: t
                )
                _ = sendQueue.enqueueFrame(frameID: fid, isKeyframe: isKey, packets: prepared, bandwidthBytesPerSec: pacingBps, now: t)
                let pop = sendQueue.popDueShards(upTo: t)
                for item in pop.shards {
                    link.hostToClientUDP.enqueue(item.packet, sizeBytes: item.sizeBytes, at: item.sendAt)
                }
            }

            // Inject periodic manual keyframe transitions at t = 0s, 3s, 6s to stress mid-scroll large keyframes too!
            var extraKeyframeTimes: [TimeInterval] = [3.0, 6.0]

            while now < 10.0 {
                now += 0.002
                if let nextExtra = extraKeyframeTimes.first, now >= nextExtra {
                    extraKeyframeTimes.removeFirst()
                    if !sendQueue.isSendingKeyframe(at: now) {
                        keyframeRequested = true
                    }
                }

                let interval = 1.0 / Double(max(15, qc.currentFPS))
                while nextCap <= now {
                    let cap = nextCap
                    nextCap += interval
                    switch flow.onCaptureArrival(now: cap, isSendingKeyframe: sendQueue.isSendingKeyframe(at: cap)) {
                    case .encodeImmediately:
                        pendingCap = nil
                        try sendFrame(capturedAt: cap, fromPending: false, at: now)
                    case .deferToWaitingSlot:
                        pendingCap = cap
                    }
                }

                let pop = sendQueue.popDueShards(upTo: now)
                for item in pop.shards {
                    link.hostToClientUDP.enqueue(item.packet, sizeBytes: item.sizeBytes, at: item.sendAt)
                }
                if !pop.completedKeyframeFrameIDs.isEmpty,
                   let cap = pendingCap,
                   flow.canEncodeNow(now: now, isSendingKeyframe: sendQueue.isSendingKeyframe(at: now)) {
                    pendingCap = nil
                    try sendFrame(capturedAt: cap, fromPending: true, at: now)
                }

                for arrived in link.hostToClientUDP.drainArrivals(upTo: now) {
                    let plain = try clientE2EE.decryptMedia(arrived.packet.payload)
                    let shard = try XCTUnwrap(VideoShardPacket.decodeInner(plain))
                    let res = reassembler.ingest(shard, now: arrived.deliverAt)
                    if let maxAb = res.allAbandonedFrameIDs.max(),
                       let ack = clientAck.markProcessed(frameID: maxAb, hostTimestampUs: 0, flags: [.abandoned]) {
                        let enc = try clientE2EE.encryptMedia(ack.encodeInner())
                        let outer = OuterPacket(type: .encryptedMedia, payload: enc)
                        link.clientToHostUDP.enqueue(outer, sizeBytes: outer.encode().count, at: arrived.deliverAt)
                    }
                    if let done = res.completedFrame {
                        let presAt = arrived.deliverAt + 0.004
                        presentedTimes.append(presAt)
                        if let ack = clientAck.markProcessed(frameID: done.frameID, hostTimestampUs: done.timestampUs) {
                            let enc = try clientE2EE.encryptMedia(ack.encodeInner())
                            let outer = OuterPacket(type: .encryptedMedia, payload: enc)
                            link.clientToHostUDP.enqueue(outer, sizeBytes: outer.encode().count, at: presAt)
                        }
                    }
                    if res.shouldRequestKeyframe && !sendQueue.isSendingKeyframe(at: arrived.deliverAt) {
                        keyframeRequested = true
                    }
                }

                for arrived in link.clientToHostUDP.drainArrivals(upTo: now) {
                    let plain = try hostE2EE.decryptMedia(arrived.packet.payload)
                    let ack = try XCTUnwrap(FrameAckPacket.decodeInner(plain))
                    let res = flow.onFrameAck(ack, now: arrived.deliverAt)
                    if res.accepted {
                        if let rtt = res.measuredRTTMs, let sentAt = res.ackedFrameSentAt {
                            qc.recordUDPAck(
                                rttMs: rtt,
                                frameSentAt: sentAt,
                                throughputBytesPerSec: res.measuredThroughputBytesPerSec,
                                now: arrived.deliverAt
                            )
                        }
                        let lossStats = reassembler.recentLossStats(now: arrived.deliverAt)
                        let dec = qc.evaluate(
                            now: arrived.deliverAt,
                            lossRate1s: lossStats.lossRate,
                            lossSampleCount1s: lossStats.sampleCount,
                            deferredCaptureRatio1s: flow.deferredCaptureRatio1s(now: arrived.deliverAt),
                            throughputBytesPerSec: res.measuredThroughputBytesPerSec,
                            isAckStalled: false
                        )
                        if dec.fpsChanged { flow.updateTargetFPS(dec.targetFPS) }
                        if res.shouldDrainPendingSlot,
                           let cap = pendingCap,
                           flow.canEncodeNow(now: arrived.deliverAt, isSendingKeyframe: sendQueue.isSendingKeyframe(at: arrived.deliverAt)) {
                            pendingCap = nil
                            try sendFrame(capturedAt: cap, fromPending: true, at: arrived.deliverAt)
                        }
                    }
                }
            }

            XCTAssertGreaterThan(presentedTimes.count, 400, "\(keyBytes / 1000)KB 키프레임 10초 스크롤 동안 정상 표시되어야 합니다.")
            XCTAssertEqual(reassembler.totalFramesDropped, 0, "100Mbps 0% 손실에서 순서 보장 전송 시 프레임이 버려지면 안 됩니다 (\(keyBytes / 1000)KB).")

            var maxGap: TimeInterval = 0
            for i in 1..<presentedTimes.count {
                maxGap = max(maxGap, presentedTimes[i] - presentedTimes[i - 1])
            }
            XCTAssertLessThanOrEqual(
                maxGap,
                0.30,
                "100Mbps, 0% 손실, FEC 켬, \(keyBytes / 1000)KB 키프레임 10초 연속 스크롤에서 0.3초 넘게 멈추면 안 됩니다 (최대 멈춤: \(String(format: "%.3f", maxGap))s)."
            )
        }
    }

    // MARK: - [A]#2: 10-Second Peak Throughput for Keyframe Pacing

    func testKeyframePacingUses10SecondPeakThroughputWhenUncongestedAndRecentWhenCongested() {
        let flow = InFlightFrameController(targetFPS: 60, defaultInitialRTTMs: 20)

        // Phase 1: High-throughput burst at ~8 MB/s (12 frames of 16KB across 25ms)
        var t: TimeInterval = 1.0
        for fid: UInt32 in 1...12 {
            flow.didSubmitFrame(frameID: fid, wireBytes: 16_000, now: t)
            t += 0.002
        }
        // Ack continuously so throughput estimator samples high rate
        for fid: UInt32 in 1...12 {
            _ = flow.onFrameAck(FrameAckPacket(latestProcessedFrameID: fid), now: 1.020 + Double(fid) * 0.002)
        }
        let highRate = flow.peakThroughputBytesPerSec10s(now: 1.1) ?? 0
        XCTAssertGreaterThan(highRate, 2_000_000)

        // Phase 2: Quiet trickle (small frames at low measured rate) at t = 3.0..4.0
        for i: UInt32 in 0..<6 {
            let fid = 13 + i
            let sendT = 3.0 + Double(i) * 0.040
            flow.didSubmitFrame(frameID: fid, wireBytes: 2_000, now: sendT)
            _ = flow.onFrameAck(FrameAckPacket(latestProcessedFrameID: fid), now: sendT + 0.030)
        }
        let recentLow = flow.measuredThroughputBytesPerSec ?? 0
        XCTAssertLessThan(recentLow, highRate * 0.5)

        // When NOT congested: pacing bandwidth MUST use the 10s peak (not the quiet low rate!)
        let uncongestedBps = flow.pacingBandwidthBytesPerSec(isCongested: false, fallbackKbps: 12_000, now: 4.5)
        XCTAssertGreaterThanOrEqual(uncongestedBps, highRate * 0.99, "혼잡하지 않을 때는 최근 10초 최고 전송 속도를 써야 합니다.")

        // When CONGESTED: pacing bandwidth drops to recent measured rate!
        let congestedBps = flow.pacingBandwidthBytesPerSec(isCongested: true, fallbackKbps: 12_000, now: 4.5)
        XCTAssertEqual(congestedBps, recentLow, accuracy: 1.0, "혼잡할 때만 최근 측정 속도로 낮춰야 합니다.")
    }

    // MARK: - [A]#3 & [A] Test #4: 30s Typing (3KB every 0.18s, RTT 35~80ms, 0% loss) NEVER Drops Quality

    func testTyping30SecondsAtRTT35to80msZeroLossNeverDropsQuality() {
        let flow = InFlightFrameController(targetFPS: 60, defaultInitialRTTMs: 40)
        let qc = CodingQualityController(
            initialFPS: 60,
            initialBitrateKbps: 12_000,
            minBitrateKbps: 1_200,
            maxBitrateKbps: 12_000,
            nativeLongEdge: 2360
        )

        var now: TimeInterval = 0.0
        var fid: UInt32 = 0
        while now < 30.0 {
            now += 0.18
            fid += 1
            // RTT varies across 35~80ms including a sustained plateau around 78~80ms
            let rttMs: Double = (now > 10.0 && now < 16.0)
                ? 79.0
                : (35.0 + 45.0 * (0.5 + 0.5 * sin(Double(fid) * 0.4)))
            let decision = flow.onCaptureArrival(now: now)
            XCTAssertEqual(decision, .encodeImmediately)
            flow.didSubmitFrame(frameID: fid, wireBytes: 3_000, now: now)
            let ackTime = now + (rttMs / 1_000.0)
            let ackRes = flow.onFrameAck(FrameAckPacket(latestProcessedFrameID: fid), now: ackTime)
            if let measuredRTT = ackRes.measuredRTTMs, let sentAt = ackRes.ackedFrameSentAt {
                qc.recordUDPAck(
                    rttMs: measuredRTT,
                    frameSentAt: sentAt,
                    throughputBytesPerSec: 16_700,
                    now: ackTime
                )
            }
            _ = qc.evaluate(
                now: ackTime,
                lossRate1s: 0.0,
                lossSampleCount1s: 5,
                deferredCaptureRatio1s: flow.deferredCaptureRatio1s(now: ackTime),
                throughputBytesPerSec: 16_700,
                isAckStalled: false
            )
        }

        XCTAssertEqual(qc.currentFPS, 60, "타이핑 중 화질(FPS)이 한 번도 내려가면 안 됩니다.")
        XCTAssertEqual(qc.currentBitrateKbps, 12_000, "타이핑 중 화질(비트레이트)이 한 번도 내려가면 안 됩니다.")
        XCTAssertEqual(qc.currentLongEdge, 2360, "타이핑 중 화질(해상도)이 한 번도 내려가면 안 됩니다.")
    }

    /// [A]#3: Loss rate with fewer than 20 frames in last 1s MUST NOT trigger quality reduction,
    /// while >= 20 samples DOES trigger backoff; throughputCongested requires deferredCaptureRatio1s >= 0.30.
    func testLossRateSampleCountGateAndDeferredCaptureRatioGate() {
        let qc = CodingQualityController(initialFPS: 60, initialBitrateKbps: 12_000, maxBitrateKbps: 12_000, nativeLongEdge: 2360)

        // 5 samples in last 1s with 20% loss -> MUST NOT reduce quality!
        qc.recordUDPAck(rttMs: 40, frameSentAt: 0.96, throughputBytesPerSec: 500_000, now: 1.0)
        let smallSampleDec = qc.evaluate(now: 1.0, lossRate1s: 0.20, lossSampleCount1s: 5, deferredCaptureRatio1s: 0.0, throughputBytesPerSec: 500_000, isAckStalled: false)
        XCTAssertEqual(smallSampleDec.targetFPS, 60, "최근 1초 표본이 20장 미만이면 손실률로 화질을 낮추면 안 됩니다.")

        // Low throughput while deferredCaptureRatio1s < 0.30 (e.g. 0.10) -> MUST NOT trigger throughput congestion!
        for i in 1...10 {
            let t = 1.0 + Double(i) * 0.1
            qc.recordUDPAck(rttMs: 85, frameSentAt: t - 0.085, throughputBytesPerSec: 100_000, now: t)
            let d = qc.evaluate(now: t, lossRate1s: 0.0, lossSampleCount1s: 20, deferredCaptureRatio1s: 0.10, throughputBytesPerSec: 100_000, isAckStalled: false)
            XCTAssertEqual(d.targetFPS, 60, "대기 칸 밀림 비율이 30% 미만이면 전송량 부족 혼잡으로 오판하면 안 됩니다.")
        }

        // Now >= 20 samples with 20% loss -> MUST reduce FPS!
        let realLossDec = qc.evaluate(now: 2.2, lossRate1s: 0.20, lossSampleCount1s: 25, deferredCaptureRatio1s: 0.0, throughputBytesPerSec: 500_000, isAckStalled: false)
        XCTAssertLessThan(realLossDec.targetFPS, 60, "최근 1초 표본이 20장 이상이고 손실률이 5% 이상이면 화질을 낮춰야 합니다.")
    }

    // MARK: - [A]#4: Pipeline Restart Uses QualityController Current Values + Single-Flight Coalescer

    func testPipelineRestartPreservesQualityControllerValuesAndCoalescesOverlappingRestarts() {
        let qc = CodingQualityController(initialFPS: 60, initialBitrateKbps: 12_000, maxBitrateKbps: 12_000, nativeLongEdge: 2360)
        // Drop quality via real loss
        for i in 0..<8 {
            let t = 1.0 + Double(i) * 0.4
            _ = qc.evaluate(now: t, lossRate1s: 0.25, lossSampleCount1s: 30, deferredCaptureRatio1s: 0.5, throughputBytesPerSec: 300_000, isAckStalled: false)
        }
        XCTAssertLessThan(qc.currentFPS, 60)
        XCTAssertLessThan(qc.currentBitrateKbps, 12_000)

        // Base StreamConfig still holds user's original 60fps / 12Mbps
        let baseCfg = StreamConfig.codingDefault()
        let (effectiveCfg, _) = qc.effectiveConfig(from: baseCfg)
        XCTAssertEqual(effectiveCfg.fps, qc.currentFPS, "파이프라인 재시작 시 원래 설정이 아니라 화질 조절기의 현재 FPS를 써야 합니다.")
        XCTAssertEqual(effectiveCfg.targetBitrateKbps, qc.currentBitrateKbps, "파이프라인 재시작 시 화질 조절기의 현재 비트레이트를 써야 합니다.")

        // Explicit user config change syncs BOTH bounds and active values identically
        var userCfg = baseCfg
        userCfg.fps = 30
        userCfg.targetBitrateKbps = 6_000
        qc.syncFromUserConfig(userCfg)
        XCTAssertEqual(qc.currentFPS, 30)
        XCTAssertEqual(qc.currentBitrateKbps, 6_000)
        let (syncedCfg, syncedOverride) = qc.effectiveConfig(from: userCfg)
        XCTAssertEqual(syncedCfg.fps, 30)
        XCTAssertEqual(syncedCfg.targetBitrateKbps, 6_000)
        XCTAssertNil(syncedOverride)

        // Single-flight PipelineRestartCoalescer: 3 overlapping requests execute only initial pass + 1 latest follow-up
        let coalescer = PipelineRestartCoalescer()
        XCTAssertTrue(coalescer.requestRestart(), "첫 요청은 즉시 실행 권한을 얻어야 합니다.")
        XCTAssertFalse(coalescer.requestRestart(), "실행 중 겹친 2번째 요청은 병합되어야 합니다.")
        XCTAssertFalse(coalescer.requestRestart(), "실행 중 겹친 3번째 요청도 마지막 1회로 병합되어야 합니다.")
        XCTAssertTrue(coalescer.finishPassAndShouldRepeat(), "겹친 요청이 있었으므로 최신 설정으로 딱 1회 더 실행해야 합니다.")
        XCTAssertFalse(coalescer.finishPassAndShouldRepeat(), "더 이상 대기 요청이 없으면 종료해야 합니다.")
        XCTAssertTrue(coalescer.requestRestart(), "종료 후 새 요청은 다시 실행될 수 있어야 합니다.")
    }

    // MARK: - [A]#6: KeyframeRequestScheduler Retries Every 0.25s Without Losing Throttled Requests

    func testKeyframeRequestSchedulerRetriesEvery0_25sAndSuppressesWhileReceivingKeyframe() {
        let sched = KeyframeRequestScheduler(minIntervalSeconds: 0.25)
        let reassembler = FrameReassembler(maxBufferedFrames: 24)

        // Initial request at t = 1.00 succeeds
        XCTAssertTrue(sched.requestNow(now: 1.00))
        // Second request at t = 1.10 is throttled, NOT dropped (arms pendingRetry!)
        XCTAssertFalse(sched.requestNow(now: 1.10))

        // At t = 1.20 (< 0.25s since 1.00): not yet due
        XCTAssertFalse(sched.pollRetry(isAwaitingKeyframe: true, isReceivingKeyframe: false, now: 1.20))
        // At t = 1.25 (>= 0.25s): retries automatically!
        XCTAssertTrue(sched.pollRetry(isAwaitingKeyframe: true, isReceivingKeyframe: false, now: 1.25))
        // Still awaiting keyframe at t = 1.50 -> retries again!
        XCTAssertTrue(sched.pollRetry(isAwaitingKeyframe: true, isReceivingKeyframe: false, now: 1.50))

        // Now shard 0 of a keyframe starts arriving -> `isReceivingKeyframe == true` suppresses duplicate request!
        let kFrame = EncodedVideoFrame(frameID: 10, timestampUs: 10_000, codec: .hevc, isKeyframe: true, width: 2360, height: 1534, payload: Data(repeating: 0xAA, count: 4_000))
        let kShards = FrameChunker.chunk(frame: kFrame, fecEnabled: false)
        _ = reassembler.ingest(kShards[0], now: 1.60)
        XCTAssertTrue(reassembler.isReceivingKeyframe(now: 1.65))
        XCTAssertFalse(
            sched.pollRetry(isAwaitingKeyframe: true, isReceivingKeyframe: reassembler.isReceivingKeyframe(now: 1.80), now: 1.80),
            "키프레임을 이미 받는 중이면 재요청하지 않아야 합니다."
        )
    }

    // MARK: - [A]#7: Recovery Keyframe Skipped While Sending Keyframe + 0.5s Bandwidth Budget

    func testRecoveryKeyframeSkippedWhileSendingKeyframeAndBudgetedToHalfSecond() {
        let flow = InFlightFrameController(targetFPS: 60, defaultInitialRTTMs: 20, ackStallTimeoutSeconds: 1.0) // limit = 4
        flow.didSubmitFrame(frameID: 1, wireBytes: 50_000, now: 1.0)
        flow.didSubmitFrame(frameID: 2, wireBytes: 50_000, now: 1.02)
        flow.didSubmitFrame(frameID: 3, wireBytes: 50_000, now: 1.04)
        flow.didSubmitFrame(frameID: 4, wireBytes: 50_000, now: 1.06)

        // At t = 2.5s (> 1.0s ACK timeout), if already sending a keyframe -> MUST return false!
        XCTAssertFalse(
            flow.shouldSendRecoveryKeyframe(now: 2.5, isSendingKeyframe: true),
            "이미 키프레임을 보내는 중이면 회복 키프레임을 또 보내면 안 됩니다."
        )
        // Once keyframe transmission finishes -> allowed!
        XCTAssertTrue(flow.shouldSendRecoveryKeyframe(now: 2.5, isSendingKeyframe: false))

        // Keyframe budget is <= 0.5s of current bandwidth (e.g. 2 Mbps = 250 KB/s -> <= 125 KB)
        let budget2Mbps = flow.keyframeBudgetBytes(isCongested: true, fallbackKbps: 2_000, now: 2.5)
        XCTAssertLessThanOrEqual(budget2Mbps, 125_000)
        XCTAssertGreaterThanOrEqual(budget2Mbps, 16_000)
    }

    // MARK: - [A]#8: Sharpener Defers on User Input & Ignores Tiny Cursor Blink

    func testSharpenerDefersOnUserInputAndIgnoresTinyCursorBlink() {
        let sharpener = StaticScreenSharpener(idleTriggerSeconds: 0.20, passIntervalSeconds: 0.10, maxPasses: 3)
        sharpener.onScreenChanged(now: 1.000, dirtyAreaRatio: 0.40)

        // Pass #1 fires at 1.210 and is actually encoded
        let p1 = sharpener.nextPassIfDue(now: 1.210, bandwidthBytesPerSec: 500_000, inFlightCount: 0)
        XCTAssertEqual(p1?.passIndex, 1)
        if let p1 { sharpener.markPassEncoded(p1, now: 1.215) }

        // Key-up arrives at 1.250 (produces NO screen change!)
        sharpener.onUserInput(now: 1.250)

        // Within 0.2s deferral window (1.350): paused so input has priority
        XCTAssertNil(sharpener.nextPassIfDue(now: 1.350, bandwidthBytesPerSec: 500_000, inFlightCount: 0))

        // After 0.2s deferral expires (1.460) with no screen change: Pass #2 & #3 MUST resume and complete!
        let p2 = sharpener.nextPassIfDue(now: 1.460, bandwidthBytesPerSec: 500_000, inFlightCount: 0)
        XCTAssertEqual(p2?.passIndex, 2, "화면 변화가 없는 입력(키 뗌 등) 뒤에는 선명화를 취소하지 말고 0.2초 미뤘다가 재개해야 합니다.")
        if let p2 { sharpener.markPassEncoded(p2, now: 1.465) }
        let p3 = sharpener.nextPassIfDue(now: 1.570, bandwidthBytesPerSec: 500_000, inFlightCount: 0)
        XCTAssertEqual(p3?.passIndex, 3)
        if let p3 { sharpener.markPassEncoded(p3, now: 1.575) }

        // Screen is now sharp! A tiny blinking cursor (0.05% of screen area) MUST NOT restart full sharpening!
        sharpener.onScreenChanged(now: 2.000, dirtyAreaRatio: 0.0005)
        XCTAssertNil(
            sharpener.nextPassIfDue(now: 2.300, bandwidthBytesPerSec: 500_000, inFlightCount: 0),
            "커서 깜빡임처럼 아주 작은 변화는 전체 선명화를 다시 시작하면 안 됩니다."
        )

        // Real scroll / edit (15% dirty area) DOES trigger sharpening cleanly
        sharpener.onScreenChanged(now: 2.500, dirtyAreaRatio: 0.15)
        XCTAssertEqual(sharpener.nextPassIfDue(now: 2.710, bandwidthBytesPerSec: 500_000, inFlightCount: 0)?.passIndex, 1)
    }

    // MARK: - [A]#9: Output-Order Frame Numbering & Forced Keyframe Retry on Drop

    func testEncoderOutputSequencerAvoidsFrameIDGapsAndRetriesDroppedForcedKeyframe() {
        let seq = EncoderOutputSequencer()

        // Frame 1 (forced initial keyframe) succeeds -> allocates wire frameID 1
        let s1 = seq.beginSubmit()
        XCTAssertTrue(s1.shouldForceKeyframe)
        XCTAssertEqual(seq.allocateOutputFrameID(), 1)

        // Frame 2 is DROPPED by encoder -> NO wire frameID allocated!
        let s2 = seq.beginSubmit()
        XCTAssertFalse(s2.shouldForceKeyframe)
        seq.markDroppedOrFailed(wasForcedKeyframe: s2.shouldForceKeyframe)
        XCTAssertEqual(seq.currentFrameID, 1, "인코더가 버린 프레임에는 번호를 매기면 안 됩니다.")

        // Frame 3 succeeds -> gets strictly contiguous frameID 2 (so iPad NEVER sees a false loss gap!)
        let s3 = seq.beginSubmit()
        XCTAssertFalse(s3.shouldForceKeyframe)
        XCTAssertEqual(seq.allocateOutputFrameID(), 2)

        // Now a forced keyframe is requested, submitted, and DROPS -> MUST re-arm forceNextKeyframe!
        seq.requestKeyframe()
        let s4 = seq.beginSubmit()
        XCTAssertTrue(s4.shouldForceKeyframe)
        seq.markDroppedOrFailed(wasForcedKeyframe: s4.shouldForceKeyframe)
        XCTAssertTrue(seq.isKeyframeForcedNext, "강제 키프레임 인코딩이 실패하면 다음 프레임에서 다시 시도해야 합니다.")

        let s5 = seq.beginSubmit()
        XCTAssertTrue(s5.shouldForceKeyframe)
        XCTAssertEqual(seq.allocateOutputFrameID(), 3)
    }

    // MARK: - [A]#10: Whole-Link Stall Preserves Partial Frame; Other-Traffic Stall Expires After 0.16s

    func testWholeLinkRadioStallDoesNotDiscardInProgressPartialFrame() {
        let reassembler = FrameReassembler(maxBufferedFrames: 24)
        let f1 = EncodedVideoFrame(frameID: 1, timestampUs: 1_000, codec: .hevc, isKeyframe: true, width: 2360, height: 1534, payload: Data(repeating: 0xEE, count: 2_000))
        let shards = FrameChunker.chunk(frame: f1, fecEnabled: false)
        XCTAssertEqual(shards.count, 2)

        // Shard 0 arrives at t = 1.000
        _ = reassembler.ingest(shards[0], now: 1.000)

        // Whole hotspot link freezes for 0.8s (ZERO packets arrive at all during t = 1.00..1.80)
        let pollRes = reassembler.pollStalledFrames(now: 1.500)
        XCTAssertTrue(pollRes.droppedFrameIDs.isEmpty, "링크 전체가 멈춘 동안(다른 패킷도 안 올 때) 받던 프레임을 버리면 안 됩니다.")

        // Stall releases at t = 1.800 and Shard 1 arrives -> frame MUST still assemble!
        let finalRes = reassembler.ingest(shards[1], now: 1.800)
        XCTAssertEqual(finalRes.completedFrame?.frameID, 1, "핫스팟 멈춤 해제 후 나머지 조각이 오면 받던 프레임이 완성되어야 합니다.")

        // Contrast: if Frame 2 stalls at t=2.000 while Frame 3 keeps receiving packets at t=2.200 (> 0.16s), Frame 2 DOES expire!
        let f2 = EncodedVideoFrame(frameID: 2, timestampUs: 2_000, codec: .hevc, isKeyframe: false, width: 2360, height: 1534, payload: Data(repeating: 0x11, count: 2_000))
        let f3 = EncodedVideoFrame(frameID: 3, timestampUs: 3_000, codec: .hevc, isKeyframe: false, width: 2360, height: 1534, payload: Data(repeating: 0x22, count: 2_000))
        _ = reassembler.ingest(FrameChunker.chunk(frame: f2, fecEnabled: false)[0], now: 2.000)
        let f3Res = reassembler.ingest(FrameChunker.chunk(frame: f3, fecEnabled: false)[0], now: 2.200)
        XCTAssertEqual(f3Res.droppedFrameIDs, [2], "다른 패킷은 오는데 특정 프레임만 0.16초 이상 진행이 없으면 만료해야 합니다.")
    }

    // MARK: - Helpers

    private func makeE2EEPair() throws -> (host: E2EESession, client: E2EESession) {
        let hostPriv = Curve25519.KeyAgreement.PrivateKey()
        let clientPriv = Curve25519.KeyAgreement.PrivateKey()
        let hostSecret = try hostPriv.sharedSecretFromKeyAgreement(with: clientPriv.publicKey)
        let clientSecret = try clientPriv.sharedSecretFromKeyAgreement(with: hostPriv.publicKey)
        let salt = Data("step3-1-test-salt".utf8)
        return (
            E2EESession(role: .host, sharedSecret: hostSecret, transcriptSalt: salt),
            E2EESession(role: .client, sharedSecret: clientSecret, transcriptSalt: salt)
        )
    }
}

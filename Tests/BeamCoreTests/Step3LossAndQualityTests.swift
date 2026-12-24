import XCTest
import CryptoKit
@testable import BeamCore

final class Step3LossAndQualityTests: XCTestCase {

    // MARK: - 1. 5 Mbps, 0% Loss: 150 KB and 300 KB Keyframes Complete Intact ([B]#3 & Spec 12)

    func test5MbpsZeroLoss150KBKeyframeCompletes() throws {
        try assertLargeKeyframeCompletesAt5Mbps(payloadBytes: 150_000)
    }

    func test5MbpsZeroLoss300KBKeyframeCompletes() throws {
        try assertLargeKeyframeCompletesAt5Mbps(payloadBytes: 300_000)
    }

    private func assertLargeKeyframeCompletesAt5Mbps(payloadBytes: Int) throws {
        let link = SimulatedNetworkLink(downlinkMbps: 5.0, uplinkMbps: 5.0, rttSeconds: 0.060, udpLossRate: 0.0)
        let (hostE2EE, clientE2EE) = try makeE2EEPair()
        let reassembler = FrameReassembler(maxBufferedFrames: 24)

        let payload = Data((0..<payloadBytes).map { UInt8($0 & 0xFF) })
        let keyframe = EncodedVideoFrame(
            frameID: 1,
            timestampUs: 1_000_000,
            codec: .hevc,
            isKeyframe: true,
            width: 2360,
            height: 1534,
            payload: payload
        )
        let shards = FrameChunker.chunk(frame: keyframe, fecEnabled: true, fecGroupSize: 4)
        var prepared: [(OuterPacket, Int)] = []
        for shard in shards {
            let enc = try hostE2EE.encryptMedia(shard.encodeInner())
            let outer = OuterPacket(type: .encryptedMedia, payload: enc)
            prepared.append((outer, outer.encode().count))
        }

        // Apply Step 3 Keyframe PacketPacer (5 Mbps = 625,000 B/s)
        let offsets = PacketPacer.planSendOffsets(
            shardSizes: prepared.map(\.1),
            isKeyframe: true,
            bandwidthBytesPerSec: 625_000.0
        )
        XCTAssertGreaterThan(offsets.last ?? 0, 0.05, "큰 키프레임은 한꺼번에 쏟지 않고 나눠 보내야 합니다.")

        let startTime: TimeInterval = 1.0
        for (idx, item) in prepared.enumerated() {
            link.hostToClientUDP.enqueue(item.0, sizeBytes: item.1, at: startTime + offsets[idx])
        }

        // Advance virtual clock smoothly until all shards arrive
        var assembled: EncodedVideoFrame?
        var now = startTime
        while now <= startTime + 1.5 {
            now += 0.005
            for arrived in link.hostToClientUDP.drainArrivals(upTo: now) {
                let plain = try clientE2EE.decryptMedia(arrived.packet.payload)
                let shard = try XCTUnwrap(VideoShardPacket.decodeInner(plain))
                let res = reassembler.ingest(shard, now: arrived.deliverAt)
                if let frame = res.completedFrame {
                    assembled = frame
                }
            }
        }

        let done = try XCTUnwrap(assembled, "5Mbps, 손실 0%에서 \(payloadBytes / 1000)KB 키프레임이 완성되어야 합니다.")
        XCTAssertEqual(done.frameID, 1)
        XCTAssertEqual(done.payload, payload)
        XCTAssertEqual(reassembler.totalFramesDropped, 0)
    }

    // MARK: - 2. Last-Frame Loss Followed by Static Screen Recovers Within 1 Second (Spec 6.1, 6.2, 12)

    func testLastFrameLossThenStaticScreenRecoversWithin1Second() throws {
        // Test BOTH whole-last-frame loss and partial-shard loss before screen goes completely static!
        for dropEntireLastFrame in [true, false] {
            let link = SimulatedNetworkLink(downlinkMbps: 8.0, uplinkMbps: 8.0, rttSeconds: 0.050, udpLossRate: 0.0)
            let (hostE2EE, clientE2EE) = try makeE2EEPair()
            let seq = MonotonicFrameSequence()
            let ptsAdjuster = MonotonicPTSAdjuster()
            let announcer = LatestFrameAnnouncer()
            let reassembler = FrameReassembler(maxBufferedFrames: 24)

            var lastStoredPTSUs: Int64 = 0
            var hostReceivedKeyframeRequestAt: TimeInterval? = nil
            var clientRecoveredFrameID: UInt32? = nil
            var clientRecoveredAt: TimeInterval? = nil

            func hostSendFrame(isKeyframe: Bool, payloadSize: Int, at t: TimeInterval, dropAll: Bool = false, dropLastShard: Bool = false) throws -> UInt32 {
                let fid = seq.next()
                let pts = ptsAdjuster.nextPTSUs(candidatePTSUs: lastStoredPTSUs, now: t)
                lastStoredPTSUs = pts
                let frame = EncodedVideoFrame(
                    frameID: fid,
                    timestampUs: UInt64(t * 1_000_000),
                    codec: .hevc,
                    isKeyframe: isKeyframe,
                    width: 2360,
                    height: 1534,
                    payload: Data(repeating: isKeyframe ? 0x77 : 0x55, count: payloadSize)
                )
                announcer.noteFrameSent(frameID: fid, at: t)
                let shards = FrameChunker.chunk(frame: frame, fecEnabled: false)
                for (i, shard) in shards.enumerated() {
                    if dropAll { continue }
                    if dropLastShard && i == shards.count - 1 { continue }
                    let enc = try hostE2EE.encryptMedia(shard.encodeInner())
                    let outer = OuterPacket(type: .encryptedMedia, payload: enc)
                    link.hostToClientUDP.enqueue(outer, sizeBytes: outer.encode().count, at: t)
                }
                return fid
            }

            // Send normal frames 1..5 cleanly
            for i in 0..<5 {
                let t = 1.0 + Double(i) * 0.017
                lastStoredPTSUs = Int64(t * 1_000_000)
                _ = try hostSendFrame(isKeyframe: i == 0, payloadSize: 3_000, at: t)
            }

            // Frame 6 is the FINAL frame before the screen becomes 100% STATIC -> loses shards!
            let freezeTime: TimeInterval = 1.100
            lastStoredPTSUs = Int64(freezeTime * 1_000_000)
            let lostFinalFrameID = try hostSendFrame(
                isKeyframe: false,
                payloadSize: 3_000,
                at: freezeTime,
                dropAll: dropEntireLastFrame,
                dropLastShard: !dropEntireLastFrame
            )
            XCTAssertEqual(lostFinalFrameID, 6)

            // Run simulation for 1.0s with ZERO new screen captures after freezeTime!
            var now = 1.0
            var lastKeyframeReqSentAt: TimeInterval = -.infinity
            while now <= freezeTime + 1.0 {
                now += 0.010

                // Host sends periodic LatestFrameNotice when due (+60ms, +160ms, +320ms, +500ms...)
                if let notice = announcer.nextNoticeIfDue(now: now) {
                    let enc = try hostE2EE.encryptMedia(notice.encodeInner())
                    let outer = OuterPacket(type: .encryptedMedia, payload: enc)
                    link.hostToClientUDP.enqueue(outer, sizeBytes: outer.encode().count, at: now)
                }

                // Client receives UDP datagrams
                for arrived in link.hostToClientUDP.drainArrivals(upTo: now) {
                    let plain = try clientE2EE.decryptMedia(arrived.packet.payload)
                    guard let first = plain.first, let type = InnerPayloadType(rawValue: first) else { continue }
                    switch type {
                    case .videoShard:
                        let shard = try XCTUnwrap(VideoShardPacket.decodeInner(plain))
                        let res = reassembler.ingest(shard, now: arrived.deliverAt)
                        if let completed = res.completedFrame, completed.frameID > lostFinalFrameID {
                            clientRecoveredFrameID = completed.frameID
                            clientRecoveredAt = arrived.deliverAt
                        }
                        if res.shouldRequestKeyframe && (arrived.deliverAt - lastKeyframeReqSentAt) >= 0.25 {
                            lastKeyframeReqSentAt = arrived.deliverAt
                            let req = OuterPacket(type: .encryptedControl, payload: Data("REQKEY".utf8))
                            link.clientToHostTCP.enqueue(req, sizeBytes: 32, at: arrived.deliverAt)
                        }
                    case .latestFrameNotice:
                        let body = plain.subdata(in: 1..<plain.count)
                        let notice = try XCTUnwrap(LatestFrameNoticePacket.decodeBody(body))
                        let res = reassembler.reconcileLatestHostFrame(hostLatestFrameID: notice.latestFrameID, now: arrived.deliverAt)
                        if res.shouldRequestKeyframe && (arrived.deliverAt - lastKeyframeReqSentAt) >= 0.25 {
                            lastKeyframeReqSentAt = arrived.deliverAt
                            let req = OuterPacket(type: .encryptedControl, payload: Data("REQKEY".utf8))
                            link.clientToHostTCP.enqueue(req, sizeBytes: 32, at: arrived.deliverAt)
                        }
                    default:
                        break
                    }
                }

                // Client polls stalled partial frames every 100ms
                let stalledRes = reassembler.pollStalledFrames(now: now)
                if stalledRes.shouldRequestKeyframe && (now - lastKeyframeReqSentAt) >= 0.25 {
                    lastKeyframeReqSentAt = now
                    let req = OuterPacket(type: .encryptedControl, payload: Data("REQKEY".utf8))
                    link.clientToHostTCP.enqueue(req, sizeBytes: 32, at: now)
                }

                // Host receives keyframe request -> IMMEDIATELY re-encodes stored last frame as keyframe (Spec 6.2)!
                for req in link.clientToHostTCP.drainArrivals(upTo: now) {
                    hostReceivedKeyframeRequestAt = req.deliverAt
                    _ = try hostSendFrame(isKeyframe: true, payloadSize: 30_000, at: req.deliverAt)
                }

                if clientRecoveredFrameID != nil { break }
            }

            XCTAssertNotNil(hostReceivedKeyframeRequestAt, "마지막 프레임 손실 후 키프레임 요청이 호스트에 도착해야 합니다 (dropEntire=\(dropEntireLastFrame)).")
            let recAt = try XCTUnwrap(clientRecoveredAt, "정지 화면 마지막 프레임 손실이 복구되지 않았습니다 (dropEntire=\(dropEntireLastFrame)).")
            let recoveryDelay = recAt - freezeTime
            XCTAssertLessThanOrEqual(
                recoveryDelay,
                1.0,
                "마지막 프레임 손실 후 정지 화면이 1초 안에 최신 화면으로 복구되어야 합니다 (실측: \(String(format: "%.3f", recoveryDelay))s)."
            )
            XCTAssertGreaterThan(clientRecoveredFrameID ?? 0, lostFinalFrameID)
        }
    }

    // MARK: - 3. 10 Minutes Normal -> Total Loss Detected Within 1 Second (Spec 6.5, 12)

    func testTenMinutesNormalThenTotalLossDetectedWithin1Second() {
        let reassembler = FrameReassembler(maxBufferedFrames: 24)
        let hostFlow = InFlightFrameController(targetFPS: 60, defaultInitialRTTMs: 30, ackStallTimeoutSeconds: 0.8)

        // Simulate 10 minutes (600 seconds @ 60fps = 36,000 frames) of 0% loss!
        let frameInterval = 1.0 / 60.0
        for fid: UInt32 in 1...36_000 {
            let t = Double(fid) * frameInterval
            let f = EncodedVideoFrame(
                frameID: fid,
                timestampUs: UInt64(t * 1_000_000),
                codec: .hevc,
                isKeyframe: fid == 1,
                width: 2360,
                height: 1534,
                payload: Data([0xAA])
            )
            let shard = FrameChunker.chunk(frame: f, fecEnabled: false)[0]
            _ = reassembler.ingest(shard, now: t)
            if fid > 35_900 {
                hostFlow.didSubmitFrame(frameID: fid, wireBytes: 1_500, now: t)
                _ = hostFlow.onFrameAck(FrameAckPacket(latestProcessedFrameID: fid), now: t + 0.030)
            }
        }
        let tenMinMark = 36_000.0 * frameInterval
        XCTAssertEqual(reassembler.recentLossRate(now: tenMinMark), 0.0, accuracy: 0.001)

        // Sudden TOTAL LOSS starting right after 10 minutes (at t = 600.0s)!
        // Case A: Client detects via Host latestFrameNotice gap within 1s -> 1s sliding loss rate jumps cleanly
        let noticeT1 = tenMinMark + 0.10
        let noticeT2 = tenMinMark + 0.30
        _ = reassembler.reconcileLatestHostFrame(hostLatestFrameID: 36_020, now: noticeT1)
        let gapRes = reassembler.reconcileLatestHostFrame(hostLatestFrameID: 36_020, now: noticeT2)
        XCTAssertTrue(gapRes.shouldRequestKeyframe, "10분 정상 후 전체 손실 시 1초 안에 키프레임 요청이 발생해야 합니다.")
        let lossAtPlus0_9s = reassembler.recentLossRate(now: tenMinMark + 0.90)
        XCTAssertGreaterThan(lossAtPlus0_9s, 0.20, "10분 정상 후 전체 손실이 1초 안에 최근 1초 손실률에 반영되어야 합니다 (실측: \(lossAtPlus0_9s)).")

        // Case B: Even if ALL UDP packets (both video and notices) vanish 100%, Host detects ACK blackout within <= 1.0s!
        let blackoutStart = tenMinMark + 0.05
        for i: UInt32 in 1...6 {
            let fid = 36_000 + i
            let sendT = blackoutStart + Double(i) * frameInterval
            if hostFlow.onCaptureArrival(now: sendT) == .encodeImmediately {
                hostFlow.didSubmitFrame(frameID: fid, wireBytes: 1_500, now: sendT)
            }
        }
        XCTAssertTrue(
            hostFlow.shouldSendRecoveryKeyframe(now: blackoutStart + 0.90),
            "10분 정상 후 전체 UDP 손실 시 호스트도 1초 안에 손실/끊김을 감지해야 합니다."
        )
    }

    // MARK: - 4. Early Loss Followed by Recovery Within 30 Seconds (Spec 6.6, 12)

    func testEarlyLossRecoversFullCodingQualityWithin30Seconds() {
        let qc = CodingQualityController(
            initialFPS: 60,
            initialBitrateKbps: 12_000,
            minBitrateKbps: 1_200,
            maxBitrateKbps: 12_000,
            nativeLongEdge: 2360
        )

        // Early loss phase: 4 seconds of heavy loss (20%) drops quality significantly
        var now: TimeInterval = 0.0
        while now < 4.0 {
            now += 0.20
            qc.recordUDPAck(rttMs: 120, frameSentAt: now - 0.12, throughputBytesPerSec: 300_000, now: now)
            _ = qc.evaluate(now: now, lossRate1s: 0.20, throughputBytesPerSec: 300_000, isAckStalled: false)
        }
        XCTAssertLessThan(qc.currentBitrateKbps, 6_000, "초반 손실로 화질이 낮아졌어야 합니다.")
        XCTAssertLessThan(qc.currentFPS, 60)

        // Link clears completely at t = 4.0s -> assert full recovery within 30 seconds (by t = 34.0s)!
        let recoveryStart = now
        while now < recoveryStart + 30.0 {
            now += 0.20
            qc.recordUDPAck(rttMs: 40, frameSentAt: now - 0.04, throughputBytesPerSec: 2_000_000, now: now)
            _ = qc.evaluate(now: now, lossRate1s: 0.0, throughputBytesPerSec: 2_000_000, isAckStalled: false)
        }

        XCTAssertEqual(qc.currentLongEdge, 2360, "초반 손실 해소 후 30초 안에 해상도가 원복되어야 합니다.")
        XCTAssertEqual(qc.currentBitrateKbps, 12_000, "초반 손실 해소 후 30초 안에 비트레이트가 회복되어야 합니다.")
        XCTAssertEqual(qc.currentFPS, 60, "초반 손실 해소 후 30초 안에 프레임률이 회복되어야 합니다.")
    }

    // MARK: - 5. Stall-Burst Link (0.4s, 0.8s, 1.4s, 0.7s stalls -> burst -> 30~140ms stable) ([B]#4 & Spec 12)

    func testStallBurstHotspotLinkDoesNotCollapseQualityAndShowsLatestWithin0_2sAfterStall() throws {
        let link = SimulatedNetworkLink(downlinkMbps: 10.0, uplinkMbps: 10.0, rttSeconds: 0.050, udpLossRate: 0.0)
        let (hostE2EE, clientE2EE) = try makeE2EEPair()
        let flow = InFlightFrameController(targetFPS: 60, defaultInitialRTTMs: 50, ackStallTimeoutSeconds: 2.0)
        let qc = CodingQualityController(initialFPS: 60, initialBitrateKbps: 8_000, maxBitrateKbps: 8_000, nativeLongEdge: 2360)
        let reassembler = FrameReassembler(maxBufferedFrames: 24)
        let clientAck = ClientAckAccumulator()
        let seq = MonotonicFrameSequence()

        var now: TimeInterval = 0.0
        var nextCaptureAt: TimeInterval = 0.0
        var pendingCap: TimeInterval? = nil
        var captureTimes: [UInt32: TimeInterval] = [:]
        var presented: [(frameID: UInt32, capturedAt: TimeInterval, presentedAt: TimeInterval)] = []
        var reconnectTriggered = false

        // Exact hotspot stall schedule from Spec Section 12: 0.4s, 0.8s, 1.4s, 0.7s stalls followed by stable 30~140ms RTT
        let stalls: [(start: TimeInterval, duration: TimeInterval)] = [
            (1.0, 0.4),
            (2.2, 0.8),
            (4.0, 1.4),
            (6.5, 0.7)
        ]
        var nextStallIdx = 0

        func sendFrame(capturedAt: TimeInterval, fromPending: Bool, at t: TimeInterval) throws {
            let fid = seq.next()
            let bytes = max(1_500, (qc.currentBitrateKbps * 1_000 / 8) / max(1, qc.currentFPS))
            let frame = EncodedVideoFrame(
                frameID: fid,
                timestampUs: UInt64(t * 1_000_000),
                codec: .hevc,
                isKeyframe: fid == 1,
                width: 2360,
                height: 1534,
                payload: Data(repeating: 0x42, count: bytes)
            )
            let shards = FrameChunker.chunk(frame: frame, fecEnabled: false)
            var wireTotal = 0
            var pkts: [(OuterPacket, Int)] = []
            for s in shards {
                let enc = try hostE2EE.encryptMedia(s.encodeInner())
                let outer = OuterPacket(type: .encryptedMedia, payload: enc)
                let sz = outer.encode().count
                wireTotal += sz
                pkts.append((outer, sz))
            }
            flow.didSubmitFrame(frameID: fid, wireBytes: wireTotal, fromPendingSlot: fromPending, now: t)
            captureTimes[fid] = capturedAt
            for (pkt, sz) in pkts {
                link.hostToClientUDP.enqueue(pkt, sizeBytes: sz, at: t)
            }
        }

        // Run 14 seconds total (covering all 4 stalls + 6+ seconds of 30~140ms stable jitter)
        while now < 14.0 {
            now += 0.005

            // Activate scheduled radio stall (packets freeze & burst together at stall release)
            if nextStallIdx < stalls.count && now >= stalls[nextStallIdx].start {
                let s = stalls[nextStallIdx]
                link.hostToClientUDP.stallReleaseAt = s.start + s.duration
                link.clientToHostUDP.stallReleaseAt = s.start + s.duration
                nextStallIdx += 1
            }

            // After all stalls (t >= 7.5s), vary RTT smoothly in 30~140ms range
            if now >= 7.5 {
                let rtt = 0.050 + 0.045 * sin(now * 2.0) + (Int(now * 10) % 17 == 0 ? 0.045 : 0.0)
                link.setRTTSeconds(min(0.140, max(0.030, rtt)))
            }

            // Capture at current Coding FPS
            let interval = 1.0 / Double(max(15, qc.currentFPS))
            while nextCaptureAt <= now {
                let capT = nextCaptureAt
                nextCaptureAt += interval
                switch flow.onCaptureArrival(now: capT) {
                case .encodeImmediately:
                    pendingCap = nil
                    try sendFrame(capturedAt: capT, fromPending: false, at: now)
                case .deferToWaitingSlot:
                    pendingCap = capT
                }
            }

            // Client receives UDP shards -> assembles -> presents -> sends UDP ACK
            for arrived in link.hostToClientUDP.drainArrivals(upTo: now) {
                let plain = try clientE2EE.decryptMedia(arrived.packet.payload)
                let shard = try XCTUnwrap(VideoShardPacket.decodeInner(plain))
                let res = reassembler.ingest(shard, now: arrived.deliverAt)
                if let done = res.completedFrame {
                    let presAt = arrived.deliverAt + 0.004
                    if let capT = captureTimes.removeValue(forKey: done.frameID) {
                        presented.append((done.frameID, capT, presAt))
                    }
                    if let ack = clientAck.markProcessed(frameID: done.frameID, hostTimestampUs: done.timestampUs) {
                        let enc = try clientE2EE.encryptMedia(ack.encodeInner())
                        let outer = OuterPacket(type: .encryptedMedia, payload: enc)
                        link.clientToHostUDP.enqueue(outer, sizeBytes: outer.encode().count, at: presAt)
                    }
                }
            }

            // Host receives UDP ACKs -> feeds CodingQualityController -> drains waiting slot immediately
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
                    _ = qc.evaluate(
                        now: arrived.deliverAt,
                        lossRate1s: reassembler.recentLossRate(now: arrived.deliverAt),
                        throughputBytesPerSec: res.measuredThroughputBytesPerSec,
                        isAckStalled: false
                    )
                    if res.shouldDrainPendingSlot, let cap = pendingCap {
                        pendingCap = nil
                        try sendFrame(capturedAt: cap, fromPending: true, at: arrived.deliverAt)
                    }
                }
            }

            // Hotspot unresponsiveness threshold is 3.0s (Step 6): max stall is 1.4s -> zero reconnects!
            if flow.inFlightCount > 0, let lastP = presented.last, (now - lastP.presentedAt) > 3.0 {
                reconnectTriggered = true
            }
        }

        XCTAssertFalse(reconnectTriggered, "0.4~1.4초 멈춤 뒤 몰려오는 링크에서 재연결이 일어나면 안 됩니다.")
        // Quality MUST NOT collapse to minimum (minBitrate = 1200, minLongEdge = 1920, minFPS = 20)
        XCTAssertGreaterThan(qc.currentBitrateKbps, qc.minBitrateKbps, "멈춤 뒤 몰려온 패킷을 혼잡으로 오해해 최저 화질로 떨어지면 안 됩니다.")
        XCTAssertEqual(qc.currentLongEdge, 2360, "멈춤 뒤 몰림 링크에서 해상도가 깎이면 안 됩니다.")

        // After each stall releases, a FRESH frame captured right around release MUST display within 0.20s!
        for s in stalls {
            let release = s.start + s.duration
            let freshAfterRelease = presented.first { $0.capturedAt >= release - 0.05 && $0.presentedAt >= release }
            let sample = try XCTUnwrap(freshAfterRelease, "멈춤(\(s.duration)초) 해제 후 최신 화면이 표시되어야 합니다.")
            XCTAssertLessThanOrEqual(
                sample.presentedAt - release,
                0.20,
                "멈춤(\(s.duration)초)이 풀리면 0.2초 안에 최신 화면이 보여야 합니다 (실측: \(String(format: "%.3f", sample.presentedAt - release))s)."
            )
        }
    }

    // MARK: - 6. Coding Mode Ladder Order (FPS -> Bitrate -> Resolution) & 1920 Hard Floor (Spec 6.6, 12)

    func testCodingModeLadderOrderAndMinimumLongEdge1920() {
        let qc = CodingQualityController(
            initialFPS: 60,
            initialBitrateKbps: 12_000,
            minBitrateKbps: 1_200,
            maxBitrateKbps: 12_000,
            nativeLongEdge: 2360
        )

        // Establish clean 40ms baseline over first 1.0s
        for i in 0..<10 {
            let t = 0.1 + Double(i) * 0.08
            qc.recordUDPAck(rttMs: 40, frameSentAt: t - 0.04, throughputBytesPerSec: 1_500_000, now: t)
        }

        // Now inject sustained congestion (even lowest RTT in last 1s climbs to 160ms, throughput 600 kbps)
        var t: TimeInterval = 2.0
        var firstFPSDropAt: TimeInterval?
        var firstBitrateDropAt: TimeInterval?
        var firstResolutionDropAt: TimeInterval?

        for _ in 0..<80 {
            t += 0.10
            qc.recordUDPAck(rttMs: 160, frameSentAt: t - 0.16, throughputBytesPerSec: 75_000, now: t)
            let dec = qc.evaluate(now: t, lossRate1s: 0.0, throughputBytesPerSec: 75_000, isAckStalled: false)
            if dec.fpsChanged && firstFPSDropAt == nil { firstFPSDropAt = t }
            if dec.perFrameQualityChanged && firstBitrateDropAt == nil { firstBitrateDropAt = t }
            if dec.resolutionChanged && firstResolutionDropAt == nil { firstResolutionDropAt = t }

            // HARD INVARIANT: Coding mode long edge MUST NEVER drop below 1920!
            XCTAssertGreaterThanOrEqual(
                qc.currentLongEdge,
                1920,
                "코딩 설정에서는 대역폭이 아무리 줄어도 긴 변이 1920 아래로 내려가면 안 됩니다."
            )
        }

        let fpsT = try! XCTUnwrap(firstFPSDropAt, "혼잡 시 프레임률이 가장 먼저 내려가야 합니다.")
        let brT = try! XCTUnwrap(firstBitrateDropAt, "프레임률 다음으로 비트레이트가 내려가야 합니다.")
        let resT = try! XCTUnwrap(firstResolutionDropAt, "비트레이트 다음 마지막 수단으로 해상도가 내려가야 합니다.")

        XCTAssertLessThan(fpsT, brT, "코딩 설정은 프레임률 → 비트레이트 순으로 낮춰야 합니다.")
        XCTAssertLessThan(brT, resT, "코딩 설정은 비트레이트 → 해상도 순으로 낮춰야 합니다.")
        XCTAssertEqual(qc.currentLongEdge, 1920, "최종 해상도 하한은 정확히 긴 변 1920이어야 합니다.")
    }

    // MARK: - 7. Static-Screen Progressive Sharpening & New Input Preemption ([B]#2 & Spec 6.6, 12)

    func testStaticScreenProgressiveSharpeningRespects0_1sBudgetAndYieldsToNewInput() {
        let sharpener = StaticScreenSharpener(
            idleTriggerSeconds: 0.20,
            passIntervalSeconds: 0.10,
            maxPasses: 3,
            maxFrameBandwidthSeconds: 0.10
        )

        // Screen moves at t = 1.000
        sharpener.onScreenChanged(now: 1.000)

        // Before 0.20s idle -> NO sharpening yet
        XCTAssertNil(sharpener.nextPassIfDue(now: 1.150, bandwidthBytesPerSec: 500_000, inFlightCount: 0))

        // At t = 1.210 (>= 0.20s static, pipe idle): Pass #1 fires with frame budget <= 0.1s * 500KB/s = 50,000 B!
        let pass1 = sharpener.nextPassIfDue(now: 1.210, bandwidthBytesPerSec: 500_000, inFlightCount: 0)
        XCTAssertNotNil(pass1)
        XCTAssertEqual(pass1?.passIndex, 1)
        XCTAssertLessThanOrEqual(pass1?.maxFrameBytes ?? Int.max, 50_000, "선명화 한 장은 대역폭의 0.1초 분량 이내여야 합니다.")
        if let pass1 { sharpener.markPassEncoded(pass1, now: 1.215) }

        // While pass #1 is still in flight (`inFlightCount == 1`), pass #2 MUST wait (never pile up)
        XCTAssertNil(sharpener.nextPassIfDue(now: 1.320, bandwidthBytesPerSec: 500_000, inFlightCount: 1))

        // Now user clicks/types at t = 1.260 while pass #1 was sent!
        // Pass #1 is NOT cancelled (already encoded), but Pass #2 and #3 MUST NOT be created so new input goes FIRST!
        sharpener.onUserInput(now: 1.260)
        XCTAssertNil(
            sharpener.nextPassIfDue(now: 1.330, bandwidthBytesPerSec: 500_000, inFlightCount: 0),
            "선명화 도중 새 입력이 들어오면 다음 선명화 장부터 만들지 않고 입력 화면이 먼저 처리되어야 합니다."
        )

        // After new input's screen change arrives at t = 1.280 and then stops for 0.2s -> full 3 passes finish within 0.5s!
        sharpener.onScreenChanged(now: 1.280)
        let p1 = sharpener.nextPassIfDue(now: 1.485, bandwidthBytesPerSec: 500_000, inFlightCount: 0)
        if let p1 { sharpener.markPassEncoded(p1, now: 1.488) }
        let p2 = sharpener.nextPassIfDue(now: 1.590, bandwidthBytesPerSec: 500_000, inFlightCount: 0)
        if let p2 { sharpener.markPassEncoded(p2, now: 1.593) }
        let p3 = sharpener.nextPassIfDue(now: 1.695, bandwidthBytesPerSec: 500_000, inFlightCount: 0)
        if let p3 { sharpener.markPassEncoded(p3, now: 1.698) }
        let p4 = sharpener.nextPassIfDue(now: 1.850, bandwidthBytesPerSec: 500_000, inFlightCount: 0)
        XCTAssertEqual(p1?.passIndex, 1)
        XCTAssertEqual(p2?.passIndex, 2)
        XCTAssertEqual(p3?.passIndex, 3)
        XCTAssertNil(p4, "정지 화면 선명화가 완료된 뒤에는 무한 반복 전송하지 않아야 합니다.")
    }

    // MARK: - 8. Decode Error Suppresses Subsequent P-Frames Until Keyframe ([B]#1)

    func testDecodeErrorSuppressesSubsequentPFramesUntilKeyframeArrives() {
        let gate = DecodeQueueGate<String>(maxPendingFrames: 3)

        // Queue has P2, P3 waiting while P1 fails inside VideoToolbox
        _ = gate.enqueue(frameID: 2, hostTimestampUs: 200, isKeyframe: false, item: "P2")
        _ = gate.enqueue(frameID: 3, hostTimestampUs: 300, isKeyframe: false, item: "P3")

        let errRes = gate.markDecodeError()
        XCTAssertEqual(errRes.droppedFrameIDs, [2, 3])
        XCTAssertTrue(errRes.shouldRequestKeyframe)
        XCTAssertTrue(gate.isAwaitingKeyframe)
        XCTAssertEqual(gate.pendingCount, 0)

        // Next P-frame #4 MUST NOT be decoded while waiting for keyframe
        let p4 = gate.enqueue(frameID: 4, hostTimestampUs: 400, isKeyframe: false, item: "P4")
        XCTAssertEqual(gate.pendingCount, 0)
        XCTAssertEqual(p4.flushedFrameIDs, [4])
        XCTAssertTrue(p4.shouldRequestKeyframe)

        // Keyframe #5 arrives -> clears gate and decodes cleanly, followed by P6!
        let k5 = gate.enqueue(frameID: 5, hostTimestampUs: 500, isKeyframe: true, item: "K5")
        XCTAssertFalse(gate.isAwaitingKeyframe)
        XCTAssertTrue(k5.flushedFrameIDs.isEmpty)
        XCTAssertFalse(k5.shouldRequestKeyframe)
        XCTAssertEqual(gate.pendingCount, 1)

        let p6 = gate.enqueue(frameID: 6, hostTimestampUs: 600, isKeyframe: false, item: "P6")
        XCTAssertTrue(p6.flushedFrameIDs.isEmpty)
        XCTAssertEqual(gate.pendingCount, 2)
        XCTAssertEqual(gate.popNext()?.item, "K5")
        XCTAssertEqual(gate.popNext()?.item, "P6")
    }

    // MARK: - 9. Realistic 150KB / 300KB Keyframes Under 12Mbps -> 10Mbps -> 2Mbps Drop ([B]#3)

    func testBandwidthDropWith150KBAnd300KBKeyframesAndUDPQualityController() throws {
        for keyframeBytes in [150_000, 300_000] {
            let link = SimulatedNetworkLink(downlinkMbps: 10.0, uplinkMbps: 10.0, rttSeconds: 0.040)
            let (hostE2EE, clientE2EE) = try makeE2EEPair()
            let flow = InFlightFrameController(targetFPS: 60, defaultInitialRTTMs: 40)
            let qc = CodingQualityController(initialFPS: 60, initialBitrateKbps: 12_000, maxBitrateKbps: 12_000, nativeLongEdge: 2360)
            let sendQueue = OrderedVideoSendQueue()
            let reassembler = FrameReassembler(maxBufferedFrames: 24)
            let clientAck = ClientAckAccumulator()
            let seq = MonotonicFrameSequence()

            var now: TimeInterval = 0.0
            var nextCap: TimeInterval = 0.0
            var pendingCap: TimeInterval? = nil
            var capTimes: [UInt32: TimeInterval] = [:]
            var samples: [(presentedAt: TimeInterval, latency: TimeInterval)] = []

            func sendOne(capturedAt: TimeInterval, fromPending: Bool, isKey: Bool, at t: TimeInterval) throws {
                let fid = seq.next()
                let pBytes = max(1_200, (qc.currentBitrateKbps * 1_000 / 8) / max(1, qc.currentFPS))
                let bytes = isKey ? keyframeBytes : pBytes
                let frame = EncodedVideoFrame(
                    frameID: fid,
                    timestampUs: UInt64(t * 1_000_000),
                    codec: .hevc,
                    isKeyframe: isKey,
                    width: 2360,
                    height: 1534,
                    payload: Data(repeating: 0x33, count: bytes)
                )
                let shards = FrameChunker.chunk(frame: frame, fecEnabled: false)
                var prepared: [(packet: OuterPacket, sizeBytes: Int)] = []
                var wireTotal = 0
                for s in shards {
                    let enc = try hostE2EE.encryptMedia(s.encodeInner())
                    let outer = OuterPacket(type: .encryptedMedia, payload: enc)
                    let sz = outer.encode().count
                    wireTotal += sz
                    prepared.append((outer, sz))
                }
                flow.didSubmitFrame(frameID: fid, wireBytes: wireTotal, fromPendingSlot: fromPending, now: t)
                capTimes[fid] = capturedAt
                let bps = flow.pacingBandwidthBytesPerSec(
                    isCongested: qc.isCurrentlyCongested,
                    fallbackKbps: qc.currentBitrateKbps,
                    now: t
                )
                _ = sendQueue.enqueueFrame(frameID: fid, isKeyframe: isKey, packets: prepared, bandwidthBytesPerSec: bps, now: t)
                let pop = sendQueue.popDueShards(upTo: t)
                for item in pop.shards {
                    link.hostToClientUDP.enqueue(item.packet, sizeBytes: item.sizeBytes, at: item.sendAt)
                }
            }

            // 3s at 10 Mbps (starting with 150KB or 300KB keyframe!), then abrupt drop to 2 Mbps for 4s
            let dropTime: TimeInterval = 3.0
            var dropped = false
            while now < 7.0 {
                now += 0.002
                if !dropped && now >= dropTime {
                    dropped = true
                    link.setDownlinkBandwidthMbps(2.0)
                }

                let interval = 1.0 / Double(max(15, qc.currentFPS))
                while nextCap <= now {
                    let c = nextCap
                    nextCap += interval
                    switch flow.onCaptureArrival(now: c, isSendingKeyframe: sendQueue.isSendingKeyframe(at: c)) {
                    case .encodeImmediately:
                        pendingCap = nil
                        try sendOne(capturedAt: c, fromPending: false, isKey: seq.current == 0, at: now)
                    case .deferToWaitingSlot:
                        pendingCap = c
                    }
                }

                // Pump HostServer's shared OrderedVideoSendQueue
                let pop = sendQueue.popDueShards(upTo: now)
                for item in pop.shards {
                    link.hostToClientUDP.enqueue(item.packet, sizeBytes: item.sizeBytes, at: item.sendAt)
                }
                if !pop.completedKeyframeFrameIDs.isEmpty,
                   let c = pendingCap,
                   flow.canEncodeNow(now: now, isSendingKeyframe: sendQueue.isSendingKeyframe(at: now)) {
                    pendingCap = nil
                    try sendOne(capturedAt: c, fromPending: true, isKey: false, at: now)
                }

                for arrived in link.hostToClientUDP.drainArrivals(upTo: now) {
                    let plain = try clientE2EE.decryptMedia(arrived.packet.payload)
                    let shard = try XCTUnwrap(VideoShardPacket.decodeInner(plain))
                    let res = reassembler.ingest(shard, now: arrived.deliverAt)
                    if let done = res.completedFrame {
                        let presAt = arrived.deliverAt + 0.004
                        if let capT = capTimes.removeValue(forKey: done.frameID) {
                            samples.append((presAt, presAt - capT))
                        }
                        if let ack = clientAck.markProcessed(frameID: done.frameID, hostTimestampUs: done.timestampUs) {
                            let enc = try clientE2EE.encryptMedia(ack.encodeInner())
                            let outer = OuterPacket(type: .encryptedMedia, payload: enc)
                            link.clientToHostUDP.enqueue(outer, sizeBytes: outer.encode().count, at: presAt)
                        }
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
                           let c = pendingCap,
                           flow.canEncodeNow(now: arrived.deliverAt, isSendingKeyframe: sendQueue.isSendingKeyframe(at: arrived.deliverAt)) {
                            pendingCap = nil
                            try sendOne(capturedAt: c, fromPending: true, isKey: false, at: arrived.deliverAt)
                        }
                    }
                }
            }

            let peak = samples.filter { $0.presentedAt >= dropTime }.map(\.latency).max() ?? 99
            let recovered = samples.filter { $0.presentedAt >= dropTime + 3.0 }.map(\.latency).max() ?? 99
            XCTAssertLessThanOrEqual(peak, 1.0, "\(keyframeBytes / 1000)KB 키프레임 + 12Mbps 시작 급감 시 최대 지연 ≤ 1.0초 (실측: \(String(format: "%.3f", peak))s)")
            XCTAssertLessThanOrEqual(recovered, 0.30, "\(keyframeBytes / 1000)KB 키프레임 + 12Mbps 시작 급감 3초 뒤 지연 ≤ 0.3초 (실측: \(String(format: "%.3f", recovered))s)")
        }
    }

    func testCodingQualityControllerStepsDownTo15FPSFloorBeforeTouchingResolutionAndRecovers() {
        let qc = CodingQualityController(
            initialFPS: StreamLimits.maxFPS,
            initialBitrateKbps: StreamLimits.defaultCodingBitrateKbps,
            minBitrateKbps: StreamLimits.minBitrateKbps,
            maxBitrateKbps: StreamLimits.defaultCodingBitrateKbps,
            nativeLongEdge: StreamLimits.codingMaxLongEdge
        )

        var sawFPS15 = false
        var resolutionDroppedBeforeFPS15 = false
        var t = 1.0
        for _ in 0..<25 {
            t += 0.40
            let dec = qc.evaluate(now: t, lossRate1s: 0.25, lossSampleCount1s: 30, deferredCaptureRatio1s: 0.5, isAckStalled: false)
            if dec.targetFPS == StreamLimits.minFPS { sawFPS15 = true }
            if dec.targetLongEdge < StreamLimits.codingMaxLongEdge && dec.targetFPS > StreamLimits.minFPS {
                resolutionDroppedBeforeFPS15 = true
            }
        }
        XCTAssertTrue(sawFPS15, "코딩 화질 조절기는 통일된 최소 FPS(\(StreamLimits.minFPS)fps) 단계까지 내려갈 수 있어야 합니다.")
        XCTAssertFalse(resolutionDroppedBeforeFPS15, "해상도는 최소 FPS(\(StreamLimits.minFPS)fps) 도달 전에는 내려가면 안 됩니다.")
        XCTAssertGreaterThanOrEqual(qc.currentLongEdge, StreamLimits.codingMinLongEdge)

        // Recover back from 15fps -> 20 -> 30 -> 45 -> 60 within 30s
        for _ in 0..<28 {
            t += 1.05
            _ = qc.evaluate(now: t, lossRate1s: 0.0, lossSampleCount1s: 30, deferredCaptureRatio1s: 0.0, isAckStalled: false)
        }
        XCTAssertEqual(qc.currentFPS, StreamLimits.maxFPS)
        XCTAssertEqual(qc.currentLongEdge, StreamLimits.codingMaxLongEdge)
        XCTAssertEqual(qc.currentBitrateKbps, StreamLimits.defaultCodingBitrateKbps)
    }

    func testSharedLinkEstimatorFeedsBothInFlightControllerAndCodingQualityControllerFromSingleAckRecord() {
        let estimator = LinkEstimator()
        let flow = InFlightFrameController(targetFPS: 60, linkEstimator: estimator)
        let qc = CodingQualityController(
            initialFPS: 60,
            initialBitrateKbps: 12_000,
            maxBitrateKbps: 12_000,
            nativeLongEdge: 2360,
            linkEstimator: estimator
        )

        // Establish 20ms baseline RTT via flowController ONLY (never calling qc.recordUDPAck separately!)
        for i in 1...15 {
            let sentAt = 1.0 + Double(i) * 0.05
            XCTAssertTrue(flow.didSubmitFrame(frameID: UInt32(i), wireBytes: 5_000, now: sentAt))
            _ = flow.onFrameAck(FrameAckPacket(latestProcessedFrameID: UInt32(i)), now: sentAt + 0.020)
        }
        XCTAssertEqual(flow.baseRTTMs(now: 2.0), 20.0, accuracy: 2.0)
        XCTAssertEqual(estimator.observedBaseRTTMs(now: 2.0) ?? 0, 20.0, accuracy: 2.0)

        // Now inject standing queue delay (120ms for 0.6s) through flowController ONLY; qc must detect delay congestion directly from shared LinkEstimator!
        var congested = false
        for i in 16...30 {
            let sentAt = 2.0 + Double(i - 16) * 0.05
            XCTAssertTrue(flow.didSubmitFrame(frameID: UInt32(i), wireBytes: 5_000, now: sentAt))
            let ackAt = sentAt + 0.120
            _ = flow.onFrameAck(FrameAckPacket(latestProcessedFrameID: UInt32(i)), now: ackAt)
            let dec = qc.evaluate(now: ackAt, lossRate1s: 0, lossSampleCount1s: 20, deferredCaptureRatio1s: 0, isAckStalled: false)
            if dec.congested { congested = true }
        }
        XCTAssertTrue(congested, "공유 LinkEstimator의 RTT 상승을 CodingQualityController가 별도 기록 없이 바로 감지해야 합니다.")
        XCTAssertLessThan(qc.currentFPS, 60)
    }

    // MARK: - Helpers

    private func makeE2EEPair() throws -> (host: E2EESession, client: E2EESession) {
        let hostPriv = Curve25519.KeyAgreement.PrivateKey()
        let clientPriv = Curve25519.KeyAgreement.PrivateKey()
        let hostSecret = try hostPriv.sharedSecretFromKeyAgreement(with: clientPriv.publicKey)
        let clientSecret = try clientPriv.sharedSecretFromKeyAgreement(with: hostPriv.publicKey)
        let salt = Data("step3-test-salt".utf8)
        return (
            E2EESession(role: .host, sharedSecret: hostSecret, transcriptSalt: salt),
            E2EESession(role: .client, sharedSecret: clientSecret, transcriptSalt: salt)
        )
    }
}

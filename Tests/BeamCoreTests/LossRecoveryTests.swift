import XCTest
@testable import BeamCore

/// Red-phase tests reproducing Step 3 bugs before fixes are implemented.
final class LossRecoveryTests: XCTestCase {

    /// Spec 6.8: ReplayWindow is currently 64 packets -> out-of-order packet 120 slots behind is rejected!
    func testReplayWindowMustAcceptOutOfOrderPacketsBeyond64UpToAtLeast1024() {
        var window = ReplayWindow()
        XCTAssertTrue(window.accept(1))
        XCTAssertTrue(window.accept(500))
        // Packet 200 is 300 packets behind 500 (well inside >= 1024 window, rejected by old 64-slot window)
        XCTAssertTrue(window.accept(200), "재전송 방지 창이 1024개 이상이어야 300패킷 뒤늦은 패킷을 허용합니다.")
        XCTAssertFalse(window.accept(200), "중복 패킷은 여전히 차단해야 합니다.")
    }

    /// Spec 6.8: groupIndex is currently UInt8 -> 300KB keyframe with fecGroupSize=2 overflows UInt8 (> 255 groups)
    /// and protocolVersion must be bumped above 2.
    func testProtocolVersionBumpedAndLarge300KBKeyframeGroupIndexDoesNotOverflow() {
        XCTAssertGreaterThanOrEqual(BeamWire.protocolVersion, 3, "3단계 와이어 변경(groupIndex UInt16 등)으로 프로토콜 버전을 올려야 합니다.")
        let frame = EncodedVideoFrame(
            frameID: 1,
            timestampUs: 1000,
            codec: .hevc,
            isKeyframe: true,
            width: 2360,
            height: 1534,
            payload: Data(repeating: 0xCC, count: 300_000)
        )
        let shards = FrameChunker.chunk(frame: frame, fecEnabled: true, fecGroupSize: 2)
        // 300,000 / 1072 = 280 data shards -> 140 groups; with 600KB or groupSize=1 it would wrap UInt8.
        // Verify groupIndex type is UInt16 (bitWidth == 16)
        let first = shards[0]
        XCTAssertEqual(MemoryLayout.size(ofValue: first.groupIndex), 2, "groupIndex는 UInt16(2바이트)이어야 합니다.")
    }

    /// Spec 6.3: At 5 Mbps (625 KB/s) with 0% loss, a 150 KB keyframe takes ~240ms to arrive.
    /// Current 0.12s limit from `createdAt` drops it mid-transfer even though shards arrive steadily every ~1.8ms!
    func test150KBKeyframeAt5MbpsZeroLossMustAssembleWithout0_12sTimeoutDrop() {
        let reassembler = FrameReassembler(maxBufferedFrames: 24)
        let keyframe = EncodedVideoFrame(
            frameID: 1,
            timestampUs: 1_000_000,
            codec: .hevc,
            isKeyframe: true,
            width: 2360,
            height: 1534,
            payload: Data(repeating: 0x5A, count: 150_000)
        )
        let shards = FrameChunker.chunk(frame: keyframe, fecEnabled: true, fecGroupSize: 8)

        // Feed shards at 5 Mbps (625,000 B/s): ~1.8ms per shard -> total duration ~280ms
        var t: TimeInterval = 1.0
        var assembled: EncodedVideoFrame?
        for shard in shards {
            let wireBytes = shard.encodeInner().count + 28
            t += Double(wireBytes) / 625_000.0
            let res = reassembler.ingest(shard, now: t)
            if let f = res.completedFrame { assembled = f }
        }
        XCTAssertNotNil(assembled, "5Mbps, 손실 0%에서 150KB 키프레임이 0.12초 첫 조각 제한 때문에 폐기되면 안 됩니다.")
        XCTAssertEqual(assembled?.payload.count, 150_000)
    }

    /// Spec 6.4: After losing a reference frame (frame #2 lost), subsequent P-frame #3 MUST NOT be emitted for decoding!
    func testMissingReferenceFrameBlocksSubsequentPFramesUntilKeyframe() {
        let reassembler = FrameReassembler(maxBufferedFrames: 24)

        // Frame 1 (Keyframe) completes cleanly
        let f1 = EncodedVideoFrame(frameID: 1, timestampUs: 1000, codec: .hevc, isKeyframe: true, width: 2360, height: 1534, payload: Data(repeating: 0x11, count: 600))
        let r1 = reassembler.ingest(FrameChunker.chunk(frame: f1, fecEnabled: false)[0], now: 1.000)
        XCTAssertEqual(r1.completedFrame?.frameID, 1)

        // Frame 2 (P-frame) is completely lost on the network!
        // Frame 3 (P-frame) arrives at t=1.033 -> references missing Frame 2!
        let f3 = EncodedVideoFrame(frameID: 3, timestampUs: 3000, codec: .hevc, isKeyframe: false, width: 2360, height: 1534, payload: Data(repeating: 0x33, count: 600))
        let r3 = reassembler.ingest(FrameChunker.chunk(frame: f3, fecEnabled: false)[0], now: 1.033)
        XCTAssertNil(r3.completedFrame, "참조 프레임(2)을 잃었으면 키프레임이 올 때까지 후속 P-프레임(3)을 디코딩으로 넘기면 안 됩니다.")
        XCTAssertTrue(r3.shouldRequestKeyframe, "참조 프레임 유실 시 키프레임을 요청해야 합니다.")
    }

    /// Spec 6.5: After 10 minutes (36,000 frames) of 0% loss, losing 10 frames in 1 second
    /// MUST report high recent loss rate (~100%), NOT lifetime 10/36010 ≈ 0.027%!
    func testLossRateUsesRecent1SecondWindowNotLifetimeCumulative() {
        let reassembler = FrameReassembler(maxBufferedFrames: 24)

        // 10 minutes @ 60fps = 36,000 clean frames (simulate fast with 600 frames over 10s, same bug applies!)
        for fid: UInt32 in 1...600 {
            let f = EncodedVideoFrame(frameID: fid, timestampUs: UInt64(fid) * 16_667, codec: .hevc, isKeyframe: fid == 1, width: 1920, height: 1200, payload: Data(repeating: 0xAA, count: 500))
            _ = reassembler.ingest(FrameChunker.chunk(frame: f, fecEnabled: false)[0], now: Double(fid) * 0.0167)
        }
        XCTAssertEqual(reassembler.estimatedLossRate, 0.0, accuracy: 0.001)

        // Now at t = 12.0s (all prior 600 frames are > 1.0s old!), 10 frames suffer partial loss and expire!
        for i: UInt32 in 0..<10 {
            let fid = 601 + i
            let f = EncodedVideoFrame(frameID: fid, timestampUs: UInt64(fid) * 16_667, codec: .hevc, isKeyframe: false, width: 1920, height: 1200, payload: Data(repeating: 0xBB, count: 1800))
            let shards = FrameChunker.chunk(frame: f, fecEnabled: false)
            // Send only shard 0 -> never completes, expires as next frames arrive
            _ = reassembler.ingest(shards[0], now: 12.0 + Double(i) * 0.08)
        }
        // Trigger expiry of earlier partial frames at t = 12.95
        let trigger = EncodedVideoFrame(frameID: 612, timestampUs: 12_950_000, codec: .hevc, isKeyframe: false, width: 1920, height: 1200, payload: Data(repeating: 0xCC, count: 1800))
        _ = reassembler.ingest(FrameChunker.chunk(frame: trigger, fecEnabled: false)[0], now: 12.95)

        XCTAssertGreaterThan(
            reassembler.estimatedLossRate,
            0.50,
            "최근 1초 기준 손실률이어야 합니다. 누적 손실률을 쓰면 600프레임 뒤 전부 손실돼도 1.5% 미만으로 나옵니다."
        )
    }

    /// [B]#1: After DecodeQueueGate flushes (no keyframe kept), subsequent P-frames MUST be suppressed until a keyframe arrives.
    func testDecodeQueueGateSuppressesPFramesAfterOverflowFlushUntilKeyframe() {
        let gate = DecodeQueueGate<String>(maxPendingFrames: 3)
        _ = gate.enqueue(frameID: 1, hostTimestampUs: 100, isKeyframe: false, item: "P1")
        _ = gate.enqueue(frameID: 2, hostTimestampUs: 200, isKeyframe: false, item: "P2")
        _ = gate.enqueue(frameID: 3, hostTimestampUs: 300, isKeyframe: false, item: "P3")
        let overflow = gate.enqueue(frameID: 4, hostTimestampUs: 400, isKeyframe: false, item: "P4")
        XCTAssertTrue(overflow.shouldRequestKeyframe)

        // Next frame #5 is STILL a P-frame -> MUST NOT be decoded while waiting for keyframe!
        let p5 = gate.enqueue(frameID: 5, hostTimestampUs: 500, isKeyframe: false, item: "P5")
        XCTAssertEqual(gate.pendingCount, 0, "대기열 비운 뒤 키프레임이 오기 전 P-프레임(5)은 디코딩하지 않아야 합니다.")
        XCTAssertEqual(p5.flushedFrameIDs, [5])
        XCTAssertTrue(p5.shouldRequestKeyframe)
    }
}

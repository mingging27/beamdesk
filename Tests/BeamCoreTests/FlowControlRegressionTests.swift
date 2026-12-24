import XCTest
@testable import BeamCore

/// Red-phase tests reproducing Step 1 bugs that Step 2 must fix.
final class FlowControlRegressionTests: XCTestCase {

    /// Bug #6: If UDP video frame #10 presents BEFORE TCP inputCaptureResult(inputID: 1, captured: true, frameID: 10)
    /// arrives (e.g. click #1 and #2 were both captured in frame #10, frame header carries ackedInputID: 2),
    /// click #1 gets stuck in `capturedPending` forever when its TCP result arrives late!
    func testLateTCPCaptureResultAfterFramePresentedDoesNotStayPending() {
        let metrics = LatencyMetricsTracker()
        metrics.recordInputSent(inputID: 1, at: 10.00)
        metrics.recordInputSent(inputID: 2, at: 10.01)

        // Frame #10 arrives over UDP and presents BEFORE TCP inputCaptureResult packets arrive!
        // Frame header carries the latest ackedInputID (2).
        metrics.onFramePresented(
            frameID: 10,
            ackedInputID: 2,
            encodeMs: 4.0,
            reassemblyMs: 2.0,
            decodeMs: 2.0,
            presentWaitMs: 5.0,
            hostTimestampUs: 0,
            frameCompletedAt: 10.05,
            presentedAt: 10.06
        )

        // Now TCP inputCaptureResult arrives slightly later for click #1 (which was captured in frame #10)
        metrics.onInputCaptureResult(inputID: 1, captured: true, frameID: 10)

        let snap = metrics.snapshot(
            now: 12.0,
            pathKind: .homeWiFi,
            inFlightFrames: 0,
            fps: 60,
            bitrateMbps: 8.0,
            codec: .hevc,
            width: 2360,
            height: 1534
        )
        XCTAssertEqual(snap.pendingCapturedClickCount, 0, "이미 표시된 프레임의 클릭이 미표시 대기로 남으면 안 됩니다.")
        XCTAssertEqual(snap.pendingCapturedClickWaitMs, 0, "이미 표시된 클릭의 대기 시간이 0이어야 합니다.")
    }

    /// Bug #3: FrameReassembler.maxBufferedFrames == 4 drops frame #1 prematurely when frame #7 arrives
    /// under high RTT (200ms @ 60fps allows up to 14 frames in flight).
    func testFrameReassemblerSurvivesHighInFlightWindowWithoutPrematureDrop() {
        let reassembler = FrameReassembler()

        // Start frame 1 with 2 shards (send shard 0 first)
        let f1 = EncodedVideoFrame(frameID: 1, timestampUs: 1000, codec: .hevc, isKeyframe: true, width: 2360, height: 1534, payload: Data(repeating: 0xAA, count: 1800))
        let f1Shards = FrameChunker.chunk(frame: f1, fecEnabled: false)
        XCTAssertEqual(f1Shards.count, 2)
        _ = reassembler.ingest(f1Shards[0], now: 1.000)

        // Frame 7 shard arrives while frame 1 is still completing (within 14-frame window, only 40ms later)
        let f7 = EncodedVideoFrame(frameID: 7, timestampUs: 7000, codec: .hevc, isKeyframe: false, width: 2360, height: 1534, payload: Data(repeating: 0xBB, count: 1800))
        let f7Shards = FrameChunker.chunk(frame: f7, fecEnabled: false)
        _ = reassembler.ingest(f7Shards[0], now: 1.040)

        // Frame 1's second shard arrives at 1.050 -> MUST still assemble frame 1!
        let res = reassembler.ingest(f1Shards[1], now: 1.050)
        XCTAssertNotNil(res.completedFrame, "전송 한도(최대 14장) 내 프레임 간격에서 Frame 1이 조기 폐기되면 안 됩니다.")
        XCTAssertEqual(res.completedFrame?.frameID, 1)
    }

    /// Bug #2: Per-frame UDP cumulative ACK packet type (0x36) must exist.
    func testUDPFrameAckPayloadTypeExists() {
        XCTAssertNotNil(InnerPayloadType(rawValue: 0x36), "UDP 프레임 회신 패킷 타입(frameAck = 0x36)이 존재해야 합니다.")
    }
}

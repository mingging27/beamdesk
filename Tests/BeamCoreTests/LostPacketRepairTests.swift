import XCTest
@testable import BeamCore

/// Lost packets are sent again. A keyframe, which takes longer and blurs the picture for a moment, is the last resort.
final class LostPacketRepairTests: XCTestCase {
    /// After a stall of the phone, everything that was on its way arrives at once.
    func testAsManyFramesAsCanBeOnTheirWayFitIntoTheDecodeQueue() {
        let mostFramesOnTheWay = InFlightFrameController.computeInFlightLimit(baseRTTMs: 200, targetFPS: StreamLimits.maxFPS)
        let queue = DecodeQueueGate<Int>()
        for number in 1...mostFramesOnTheWay {
            let outcome = queue.enqueue(frameID: UInt32(number), item: number)
            XCTAssertFalse(outcome.shouldRequestKeyframe, "프레임 \(number): 디코더가 금방 따라잡을 수 있는데 버리고 키프레임을 요청하면 안 됩니다.")
        }
        XCTAssertEqual(queue.pendingCount, mostFramesOnTheWay)
    }
}

import CryptoKit
import XCTest
@testable import BeamCore
@testable import BeamHostKit

/// Lost packets are sent again. A keyframe, which takes longer and blurs the picture for a moment, is the last resort.
final class LostPacketRepairTests: XCTestCase {
    private let reassembler = FrameReassembler()

    override func setUp() {
        reassembler.roundTrip = 0.05
        XCTAssertEqual(decoded(send(1, isKeyframe: true, at: 1.00)), [1])
    }

    // MARK: - Asking again

    func testALostFrameIsAskedForAndTheNextOnesWaitForIt() {
        XCTAssertEqual(decoded(send(2, at: 1.03)), [2])

        let gap = send(4, at: 1.09)
        XCTAssertEqual(decoded(gap), [], "프레임 3이 없으면 4는 아직 디코딩할 수 없습니다.")
        XCTAssertEqual(gap.missing, [MissingShards(frameID: 3)])
        XCTAssertFalse(gap.shouldRequestKeyframe, "다시 받아 볼 수 있으면 키프레임은 필요 없습니다.")

        XCTAssertEqual(decoded(send(5, at: 1.12)), [])
        XCTAssertEqual(decoded(send(3, at: 1.15)), [3, 4, 5], "다시 받은 프레임부터 순서대로 디코딩해야 합니다.")
        XCTAssertFalse(reassembler.isAwaitingKeyframe)
    }

    func testOnlyTheMissingPacketsAreAskedFor() {
        let shards = shards(of: 2, count: 6)
        for index in [0, 1, 3, 5] { XCTAssertEqual(reassembler.ingest(shards[index], now: 1.03).missing, []) }
        XCTAssertEqual(send(3, at: 1.06).missing, [MissingShards(frameID: 2, dataIndexes: [2, 4])])
        XCTAssertEqual(decoded(reassembler.ingest(shards[2], now: 1.11)), [])
        XCTAssertEqual(decoded(reassembler.ingest(shards[4], now: 1.11)), [2, 3])
    }

    func testOnePacketPerGroupIsRepairedWithoutAsking() {
        let shards = shards(of: 2, count: 4, withParity: true)
        for index in [0, 1, 3] { _ = reassembler.ingest(shards[index], now: 1.03) }
        XCTAssertEqual(decoded(reassembler.ingest(shards[4], now: 1.03)), [2])
        XCTAssertEqual(reassembler.totalFECRecoveries, 1)
    }

    /// A keyframe takes 0.2 s to send. Waiting for its end before asking would add a round trip.
    func testLossesInALongFrameAreAskedForWhileTheRestIsStillArriving() {
        let shards = shards(of: 2, count: 16, withParity: true, groupSize: 4)
        for index in [0, 3] { XCTAssertEqual(reassembler.ingest(shards[index], now: 1.03).missing, []) }
        XCTAssertEqual(reassembler.ingest(shards[4], now: 1.03).missing, [MissingShards(frameID: 2, dataIndexes: [1, 2])])
        // Of the second group, the first packet and the parity get lost.
        for index in 6...8 { XCTAssertEqual(reassembler.ingest(shards[index], now: 1.04).missing, []) }
        XCTAssertEqual(reassembler.ingest(shards[10], now: 1.05).missing, [MissingShards(frameID: 2, dataIndexes: [4])])
    }

    /// Nothing comes after the last change of a still screen, so its loss shows only when the Mac mentions it.
    func testTheLastFrameIsAskedForWhenTheMacAnnouncesIt() {
        XCTAssertEqual(reassembler.hostAnnounced(latestFrameID: 1, now: 1.05).missing, [])
        XCTAssertEqual(reassembler.hostAnnounced(latestFrameID: 2, now: 1.10).missing, [MissingShards(frameID: 2)])
        XCTAssertEqual(decoded(send(2, at: 1.16)), [2])
    }

    func testARequestIsRepeatedOnlyAfterTheAnswerShouldHaveArrived() {
        XCTAssertEqual(send(3, at: 1.03).missing, [MissingShards(frameID: 2)])
        XCTAssertEqual(send(4, at: 1.06).missing, [], "답이 올 시간이 지나기 전에 또 요청하면 안 됩니다.")
        XCTAssertEqual(send(5, at: 1.11).missing, [MissingShards(frameID: 2)])
    }

    // MARK: - Giving up

    func testAKeyframeIsRequestedWhenAskingDoesNotHelp() {
        _ = send(3, at: 1.03)
        var last = ReassemblyResult()
        for step in 1...8 { last = send(UInt32(3 + step), at: 1.03 + Double(step) * 0.03) }
        XCTAssertTrue(last.shouldRequestKeyframe)
        XCTAssertTrue(reassembler.isAwaitingKeyframe)
        XCTAssertEqual(last.abandonedFrameIDs.max(), 11, "디코딩할 수 없는 프레임은 처리했다고 알려야 맥이 계속 보냅니다.")

        XCTAssertEqual(decoded(send(12, at: 1.30)), [], "깨진 화면을 보여 주면 안 됩니다.")
        XCTAssertEqual(decoded(send(13, isKeyframe: true, at: 1.40)), [13])
        XCTAssertEqual(decoded(send(14, at: 1.43)), [14])
    }

    /// The phone holds everything back for up to 1.4 s. Nothing is lost then.
    func testAStallOfTheWholeLinkIsNotALoss() {
        _ = send(3, at: 1.03)
        XCTAssertFalse(reassembler.poll(now: 1.9).shouldRequestKeyframe)
        XCTAssertEqual(decoded(send(2, at: 2.0)), [2, 3])
    }

    func testAKeyframeMakesWhatIsMissingBeforeItUnnecessary() {
        _ = send(3, at: 1.03)
        let keyframe = send(4, isKeyframe: true, at: 1.05)
        XCTAssertEqual(decoded(keyframe), [4])
        XCTAssertEqual(keyframe.abandonedFrameIDs, [2, 3])
        XCTAssertEqual(decoded(send(5, at: 1.08)), [5])
    }

    /// The keyframe itself loses packets, and the next frames arrive before it is repaired.
    func testFramesAfterAnUnfinishedKeyframeWaitForIt() {
        reassembler.markAwaitingKeyframe()
        let shards = shards(of: 5, count: 3, isKeyframe: true)
        _ = reassembler.ingest(shards[0], now: 1.10)
        _ = reassembler.ingest(shards[2], now: 1.10)
        let next = send(6, at: 1.14)
        XCTAssertEqual(next.missing, [MissingShards(frameID: 5, dataIndexes: [1])])
        XCTAssertEqual(next.abandonedFrameIDs, [])
        XCTAssertEqual(decoded(reassembler.ingest(shards[1], now: 1.20)), [5, 6])
    }

    func testAFrameThatHadToBeAskedForCountsAsLost() {
        for id in UInt32(2)...20 where id != 10 {
            if id == 13 { XCTAssertEqual(decoded(send(10, at: 1.255)), [10, 11, 12]) }
            _ = send(id, at: 1.0 + Double(id) * 0.02)
        }
        let stats = reassembler.recentLossStats(now: 1.45)
        XCTAssertEqual(stats.sampleCount, 20)
        XCTAssertEqual(stats.lossRate, 0.05, accuracy: 0.001)
    }

    /// One lost packet of a big frame is not a big loss, although the whole frame had to wait for it.
    func testLossIsTheShareOfPackets() {
        for id in UInt32(2)...20 {
            let shards = shards(of: id, count: 10, withParity: true, groupSize: 10)
            let now = 1.0 + Double(id) * 0.02
            // Frame 5 gets a packet back with the help of the parity packet, frame 9 loses two and has to ask.
            let lost: Set<Int> = id == 5 ? [3] : id == 9 ? [0, 7] : []
            for (index, shard) in shards.enumerated() where !lost.contains(index) { _ = reassembler.ingest(shard, now: now) }
            if id == 10 { for index in [0, 7] { _ = reassembler.ingest(self.shards(of: 9, count: 10)[index], now: now) } }
        }
        let stats = reassembler.recentLossStats(now: 1.45)
        XCTAssertEqual(stats.sampleCount, 1 + 19 * 10)
        XCTAssertEqual(stats.lossRate, 3 / 191, accuracy: 0.0001)
    }

    // MARK: - On the Mac

    func testRequestsSurviveTheWire() {
        let request = RepairRequest(frames: [MissingShards(frameID: 7), MissingShards(frameID: 900_000, dataIndexes: [0, 41, 300])])
        let wire = request.encodeInner()
        XCTAssertEqual(wire.first, InnerPayloadType.repairRequest.rawValue)
        XCTAssertEqual(RepairRequest(body: wire.dropFirst()), request)
        XCTAssertNil(RepairRequest(body: wire.dropFirst().dropLast()))
        XCTAssertNil(RepairRequest(body: Data()))
    }

    func testTheMacKeepsThePacketsOfTheLastFrames() {
        var sent = SentFrameStore()
        for id in UInt32(1)...50 { sent.add(shards(of: id, count: 3, withParity: true)) }

        XCTAssertEqual(sent.shards(for: MissingShards(frameID: 50, dataIndexes: [1])).map(\.index), [1])
        XCTAssertEqual(sent.shards(for: MissingShards(frameID: 49)).count, 4, "아무것도 못 받은 프레임은 패리티까지 모두 보냅니다.")
        XCTAssertEqual(sent.shards(for: MissingShards(frameID: 1)), [], "오래된 프레임까지 붙들고 있으면 안 됩니다.")
        XCTAssertEqual(sent.shards(for: MissingShards(frameID: 50, dataIndexes: [9])), [])
    }

    func testThePipelineSendsPacketsAgainThatAreAskedFor() throws {
        let mac = try SendingMac()
        mac.pipeline.submitEncodedFrame(frame(1, packets: 3), encodeMs: 1)
        mac.waitForPackets(4)
        mac.pipeline.handleFeedback(.repairRequest, body: RepairRequest(frames: [MissingShards(frameID: 1, dataIndexes: [1])]).encodeInner().dropFirst())
        mac.waitForPackets(5)
        XCTAssertEqual(mac.sent.map(\.packet.index), [0, 1, 2, 0, 1])
        XCTAssertEqual(mac.sent.last?.packet, mac.sent[1].packet)
    }

    /// Nothing that waits in the queue can be decoded before the lost packets are there.
    func testLostPacketsDoNotWaitInTheQueue() throws {
        let mac = try SendingMac()
        mac.pipeline.submitEncodedFrame(frame(1, packets: 6), encodeMs: 1)
        mac.pipeline.submitEncodedFrame(frame(2, packets: 120), encodeMs: 1)
        mac.pipeline.handleFeedback(.repairRequest, body: RepairRequest(frames: [MissingShards(frameID: 1)]).encodeInner().dropFirst())
        mac.waitForPackets(60)
        XCTAssertEqual(mac.sent.prefix(60).filter { $0.packet.frameID == 1 }.count, 6 + 1 + 7, "처음 6개, 늦은 패리티, 다시 보낸 7개")
    }

    /// What hits the packets of a small frame hits all of them, because they leave at the same moment.
    func testTheParityPacketOfASmallFrameLeavesALittleLater() throws {
        let mac = try SendingMac()
        mac.pipeline.submitEncodedFrame(frame(1, packets: 2), encodeMs: 1)
        mac.waitForPackets(3)
        XCTAssertEqual(mac.sent.map(\.packet.isParity), [false, false, true])
        XCTAssertGreaterThan(mac.sent[2].at - mac.sent[1].at, 0.012)
    }

    /// The iPad takes any packet of a later frame as a sign that the frame before has been sent completely.
    func testNothingOvertakesALongFrame() throws {
        let mac = try SendingMac()
        mac.pipeline.submitEncodedFrame(frame(1, packets: 60), encodeMs: 1)
        mac.pipeline.submitEncodedFrame(frame(2), encodeMs: 1)
        mac.waitForPackets(60 + 8 + 2)
        XCTAssertEqual(mac.sent.map(\.packet.frameID), Array(repeating: 1, count: 68) + [2, 2])
        XCTAssertEqual(mac.sent.suffix(2).map(\.packet.isParity), [false, true])
    }

    func testALongFrameBringsItsParityPacketsAlong() throws {
        let mac = try SendingMac()
        mac.pipeline.submitEncodedFrame(frame(1, packets: 20), encodeMs: 1)
        mac.waitForPackets(23)
        XCTAssertEqual(mac.sent.map(\.packet.isParity).lastIndex(of: false), 21)
    }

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

    // MARK: - Helpers

    private func frame(_ id: UInt32, packets: Int = 1, isKeyframe: Bool = false) -> EncodedVideoFrame {
        EncodedVideoFrame(
            frameID: id, timestampUs: UInt64(id), codec: .hevc, isKeyframe: isKeyframe, width: 2360, height: 1534,
            payload: Data(repeating: UInt8(truncatingIfNeeded: id), count: packets * FrameChunker.maxShardPayloadBytes)
        )
    }

    private func shards(of id: UInt32, count: Int = 1, isKeyframe: Bool = false, withParity: Bool = false, groupSize: Int = 8) -> [VideoShardPacket] {
        FrameChunker.chunk(frame: frame(id, packets: count, isKeyframe: isKeyframe), fecEnabled: withParity, fecGroupSize: groupSize)
    }

    /// The whole frame arrives.
    private func send(_ id: UInt32, isKeyframe: Bool = false, at now: TimeInterval) -> ReassemblyResult {
        reassembler.ingest(shards(of: id, isKeyframe: isKeyframe)[0], now: now)
    }

    private func decoded(_ result: ReassemblyResult) -> [UInt32] { result.completed.map(\.frame.frameID) }

    /// The sending side of the Mac, and what it put on the wire.
    private final class SendingMac: @unchecked Sendable {
        let pipeline = HostStreamPipeline()
        private let lock = NSLock()
        private var _sent: [(packet: VideoShardPacket, at: TimeInterval)] = []
        var sent: [(packet: VideoShardPacket, at: TimeInterval)] { lock.withLock { _sent } }

        init() throws {
            let macKey = Curve25519.KeyAgreement.PrivateKey(), iPadKey = Curve25519.KeyAgreement.PrivateKey()
            let salt = Data("repair".utf8)
            let mac = E2EESession(role: .host, sharedSecret: try macKey.sharedSecretFromKeyAgreement(with: iPadKey.publicKey), transcriptSalt: salt)
            let iPad = E2EESession(role: .client, sharedSecret: try iPadKey.sharedSecretFromKeyAgreement(with: macKey.publicKey), transcriptSalt: salt)
            pipeline.canTransmit = { true }
            pipeline.sessionProvider = { mac }
            pipeline.sendEncryptedUDP = { [weak self] outer in
                guard let self, let packet = (try? iPad.decryptMedia(outer.payload)).flatMap(VideoShardPacket.decodeInner) else { return }
                self.lock.withLock { self._sent.append((packet, ProcessInfo.processInfo.systemUptime)) }
            }
        }

        func waitForPackets(_ count: Int, file: StaticString = #filePath, line: UInt = #line) {
            let deadline = Date(timeIntervalSinceNow: 2)
            while sent.count < count, Date() < deadline { Thread.sleep(forTimeInterval: 0.002) }
            XCTAssertGreaterThanOrEqual(sent.count, count, file: file, line: line)
        }
    }
}

/// The same with the real connection code of both sides.
@MainActor
final class LossyConnectionTests: XCTestCase {
    func testLostVideoIsRepairedWithoutAKeyframe() async throws {
        let rig = LoopbackRig()
        rig.network.setDelay(0.03)
        try await rig.startStreaming()
        await rig.pause(0.3)
        let keyframes = rig.viewer.keyframesShown
        for _ in 0..<5 {
            rig.network.loseDownlink(packets: 8)
            await rig.pause(0.25)
        }
        await rig.waitForPicture("손실 뒤 화면", atMost: 0.3)
        XCTAssertEqual(rig.viewer.keyframesShown, keyframes, "빠진 조각만 다시 받으면 되는데 화면 전체를 새로 받으면 안 됩니다.")
        XCTAssertGreaterThan(rig.viewer.framesRepaired, 0)
        await rig.tearDown()
    }
}

import XCTest
@testable import BeamCore
@testable import BeamHostKit

/// Quality of a connection from outside: careful at first, better once the connection has proved steady.
final class RemoteQualityTests: XCTestCase {

    // MARK: - When is a connection steady?

    /// Feeds pings every 0.1 s from `start` to `end`.
    private func ping(_ settling: inout LinkSettling, from start: TimeInterval, to end: TimeInterval, rtt: TimeInterval) {
        for tick in 0...Int(((end - start) * 10).rounded()) {
            settling.pingArrived(at: start + Double(tick) * 0.1, rtt: rtt)
        }
    }

    func testAPerfectConnectionStillHasToProveItselfForTenSeconds() {
        var settling = LinkSettling(startedAt: 0)
        ping(&settling, from: 0, to: 9.8, rtt: 0.05)
        XCTAssertFalse(settling.isSettled)
        ping(&settling, from: 9.9, to: 10.1, rtt: 0.05)
        XCTAssertTrue(settling.isSettled)
    }

    func testStallsPostponeItUntilThreeQuietSecondsHavePassed() {
        var settling = LinkSettling(startedAt: 0)
        ping(&settling, from: 0, to: 9, rtt: 0.05)
        ping(&settling, from: 10.4, to: 13.3, rtt: 0.05) // arrives after a 1.4 s stall
        XCTAssertFalse(settling.isSettled, "멈춤이 있었던 직후에는 올리면 안 됩니다.")
        ping(&settling, from: 13.4, to: 13.6, rtt: 0.05)
        XCTAssertTrue(settling.isSettled)
    }

    func testARelayedConnectionStaysAtTheCarefulQuality() {
        var settling = LinkSettling(startedAt: 0)
        ping(&settling, from: 0, to: 60, rtt: 0.3)
        XCTAssertFalse(settling.isSettled, "중계를 거쳐 왕복 300ms인 동안에는 데이터를 늘리면 안 됩니다.")
        ping(&settling, from: 60.1, to: 63.3, rtt: 0.055)
        XCTAssertTrue(settling.isSettled, "직접 연결로 바뀌면 올려야 합니다.")
    }

    func testOnceSteadyItStaysThatWay() {
        var settling = LinkSettling(startedAt: 0)
        ping(&settling, from: 0, to: 11, rtt: 0.05)
        settling.pingArrived(at: 13, rtt: 0.4)
        XCTAssertTrue(settling.isSettled, "그 뒤의 혼잡은 화질 조절기가 맡습니다.")
    }

    // MARK: - Limits

    func testAtHomeOnlyTheSettingsCount() {
        let config = StreamConfig(fps: 60, targetBitrateKbps: 12_000, remoteQuality: .saver)
        XCTAssertEqual(config.limited(to: .homeWiFi, isSettled: false), config)
    }

    func testOutsideStartsCarefullyThenRisesToTheChosenLimit() {
        let config = StreamConfig(fps: 60, targetBitrateKbps: 12_000)
        let start = config.limited(to: .tailscale, isSettled: false)
        XCTAssertEqual([start.fps, start.targetBitrateKbps], [30, 3_000])
        XCTAssertEqual(start.resolutionPreset, config.resolutionPreset, "밖에서도 글자 크기와 선명도는 그대로여야 합니다.")

        let steady = config.limited(to: .tailscale, isSettled: true)
        XCTAssertEqual([steady.fps, steady.targetBitrateKbps], [60, 8_000])

        var saver = config
        saver.remoteQuality = .saver
        let saving = saver.limited(to: .tailscale, isSettled: true)
        XCTAssertEqual([saving.fps, saving.targetBitrateKbps], [30, 4_000])
    }

    func testOutsideNeverExceedsTheNormalSettings() {
        let modest = StreamConfig(fps: 20, targetBitrateKbps: 2_000)
        let limited = modest.limited(to: .tailscale, isSettled: true)
        XCTAssertEqual([limited.fps, limited.targetBitrateKbps], [20, 2_000])
    }

    func testSettingsSavedBeforeThisOptionExistedStillLoad() throws {
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(StreamConfig(fps: 45))) as? [String: Any])
        saved.removeValue(forKey: "remoteQuality")
        let loaded = try JSONDecoder().decode(StreamConfig.self, from: JSONSerialization.data(withJSONObject: saved))
        XCTAssertEqual(loaded.fps, 45)
        XCTAssertEqual(loaded.remoteQuality, .standard)
    }

    func testTheChoiceTravelsInAPatch() {
        var changed = StreamConfig()
        changed.remoteQuality = .high
        let patch = StreamConfigPatch.diff(from: StreamConfig(), to: changed)
        XCTAssertFalse(patch.isEmpty)
        XCTAssertEqual(patch.applied(to: StreamConfig()).remoteQuality, .high)
    }

    // MARK: - Sharpening a still screen

    /// Frame sizes in KB that the real encoder made after a switch to another file full of code, measured on the
    /// MacBook Air with `BeamSelfCheck --sharpness`. A limit that differs from the previous frame's gave 1-12 KB
    /// instead, and the text stayed blurred.
    private static let measured: [(kbps: Int, limitKB: Int, sizes: [Int])] = [
        (3_000, 75, [49, 62, 8, 2, 1]),
        (4_000, 100, [53, 70, 27, 3, 1]),
        (8_000, 200, [79, 75, 33, 3, 1]),
        (12_000, 300, [12, 63, 74, 53, 5])
    ]

    /// Lets the screen change once and then stay still, and answers every pass with the next of `sizes`.
    private func passes(kbps: [Int], sizesKB sizes: [Int], sharpener: StaticScreenSharpener = StaticScreenSharpener(), from start: TimeInterval = 0) -> [StaticScreenSharpener.SharpenPass] {
        var passes: [StaticScreenSharpener.SharpenPass] = []
        sharpener.onScreenChanged(now: start, dirtyAreaRatio: 1)
        for step in 1...60 {
            let now = start + Double(step) * 0.05
            let bandwidth = Double(kbps[passes.count % kbps.count]) * 125
            guard let pass = sharpener.nextPassIfDue(now: now, bandwidthBytesPerSec: bandwidth, inFlightCount: 0) else { continue }
            sharpener.markPassEncoded(pass, encodedBytes: sizes[min(passes.count, sizes.count - 1)] * 1_000, now: now)
            passes.append(pass)
        }
        return passes
    }

    func testTheEncoderGetsTheLimitThatWasMeasuredToMakeTextSharp() {
        for entry in Self.measured {
            let limits = Set(passes(kbps: [entry.kbps], sizesKB: entry.sizes).map(\.maxFrameBytes))
            XCTAssertEqual(limits, [entry.limitKB * 1_000], "\(entry.kbps)kbps")
        }
    }

    func testTheLimitDoesNotMoveWithTheBandwidthEstimateWhileTheScreenIsStill() {
        let sharpener = StaticScreenSharpener()
        let still = passes(kbps: [8_000, 6_500, 9_200], sizesKB: [79, 75, 33, 3], sharpener: sharpener)
        XCTAssertEqual(Set(still.map(\.maxFrameBytes)), [200_000], "한도가 바뀌면 인코더가 선명화를 거의 하지 않습니다.")
        let afterNextChange = passes(kbps: [4_000], sizesKB: [53, 70, 27, 3], sharpener: sharpener, from: 10)
        XCTAssertEqual(Set(afterNextChange.map(\.maxFrameBytes)), [100_000])
    }

    func testSharpeningGoesOnOnlyWhileTheEncoderStillAddsDetail() {
        XCTAssertEqual(passes(kbps: [3_000], sizesKB: [49, 62, 8, 2]).count, 3)
        XCTAssertEqual(passes(kbps: [8_000], sizesKB: [79, 75, 33, 3]).count, 4)
        XCTAssertEqual(passes(kbps: [12_000], sizesKB: [12, 63, 74, 53, 5]).count, 5)
        XCTAssertEqual(passes(kbps: [3_000], sizesKB: [5, 2, 1]).count, 3, "스크롤 뒤에는 이미 선명해서 더 보낼 것이 없습니다.")
        XCTAssertEqual(passes(kbps: [12_000], sizesKB: [60]).count, 5, "끝없이 보내면 안 됩니다.")
    }

    // MARK: - In the pipeline

    private func started(_ config: StreamConfig = .codingDefault(), path: TransportPathKind) -> (HostStreamPipeline, () -> [CodingQualityDecision]) {
        final class Decisions: @unchecked Sendable {
            let lock = NSLock()
            var all: [CodingQualityDecision] = []
        }
        let decisions = Decisions()
        let pipeline = HostStreamPipeline()
        pipeline.onApplyQualityDecision = { decision in decisions.lock.withLock { decisions.all.append(decision) } }
        pipeline.resetForNewSession(config: config, path: path, now: 0)
        return (pipeline, { decisions.lock.withLock { decisions.all } })
    }

    func testThePipelineRaisesQualityOnceWhenTheConnectionIsSteady() {
        let (pipeline, decisions) = started(path: .tailscale)
        XCTAssertEqual(pipeline.effectiveConfig.config.fps, 30)
        XCTAssertEqual(pipeline.effectiveConfig.config.targetBitrateKbps, 3_000)
        for tick in 0...150 {
            pipeline.linkPingArrived(LinkPing(sentAtUs: 0, lastRTTUs: 50_000), at: Double(tick) * 0.1)
        }
        XCTAssertEqual(decisions().map(\.targetFPS), [60])
        XCTAssertEqual(decisions().map(\.targetBitrateKbps), [8_000])
        XCTAssertEqual(pipeline.effectiveConfig.config.fps, 60)
    }

    func testAConnectionThatIsAlreadyStrugglingClimbsStepByStepInstead() {
        let (pipeline, decisions) = started(path: .tailscale)
        for step in 0..<4 {
            pipeline.updateClientLossReport(lossRate1s: 0.3, sampleCount1s: 300, now: 8 + Double(step) * 0.5)
        }
        let struggling = pipeline.effectiveConfig.config.targetBitrateKbps
        XCTAssertLessThan(struggling, 3_000)
        let before = decisions().count
        for tick in 0...150 {
            pipeline.linkPingArrived(LinkPing(sentAtUs: 0, lastRTTUs: 50_000), at: Double(tick) * 0.1)
        }
        XCTAssertEqual(pipeline.effectiveConfig.config.targetBitrateKbps, struggling, "손실이 있던 링크에서 한꺼번에 8Mbps로 뛰면 안 됩니다.")
        XCTAssertEqual(decisions().count, before)

        // Clean from here on: the ordinary recovery may now go beyond the careful start.
        pipeline.updateClientLossReport(lossRate1s: 0, sampleCount1s: 300, now: 20)
        for frameID: UInt32 in 1...30 {
            let sentAt = 20 + Double(frameID) * 1.1
            pipeline.flowController.didSubmitFrame(frameID: frameID, now: sentAt)
            pipeline.handleFrameAck(FrameAckPacket(latestProcessedFrameID: frameID), now: sentAt + 0.05)
        }
        XCTAssertEqual(pipeline.effectiveConfig.config.fps, 60)
        XCTAssertEqual(pipeline.effectiveConfig.config.targetBitrateKbps, 8_000)
    }

    func testChangingSettingsOutsideKeepsTheOutsideLimits() {
        let (pipeline, _) = started(path: .tailscale)
        var config = StreamConfig.codingDefault()
        config.fps = 45
        pipeline.syncFromUserConfig(config)
        XCTAssertEqual(pipeline.effectiveConfig.config.fps, 30)
    }

    func testTheOutsideLimitsAlsoHoldWithoutAdaptiveQuality() {
        let (pipeline, _) = started(StreamConfig(adaptiveBitrate: false), path: .tailscale)
        XCTAssertEqual(pipeline.effectiveConfig.config.targetBitrateKbps, 3_000)
    }

    func testQualityStaysPutWhenAdaptiveQualityIsOff() {
        let (pipeline, decisions) = started(StreamConfig(adaptiveBitrate: false), path: .homeWiFi)
        pipeline.updateClientLossReport(lossRate1s: 0.3, sampleCount1s: 300, now: 1)
        XCTAssertTrue(decisions().isEmpty, "자동 화질을 껐으면 손실이 있어도 화질을 바꾸면 안 됩니다.")

        let (adaptive, adaptiveDecisions) = started(path: .homeWiFi)
        adaptive.updateClientLossReport(lossRate1s: 0.3, sampleCount1s: 300, now: 1)
        XCTAssertEqual(adaptiveDecisions().map(\.fpsChanged), [true])
    }

    @MainActor
    func testSwitchingFilesOnAHotspotIsNotMistakenForATroubledConnection() async throws {
        let rig = LoopbackRig()
        rig.network.setDelay(0.035)
        try await rig.startStreaming(on: LoopbackRig.hotspot)
        rig.screen.setStill(true)
        let framesBefore = rig.viewer.framesShown
        for _ in 0..<13 {
            rig.screen.switchFile()
            await rig.pause(1)
        }
        XCTAssertGreaterThanOrEqual(rig.viewer.framesShown - framesBefore, 13 * 4, "바뀐 화면 한 장과 선명화 세 장이 1초 안에 모두 도착해야 합니다.")
        XCTAssertGreaterThanOrEqual(rig.screen.bitratesKbps.min() ?? 3_000, 3_000, "큰 선명화 프레임을 혼잡으로 보고 화질을 내리면 안 됩니다. \(rig.screen.bitratesKbps)")
        XCTAssertEqual(rig.screen.bitratesKbps.last, 8_000, "10초 뒤에는 화질이 올라가야 합니다.")
        XCTAssertEqual(rig.screen.framesPerSecond.last, 60)
        await rig.tearDown()
    }

    @MainActor
    func testARealConnectionFromAHotspotStartsWithTheCarefulQuality() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming(on: LoopbackRig.hotspot)
        let request = try XCTUnwrap(rig.screen.requests.last)
        XCTAssertEqual([request.config.fps, request.config.targetBitrateKbps], [30, 3_000])
        await rig.tearDown()

        let home = LoopbackRig()
        try await home.startStreaming(on: LoopbackRig.home)
        let homeRequest = try XCTUnwrap(home.screen.requests.last)
        XCTAssertEqual([homeRequest.config.fps, homeRequest.config.targetBitrateKbps], [60, 12_000])
        await home.tearDown()
    }
}

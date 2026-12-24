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
        XCTAssertEqual([start.fps, start.targetBitrateKbps], [15, 3_000])
        XCTAssertEqual(start.resolutionPreset, config.resolutionPreset, "밖에서도 글자 크기와 선명도는 그대로여야 합니다.")

        let steady = config.limited(to: .tailscale, isSettled: true)
        XCTAssertEqual([steady.fps, steady.targetBitrateKbps], [30, 8_000])

        var high = config
        high.remoteQuality = .high
        XCTAssertEqual(high.limited(to: .tailscale, isSettled: true).fps, 60)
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

    // MARK: - Sharpening a still screen over a slow connection

    /// Runs `cycles` rounds of scrolling and stopping against an encoder that emits `overshoot` times what it is asked for.
    private func sharpenedFrameSizes(bandwidthBytesPerSec: Double, overshoot: Double, cycles: Int = 3) -> [Int] {
        let sharpener = StaticScreenSharpener()
        var sizes: [Int] = []
        var now: TimeInterval = 0
        for _ in 0..<cycles {
            sharpener.onScreenChanged(now: now, dirtyAreaRatio: 1)
            for _ in 0..<40 {
                now += 0.05
                guard let pass = sharpener.nextPassIfDue(now: now, bandwidthBytesPerSec: bandwidthBytesPerSec, inFlightCount: 0) else { continue }
                // A completely sharp screen of code is about 60 KB, so more is never needed.
                let size = min(60_000, Int(Double(pass.maxFrameBytes) * overshoot))
                sharpener.markPassEncoded(pass, encodedBytes: size, now: now)
                sizes.append(size)
            }
        }
        return sizes
    }

    func testSharpeningKeepsToItsShareOfASlowConnection() throws {
        for overshoot in [1.0, 2.1, 3.0] {
            let sizes = sharpenedFrameSizes(bandwidthBytesPerSec: 375_000, overshoot: overshoot) // 3 Mbps
            XCTAssertEqual(sizes.count, 9)
            XCTAssertLessThanOrEqual(try XCTUnwrap(sizes.dropFirst().max()), 49_000, "클릭한 결과가 선명화 프레임 뒤에서 0.13초 넘게 기다리면 안 됩니다. (×\(overshoot): \(sizes))")
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(sizes.last), 30_000, "맡은 몫은 다 써야 글자가 선명해집니다. (×\(overshoot): \(sizes))")
        }
    }

    func testAFastConnectionIsSharpenedAsBefore() {
        let sharpener = StaticScreenSharpener()
        sharpener.onScreenChanged(now: 0, dirtyAreaRatio: 1)
        let pass = sharpener.nextPassIfDue(now: 0.3, bandwidthBytesPerSec: 1_500_000, inFlightCount: 0)
        XCTAssertEqual(pass?.maxFrameBytes, 150_000)
        XCTAssertEqual(sharpenedFrameSizes(bandwidthBytesPerSec: 1_500_000, overshoot: 0.4).max(), 60_000)
    }

    // MARK: - In the pipeline

    private func startedOutside() -> (HostStreamPipeline, () -> [CodingQualityDecision]) {
        final class Decisions: @unchecked Sendable {
            let lock = NSLock()
            var all: [CodingQualityDecision] = []
        }
        let decisions = Decisions()
        let pipeline = HostStreamPipeline()
        pipeline.onApplyQualityDecision = { decision in decisions.lock.withLock { decisions.all.append(decision) } }
        pipeline.resetForNewSession(config: .codingDefault(), path: .tailscale, now: 0)
        return (pipeline, { decisions.lock.withLock { decisions.all } })
    }

    func testThePipelineRaisesQualityOnceWhenTheConnectionIsSteady() {
        let (pipeline, decisions) = startedOutside()
        XCTAssertEqual(pipeline.effectiveConfig.config.fps, 15)
        XCTAssertEqual(pipeline.effectiveConfig.config.targetBitrateKbps, 3_000)
        for tick in 0...150 {
            pipeline.linkPingArrived(LinkPing(sentAtUs: 0, lastRTTUs: 50_000), at: Double(tick) * 0.1)
        }
        XCTAssertEqual(decisions().map(\.targetFPS), [30])
        XCTAssertEqual(decisions().map(\.targetBitrateKbps), [8_000])
        XCTAssertEqual(pipeline.effectiveConfig.config.fps, 30)
    }

    func testAConnectionThatIsAlreadyStrugglingClimbsStepByStepInstead() {
        let (pipeline, decisions) = startedOutside()
        for step in 0..<4 {
            pipeline.evaluateAndApplyQuality(adaptiveEnabled: true, now: 8 + Double(step) * 0.5, lossRateOverride: 0.3, lossSampleCountOverride: 30)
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
        for second in 1...30 {
            pipeline.evaluateAndApplyQuality(adaptiveEnabled: true, now: 20 + Double(second) * 1.1, lossRateOverride: 0, lossSampleCountOverride: 30)
        }
        XCTAssertEqual(pipeline.effectiveConfig.config.fps, 30)
        XCTAssertEqual(pipeline.effectiveConfig.config.targetBitrateKbps, 8_000)
    }

    func testChangingSettingsOutsideKeepsTheOutsideLimits() {
        let (pipeline, _) = startedOutside()
        var config = StreamConfig.codingDefault()
        config.fps = 45
        pipeline.syncFromUserConfig(config)
        XCTAssertEqual(pipeline.effectiveConfig.config.fps, 15)
    }

    func testTheOutsideLimitsAlsoHoldWithoutAdaptiveQuality() {
        var config = StreamConfig.codingDefault()
        config.adaptiveBitrate = false
        let pipeline = HostStreamPipeline()
        pipeline.resetForNewSession(config: config, path: .tailscale, now: 0)
        XCTAssertEqual(pipeline.effectiveConfig.config.targetBitrateKbps, 3_000)
    }

    @MainActor
    func testARealConnectionFromAHotspotStartsWithTheCarefulQuality() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming(on: LoopbackRig.hotspot)
        let request = try XCTUnwrap(rig.screen.requests.last)
        XCTAssertEqual([request.config.fps, request.config.targetBitrateKbps], [15, 3_000])
        await rig.tearDown()

        let home = LoopbackRig()
        try await home.startStreaming(on: LoopbackRig.home)
        let homeRequest = try XCTUnwrap(home.screen.requests.last)
        XCTAssertEqual([homeRequest.config.fps, homeRequest.config.targetBitrateKbps], [60, 12_000])
        await home.tearDown()
    }
}

import XCTest
@testable import BeamCore

/// On a slow line the quality has to go down to what the line carries, and then stay there. Every time it goes up too
/// far, packets wait and everything that is on the screen gets old.
final class SlowLineTests: XCTestCase {
    /// A phone hotspot like the one that was measured, but slower.
    private func hotspot(megabitsPerSecond: Double = 20, policedTo limit: Double? = nil) -> TypingSimulation.Network {
        .init(oneWay: 0.021, jitter: 0.01, megabitsPerSecond: megabitsPerSecond, policedMegabitsPerSecond: limit, lossRate: 0.006, outageRate: 0.004)
    }

    private func assertScrollsWell(on line: TypingSimulation.Network, p95: Double = 200, _ name: String, file: StaticString = #filePath, sourceLine: UInt = #line) {
        let result = TypingSimulation(.scrolling, on: line, path: .tailscale, seconds: 60).run()
        XCTAssertLessThan(result.percentile(0.95), p95, "\(name): \(result.summary)", file: file, line: sourceLine)
        XCTAssertGreaterThan(result.picturesPerSecond, 25, "\(name): \(result.summary)", file: file, line: sourceLine)
    }

    /// Smaller pictures more often take no more data, but each one arrives sooner.
    func testScrollingOnAGoodHotspotIsAsSmoothAsAtHome() {
        let result = TypingSimulation(.scrolling, on: hotspot(), path: .tailscale, seconds: 60).run()
        XCTAssertGreaterThan(result.picturesPerSecond, 45, result.summary)
        XCTAssertLessThan(result.percentile(0.5), 100, result.summary)
        XCTAssertLessThan(result.percentile(0.95), 140, result.summary)
    }

    func testScrollingOnASlowLineSettlesAtWhatItCarries() {
        for mbps in [8.0, 5, 3] {
            assertScrollsWell(on: hotspot(megabitsPerSecond: mbps), "\(mbps)Mbps")
        }
        assertScrollsWell(on: hotspot(megabitsPerSecond: 2), p95: 230, "2Mbps")
    }

    /// Nothing queues there. What is too much simply gets lost.
    func testScrollingSettlesBelowTheSpeedLimitOfAnOperator() {
        for mbps in [5.0, 3] {
            assertScrollsWell(on: hotspot(policedTo: mbps), "\(mbps)Mbps 제한")
        }
    }

    /// Somebody who types sends so little that its loss and delay say nothing about the line.
    func testTypingNeverLowersTheQuality() {
        for mbps in [20.0, 5, 1.5] {
            let result = TypingSimulation(.typing, on: hotspot(megabitsPerSecond: mbps), path: .tailscale, seconds: 120).run()
            XCTAssertEqual(result.qualityDrops, 0, "\(mbps)Mbps: \(result.summary)")
        }
        let busyWiFi = TypingSimulation.Network(oneWay: 0.004, jitter: 0.025, megabitsPerSecond: 60, lossRate: 0.01, outageRate: 0.006)
        let atHome = TypingSimulation(.typing, on: busyWiFi, path: .homeWiFi, seconds: 120).run()
        XCTAssertEqual(atHome.qualityDrops, 0, atHome.summary)
    }

    // MARK: - Trying more

    /// Lets a line carry 5 Mbps until `fasterFrom`, and returns when the quality needed more than that for the first time
    /// after a while.
    private func tries(until end: TimeInterval, fasterFrom: TimeInterval = .infinity, _ quality: CodingQualityController, _ link: LinkEstimator) -> [TimeInterval] {
        var tries: [TimeInterval] = []
        var wasTooMuch = false
        for tick in 0..<Int(end * 20) {
            let now = Double(tick) / 20
            let isTooMuch = now > 1 && now < fasterFrom && quality.currentBitrateKbps > 4_000
            link.recordAck(rttMs: isTooMuch ? 120 : 50, bytesPerSec: 620_000, now: now)
            _ = quality.evaluate(now: now, deferredCaptureRatio1s: isTooMuch ? 0.6 : 0)
            if isTooMuch, !wasTooMuch { tries.append(now) }
            wasTooMuch = isTooMuch
        }
        return tries
    }

    func testEveryFailedTryMakesTheNextOneComeLater() {
        let link = LinkEstimator()
        let tries = tries(until: 200, CodingQualityController(linkEstimator: link), link)
        let pauses = zip(tries.dropFirst(), tries).map { $0 - $1 }
        XCTAssertGreaterThanOrEqual(pauses.count, 4)
        XCTAssertGreaterThanOrEqual(pauses.first ?? 0, 8, "\(pauses)")
        XCTAssertEqual(pauses, pauses.sorted(), "\(pauses)")
        XCTAssertGreaterThanOrEqual(pauses.last ?? 0, 60, "\(pauses)")
    }

    func testALineThatGotFasterIsUsedFullyWithinHalfAMinute() {
        let link = LinkEstimator()
        let quality = CodingQualityController(linkEstimator: link)
        XCTAssertFalse(tries(until: 45, fasterFrom: 5, quality, link).isEmpty)
        XCTAssertEqual([quality.currentFPS, quality.currentBitrateKbps], [60, 12_000])
    }
}

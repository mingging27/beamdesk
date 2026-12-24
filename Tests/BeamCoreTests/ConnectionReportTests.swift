import XCTest
@testable import BeamCore
@testable import BeamHostKit

/// Shows after the fact where the time goes on a real connection, without anybody having to read numbers off the screen.
final class ConnectionReportTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - On the iPad

    func testAReportCoversTheTimeSinceTheLastOne() throws {
        let metrics = LatencyMetricsTracker()
        _ = metrics.takeReport(now: 100)
        // The Mac's clock is 500 s ahead of the iPad's.
        metrics.recordPong(rttMs: 40, hostTimeUs: 600_000_000 - 20_000, at: 100)

        for click in 0..<4 {
            let id = UInt32(click + 1), at = 100 + Double(click)
            metrics.recordInputSent(inputID: id, at: at)
            metrics.onInputCaptureResult(inputID: id, captured: true, frameID: id, injectedAtUs: UInt64((at + 500 + 0.025) * 1_000_000))
            present(id, on: metrics, at: at + 0.1 + Double(click) * 0.01)
        }

        let report = metrics.takeReport(now: 105)
        XCTAssertEqual(report.seconds, 5, accuracy: 0.001)
        let clicks = try XCTUnwrap(report[.clickToDisplay])
        XCTAssertEqual(clicks.count, 4)
        XCTAssertEqual(clicks.median, 115, accuracy: 0.5)
        XCTAssertEqual(clicks.max, 130, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(report[.inputDelivery]).median, 25, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(report[.roundTrip]).max, 40, accuracy: 0.5)

        XCTAssertNil(metrics.takeReport(now: 110)[.clickToDisplay], "지난 보고에 넣은 것을 또 넣으면 안 됩니다.")
    }

    func testOnlyLongPausesBetweenPacketsAreReported() throws {
        let metrics = LatencyMetricsTracker()
        for at in [1.0, 1.01, 1.02, 1.5, 1.51, 1.6] { metrics.recordPacketArrival(at: at) }
        let silences = try XCTUnwrap(metrics.takeReport(now: 2)[.silence])
        XCTAssertEqual(silences.count, 2)
        XCTAssertEqual(silences.max, 480, accuracy: 0.5)
    }

    private func present(_ frameID: UInt32, on metrics: LatencyMetricsTracker, at now: TimeInterval) {
        metrics.onFramePresented(
            frameID: frameID, ackedInputID: 0, encodeMs: 5, reassemblyMs: 1, decodeMs: 5, presentWaitMs: 20,
            hostTimestampUs: 0, frameCompletedAt: now - 0.03, presentedAt: now
        )
    }

    // MARK: - On the Mac

    func testTheMacAddsALineForEveryReport() throws {
        let log = try XCTUnwrap(ConnectionLog(folder: folder.path))
        for seconds in [5.0, 6.0] {
            log.write(ConnectionLog.Entry(path: .tailscale, tailscaleRoute: "direct", fps: 30, kbps: 8_000, report: ConnectionReport(seconds: seconds)))
        }
        log.flush()
        let lines = try writtenLines()
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[1].contains(#""seconds":6"#), lines[1])
        XCTAssertTrue(lines[1].contains(#""tailscaleRoute":"direct""#), lines[1])
    }

    func testNothingIsWrittenWithoutAFolder() {
        XCTAssertNil(ConnectionLog(folder: nil))
        XCTAssertNil(ConnectionLog(folder: ""))
    }

    func testTheRouteIsFoundInTailscalesStatus() {
        func status(_ peer: String) -> Data {
            Data(#"{"Version":"1.96","Peer":{"key1":{"OS":"macOS","TailscaleIPs":["100.1.1.1"],"CurAddr":"1.2.3.4:5"},"key2":\#(peer)}}"#.utf8)
        }
        let ip = "100.90.1.2"
        XCTAssertEqual(TailscaleRoute.of(ip, in: status(#"{"TailscaleIPs":["100.90.1.2","fd7a::1"],"CurAddr":"211.36.1.1:41641","Relay":"tok"}"#)), "direct")
        XCTAssertEqual(TailscaleRoute.of(ip, in: status(#"{"TailscaleIPs":["100.90.1.2"],"CurAddr":"","Relay":"tok"}"#)), "relay tok")
        XCTAssertNil(TailscaleRoute.of(ip, in: status(#"{"TailscaleIPs":["100.90.9.9"],"CurAddr":"","Relay":"tok"}"#)))
        XCTAssertNil(TailscaleRoute.of(ip, in: Data("not json".utf8)))
    }

    @MainActor
    func testReportsOfTheIPadEndUpInTheLog() async throws {
        let rig = LoopbackRig(connectionLog: ConnectionLog(folder: folder.path))
        try await rig.startStreaming()
        rig.server.mediaPipeline.updateClientLossReport(lossRate1s: 0.3, sampleCount1s: 300)
        rig.connection.send(.connectionReport(ConnectionReport(seconds: 7)))
        await rig.wait("기록", atMost: 2) { (try? writtenLines().count) == 1 }
        let line = try writtenLines()[0]
        XCTAssertTrue(line.contains(#""path":"Wi-Fi 직접""#), line)
        XCTAssertTrue(line.contains(#""qualityDrops":{"packetsGetLost":1}"#), "왜 화질을 내렸는지 남아야 합니다. \(line)")
        await rig.tearDown()
    }

    private func writtenLines() throws -> [String] {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        return try String(contentsOf: XCTUnwrap(files.first), encoding: .utf8).split(separator: "\n").map(String.init)
    }
}

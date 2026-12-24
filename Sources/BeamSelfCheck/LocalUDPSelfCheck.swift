import Foundation
import Darwin
@preconcurrency import BeamCore
import BeamMedia
import BeamHostKit

/// Checks the picture's whole way on this Mac alone: `swift run -c release BeamSelfCheck [--duration 60]`.
/// It needs no permission to record the screen, because it draws the pictures itself. Everything after that is the same
/// code as in the app:
/// 1. Real `VideoEncoder` emits zero spontaneous periodic keyframes over 300 frames.
/// 2. Real `VideoEncoder` sharpening pass sizes remain intact even when normal bitrate updates follow immediately.
/// 3. Stress check: 200x live bitrate/fps changes + 20x resolution restarts (each < 1.0s to new frame)
///    + 1s static pause verifying `inFlightCount == 0`.
/// 4. Impaired 60s real UDP check: RTT 80ms, 1% packet loss, 8Mbps limit -> display FPS, max stall (<= 500ms), p95 latency.
/// 5. Clean 60s real UDP check (2360x1534): continuous 60fps encode p50 <= 17ms, display FPS, max stall, p95 latency.
enum LocalUDPSelfCheck {
    static let widthA = 2360
    static let heightA = 1534
    static let widthB = 1920
    static let heightB = 1248

    static func run(durationSeconds: Double = 60.0) -> Int32 {
        setbuf(stdout, nil) // Show every line at once, also in a pipe.
        print("============================================================")
        print("BeamDesk Mac-Local End-to-End Self-Check (Shared App Pipeline)")
        print("Resolution: \(widthA)x\(heightA) / \(widthB)x\(heightB) | Loop Duration: \(String(format: "%.1f", durationSeconds))s")
        print("============================================================")

        guard let canvasA = SyntheticCodeCanvas(width: widthA, visibleHeight: heightA, scrollSpan: heightA),
              let canvasB = SyntheticCodeCanvas(width: widthB, visibleHeight: heightB, scrollSpan: heightB) else {
            reportFailure("합성 코드 캔버스 생성 실패")
            return 1
        }

        if !runPeriodicKeyframeCheck(canvas: canvasA) { return 2 }
        if !runSharpeningRestoreCheck(canvas: canvasA) { return 3 }
        if !runDynamicReconfigureAndRestartStressCheck(canvasA: canvasA, canvasB: canvasB) { return 4 }

        print("[Check 4] Starting \(String(format: "%.1f", durationSeconds))s IMPAIRED UDP check (RTT 80ms, 1% loss, 8 Mbps)...")
        if !runSharedPipelineUDPLoop(
            label: "Check 4: 60s Impaired UDP (RTT 80ms / 1% loss / 8 Mbps)",
            canvas: canvasA,
            durationSeconds: durationSeconds,
            impairment: LinkImpairment(bandwidthMbps: 8.0, oneWayDelaySeconds: 0.040, packetLossRate: 0.01),
            maxAllowedStallMs: 500.0,
            requireSingleKeyframe: false,
            maxAllowedEncodeP50Ms: 17.0,
            minRequiredFPS: 20.0,
            maxAllowedP95Ms: 300.0
        ) {
            return 5
        }

        print("[Check 5] Starting \(String(format: "%.1f", durationSeconds))s CLEAN local UDP E2E check (2360x1534)...")
        if !runSharedPipelineUDPLoop(
            label: "Check 5: 60s Clean Local UDP E2E (2360x1534)",
            canvas: canvasA,
            durationSeconds: durationSeconds,
            impairment: nil,
            maxAllowedStallMs: 300.0,
            requireSingleKeyframe: true,
            maxAllowedEncodeP50Ms: 17.0,
            minRequiredFPS: 45.0,
            maxAllowedP95Ms: 100.0
        ) {
            return 6
        }

        print("============================================================")
        print("[PASS] 모든 Mac 로컬 자체 점검(Check 1~5) 통과!")
        print("============================================================")
        return 0
    }
}

/// Failures go to the error output, so that they are still seen when the numbers are written to a file.
func reportFailure(_ text: String) {
    FileHandle.standardError.write(Data("[FAIL] \(text)\n".utf8))
}

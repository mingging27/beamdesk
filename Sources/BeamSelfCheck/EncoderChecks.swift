import Foundation
import CoreVideo
import CoreMedia
@preconcurrency import BeamCore
import BeamMedia

/// Checks 1 and 2: what the real `VideoEncoder` does by itself.
extension LocalUDPSelfCheck {
    // MARK: - Check 1: Zero Spontaneous Periodic Keyframes on Real VideoEncoder

    static func runPeriodicKeyframeCheck(canvas: SyntheticCodeCanvas) -> Bool {
        let lock = NSLock()
        final class PeriodicState: @unchecked Sendable {
            var keyframeIDs: [UInt32] = []
            var totalEncoded = 0
        }
        let pState = PeriodicState()
        let encoder = VideoEncoder()
        do {
            try encoder.configure(width: widthA, height: heightA, fps: 60, codec: .hevc, bitrateKbps: 12_000) { output in
                lock.withLock {
                    pState.totalEncoded += 1
                    if output.frame.isKeyframe { pState.keyframeIDs.append(output.frame.frameID) }
                }
            }
        } catch {
            fputs("[FAIL] [Check 1] VideoEncoder.configure 실패: \(error)\n", stderr)
            return false
        }

        guard let pb = canvas.makePixelBuffer() else {
            fputs("[FAIL] [Check 1] CVPixelBuffer 생성 실패\n", stderr)
            return false
        }

        for i in 0..<300 {
            canvas.fillFrame(into: pb, scrollY: (i * 6) % heightA)
            encoder.encode(.init(pixelBuffer: pb, presentationTime: CMTime(value: CMTimeValue(i * 16_667), timescale: 1_000_000)))
        }
        encoder.flush()
        encoder.invalidate()

        let (enc, keys) = lock.withLock { (pState.totalEncoded, pState.keyframeIDs) }
        print("[Check 1: No Periodic Keyframes] encoded=\(enc)/300, keyframes=\(keys)")
        if enc < 295 || keys.count != 1 {
            fputs("[FAIL] [Check 1] 주기적 키프레임 억제 실패 (encoded=\(enc), keyframes=\(keys))\n", stderr)
            return false
        }
        return true
    }

    // MARK: - Check 2: Sharpening Pass Bitrate Budget Integrity on Real VideoEncoder

    static func runSharpeningRestoreCheck(canvas: SyntheticCodeCanvas) -> Bool {
        func measure(mode: String) -> [Int]? {
            let lock = NSLock()
            final class Box: @unchecked Sendable { var sizes: [Int] = [] }
            let box = Box()
            let encoder = VideoEncoder()
            do {
                try encoder.configure(width: widthA, height: heightA, fps: 60, codec: .hevc, bitrateKbps: 1_500) { output in
                    lock.withLock { box.sizes.append(output.frame.payload.count) }
                }
            } catch {
                fputs("[FAIL] [Check 2] VideoEncoder.configure(\(mode)) 실패: \(error)\n", stderr)
                return nil
            }
            guard let pb = canvas.makePixelBuffer() else { return nil }

            for i in 0..<15 {
                canvas.fillFrame(into: pb, scrollY: (i * 12) % heightA)
                encoder.encode(.init(pixelBuffer: pb, presentationTime: CMTime(value: CMTimeValue(i * 33_333), timescale: 1_000_000)))
            }
            encoder.flush()
            let preCount = lock.withLock { box.sizes.count }

            canvas.fillFrame(into: pb, scrollY: (14 * 12) % heightA)
            for p in 0..<3 {
                let pts = CMTime(value: CMTimeValue((15 + p) * 100_000), timescale: 1_000_000)
                encoder.encode(.init(pixelBuffer: pb, presentationTime: pts, rateBudget: .sharpening(maxFrameBytes: 100_000)))
                if mode == "immediateRestore" {
                    encoder.updateBitrate(kbps: 1_500)
                }
            }
            encoder.flush()
            encoder.invalidate()
            return lock.withLock { Array(box.sizes.dropFirst(preCount)) }
        }

        guard let immediateSizes = measure(mode: "immediateRestore"),
              let budgetedSizes = measure(mode: "budgeted"),
              immediateSizes.count == 3,
              budgetedSizes.count == 3 else {
            fputs("[FAIL] [Check 2] 선명화 비교 측정 실패\n", stderr)
            return false
        }
        let immSum = immediateSizes.reduce(0, +)
        let budSum = budgetedSizes.reduce(0, +)
        let ratio = budSum > 0 ? Double(immSum) / Double(budSum) : 0
        print("[Check 2: Sharpening Restore] immediateRestore=\(immediateSizes) (\(immSum)B) vs budgeted=\(budgetedSizes) (\(budSum)B, ratio=\(String(format: "%.3f", ratio)))")
        if ratio < 0.85 {
            fputs("[FAIL] [Check 2] 즉시 restoreNormalBitrate가 선명화 프레임 크기를 저하시킴 (ratio=\(ratio))\n", stderr)
            return false
        }
        return true
    }
}

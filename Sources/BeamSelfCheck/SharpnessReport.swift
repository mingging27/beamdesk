import Foundation
import CoreMedia
import CoreVideo
import BeamCore
import BeamMedia

/// `BeamSelfCheck --sharpness`: how readable code is after the screen changed and then stays still. Made-up screens go
/// through the real encoder and decoder, and the result is compared with the original. Nothing is judged.
///
/// Without further arguments it shows what `StaticScreenSharpener` does on typical connections. An argument such as
/// `3000/15:75,75,50` tries other settings: 3000 kbps at 15 fps, and three sharpening frames limited to 75, 75 and 50 KB.
enum SharpnessReport {
    private static let width = 2360
    private static let height = 1534

    private struct Connection {
        let kbps: Int
        let fps: Int
        /// Limits for each sharpening frame, or `nil` for what the app itself does.
        var limits: [Int]?

        init(kbps: Int, fps: Int) {
            self.kbps = kbps
            self.fps = fps
        }

        init?(argument: String) {
            let parts = argument.split(whereSeparator: { "/:".contains($0) })
            guard parts.count == 3, let kbps = Int(parts[0]), let fps = Int(parts[1]) else { return nil }
            self.init(kbps: kbps, fps: fps)
            limits = parts[2].split(separator: ",").compactMap { Int($0) }.map { $0 * 1_000 }
        }

        var title: String {
            "\(kbps)kbps \(fps)fps " + (limits.map { "한도 " + $0.map { "\($0 / 1_000)" }.joined(separator: ",") } ?? "지금 앱")
        }
    }

    static func run(arguments: [String]) -> Int32 {
        guard let file = SyntheticCodeCanvas(width: width, visibleHeight: height, scrollSpan: height),
              let otherFile = SyntheticCodeCanvas(width: width, visibleHeight: height, scrollSpan: height, mirrored: true) else {
            print("[FAIL] 합성 화면을 만들지 못함")
            return 1
        }
        let typical = [Connection(kbps: 3_000, fps: 15), Connection(kbps: 8_000, fps: 30), Connection(kbps: 12_000, fps: 60)]
        print("바뀐 직후 → 선명화 1회 → 2회 ... (크기와, 글자 부분이 원본과 비슷한 정도. dB가 클수록 선명)")
        for connection in typical + arguments.compactMap(Connection.init(argument:)) {
            print("\n[\(connection.title)]")
            print("  파일 전환: \(measure(connection, from: file, to: otherFile))")
            print("  스크롤:    \(measure(connection, from: file, to: nil))")
        }
        return 0
    }

    /// Switches to another file at once, or scrolls quickly for ten frames if there is none.
    private static func measure(_ connection: Connection, from file: SyntheticCodeCanvas, to otherFile: SyntheticCodeCanvas?) -> String {
        guard let link = EncodedLink(width: width, height: height, fps: connection.fps, kbps: connection.kbps),
              let buffer = file.makePixelBuffer() else { return "측정 못 함" }
        // Start from a sharp picture that has been still for a while.
        file.fillFrame(into: buffer, scrollY: 0)
        _ = link.show(buffer, after: 0)
        for _ in 0..<3 { _ = link.show(buffer, after: 0.2, budget: .sharpening(bitrateKbps: 12_000, maxFrameBytes: 100_000)) }

        var results: [String] = []
        if let otherFile {
            otherFile.fillFrame(into: buffer, scrollY: 0)
            results.append(link.show(buffer, after: 2))
        } else {
            for step in 1...10 {
                file.fillFrame(into: buffer, scrollY: step * 150)
                let shown = link.show(buffer, after: step == 1 ? 2 : 1 / Double(connection.fps))
                if step == 10 { results.append(shown) }
            }
        }

        if let limits = connection.limits {
            for limit in limits {
                results.append(link.show(buffer, after: 0.2, budget: .sharpening(bitrateKbps: 12_000, maxFrameBytes: limit)))
            }
        } else {
            let sharpener = StaticScreenSharpener()
            var now: TimeInterval = 100
            sharpener.onScreenChanged(now: now, dirtyAreaRatio: 1)
            while results.count < 10 {
                now += 0.2
                guard let pass = sharpener.nextPassIfDue(now: now, bandwidthBytesPerSec: Double(connection.kbps) * 125, inFlightCount: 0) else { break }
                let budget = VideoEncoder.EncodeRateBudget.sharpening(bitrateKbps: pass.targetBitrateKbps, maxFrameBytes: pass.maxFrameBytes)
                results.append(link.show(buffer, after: 0.2, budget: budget))
                sharpener.markPassEncoded(pass, encodedBytes: link.lastFrameBytes, now: now)
            }
        }
        return results.joined(separator: " → ")
    }
}

/// One encoder and one decoder with nothing in between.
private final class EncodedLink: @unchecked Sendable {
    private let encoder = VideoEncoder()
    private let decoder = VideoDecoder()
    private let decodedFrames = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var encoded: EncodedVideoFrame?
    private var decoded: CVPixelBuffer?
    private var clock: TimeInterval = 1
    private(set) var lastFrameBytes = 0

    init?(width: Int, height: Int, fps: Int, kbps: Int) {
        decoder.setOutputHandler { [weak self] picture, _ in
            guard let self else { return }
            self.lock.withLock { self.decoded = picture }
            self.decodedFrames.signal()
        }
        do {
            try encoder.configure(width: width, height: height, fps: fps, codec: .hevc, bitrateKbps: kbps) { [weak self] frame, _, _, _, _ in
                guard let self else { return }
                self.lock.withLock { self.encoded = frame }
            }
        } catch {
            return nil
        }
    }

    deinit {
        encoder.invalidate()
        decoder.invalidateSync()
    }

    /// Sends one frame `seconds` after the previous one and describes what arrived.
    func show(_ screen: CVPixelBuffer, after seconds: TimeInterval, budget: VideoEncoder.EncodeRateBudget? = nil) -> String {
        clock += seconds
        lock.withLock { encoded = nil }
        encoder.encode(
            pixelBuffer: screen,
            presentationTimeStamp: CMTime(seconds: clock, preferredTimescale: 1_000_000),
            rateBudget: budget
        )
        encoder.flush()
        guard let frame = lock.withLock({ encoded }) else {
            lastFrameBytes = 0
            return "버려짐"
        }
        lastFrameBytes = frame.payload.count
        decoder.decode(frame, reassemblyMs: 0, completedAt: 0)
        guard decodedFrames.wait(timeout: .now() + 2) == .success, let picture = lock.withLock({ decoded }) else {
            return "\(frame.payload.count / 1_000)KB 디코딩 실패"
        }
        return String(format: "%dKB %.1fdB", frame.payload.count / 1_000, Self.textFidelity(of: picture, comparedTo: screen))
    }

    /// Signal-to-noise ratio of the brightness, only where the original has the edges of letters.
    private static func textFidelity(of picture: CVPixelBuffer, comparedTo original: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        CVPixelBufferLockBaseAddress(original, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(picture, .readOnly)
            CVPixelBufferUnlockBaseAddress(original, .readOnly)
        }
        guard let a = CVPixelBufferGetBaseAddressOfPlane(picture, 0)?.assumingMemoryBound(to: UInt8.self),
              let b = CVPixelBufferGetBaseAddressOfPlane(original, 0)?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        let strideA = CVPixelBufferGetBytesPerRowOfPlane(picture, 0), strideB = CVPixelBufferGetBytesPerRowOfPlane(original, 0)
        let width = min(CVPixelBufferGetWidth(picture), CVPixelBufferGetWidth(original))
        let height = min(CVPixelBufferGetHeight(picture), CVPixelBufferGetHeight(original))
        var squares = 0, count = 0
        for y in 0..<height {
            let rowA = a + y * strideA, rowB = b + y * strideB
            for x in 1..<(width - 1) where abs(Int(rowB[x + 1]) - Int(rowB[x - 1])) > 12 {
                let difference = Int(rowA[x]) - Int(rowB[x])
                squares += difference * difference
                count += 1
            }
        }
        guard count > 0, squares > 0 else { return 99 }
        return 10 * log10(255 * 255 * Double(count) / Double(squares))
    }
}

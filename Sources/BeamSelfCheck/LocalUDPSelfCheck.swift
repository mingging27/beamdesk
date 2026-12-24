import Foundation
import CoreVideo
import CoreMedia
import CoreGraphics
import CoreText
import VideoToolbox
import CryptoKit
import Darwin
@preconcurrency import BeamCore
import BeamMedia
import BeamHostKit

/// Self-contained Mac-local end-to-end verification harness (`BeamHost --self-check [--duration 60]`).
/// Runs WITHOUT Screen Recording permission using the EXACT same `ScreenCaptureEngine` + `VideoEncoder`
/// + `InFlightFrameController` + `CodingQualityController` + `OrderedVideoSendQueue` + `PipelineRestartCoalescer`
/// + `StaticScreenSharpener` + `LatestFrameAnnouncer` production pipeline code as the app:
/// 1. Real `VideoEncoder` emits zero spontaneous periodic keyframes over 300 frames.
/// 2. Real `VideoEncoder` sharpening pass sizes remain intact even when normal bitrate updates follow immediately.
/// 3. Stress check: 200x live bitrate/fps changes + 20x resolution restarts (each < 1.0s to new frame)
///    + 1s static pause verifying `inFlightCount == 0`.
/// 4. Impaired 60s real UDP check: RTT 80ms, 1% packet loss, 8Mbps limit -> display FPS, max stall (<= 500ms), p95 latency.
/// 5. Clean 60s real UDP check (2360x1534): continuous 60fps encode p50 <= 17ms, display FPS, max stall, p95 latency.
public enum LocalUDPSelfCheck {
    private static let widthA = 2360
    private static let heightA = 1534
    private static let widthB = 1920
    private static let heightB = 1248

    public static func run(durationSeconds: Double = 60.0) -> Int32 {
        setbuf(stdout, nil)
        setbuf(stderr, nil)
        print("============================================================")
        print("BeamDesk Mac-Local End-to-End Self-Check (Shared App Pipeline)")
        print("Resolution: \(widthA)x\(heightA) / \(widthB)x\(heightB) | Loop Duration: \(String(format: "%.1f", durationSeconds))s")
        print("============================================================")

        guard let canvasA = SyntheticCodeCanvas(width: widthA, visibleHeight: heightA, scrollSpan: heightA),
              let canvasB = SyntheticCodeCanvas(width: widthB, visibleHeight: heightB, scrollSpan: heightB) else {
            fputs("[FAIL] 합성 코드 캔버스 생성 실패\n", stderr)
            return 1
        }

        if !runPeriodicKeyframeCheck(canvas: canvasA) { return 2 }
        if !runSharpeningRestoreCheck(canvas: canvasA) { return 3 }
        reportSlowLinkSharpening(canvas: canvasA)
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

    // MARK: - Check 1: Zero Spontaneous Periodic Keyframes on Real VideoEncoder

    private static func runPeriodicKeyframeCheck(canvas: SyntheticCodeCanvas) -> Bool {
        let lock = NSLock()
        final class PeriodicState: @unchecked Sendable {
            var keyframeIDs: [UInt32] = []
            var totalEncoded = 0
        }
        let pState = PeriodicState()
        let encoder = VideoEncoder()
        do {
            try encoder.configure(width: widthA, height: heightA, fps: 60, codec: .hevc, bitrateKbps: 12_000) { frame, _, _, _, _ in
                lock.withLock {
                    pState.totalEncoded += 1
                    if frame.isKeyframe { pState.keyframeIDs.append(frame.frameID) }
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
            encoder.encode(pixelBuffer: pb, presentationTimeStamp: CMTime(value: CMTimeValue(i * 16_667), timescale: 1_000_000))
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

    private static func runSharpeningRestoreCheck(canvas: SyntheticCodeCanvas) -> Bool {
        func measure(mode: String) -> [Int]? {
            let lock = NSLock()
            final class Box: @unchecked Sendable { var sizes: [Int] = [] }
            let box = Box()
            let encoder = VideoEncoder()
            do {
                try encoder.configure(width: widthA, height: heightA, fps: 60, codec: .hevc, bitrateKbps: 1_500) { frame, _, _, _, _ in
                    lock.withLock { box.sizes.append(frame.payload.count) }
                }
            } catch {
                fputs("[FAIL] [Check 2] VideoEncoder.configure(\(mode)) 실패: \(error)\n", stderr)
                return nil
            }
            guard let pb = canvas.makePixelBuffer() else { return nil }

            for i in 0..<15 {
                canvas.fillFrame(into: pb, scrollY: (i * 12) % heightA)
                encoder.encode(pixelBuffer: pb, presentationTimeStamp: CMTime(value: CMTimeValue(i * 33_333), timescale: 1_000_000))
            }
            encoder.flush()
            let preCount = lock.withLock { box.sizes.count }

            canvas.fillFrame(into: pb, scrollY: (14 * 12) % heightA)
            for p in 0..<3 {
                let pts = CMTime(value: CMTimeValue((15 + p) * 100_000), timescale: 1_000_000)
                encoder.encode(
                    pixelBuffer: pb,
                    presentationTimeStamp: pts,
                    rateBudget: .sharpening(bitrateKbps: 12_000, maxFrameBytes: 100_000)
                )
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

    /// Prints how large the real encoder makes sharpening frames on a 3 Mbps connection. Not judged, because it depends
    /// on the chip; about 49 KB (0.13 s) or less from the second frame on is what the sharpener aims for.
    private static func reportSlowLinkSharpening(canvas: SyntheticCodeCanvas) {
        final class Sizes: @unchecked Sendable {
            let lock = NSLock()
            var all: [Int] = []
        }
        let sizes = Sizes()
        let encoder = VideoEncoder()
        let sharpener = StaticScreenSharpener()
        guard let buffer = canvas.makePixelBuffer(),
              (try? encoder.configure(width: widthA, height: heightA, fps: 15, codec: .hevc, bitrateKbps: 3_000) { _, _, _, _, _ in }) != nil else {
            print("[Check 2: Sharpening at 3 Mbps] 측정 못 함")
            return
        }
        var now: TimeInterval = 0
        for cycle in 0..<2 {
            for step in 0..<15 {
                now += 1.0 / 15
                canvas.fillFrame(into: buffer, scrollY: ((cycle * 15 + step) * 24) % heightA)
                encoder.encode(pixelBuffer: buffer, presentationTimeStamp: CMTime(seconds: now, preferredTimescale: 1_000_000))
            }
            encoder.flush()
            sharpener.onScreenChanged(now: now, dirtyAreaRatio: 1)
            for _ in 0..<3 {
                now += 0.25
                guard let pass = sharpener.nextPassIfDue(now: now, bandwidthBytesPerSec: 375_000, inFlightCount: 0) else { continue }
                let passTime = now
                encoder.encode(
                    pixelBuffer: buffer,
                    presentationTimeStamp: CMTime(seconds: now, preferredTimescale: 1_000_000),
                    rateBudget: .sharpening(bitrateKbps: pass.targetBitrateKbps, maxFrameBytes: pass.maxFrameBytes),
                    onEncoded: { bytes in
                        sizes.lock.withLock { sizes.all.append(bytes) }
                        sharpener.markPassEncoded(pass, encodedBytes: bytes, now: passTime)
                    }
                )
                encoder.flush()
            }
        }
        encoder.invalidate()
        print("[Check 2: Sharpening at 3 Mbps] \(sizes.lock.withLock { sizes.all }) B (목표: 두 번째부터 49000 이하)")
    }

    // MARK: - Check 3: 200x Bitrate/FPS Changes + 20x Resolution Restarts + 1s Static Drain to inFlight == 0

    private static func runDynamicReconfigureAndRestartStressCheck(
        canvasA: SyntheticCodeCanvas,
        canvasB: SyntheticCodeCanvas
    ) -> Bool {
        print("[Check 3] Starting 200x bitrate/fps + 20x resolution restart stress + 1s static drain check...")

        guard let pair = makeLoopbackPair() else {
            fputs("[FAIL] [Check 3] E2EE/UDP 초기화 실패\n", stderr)
            return false
        }
        defer {
            pair.hostSock.close()
            pair.clientSock.close()
        }

        let clientRxQueue = DispatchQueue(label: "com.beamdesk.selfcheck.stress.rx", qos: .userInteractive)
        let hostRxQueue = DispatchQueue(label: "com.beamdesk.selfcheck.stress.hostrx", qos: .userInteractive)
        let feedQueue = DispatchQueue(label: "com.beamdesk.selfcheck.stress.feed", qos: .userInteractive)

        let captureEngine = ScreenCaptureEngine()
        let hostPipeline = HostStreamPipeline(queueLabel: "com.beamdesk.selfcheck.stress.tx", nativeLongEdge: widthA)
        let clientReceiver = ClientStreamReceiver(maxBufferedFrames: 24)

        let stateLock = NSLock()
        final class StressState: @unchecked Sendable {
            var stopFlag = false
            var pausedCapture = false
            var activeUseB = false
            var frameIdx = 0
            var totalDecoded = 0
            var lastDecodedSize: (Int, Int) = (0, 0)
            var lastDecodedFrameID: UInt32 = 0
            var poolA: [CVPixelBuffer] = []
            var poolB: [CVPixelBuffer] = []
        }
        let st = StressState()
        for _ in 0..<4 {
            if let a = canvasA.makePixelBuffer() { st.poolA.append(a) }
            if let b = canvasB.makePixelBuffer() { st.poolB.append(b) }
        }
        guard st.poolA.count == 4 && st.poolB.count == 4 else {
            fputs("[FAIL] [Check 3] CVPixelBuffer 풀 생성 실패\n", stderr)
            return false
        }

        hostPipeline.canTransmit = { !st.stopFlag }
        hostPipeline.sessionProvider = { pair.hostE2EE }
        hostPipeline.sendEncryptedUDP = { packet in
            pair.hostSock.send(packet.encode(), toPort: pair.clientSock.port)
        }
        hostPipeline.onDrainPendingSlot = {
            captureEngine.drainPendingSlotIfReady()
        }

        clientReceiver.sessionProvider = { pair.clientE2EE }
        clientReceiver.sendEncryptedUDP = { packet in
            pair.clientSock.send(packet.encode(), toPort: pair.hostSock.port)
        }
        clientReceiver.onRequestKeyframe = {
            captureEngine.requestKeyframe()
        }
        clientReceiver.onDecodedFrame = { _, meta in
            stateLock.withLock {
                st.totalDecoded += 1
                st.lastDecodedFrameID = meta.frameID
                st.lastDecodedSize = (meta.width, meta.height)
            }
            clientReceiver.markFramePresented(frameID: meta.frameID, hostTimestampUs: meta.hostTimestampUs)
        }

        let clientRead = DispatchSource.makeReadSource(fileDescriptor: pair.clientSock.fd, queue: clientRxQueue)
        clientRead.setEventHandler {
            while let datagram = pair.clientSock.receiveOne() {
                guard let outer = OuterPacket.decode(datagram), outer.type == .encryptedMedia else { continue }
                clientReceiver.ingestEncryptedMedia(outer.payload)
            }
        }
        clientRead.resume()

        let hostRead = DispatchSource.makeReadSource(fileDescriptor: pair.hostSock.fd, queue: hostRxQueue)
        hostRead.setEventHandler {
            while let datagram = pair.hostSock.receiveOne() {
                guard let outer = OuterPacket.decode(datagram),
                      outer.type == .encryptedMedia,
                      let plain = try? pair.hostE2EE.decryptMedia(outer.payload),
                      let first = plain.first,
                      InnerPayloadType(rawValue: first) == .frameAck,
                      let ack = FrameAckPacket.decodeInner(plain) else { continue }
                _ = hostPipeline.handleFrameAck(ack, adaptiveEnabled: false)
            }
        }
        hostRead.resume()

        let startSyntheticSync: (Int, Int, Int, Int) -> Bool = { w, h, fps, kbps in
            let sem = DispatchSemaphore(value: 0)
            var ok = false
            Task {
                do {
                    var cfg = StreamConfig.codingDefault()
                    cfg.fps = fps
                    cfg.targetBitrateKbps = kbps
                    try await captureEngine.startSynthetic(
                        config: cfg,
                        width: w,
                        height: h,
                        hooks: CaptureHooks(
                            flowController: hostPipeline.flowController,
                            isSendingKeyframe: { hostPipeline.isSendingKeyframe() },
                            keyframeBudgetBytes: { hostPipeline.keyframeBudgetBytes() },
                            onVideoFrame: { frame, encodeMs in
                                hostPipeline.submitEncodedFrame(frame, encodeMs: encodeMs)
                            }
                        )
                    )
                    ok = true
                } catch {
                    fputs("[FAIL] [Check 3] startSynthetic(\(w)x\(h)) 실패: \(error)\n", stderr)
                }
                sem.signal()
            }
            sem.wait()
            return ok
        }

        guard startSyntheticSync(widthA, heightA, 60, 12_000) else { return false }

        // Continuous 60fps synthetic feeder
        let feedTimer = DispatchSource.makeTimerSource(queue: feedQueue)
        feedTimer.schedule(deadline: .now(), repeating: .microseconds(16_667), leeway: .microseconds(500))
        feedTimer.setEventHandler {
            let (paused, useB, idx) = stateLock.withLock { () -> (Bool, Bool, Int) in
                if st.pausedCapture || st.stopFlag { return (true, st.activeUseB, st.frameIdx) }
                st.frameIdx += 1
                return (false, st.activeUseB, st.frameIdx)
            }
            guard !paused else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let pts = CMTime(value: CMTimeValue((now * 1_000_000.0).rounded()), timescale: 1_000_000)
            if useB {
                let pb = st.poolB[idx % st.poolB.count]
                canvasB.fillFrame(into: pb, scrollY: (idx * 8) % heightB)
                captureEngine.ingestSyntheticFrame(pixelBuffer: pb, pts: pts, dirtyAreaRatio: 1.0, capturedAt: now)
            } else {
                let pb = st.poolA[idx % st.poolA.count]
                canvasA.fillFrame(into: pb, scrollY: (idx * 8) % heightA)
                captureEngine.ingestSyntheticFrame(pixelBuffer: pb, pts: pts, dirtyAreaRatio: 1.0, capturedAt: now)
            }
        }
        feedTimer.resume()

        // 0.1s client periodic maintenance (ACK retransmit, stall polling, keyframe retry)
        let ackTimer = DispatchSource.makeTimerSource(queue: clientRxQueue)
        ackTimer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        ackTimer.setEventHandler {
            clientReceiver.pollPeriodicMaintenance()
        }
        ackTimer.resume()

        // Phase 3A: 200x live bitrate & fps changes during active 60fps streaming
        let bitrates = [2_000, 4_000, 6_000, 8_000, 10_000, 12_000]
        let fpsList = [20, 30, 45, 60]
        for i in 0..<200 {
            captureEngine.updateBitrate(kbps: bitrates[i % bitrates.count])
            captureEngine.updateFPS(fpsList[i % fpsList.count])
            Thread.sleep(forTimeInterval: 0.005)
        }
        captureEngine.updateBitrate(kbps: 12_000)
        captureEngine.updateFPS(60)
        Thread.sleep(forTimeInterval: 0.15)
        let decodedAfter200 = stateLock.withLock { st.totalDecoded }

        // Phase 3B: 20x full resolution restarts (2360x1534 <-> 1920x1248); each MUST emit a decoded frame of new size within 1.0s!
        var maxRestartRecoveryMs: Double = 0
        var restartFailures = 0
        for r in 1...20 {
            let useB = (r % 2 == 1)
            let targetW = useB ? widthB : widthA
            let targetH = useB ? heightB : heightA
            let prevFrameID = stateLock.withLock { () -> UInt32 in
                st.activeUseB = useB
                return st.lastDecodedFrameID
            }
            let restartStart = ProcessInfo.processInfo.systemUptime
            guard startSyntheticSync(targetW, targetH, 60, 12_000) else {
                restartFailures += 1
                break
            }

            var recoveredMs: Double? = nil
            while (ProcessInfo.processInfo.systemUptime - restartStart) < 1.0 {
                let (fid, sz) = stateLock.withLock { (st.lastDecodedFrameID, st.lastDecodedSize) }
                if fid > prevFrameID && sz.0 == targetW && sz.1 == targetH {
                    recoveredMs = (ProcessInfo.processInfo.systemUptime - restartStart) * 1_000.0
                    break
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
            if let ms = recoveredMs {
                maxRestartRecoveryMs = max(maxRestartRecoveryMs, ms)
            } else {
                fputs("[FAIL] [Check 3] 재시작 #\(r) (\(targetW)x\(targetH)) 후 1초 안에 새 화면이 나오지 않음!\n", stderr)
                restartFailures += 1
                break
            }
        }

        // Phase 3C: Stop captures for 1.0s after restarts finish -> verify `inFlightCount == 0`!
        stateLock.withLock { st.pausedCapture = true }
        Thread.sleep(forTimeInterval: 1.0)
        let inFlightAfter1sStatic = hostPipeline.inFlightCount

        // Cleanup
        st.stopFlag = true
        feedTimer.cancel()
        ackTimer.cancel()
        clientRead.cancel()
        hostRead.cancel()
        hostPipeline.resetSendQueue()
        let stopSem = DispatchSemaphore(value: 0)
        Task { await captureEngine.stop(); stopSem.signal() }
        stopSem.wait()
        clientReceiver.invalidateSync()

        print(String(format: "[Check 3: 200x Live Updates + 20x Restarts + 1s Static] decodedAfter200=%d, restartFailures=%d, maxRestartRecovery=%.1f ms, inFlightAfter1sStatic=%d",
                     decodedAfter200, restartFailures, maxRestartRecoveryMs, inFlightAfter1sStatic))

        let passed = (decodedAfter200 > 0) && (restartFailures == 0) && (maxRestartRecoveryMs < 1_000.0) && (inFlightAfter1sStatic == 0)
        if !passed {
            fputs("[FAIL] [Check 3] 동적 변경/재시작/정지 후 전송 중 0 기준 미달!\n", stderr)
        }
        return passed
    }

    // MARK: - Shared App-Pipeline Local UDP E2E Check (Clean & Impaired 80ms / 1% Loss / 8 Mbps)

    private struct LinkImpairment {
        let bandwidthMbps: Double
        let oneWayDelaySeconds: TimeInterval
        let packetLossRate: Double
    }

    private static func runSharedPipelineUDPLoop(
        label: String,
        canvas: SyntheticCodeCanvas,
        durationSeconds: Double,
        impairment: LinkImpairment?,
        maxAllowedStallMs: Double,
        requireSingleKeyframe: Bool,
        maxAllowedEncodeP50Ms: Double,
        minRequiredFPS: Double,
        maxAllowedP95Ms: Double
    ) -> Bool {
        guard let pair = makeLoopbackPair() else {
            fputs("[FAIL] [\(label)] E2EE/UDP 초기화 실패\n", stderr)
            return false
        }
        defer {
            pair.hostSock.close()
            pair.clientSock.close()
        }

        let clientRxQueue = DispatchQueue(label: "com.beamdesk.selfcheck.loop.rx", qos: .userInteractive)
        let hostRxQueue = DispatchQueue(label: "com.beamdesk.selfcheck.loop.hostrx", qos: .userInteractive)
        let feedQueue = DispatchQueue(label: "com.beamdesk.selfcheck.loop.feed", qos: .userInteractive)
        let sweepQueue = DispatchQueue(label: "com.beamdesk.selfcheck.loop.sweep", qos: .utility)

        let captureEngine = ScreenCaptureEngine()
        let hostPipeline = HostStreamPipeline(
            queueLabel: "com.beamdesk.selfcheck.loop.tx",
            initialFPS: 60,
            initialBitrateKbps: 12_000,
            maxBitrateKbps: 12_000,
            nativeLongEdge: widthA,
            fecEnabled: true
        )
        let clientReceiver = ClientStreamReceiver(maxBufferedFrames: 24)

        let hostToClientShaper: RealtimeUDPShaper? = impairment.map {
            RealtimeUDPShaper(
                label: "downlink",
                bandwidthMbps: $0.bandwidthMbps,
                oneWayDelaySeconds: $0.oneWayDelaySeconds,
                lossRate: $0.packetLossRate,
                seed: 0x41B3_2026_01
            ) { data in pair.hostSock.send(data, toPort: pair.clientSock.port) }
        }
        let clientToHostShaper: RealtimeUDPShaper? = impairment.map {
            RealtimeUDPShaper(
                label: "uplink",
                bandwidthMbps: $0.bandwidthMbps,
                oneWayDelaySeconds: $0.oneWayDelaySeconds,
                lossRate: $0.packetLossRate,
                seed: 0x41B3_2026_02
            ) { data in pair.clientSock.send(data, toPort: pair.hostSock.port) }
        }

        let sendDownlink: @Sendable (Data) -> Void = { data in
            if let shaper = hostToClientShaper {
                shaper.send(data)
            } else {
                pair.hostSock.send(data, toPort: pair.clientSock.port)
            }
        }
        let sendUplink: @Sendable (Data) -> Void = { data in
            if let shaper = clientToHostShaper {
                shaper.send(data)
            } else {
                pair.clientSock.send(data, toPort: pair.hostSock.port)
            }
        }
        let sendReliableControlKeyframeReq: @Sendable () -> Void = {
            let delay = impairment?.oneWayDelaySeconds ?? 0
            if delay > 0 {
                sweepQueue.asyncAfter(deadline: .now() + delay) {
                    captureEngine.requestKeyframe()
                }
            } else {
                captureEngine.requestKeyframe()
            }
        }

        let statsLock = NSLock()
        final class LoopState: @unchecked Sendable {
            var captureTimesByFrameID: [UInt32: TimeInterval] = [:]
            var encodeMsList: [Double] = []
            var decodeMsList: [Double] = []
            var e2eLatencyMsList: [Double] = []
            var presentedTimestamps: [TimeInterval] = []
            var totalCaptures = 0
            var totalEncoded = 0
            var totalKeyframes = 0
            var totalDecoded = 0
            var totalDecodeErrors = 0
            var bufferPool: [CVPixelBuffer] = []
            var frameIdx = 0
            var stopFlag = false
        }
        let st = LoopState()
        for _ in 0..<8 {
            if let pb = canvas.makePixelBuffer() { st.bufferPool.append(pb) }
        }
        guard st.bufferPool.count == 8 else { return false }

        // Wire REAL `HostStreamPipeline`
        hostPipeline.canTransmit = { !st.stopFlag }
        hostPipeline.sessionProvider = { pair.hostE2EE }
        hostPipeline.sendEncryptedUDP = { packet in
            sendDownlink(packet.encode())
        }
        hostPipeline.onDrainPendingSlot = {
            captureEngine.drainPendingSlotIfReady()
        }
        hostPipeline.onApplyQualityDecision = { dec in
            if dec.fpsChanged { captureEngine.updateFPS(dec.targetFPS) }
            if dec.bitrateChanged { captureEngine.updateBitrate(kbps: dec.targetBitrateKbps) }
        }
        hostPipeline.onRequestRecoveryKeyframe = {
            captureEngine.sendRecoveryKeyframe()
        }

        // Start REAL `ScreenCaptureEngine` pipeline
        let initSem = DispatchSemaphore(value: 0)
        var initOK = false
        Task {
            do {
                let cfg = StreamConfig.codingDefault()
                try await captureEngine.startSynthetic(
                    config: cfg,
                    width: widthA,
                    height: heightA,
                    hooks: CaptureHooks(
                        flowController: hostPipeline.flowController,
                        sharpener: hostPipeline.sharpener,
                        isSendingKeyframe: { hostPipeline.isSendingKeyframe() },
                        keyframeBudgetBytes: { hostPipeline.keyframeBudgetBytes() },
                        onVideoFrame: { frame, encodeMs in
                            let submitTimeSec = Double(frame.timestampUs) / 1_000_000.0
                            statsLock.withLock {
                                st.totalEncoded += 1
                                if frame.isKeyframe { st.totalKeyframes += 1 }
                                st.encodeMsList.append(encodeMs)
                                st.captureTimesByFrameID[frame.frameID] = submitTimeSec
                                if st.captureTimesByFrameID.count > 256 {
                                    let cutoff = frame.frameID > 128 ? frame.frameID - 128 : 0
                                    st.captureTimesByFrameID = st.captureTimesByFrameID.filter { $0.key >= cutoff }
                                }
                            }
                            hostPipeline.submitEncodedFrame(frame, encodeMs: encodeMs)
                        }
                    )
                )
                initOK = true
            } catch {
                fputs("[FAIL] [\(label)] startSynthetic 실패: \(error)\n", stderr)
            }
            initSem.signal()
        }
        initSem.wait()
        guard initOK else { return false }

        // Wire REAL `ClientStreamReceiver` + REAL `BeamMedia.VideoDecoder`
        clientReceiver.sessionProvider = { pair.clientE2EE }
        clientReceiver.sendEncryptedUDP = { packet in
            sendUplink(packet.encode())
        }
        clientReceiver.onRequestKeyframe = sendReliableControlKeyframeReq
        clientReceiver.onDecodeError = {
            statsLock.withLock { st.totalDecodeErrors += 1 }
        }
        clientReceiver.onDecodedFrame = { _, meta in
            let presentedNowNs = DispatchTime.now().uptimeNanoseconds
            let presentedAt = ProcessInfo.processInfo.systemUptime
            statsLock.withLock {
                st.totalDecoded += 1
                st.decodeMsList.append(meta.decodeMs)
                st.presentedTimestamps.append(presentedAt)
                if let submitSec = st.captureTimesByFrameID.removeValue(forKey: meta.frameID) {
                    let presentedSec = Double(presentedNowNs) / 1_000_000_000.0
                    st.e2eLatencyMsList.append(max(0, (presentedSec - submitSec) * 1_000.0))
                }
            }
            clientReceiver.markFramePresented(frameID: meta.frameID, hostTimestampUs: meta.hostTimestampUs)
        }

        // Client UDP RX
        let clientRead = DispatchSource.makeReadSource(fileDescriptor: pair.clientSock.fd, queue: clientRxQueue)
        clientRead.setEventHandler {
            while let datagram = pair.clientSock.receiveOne() {
                guard let outer = OuterPacket.decode(datagram), outer.type == .encryptedMedia else { continue }
                clientReceiver.ingestEncryptedMedia(outer.payload)
            }
        }
        clientRead.resume()

        // Host UDP RX
        let hostRead = DispatchSource.makeReadSource(fileDescriptor: pair.hostSock.fd, queue: hostRxQueue)
        hostRead.setEventHandler {
            while let datagram = pair.hostSock.receiveOne() {
                guard let outer = OuterPacket.decode(datagram),
                      outer.type == .encryptedMedia,
                      let plain = try? pair.hostE2EE.decryptMedia(outer.payload),
                      let first = plain.first,
                      InnerPayloadType(rawValue: first) == .frameAck,
                      let ack = FrameAckPacket.decodeInner(plain) else { continue }
                let now = ProcessInfo.processInfo.systemUptime
                let (loss1s, samples1s) = clientReceiver.recentLossStats(now: now)
                _ = hostPipeline.handleFrameAck(
                    ack,
                    adaptiveEnabled: true,
                    lossRateOverride: loss1s,
                    lossSampleCountOverride: samples1s,
                    now: now
                )
            }
        }
        hostRead.resume()

        // Host 50ms sweep timer (LatestFrameNotice + ACK-stall recovery)
        let hostSweep = DispatchSource.makeTimerSource(queue: sweepQueue)
        hostSweep.schedule(deadline: .now() + 0.05, repeating: 0.05)
        hostSweep.setEventHandler {
            guard !st.stopFlag else { return }
            hostPipeline.tickMaintenance(
                adaptiveEnabled: true,
                enableSharpening: false
            )
        }
        hostSweep.resume()

        // Client 0.1s timer (ACK retransmit + stall poll + 0.25s keyframe retry)
        let clientTimer = DispatchSource.makeTimerSource(queue: clientRxQueue)
        clientTimer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        clientTimer.setEventHandler {
            guard !st.stopFlag else { return }
            clientReceiver.pollPeriodicMaintenance()
        }
        clientTimer.resume()

        // Synthetic 60fps scrolling capture generator respecting current CodingQualityController FPS
        let startTime = ProcessInfo.processInfo.systemUptime
        let endTime = startTime + durationSeconds
        let doneSem = DispatchSemaphore(value: 0)
        var nextCaptureDue = startTime

        let feedTimer = DispatchSource.makeTimerSource(queue: feedQueue)
        feedTimer.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .microseconds(500))
        feedTimer.setEventHandler {
            let now = ProcessInfo.processInfo.systemUptime
            if now >= endTime {
                feedTimer.cancel()
                doneSem.signal()
                return
            }
            guard now >= nextCaptureDue else { return }
            let interval = 1.0 / Double(max(StreamLimits.minFPS, hostPipeline.qualityController.currentFPS))
            nextCaptureDue = max(now, nextCaptureDue + interval)

            let idx = st.frameIdx
            st.frameIdx += 1
            statsLock.withLock { st.totalCaptures += 1 }
            let pb = st.bufferPool[idx % st.bufferPool.count]
            canvas.fillFrame(into: pb, scrollY: (idx * 8) % heightA)
            let pts = CMTime(value: CMTimeValue((now * 1_000_000.0).rounded()), timescale: 1_000_000)
            captureEngine.ingestSyntheticFrame(pixelBuffer: pb, pts: pts, dirtyAreaRatio: 1.0, capturedAt: now)
        }
        feedTimer.resume()

        doneSem.wait()
        Thread.sleep(forTimeInterval: 0.30)

        st.stopFlag = true
        hostSweep.cancel()
        clientTimer.cancel()
        clientRead.cancel()
        hostRead.cancel()
        hostToClientShaper?.stop()
        clientToHostShaper?.stop()
        hostPipeline.resetSendQueue()
        let stopSem = DispatchSemaphore(value: 0)
        Task { await captureEngine.stop(); stopSem.signal() }
        stopSem.wait()
        clientReceiver.invalidateSync()

        let actualDuration = max(0.1, ProcessInfo.processInfo.systemUptime - startTime - 0.30)
        let (caps, encs, keys, decs, decErrs, encList, decList, latList, tsList) = statsLock.withLock {
            (st.totalCaptures, st.totalEncoded, st.totalKeyframes, st.totalDecoded, st.totalDecodeErrors, st.encodeMsList, st.decodeMsList, st.e2eLatencyMsList, st.presentedTimestamps)
        }
        let displayFPS = Double(decs) / actualDuration
        let sortedLat = latList.sorted()
        let latP50 = LatencyMetricsTracker.percentile(sorted: sortedLat, p: 0.50)
        let latP95 = LatencyMetricsTracker.percentile(sorted: sortedLat, p: 0.95)
        let latMax = sortedLat.last ?? 0
        let sortedEnc = encList.sorted()
        let encP50 = LatencyMetricsTracker.percentile(sorted: sortedEnc, p: 0.50)
        let encP95 = LatencyMetricsTracker.percentile(sorted: sortedEnc, p: 0.95)
        let sortedDec = decList.sorted()
        let decP50 = LatencyMetricsTracker.percentile(sorted: sortedDec, p: 0.50)
        let decP95 = LatencyMetricsTracker.percentile(sorted: sortedDec, p: 0.95)

        var maxStallMs: Double = 0
        var stallsOver500ms = 0
        var stallsOver300ms = 0
        if tsList.count >= 2 {
            for i in 1..<tsList.count {
                let gapMs = (tsList[i] - tsList[i - 1]) * 1_000.0
                if gapMs > maxStallMs { maxStallMs = gapMs }
                if gapMs >= 500.0 { stallsOver500ms += 1 }
                if gapMs >= 300.0 { stallsOver300ms += 1 }
            }
        }

        print("------------------------------------------------------------")
        print("[\(label)]")
        print(String(format: "  표시 FPS       : %.2f fps (%d/%d frames decoded, captures=%d)", displayFPS, decs, encs, caps))
        print(String(format: "  최대 멈춤      : %.2f ms (>=300ms: %d회, >=500ms: %d회)", maxStallMs, stallsOver300ms, stallsOver500ms))
        print(String(format: "  종단 지연      : p50=%.2f ms | p95=%.2f ms | max=%.2f ms", latP50, latP95, latMax))
        print(String(format: "  인코딩 시간    : p50=%.2f ms | p95=%.2f ms (keyframes=%d)", encP50, encP95, keys))
        print(String(format: "  디코딩 시간    : p50=%.2f ms | p95=%.2f ms (decodeErrors=%d)", decP50, decP95, decErrs))
        print(String(format: "  재조립/화질    : fecRecovered=%d, dropped=%d | final=%dfps / %dkbps / %dpx",
                     clientReceiver.totalFECRecoveries, clientReceiver.totalFramesDropped,
                     hostPipeline.qualityController.currentFPS, hostPipeline.qualityController.currentBitrateKbps, hostPipeline.qualityController.currentLongEdge))
        print("------------------------------------------------------------")

        var passed = (decs > 0)
            && (displayFPS >= minRequiredFPS)
            && (maxStallMs <= maxAllowedStallMs)
            && (latP95 <= maxAllowedP95Ms)
            && (encP50 <= maxAllowedEncodeP50Ms)
            && (decErrs == 0)
        if requireSingleKeyframe {
            passed = passed && (keys == 1)
        }
        if !passed {
            fputs("[FAIL] [\(label)] 기준 미달! (maxStall=\(String(format: "%.2f", maxStallMs))ms / limit=\(maxAllowedStallMs)ms, encP50=\(String(format: "%.2f", encP50))ms / limit=\(maxAllowedEncodeP50Ms)ms, fps=\(String(format: "%.2f", displayFPS)), latP95=\(String(format: "%.2f", latP95))ms)\n", stderr)
        }
        return passed
    }

    private struct LoopbackPair {
        let hostE2EE: E2EESession
        let clientE2EE: E2EESession
        let hostSock: LocalUDPSocket
        let clientSock: LocalUDPSocket
    }

    private static func makeLoopbackPair() -> LoopbackPair? {
        let hostPriv = Curve25519.KeyAgreement.PrivateKey()
        let clientPriv = Curve25519.KeyAgreement.PrivateKey()
        guard let hostSecret = try? hostPriv.sharedSecretFromKeyAgreement(with: clientPriv.publicKey),
              let clientSecret = try? clientPriv.sharedSecretFromKeyAgreement(with: hostPriv.publicKey),
              let hostSock = LocalUDPSocket.createBoundLoopback(),
              let clientSock = LocalUDPSocket.createBoundLoopback() else {
            return nil
        }
        let salt = Data("beamdesk-local-selfcheck".utf8)
        return LoopbackPair(
            hostE2EE: E2EESession(role: .host, sharedSecret: hostSecret, transcriptSalt: salt),
            clientE2EE: E2EESession(role: .client, sharedSecret: clientSecret, transcriptSalt: salt),
            hostSock: hostSock,
            clientSock: clientSock
        )
    }
}

// MARK: - Real-Time Bandwidth + One-Way Latency + Packet-Loss UDP Shaper

private final class RealtimeUDPShaper: @unchecked Sendable {
    private let queue: DispatchQueue
    private let bandwidthBps: Double
    private let oneWayDelaySeconds: TimeInterval
    private let lossRate: Double
    private var rngState: UInt64
    private let deliver: @Sendable (Data) -> Void

    private var serializerBusyUntil: TimeInterval = 0
    private var pending: [(deliverAt: TimeInterval, data: Data)] = []
    private var head: Int = 0
    private var timer: DispatchSourceTimer?
    private var stopped = false

    init(
        label: String,
        bandwidthMbps: Double,
        oneWayDelaySeconds: TimeInterval,
        lossRate: Double,
        seed: UInt64,
        deliver: @escaping @Sendable (Data) -> Void
    ) {
        self.queue = DispatchQueue(label: "com.beamdesk.selfcheck.shaper.\(label)", qos: .userInteractive)
        self.bandwidthBps = max(100_000.0, bandwidthMbps * 1_000_000.0 / 8.0)
        self.oneWayDelaySeconds = max(0, oneWayDelaySeconds)
        self.lossRate = max(0, min(1, lossRate))
        self.rngState = seed == 0 ? 1 : seed
        self.deliver = deliver
    }

    func send(_ data: Data) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let txStart = max(now, self.serializerBusyUntil)
            let txDur = Double(max(1, data.count + 28)) / self.bandwidthBps
            let txEnd = txStart + txDur
            self.serializerBusyUntil = txEnd

            // Deterministic xorshift64* packet drop
            if self.lossRate > 0 && self.nextUnitDouble() < self.lossRate {
                return
            }

            let deliverAt = txEnd + self.oneWayDelaySeconds
            self.pending.append((deliverAt: deliverAt, data: data))
            self.scheduleNextOnQueue()
        }
    }

    func stop() {
        queue.sync {
            stopped = true
            timer?.cancel()
            timer = nil
            pending.removeAll()
            head = 0
        }
    }

    private func nextUnitDouble() -> Double {
        var x = rngState
        x ^= x >> 12
        x ^= x << 25
        x ^= x >> 27
        rngState = x
        let v = x &* 2685821657736338717
        return Double(v >> 11) / Double(UInt64(1) << 53)
    }

    private func scheduleNextOnQueue() {
        let now = ProcessInfo.processInfo.systemUptime
        while head < pending.count && pending[head].deliverAt <= now + 0.0005 {
            let item = pending[head]
            head += 1
            deliver(item.data)
        }
        if head >= pending.count {
            pending.removeAll(keepingCapacity: true)
            head = 0
            timer?.cancel()
            timer = nil
            return
        } else if head >= 256 {
            pending.removeFirst(head)
            head = 0
        }

        let delay = max(0.0005, pending[head].deliverAt - ProcessInfo.processInfo.systemUptime)
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + delay, leeway: .microseconds(500))
        t.setEventHandler { [weak self] in
            self?.scheduleNextOnQueue()
        }
        timer = t
        t.resume()
    }
}

// MARK: - Synthetic VS Code Scrolling NV12 Canvas (Zero Screen Permission)

private final class SyntheticCodeCanvas: @unchecked Sendable {
    let width: Int
    let visibleHeight: Int
    let totalHeight: Int
    private let yPlane: [UInt8]
    private let uvPlane: [UInt8]

    init?(width: Int, visibleHeight: Int, scrollSpan: Int) {
        self.width = (width / 2) * 2
        self.visibleHeight = (visibleHeight / 2) * 2
        self.totalHeight = self.visibleHeight + ((scrollSpan / 2) * 2)

        let bytesPerRow = self.width * 4
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * self.totalHeight)
        guard let ctx = CGContext(
            data: &rgba,
            width: self.width,
            height: self.totalHeight,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.setFillColor(red: 0.118, green: 0.118, blue: 0.118, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: self.width, height: self.totalHeight))
        ctx.setFillColor(red: 0.145, green: 0.145, blue: 0.149, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 280, height: self.totalHeight))

        let font = CTFontCreateWithName("Menlo-Regular" as CFString, 18.0, nil)
        let sampleLines: [(String, CGColor)] = [
            ("// BeamDesk 저지연 코딩 스트리밍 — 한글 주석 선명도 검증", CGColor(red: 0.42, green: 0.60, blue: 0.33, alpha: 1)),
            ("public final class OrderedVideoSendQueue: @unchecked Sendable {", CGColor(red: 0.34, green: 0.61, blue: 0.84, alpha: 1)),
            ("    private let lock = NSLock() // 키프레임 앞지르기 방지 단일 전송 대기열", CGColor(red: 0.61, green: 0.86, blue: 0.99, alpha: 1)),
            ("    func enqueueFrame(frameID: UInt32, bandwidthBps: Double) -> TimeInterval? {", CGColor(red: 0.86, green: 0.86, blue: 0.67, alpha: 1)),
            ("        let baseStart = max(now, tailSendTime) // 앞 프레임 마지막 조각 이후 시작", CGColor(red: 0.81, green: 0.57, blue: 0.47, alpha: 1)),
            ("        return queue[headIndex].sendAt // p95 지연 및 멈춤 없음 확인", CGColor(red: 0.77, green: 0.53, blue: 0.75, alpha: 1)),
            ("    }", CGColor(red: 0.83, green: 0.83, blue: 0.83, alpha: 1)),
            ("}", CGColor(red: 0.83, green: 0.83, blue: 0.83, alpha: 1))
        ]

        let lineHeight = 28
        let numLines = self.totalHeight / lineHeight
        for row in 0..<numLines {
            let y = CGFloat(row * lineHeight + 6)
            let entry = sampleLines[row % sampleLines.count]
            let lineStr = String(format: "%4d  %@", row + 1, entry.0)
            let attrs: [CFString: Any] = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: entry.1
            ]
            let attrStr = CFAttributedStringCreate(nil, lineStr as CFString, attrs as CFDictionary)!
            let ctLine = CTLineCreateWithAttributedString(attrStr)
            ctx.textPosition = CGPoint(x: 310, y: y)
            CTLineDraw(ctLine, ctx)

            if row % 2 == 0 {
                let sideStr = "  ▸ SourceFile_\(row % 32).swift"
                let sideAttrs: [CFString: Any] = [
                    kCTFontAttributeName: font,
                    kCTForegroundColorAttributeName: CGColor(red: 0.75, green: 0.75, blue: 0.78, alpha: 1)
                ]
                let sideLine = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, sideStr as CFString, sideAttrs as CFDictionary)!)
                ctx.textPosition = CGPoint(x: 16, y: y)
                CTLineDraw(sideLine, ctx)
            }
        }

        var yBuf = [UInt8](repeating: 16, count: self.width * self.totalHeight)
        var uvBuf = [UInt8](repeating: 128, count: self.width * (self.totalHeight / 2))

        for y in 0..<self.totalHeight {
            let rowOff = y * bytesPerRow
            let yRowOff = y * self.width
            for x in 0..<self.width {
                let p = rowOff + x * 4
                let r = Double(rgba[p])
                let g = Double(rgba[p + 1])
                let b = Double(rgba[p + 2])
                let luma = 16.0 + (0.182586 * r + 0.614231 * g + 0.062007 * b)
                yBuf[yRowOff + x] = UInt8(max(16, min(235, Int(luma.rounded()))))
            }
            if y % 2 == 0 {
                let uvRowOff = (y / 2) * self.width
                for x in stride(from: 0, to: self.width, by: 2) {
                    let p = rowOff + x * 4
                    let r = Double(rgba[p])
                    let g = Double(rgba[p + 1])
                    let b = Double(rgba[p + 2])
                    let cb = 128.0 + (-0.100644 * r - 0.338572 * g + 0.439216 * b)
                    let cr = 128.0 + (0.439216 * r - 0.398942 * g - 0.040274 * b)
                    uvBuf[uvRowOff + x] = UInt8(max(16, min(240, Int(cb.rounded()))))
                    uvBuf[uvRowOff + x + 1] = UInt8(max(16, min(240, Int(cr.rounded()))))
                }
            }
        }

        self.yPlane = yBuf
        self.uvPlane = uvBuf
    }

    func makePixelBuffer() -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        let st = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            visibleHeight,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary,
            &pb
        )
        return st == kCVReturnSuccess ? pb : nil
    }

    func fillFrame(into pb: CVPixelBuffer, scrollY: Int) {
        let evenY = ((scrollY % (totalHeight - visibleHeight)) / 2) * 2
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        if let dstY = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) {
            let dstStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            yPlane.withUnsafeBufferPointer { src in
                guard let base = src.baseAddress else { return }
                for row in 0..<visibleHeight {
                    memcpy(dstY.advanced(by: row * dstStride), base.advanced(by: (evenY + row) * width), width)
                }
            }
        }
        if let dstUV = CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self) {
            let dstStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            let halfH = visibleHeight / 2
            let uvStartRow = evenY / 2
            uvPlane.withUnsafeBufferPointer { src in
                guard let base = src.baseAddress else { return }
                for row in 0..<halfH {
                    memcpy(dstUV.advanced(by: row * dstStride), base.advanced(by: (uvStartRow + row) * width), width)
                }
            }
        }
    }
}

// MARK: - Minimal Non-Blocking Localhost UDP Socket (`127.0.0.1`)

private final class LocalUDPSocket: @unchecked Sendable {
    let fd: Int32
    let port: UInt16

    private init(fd: Int32, port: UInt16) {
        self.fd = fd
        self.port = port
    }

    static func createBoundLoopback() -> LocalUDPSocket? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }

        var flags = fcntl(fd, F_GETFL, 0)
        flags |= O_NONBLOCK
        _ = fcntl(fd, F_SETFL, flags)

        var bufSize: Int32 = 4 * 1024 * 1024
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            Darwin.close(fd)
            return nil
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &addrLen)
            }
        }
        guard nameRes == 0 else {
            Darwin.close(fd)
            return nil
        }
        return LocalUDPSocket(fd: fd, port: UInt16(bigEndian: boundAddr.sin_port))
    }

    func send(_ data: Data, toPort port: UInt16) {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    _ = sendto(fd, base, data.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    func receiveOne() -> Data? {
        var buf = [UInt8](repeating: 0, count: 65_536)
        let n = recv(fd, &buf, buf.count, 0)
        guard n > 0 else { return nil }
        return Data(buf[0..<n])
    }

    func close() {
        Darwin.close(fd)
    }
}

import Foundation
import CoreVideo
import CoreMedia
@preconcurrency import BeamCore
import BeamMedia
import BeamHostKit

/// Check 3: settings that change all the time, and a picture that then stands still.
extension LocalUDPSelfCheck {
    // MARK: - Check 3: 200x Bitrate/FPS Changes + 20x Resolution Restarts + 1s Static Drain to inFlight == 0

    static func runDynamicReconfigureAndRestartStressCheck(
        canvasA: SyntheticCodeCanvas,
        canvasB: SyntheticCodeCanvas
    ) -> Bool {
        print("[Check 3] Starting 200x bitrate/fps + 20x resolution restart stress + 1s static drain check...")

        guard let pair = LoopbackPair.make() else {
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
        let hostPipeline = HostStreamPipeline(
            queueLabel: "com.beamdesk.selfcheck.stress.tx",
            config: StreamConfig(adaptiveBitrate: false)
        )
        let clientReceiver = ClientStreamReceiver()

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
            clientReceiver.markFramePresented(frameID: meta.frameID)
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
                      let type = plain.first.flatMap(InnerPayloadType.init(rawValue:)) else { continue }
                hostPipeline.handleFeedback(type, body: plain.dropFirst())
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
}

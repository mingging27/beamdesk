import Foundation
import CoreVideo
import CoreMedia
@preconcurrency import BeamCore
import BeamMedia
import BeamHostKit

/// Checks 4 and 5: the whole way of a picture from capture to decoding, through real UDP sockets.
extension LocalUDPSelfCheck {
    // MARK: - Shared App-Pipeline Local UDP E2E Check (Clean & Impaired 80ms / 1% Loss / 8 Mbps)

    struct LinkImpairment {
        let bandwidthMbps: Double
        let oneWayDelaySeconds: TimeInterval
        let packetLossRate: Double
    }

    static func runSharedPipelineUDPLoop(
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
        guard let pair = LoopbackPair.make() else {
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
        let hostPipeline = HostStreamPipeline(queueLabel: "com.beamdesk.selfcheck.loop.tx")
        let clientReceiver = ClientStreamReceiver()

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
            clientReceiver.markFramePresented(frameID: meta.frameID)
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
                      let type = plain.first.flatMap(InnerPayloadType.init(rawValue:)) else { continue }
                let now = ProcessInfo.processInfo.systemUptime
                let loss = clientReceiver.recentLossStats(now: now)
                hostPipeline.updateClientLossReport(lossRate1s: loss.lossRate, sampleCount1s: loss.sampleCount, now: now)
                hostPipeline.handleFeedback(type, body: plain.dropFirst(), now: now)
            }
        }
        hostRead.resume()

        // Host 50ms sweep timer (LatestFrameNotice + ACK-stall recovery)
        let hostSweep = DispatchSource.makeTimerSource(queue: sweepQueue)
        hostSweep.schedule(deadline: .now() + 0.05, repeating: 0.05)
        hostSweep.setEventHandler {
            guard !st.stopFlag else { return }
            hostPipeline.tickMaintenance(enableSharpening: false)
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
}

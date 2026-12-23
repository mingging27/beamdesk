import Foundation
import CoreVideo
import CoreMedia
import CoreGraphics
import CoreText
import VideoToolbox
import CryptoKit
import Darwin
@preconcurrency import BeamCore

/// Self-contained Mac-local end-to-end verification harness (`BeamHost --self-check [--duration 60]`).
/// Runs WITHOUT Screen Recording permission:
/// 1. Verifies real `VideoEncoder` emits ZERO spontaneous periodic keyframes over 300 frames ([A]#5).
/// 2. Verifies real `VideoEncoder` sharpening pass bytes are unaffected by `restoreNormalBitrate()` ([A]#8).
/// 3. Runs a full 60-second scrolling code loop (long edge 2360x1534) through:
///    Synthetic scrolling VS Code frames -> real `VideoEncoder` -> real `InFlightFrameController` + `OrderedVideoSendQueue`
///    + `E2EESession` + `FrameChunker` (FEC ON) -> real localhost UDP sockets (`127.0.0.1`) -> real `FrameReassembler`
///    + `ClientAckAccumulator` + `DecodeQueueGate` -> real Apple Silicon `VTDecompressionSession` -> UDP ACK back to host.
/// Outputs display FPS, max stall (ms), and end-to-end latency p50/p95 (ms).
public enum LocalUDPSelfCheck {
    private static let width = 2360
    private static let height = 1534

    public static func run(durationSeconds: Double = 60.0) -> Int32 {
        setbuf(stdout, nil)
        setbuf(stderr, nil)
        print("============================================================")
        print("BeamDesk Mac-Local End-to-End Self-Check (No Screen Permission)")
        print("Resolution: \(width)x\(height) | Duration: \(String(format: "%.1f", durationSeconds))s")
        print("============================================================")

        guard let canvas = SyntheticCodeCanvas(width: width, visibleHeight: height, scrollSpan: height) else {
            fputs("[FAIL] 합성 코드 캔버스 생성 실패\n", stderr)
            return 1
        }

        // 1. Real VideoEncoder periodic keyframe check ([A]#5)
        let periodicOK = runPeriodicKeyframeCheck(canvas: canvas)
        if !periodicOK { return 2 }

        // 2. Real VideoEncoder sharpening restoreNormalBitrate check ([A]#8)
        let sharpenOK = runSharpeningRestoreCheck(canvas: canvas)
        if !sharpenOK { return 3 }

        // 3. Full 60s end-to-end localhost UDP + real VideoEncoder + real VTDecompressionSession check ([A] Test #6)
        print("[Check 3] Starting \(String(format: "%.1f", durationSeconds))s local UDP end-to-end loop...")
        let e2eOK = runLocalUDPLoop(canvas: canvas, durationSeconds: durationSeconds)
        return e2eOK ? 0 : 4
    }

    // MARK: - Check 1: Zero Spontaneous Periodic Keyframes on Real VideoEncoder ([A]#5)

    private static func runPeriodicKeyframeCheck(canvas: SyntheticCodeCanvas) -> Bool {
        let lock = NSLock()
        final class PeriodicState: @unchecked Sendable {
            var keyframeIDs: [UInt32] = []
            var totalEncoded = 0
        }
        let pState = PeriodicState()

        let encoder = VideoEncoder()
        do {
            try encoder.configure(width: width, height: height, fps: 60, codec: .hevc, bitrateKbps: 12_000) { frame, _, _, _ in
                lock.withLock {
                    pState.totalEncoded += 1
                    if frame.isKeyframe { pState.keyframeIDs.append(frame.frameID) }
                }
            }
        } catch {
            fputs("[FAIL] [A]#5 VideoEncoder.configure 실패: \(error)\n", stderr)
            return false
        }

        guard let pb = canvas.makePixelBuffer() else {
            fputs("[FAIL] [A]#5 CVPixelBuffer 생성 실패\n", stderr)
            return false
        }

        for i in 0..<300 {
            canvas.fillFrame(into: pb, scrollY: (i * 6) % height)
            let pts = CMTime(value: CMTimeValue(i * 16_667), timescale: 1_000_000)
            _ = encoder.encode(pixelBuffer: pb, presentationTimeStamp: pts)
        }
        encoder.flush()
        encoder.invalidate()

        let (enc, keys) = lock.withLock { (pState.totalEncoded, pState.keyframeIDs) }
        print("[Check 1: No Periodic Keyframes] encoded=\(enc)/300, keyframes=\(keys)")
        if enc < 295 || keys.count != 1 {
            fputs("[FAIL] [A]#5 주기적 키프레임 억제 실패 (encoded=\(enc), keyframes=\(keys))\n", stderr)
            return false
        }
        return true
    }

    // MARK: - Check 2: restoreNormalBitrate vs Sharpening Frame on Real VideoEncoder ([A]#8)

    private static func runSharpeningRestoreCheck(canvas: SyntheticCodeCanvas) -> Bool {
        func measure(mode: String) -> [Int]? {
            let lock = NSLock()
            final class Box: @unchecked Sendable { var sizes: [Int] = [] }
            let box = Box()
            let encoder = VideoEncoder()
            do {
                try encoder.configure(width: width, height: height, fps: 60, codec: .hevc, bitrateKbps: 1_500) { frame, _, _, _ in
                    lock.withLock { box.sizes.append(frame.payload.count) }
                }
            } catch {
                fputs("[FAIL] [A]#8 VideoEncoder.configure(\(mode)) 실패: \(error)\n", stderr)
                return nil
            }
            guard let pb = canvas.makePixelBuffer() else { return nil }

            // 15 scrolling frames at 1.5 Mbps to prime rate control
            for i in 0..<15 {
                canvas.fillFrame(into: pb, scrollY: (i * 12) % height)
                _ = encoder.encode(pixelBuffer: pb, presentationTimeStamp: CMTime(value: CMTimeValue(i * 33_333), timescale: 1_000_000))
            }
            encoder.flush()
            let preCount = lock.withLock { box.sizes.count }

            // Freeze on frame 14 and run 3 sharpening passes (<= 0.1s @ 8Mbps = 100KB cap)
            canvas.fillFrame(into: pb, scrollY: (14 * 12) % height)
            for p in 0..<3 {
                let pts = CMTime(value: CMTimeValue((15 + p) * 100_000), timescale: 1_000_000)
                if mode == "immediateRestore" {
                    encoder.applySharpeningBudget(bitrateKbps: 12_000, maxFrameBytes: 100_000)
                    _ = encoder.encode(pixelBuffer: pb, presentationTimeStamp: pts)
                    encoder.restoreNormalBitrate()
                } else {
                    _ = encoder.encode(
                        pixelBuffer: pb,
                        presentationTimeStamp: pts,
                        rateBudget: .sharpening(bitrateKbps: 12_000, maxFrameBytes: 100_000)
                    )
                }
            }
            encoder.flush()
            encoder.invalidate()
            return lock.withLock { Array(box.sizes.dropFirst(preCount)) }
        }

        guard let immediateSizes = measure(mode: "immediateRestore"),
              let callbackSizes = measure(mode: "callbackRestore"),
              immediateSizes.count == 3,
              callbackSizes.count == 3 else {
            fputs("[FAIL] [A]#8 선명화 비교 측정 실패\n", stderr)
            return false
        }

        let immTotal = immediateSizes.reduce(0, +)
        let cbTotal = callbackSizes.reduce(0, +)
        let ratio = cbTotal > 0 ? Double(immTotal) / Double(cbTotal) : 0
        print("[Check 2: Sharpening Restore] immediateRestore=\(immediateSizes) (sum=\(immTotal)B) vs callbackRestore=\(callbackSizes) (sum=\(cbTotal)B, ratio=\(String(format: "%.3f", ratio)))")
        if ratio < 0.85 {
            fputs("[FAIL] [A]#8 즉시 restoreNormalBitrate가 선명화 프레임 크기를 저하시킴 (ratio=\(ratio))\n", stderr)
            return false
        }
        return true
    }

    // MARK: - Check 3: 60s Localhost UDP End-to-End Pipeline ([A] Test #6)

    private static func runLocalUDPLoop(canvas: SyntheticCodeCanvas, durationSeconds: Double) -> Bool {
        // Pair of E2EE sessions (host <-> client)
        let hostPriv = Curve25519.KeyAgreement.PrivateKey()
        let clientPriv = Curve25519.KeyAgreement.PrivateKey()
        guard let hostSecret = try? hostPriv.sharedSecretFromKeyAgreement(with: clientPriv.publicKey),
              let clientSecret = try? clientPriv.sharedSecretFromKeyAgreement(with: hostPriv.publicKey) else {
            fputs("[FAIL] E2EE 키 합의 실패\n", stderr)
            return false
        }
        let salt = Data("beamdesk-local-selfcheck".utf8)
        let hostE2EE = E2EESession(role: .host, sharedSecret: hostSecret, transcriptSalt: salt)
        let clientE2EE = E2EESession(role: .client, sharedSecret: clientSecret, transcriptSalt: salt)

        guard let hostSock = LocalUDPSocket.createBoundLoopback(),
              let clientSock = LocalUDPSocket.createBoundLoopback() else {
            fputs("[FAIL] 로컬 UDP 소켓 생성 실패\n", stderr)
            return false
        }
        defer {
            hostSock.close()
            clientSock.close()
        }

        let videoQueue = DispatchQueue(label: "com.beamdesk.selfcheck.video", qos: .userInteractive)
        let mediaTxQueue = DispatchQueue(label: "com.beamdesk.selfcheck.tx", qos: .userInteractive)
        let clientRxQueue = DispatchQueue(label: "com.beamdesk.selfcheck.rx", qos: .userInteractive)
        let hostRxQueue = DispatchQueue(label: "com.beamdesk.selfcheck.hostrx", qos: .userInteractive)

        let flowController = InFlightFrameController(targetFPS: 60)
        let qualityController = CodingQualityController(initialFPS: 60, initialBitrateKbps: 12_000, maxBitrateKbps: 12_000)
        let orderedQueue = OrderedVideoSendQueue()
        let latestAnnouncer = LatestFrameAnnouncer()
        let reassembler = FrameReassembler(maxBufferedFrames: 24)
        let ackAccumulator = ClientAckAccumulator()
        let keyframeScheduler = KeyframeRequestScheduler(minIntervalSeconds: 0.25)

        let statsLock = NSLock()
        final class LoopState: @unchecked Sendable {
            var captureTimesByFrameID: [UInt32: TimeInterval] = [:]
            var encodeMsList: [Double] = []
            var decodeMsList: [Double] = []
            var e2eLatencyMsList: [Double] = []
            var presentedTimestamps: [TimeInterval] = []
            var totalCaptures = 0
            var totalEncoded = 0
            var totalEncoderDrops = 0
            var totalKeyframes = 0
            var totalDecoded = 0
            var totalDecodeErrors = 0
            var pendingScrollY: (scrollY: Int, capturedAt: TimeInterval)? = nil
            var submittedCaptureTimes: [TimeInterval] = []
            var orderedTimer: DispatchSourceTimer?
            var bufferPool: [CVPixelBuffer] = []
            var poolCursor = 0
            var frameIdx = 0
            var pumpTx: (() -> Void)?
            var drainPending: (() -> Void)?
            var stopFlag = false
        }
        let st = LoopState()

        // Create pool of 8 IOSurface-backed pixel buffers
        for _ in 0..<8 {
            if let pb = canvas.makePixelBuffer() { st.bufferPool.append(pb) }
        }
        guard st.bufferPool.count == 8 else {
            fputs("[FAIL] CVPixelBuffer 풀 생성 실패\n", stderr)
            return false
        }

        let encoder = VideoEncoder()
        let decoder = LocalVTDecoder()

        st.pumpTx = {
            if st.stopFlag {
                st.orderedTimer?.cancel()
                st.orderedTimer = nil
                orderedQueue.reset()
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            let pop = orderedQueue.popDueShards(upTo: now)
            for item in pop.shards {
                hostSock.send(item.packet.encode(), toPort: clientSock.port)
                if item.isLastShardOfFrame {
                    latestAnnouncer.noteFrameSent(frameID: item.frameID, at: now)
                }
            }
            if !pop.completedKeyframeFrameIDs.isEmpty {
                st.drainPending?()
            }
            if let nextDue = pop.nextDueTime {
                let delay = max(0.0005, nextDue - ProcessInfo.processInfo.systemUptime)
                st.orderedTimer?.cancel()
                let t = DispatchSource.makeTimerSource(queue: mediaTxQueue)
                t.schedule(deadline: .now() + delay, leeway: .microseconds(500))
                t.setEventHandler { st.pumpTx?() }
                st.orderedTimer = t
                t.resume()
            } else {
                st.orderedTimer?.cancel()
                st.orderedTimer = nil
            }
        }

        let encodeFrameOnVideoQueue: @Sendable (Int, TimeInterval, Bool) -> Void = { scrollY, capturedAt, fromPending in
            let pb = st.bufferPool[st.poolCursor % st.bufferPool.count]
            st.poolCursor += 1
            canvas.fillFrame(into: pb, scrollY: scrollY)
            statsLock.withLock { st.submittedCaptureTimes.append(capturedAt) }
            flowController.didBeginEncoding(fromPendingSlot: fromPending)
            let ptsUs = Int64((capturedAt * 1_000_000.0).rounded())
            _ = encoder.encode(
                pixelBuffer: pb,
                presentationTimeStamp: CMTime(value: ptsUs, timescale: 1_000_000),
                onDropped: { _ in
                    flowController.didDropBeforeOutput()
                    statsLock.withLock {
                        st.totalEncoderDrops += 1
                        if !st.submittedCaptureTimes.isEmpty { st.submittedCaptureTimes.removeFirst() }
                    }
                }
            )
        }

        st.drainPending = {
            videoQueue.async {
                guard !st.stopFlag else { return }
                let now = ProcessInfo.processInfo.systemUptime
                guard flowController.canEncodeNow(now: now, isSendingKeyframe: orderedQueue.isSendingKeyframe(at: now)) else { return }
                let pending = statsLock.withLock { () -> (Int, TimeInterval)? in
                    let p = st.pendingScrollY
                    st.pendingScrollY = nil
                    return p
                }
                if let (sy, capAt) = pending {
                    encodeFrameOnVideoQueue(sy, capAt, true)
                }
            }
        }

        do {
            try encoder.configure(width: width, height: height, fps: 60, codec: .hevc, bitrateKbps: 12_000) { frame, encodeMs, _, isRecKey in
                let now = ProcessInfo.processInfo.systemUptime
                statsLock.withLock {
                    st.totalEncoded += 1
                    if frame.isKeyframe { st.totalKeyframes += 1 }
                    st.encodeMsList.append(encodeMs)
                    let capAt = st.submittedCaptureTimes.isEmpty ? now : st.submittedCaptureTimes.removeFirst()
                    st.captureTimesByFrameID[frame.frameID] = capAt
                    if st.captureTimesByFrameID.count > 256 {
                        let cutoff = frame.frameID > 128 ? frame.frameID - 128 : 0
                        st.captureTimesByFrameID = st.captureTimesByFrameID.filter { $0.key >= cutoff }
                    }
                }
                flowController.didSubmitFrame(
                    frameID: frame.frameID,
                    wireBytes: frame.payload.count,
                    fromPendingSlot: false,
                    fromPendingEncode: true,
                    isRecoveryKeyframe: isRecKey,
                    now: now
                )

                mediaTxQueue.async {
                    guard !st.stopFlag else { return }
                    let shards = FrameChunker.chunk(frame: frame, fecEnabled: qualityController.fecEnabled, fecGroupSize: qualityController.fecGroupSize)
                    var prepared: [(packet: OuterPacket, sizeBytes: Int)] = []
                    prepared.reserveCapacity(shards.count)
                    var totalWire = 0
                    for shard in shards {
                        guard let enc = try? hostE2EE.encryptMedia(shard.encodeInner()) else { continue }
                        let outer = OuterPacket(type: .encryptedMedia, payload: enc)
                        let sz = outer.encode().count
                        totalWire += sz
                        prepared.append((outer, sz))
                    }
                    guard !prepared.isEmpty else { return }
                    let txNow = ProcessInfo.processInfo.systemUptime
                    flowController.updateFrameWireBytes(frameID: frame.frameID, wireBytes: totalWire)
                    let pacingBps = flowController.pacingBandwidthBytesPerSec(
                        isCongested: qualityController.isCurrentlyCongested,
                        fallbackKbps: qualityController.currentBitrateKbps,
                        now: txNow
                    )
                    _ = orderedQueue.enqueueFrame(
                        frameID: frame.frameID,
                        isKeyframe: frame.isKeyframe,
                        packets: prepared,
                        bandwidthBytesPerSec: pacingBps,
                        now: txNow
                    )
                    st.pumpTx?()
                }
            }
        } catch {
            fputs("[FAIL] VideoEncoder.configure 실패: \(error)\n", stderr)
            return false
        }

        let sendClientAck: @Sendable (UInt32, UInt64, FrameAckFlags) -> Void = { fid, ts, flags in
            guard let ack = ackAccumulator.markProcessed(frameID: fid, hostTimestampUs: ts, flags: flags) else { return }
            guard let enc = try? clientE2EE.encryptMedia(ack.encodeInner()) else { return }
            let outer = OuterPacket(type: .encryptedMedia, payload: enc)
            clientSock.send(outer.encode(), toPort: hostSock.port)
        }

        decoder.onDecoded = { frameID, hostTsUs, decodeMs in
            let presentedAt = ProcessInfo.processInfo.systemUptime
            statsLock.withLock {
                st.totalDecoded += 1
                st.decodeMsList.append(decodeMs)
                st.presentedTimestamps.append(presentedAt)
                if let capAt = st.captureTimesByFrameID.removeValue(forKey: frameID) {
                    st.e2eLatencyMsList.append(max(0, (presentedAt - capAt) * 1_000.0))
                }
            }
            sendClientAck(frameID, hostTsUs, [])
        }
        decoder.onDecodeAborted = { abandonedIDs, hostTsUs, flags, needKey in
            statsLock.withLock {
                if flags.contains(.decodeError) { st.totalDecodeErrors += 1 }
            }
            if needKey {
                clientRxQueue.async { reassembler.markAwaitingKeyframe() }
            }
            if let maxID = abandonedIDs.max() {
                sendClientAck(maxID, hostTsUs, flags)
            }
            if needKey, keyframeScheduler.requestNow(now: ProcessInfo.processInfo.systemUptime) {
                encoder.requestKeyframe()
            }
        }

        // Client UDP RX reader
        let clientReadSource = DispatchSource.makeReadSource(fileDescriptor: clientSock.fd, queue: clientRxQueue)
        clientReadSource.setEventHandler {
            while let datagram = clientSock.receiveOne() {
                guard let outer = OuterPacket.decode(datagram),
                      outer.type == .encryptedMedia,
                      let plain = try? clientE2EE.decryptMedia(outer.payload),
                      let first = plain.first,
                      let innerType = InnerPayloadType(rawValue: first) else {
                    continue
                }
                let now = ProcessInfo.processInfo.systemUptime
                switch innerType {
                case .videoShard:
                    guard let shard = VideoShardPacket.decodeInner(plain) else { continue }
                    ackAccumulator.noteFrameObserved(shard.frameID)
                    let res = reassembler.ingest(shard, now: now)
                    if let maxAb = res.allAbandonedFrameIDs.max() {
                        sendClientAck(maxAb, 0, [.abandoned])
                    }
                    if let frame = res.completedFrame {
                        decoder.decode(frame)
                    }
                    if res.shouldRequestKeyframe, keyframeScheduler.requestNow(now: now) {
                        encoder.requestKeyframe()
                    }
                case .latestFrameNotice:
                    let body = plain.subdata(in: 1..<plain.count)
                    guard let notice = LatestFrameNoticePacket.decodeBody(body) else { continue }
                    let res = reassembler.reconcileLatestHostFrame(hostLatestFrameID: notice.latestFrameID, now: now)
                    if let maxAb = res.allAbandonedFrameIDs.max() {
                        sendClientAck(maxAb, 0, [.abandoned])
                    }
                    if res.shouldRequestKeyframe, keyframeScheduler.requestNow(now: now) {
                        encoder.requestKeyframe()
                    }
                default:
                    break
                }
            }
        }
        clientReadSource.resume()

        // Host UDP RX reader (cumulative UDP ACKs)
        let hostReadSource = DispatchSource.makeReadSource(fileDescriptor: hostSock.fd, queue: hostRxQueue)
        hostReadSource.setEventHandler {
            while let datagram = hostSock.receiveOne() {
                guard let outer = OuterPacket.decode(datagram),
                      outer.type == .encryptedMedia,
                      let plain = try? hostE2EE.decryptMedia(outer.payload),
                      let first = plain.first,
                      InnerPayloadType(rawValue: first) == .frameAck,
                      let ack = FrameAckPacket.decodeInner(plain) else {
                    continue
                }
                let now = ProcessInfo.processInfo.systemUptime
                let res = flowController.onFrameAck(ack, now: now)
                if res.accepted {
                    if let rtt = res.measuredRTTMs, let sentAt = res.ackedFrameSentAt {
                        qualityController.recordUDPAck(
                            rttMs: rtt,
                            frameSentAt: sentAt,
                            throughputBytesPerSec: res.measuredThroughputBytesPerSec,
                            now: now
                        )
                    }
                    let (loss1s, samples1s) = clientRxQueue.sync { reassembler.recentLossStats(now: now) }
                    let dec = qualityController.evaluate(
                        now: now,
                        lossRate1s: loss1s,
                        lossSampleCount1s: samples1s,
                        deferredCaptureRatio1s: flowController.deferredCaptureRatio1s(now: now),
                        throughputBytesPerSec: res.measuredThroughputBytesPerSec,
                        isAckStalled: false
                    )
                    if dec.fpsChanged {
                        encoder.updateFPS(dec.targetFPS)
                        flowController.updateTargetFPS(dec.targetFPS)
                    }
                    if dec.bitrateChanged {
                        encoder.updateBitrate(kbps: dec.targetBitrateKbps)
                    }
                    if res.shouldDrainPendingSlot {
                        st.drainPending?()
                    }
                }
            }
        }
        hostReadSource.resume()

        // 60fps capture generator timer
        let startTime = ProcessInfo.processInfo.systemUptime
        let endTime = startTime + durationSeconds
        let doneSem = DispatchSemaphore(value: 0)

        let captureTimer = DispatchSource.makeTimerSource(queue: videoQueue)
        captureTimer.schedule(deadline: .now(), repeating: .microseconds(16_667), leeway: .microseconds(500))
        captureTimer.setEventHandler {
            let now = ProcessInfo.processInfo.systemUptime
            if now >= endTime {
                captureTimer.cancel()
                doneSem.signal()
                return
            }
            let scrollY = (st.frameIdx * 8) % height
            st.frameIdx += 1
            statsLock.withLock { st.totalCaptures += 1 }

            let sendingKey = orderedQueue.isSendingKeyframe(at: now)
            switch flowController.onCaptureArrival(now: now, isSendingKeyframe: sendingKey) {
            case .encodeImmediately:
                statsLock.withLock { st.pendingScrollY = nil }
                encodeFrameOnVideoQueue(scrollY, now, false)
            case .deferToWaitingSlot:
                statsLock.withLock { st.pendingScrollY = (scrollY, now) }
            }
        }

        // 0.1s client ACK retransmit & keyframe retry timer
        let clientTimer = DispatchSource.makeTimerSource(queue: clientRxQueue)
        clientTimer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        clientTimer.setEventHandler {
            let now = ProcessInfo.processInfo.systemUptime
            if let reAck = ackAccumulator.latestAckForRetransmit(),
               let enc = try? clientE2EE.encryptMedia(reAck.encodeInner()) {
                clientSock.send(OuterPacket(type: .encryptedMedia, payload: enc).encode(), toPort: hostSock.port)
            }
            let stallRes = reassembler.pollStalledFrames(now: now)
            if let maxDrop = stallRes.allAbandonedFrameIDs.max() {
                sendClientAck(maxDrop, 0, [.abandoned])
            }
            if keyframeScheduler.pollRetry(
                isAwaitingKeyframe: reassembler.isAwaitingKeyframe || decoder.isAwaitingKeyframe,
                isReceivingKeyframe: reassembler.isReceivingKeyframe(now: now),
                now: now
            ) {
                encoder.requestKeyframe()
            }
        }

        captureTimer.resume()
        clientTimer.resume()

        doneSem.wait()
        // Allow trailing in-flight frames to finish decoding
        Thread.sleep(forTimeInterval: 0.25)

        st.stopFlag = true
        clientTimer.cancel()
        clientReadSource.cancel()
        hostReadSource.cancel()
        mediaTxQueue.sync {
            st.orderedTimer?.cancel()
            st.orderedTimer = nil
            orderedQueue.reset()
        }
        encoder.flush()
        encoder.invalidate()
        decoder.invalidate()

        // Compute summary statistics
        let actualDuration = max(0.1, ProcessInfo.processInfo.systemUptime - startTime - 0.25)
        let (caps, encs, drops, keys, decs, decErrs, encList, decList, latList, tsList) = statsLock.withLock {
            (st.totalCaptures, st.totalEncoded, st.totalEncoderDrops, st.totalKeyframes, st.totalDecoded, st.totalDecodeErrors, st.encodeMsList, st.decodeMsList, st.e2eLatencyMsList, st.presentedTimestamps)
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
        var stallsOver300ms = 0
        if tsList.count >= 2 {
            for i in 1..<tsList.count {
                let gapMs = (tsList[i] - tsList[i - 1]) * 1_000.0
                if gapMs > maxStallMs { maxStallMs = gapMs }
                if gapMs >= 300.0 { stallsOver300ms += 1 }
            }
        }

        print("------------------------------------------------------------")
        print("[Check 3: 60s Local UDP E2E Results]")
        print(String(format: "  표시 FPS       : %.2f fps (%d/%d frames decoded, captures=%d)", displayFPS, decs, encs, caps))
        print(String(format: "  최대 멈춤      : %.2f ms (300ms 이상 멈춤 횟수: %d)", maxStallMs, stallsOver300ms))
        print(String(format: "  종단 지연      : p50=%.2f ms | p95=%.2f ms | max=%.2f ms", latP50, latP95, latMax))
        print(String(format: "  인코딩 시간    : p50=%.2f ms | p95=%.2f ms (drops=%d, keyframes=%d)", encP50, encP95, drops, keys))
        print(String(format: "  디코딩 시간    : p50=%.2f ms | p95=%.2f ms (decodeErrors=%d)", decP50, decP95, decErrs))
        print(String(format: "  재조립/화질    : fecRecovered=%d, dropped=%d | final=%dfps / %dkbps / %dpx",
                     reassembler.totalFECRecoveries, reassembler.totalFramesDropped,
                     qualityController.currentFPS, qualityController.currentBitrateKbps, qualityController.currentLongEdge))
        print("============================================================")

        let passed = (decs > 0)
            && (displayFPS >= 45.0)
            && (maxStallMs < 300.0)
            && (latP95 < 100.0)
            && (decErrs == 0)
            && (keys == 1)

        if !passed {
            fputs("[FAIL] 60초 로컬 자체 점검 기준 미달!\n", stderr)
        } else {
            print("[PASS] 60초 로컬 자체 점검 모든 기준 통과!")
        }
        return passed
    }
}

// MARK: - Synthetic VS Code Scrolling NV12 Canvas (Zero Screen Permission)

private final class SyntheticCodeCanvas {
    let width: Int
    let visibleHeight: Int
    let totalHeight: Int
    private let yPlane: [UInt8]
    private let uvPlane: [UInt8]

    init?(width: Int, visibleHeight: Int, scrollSpan: Int) {
        self.width = (width / 2) * 2
        self.visibleHeight = (visibleHeight / 2) * 2
        self.totalHeight = self.visibleHeight + ((scrollSpan / 2) * 2)

        // Render high-detail VS Code dark-theme code with colored syntax tokens & crisp Korean comments via CoreGraphics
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

        // VS Code dark background (#1E1E1E) + sidebar (#252526)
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

            // Sidebar explorer items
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

        // Convert RGBA -> NV12 (BT.709 video range) ONCE at startup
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

// MARK: - Mac-Side Real Apple Silicon VideoToolbox Decoder Mirroring iPad `VideoDecoder`

private final class LocalVTDecoder: @unchecked Sendable {
    private let decodeQueue = DispatchQueue(label: "com.beamdesk.selfcheck.vtdecode", qos: .userInteractive)
    private let queueGate = DecodeQueueGate<EncodedVideoFrame>(maxPendingFrames: 3)
    private var session: VTDecompressionSession?
    private var formatDesc: CMVideoFormatDescription?
    private var currentCodec: VideoCodec?
    private var lastParamSets: [Data] = []

    var onDecoded: (@Sendable (_ frameID: UInt32, _ hostTsUs: UInt64, _ decodeMs: Double) -> Void)?
    var onDecodeAborted: (@Sendable (_ abandoned: [UInt32], _ hostTsUs: UInt64, _ flags: FrameAckFlags, _ needKey: Bool) -> Void)?

    var isAwaitingKeyframe: Bool { queueGate.isAwaitingKeyframe }

    func decode(_ frame: EncodedVideoFrame) {
        let outcome = queueGate.enqueue(frameID: frame.frameID, hostTimestampUs: frame.timestampUs, isKeyframe: frame.isKeyframe, item: frame)
        if !outcome.flushedFrameIDs.isEmpty {
            onDecodeAborted?(outcome.flushedFrameIDs, frame.timestampUs, [.abandoned, .decodeQueueOverflow], outcome.shouldRequestKeyframe)
        }
        if outcome.shouldScheduleDrain {
            decodeQueue.async { [weak self] in self?.drainLoop() }
        }
    }

    func invalidate() {
        _ = queueGate.clear()
        decodeQueue.sync {
            if let s = session {
                VTDecompressionSessionInvalidate(s)
                session = nil
            }
            formatDesc = nil
            currentCodec = nil
            lastParamSets.removeAll()
        }
    }

    private func drainLoop() {
        while let entry = queueGate.popNext() {
            decodeLocked(entry.item)
        }
    }

    private func notifyError(_ frame: EncodedVideoFrame) {
        let (dropped, _) = queueGate.markDecodeError()
        onDecodeAborted?(([frame.frameID] + dropped).sorted(), frame.timestampUs, [.abandoned, .decodeError], true)
    }

    private func decodeLocked(_ frame: EncodedVideoFrame) {
        let payload = frame.payload
        guard !payload.isEmpty else { notifyError(frame); return }
        let s = payload.startIndex
        let paramCount = Int(payload[s])
        var offset = 1
        var paramSets: [Data] = []
        if paramCount > 0 {
            for _ in 0..<paramCount {
                guard let len = payload.readBigEndianUInt16(at: offset) else { notifyError(frame); return }
                let nextOff = offset + 2 + Int(len)
                guard nextOff <= payload.count else { notifyError(frame); return }
                paramSets.append(payload.subdata(in: (s + offset + 2)..<(s + nextOff)))
                offset = nextOff
            }
            if paramSets != lastParamSets || currentCodec != frame.codec || session == nil {
                if !recreateSession(codec: frame.codec, paramSets: paramSets) {
                    notifyError(frame)
                    return
                }
            }
        }
        guard let session, let formatDesc, offset < payload.count else { notifyError(frame); return }
        let sampleData = payload.subdata(in: (s + offset)..<payload.endIndex)
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: sampleData.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: sampleData.count, flags: 0, blockBufferOut: &blockBuffer
        ) == kCMBlockBufferNoErr, let blockBuffer else { notifyError(frame); return }

        let copySt = sampleData.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: sampleData.count)
        }
        guard copySt == kCMBlockBufferNoErr else { notifyError(frame); return }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: CMTimeValue(frame.timestampUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = sampleData.count
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, formatDescription: formatDesc,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer else { notifyError(frame); return }

        let startNs = DispatchTime.now().uptimeNanoseconds
        let fid = frame.frameID
        let tsUs = frame.timestampUs
        var infoFlags = VTDecodeInfoFlags()
        let st = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sampleBuffer, flags: [._1xRealTimePlayback], infoFlagsOut: &infoFlags
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard status == noErr, imageBuffer != nil else {
                self?.notifyError(frame)
                return
            }
            let ms = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
            self?.onDecoded?(fid, tsUs, ms)
        }
        if st != noErr { notifyError(frame) }
    }

    private func recreateSession(codec: VideoCodec, paramSets: [Data]) -> Bool {
        if let s = session { VTDecompressionSessionInvalidate(s); session = nil }
        guard !paramSets.isEmpty else { return false }
        var newDesc: CMVideoFormatDescription?
        let sizes = paramSets.map(\.count)
        let st: OSStatus = withUnsafePointers(to: paramSets) { ptrs in
            if codec == .hevc {
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: ptrs.count,
                    parameterSetPointers: ptrs, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &newDesc
                )
            } else {
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: ptrs.count,
                    parameterSetPointers: ptrs, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &newDesc
                )
            }
        }
        guard st == noErr, let desc = newDesc else { return false }
        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var created: VTDecompressionSession?
        guard VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: desc,
            decoderSpecification: nil, imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &created
        ) == noErr, let created else { return false }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        self.formatDesc = desc
        self.session = created
        self.currentCodec = codec
        self.lastParamSets = paramSets
        return true
    }

    private func withUnsafePointers<R>(to datas: [Data], body: ([UnsafePointer<UInt8>]) -> R) -> R {
        var pointers: [UnsafePointer<UInt8>] = []
        pointers.reserveCapacity(datas.count)
        func recurse(_ i: Int) -> R {
            if i == datas.count { return body(pointers) }
            return datas[i].withUnsafeBytes { raw in
                pointers.append(raw.baseAddress!.assumingMemoryBound(to: UInt8.self))
                return recurse(i + 1)
            }
        }
        return recurse(0)
    }
}

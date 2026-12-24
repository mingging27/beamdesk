import Foundation
import CoreVideo
import BeamCore

/// Shared client-side encrypted UDP media receiver used by BOTH the iPad app and `BeamSelfCheck`.
/// Owns the full hot path: E2EE media decryption -> frame reassembly (FEC) -> bounded VideoToolbox decode ->
/// cumulative UDP frame ACKs -> throttled & retried keyframe requests.
public final class ClientStreamReceiver: @unchecked Sendable {
    private let lock = NSLock()
    private let reassembler: FrameReassembler
    private let ackAccumulator = ClientAckAccumulator()
    private let keyframeScheduler: KeyframeRequestScheduler
    public let videoDecoder = VideoDecoder()

    public var sessionProvider: (@Sendable () -> E2EESession?)?
    public var sendEncryptedUDP: (@Sendable (OuterPacket) -> Void)?
    public var onRequestKeyframe: (@Sendable () -> Void)?
    public var onDecodedFrame: (@Sendable (CVPixelBuffer, DecodedFrameMetadata) -> Void)?
    public var onDecodeError: (@Sendable () -> Void)?
    public var onAudioFrame: (@Sendable (AudioFramePacket) -> Void)?
    public var onUDPPathAck: (@Sendable (UInt64) -> Void)?
    public var onLinkPong: (@Sendable (LinkPong, TimeInterval) -> Void)?
    public var onPacketArrival: (@Sendable (TimeInterval) -> Void)?

    public init(maxBufferedFrames: Int = 20, keyframeMinIntervalSeconds: TimeInterval = 0.25) {
        self.reassembler = FrameReassembler(maxBufferedFrames: maxBufferedFrames)
        self.keyframeScheduler = KeyframeRequestScheduler(minIntervalSeconds: keyframeMinIntervalSeconds)
        wireDecoderCallbacks()
    }

    private func wireDecoderCallbacks() {
        videoDecoder.setOutputHandler { [weak self] pixelBuffer, meta in
            guard let self else { return }
            if let handler = self.onDecodedFrame {
                handler(pixelBuffer, meta)
            } else {
                // No renderer attached: still advance cumulative UDP ACK so host does not stall.
                self.markFramePresented(frameID: meta.frameID, hostTimestampUs: meta.hostTimestampUs, flags: [.abandoned])
            }
        }

        videoDecoder.setAbortHandler { [weak self] abandonedIDs, hostTs, flags, shouldReqKey in
            guard let self else { return }
            if flags.contains(.decodeError) {
                self.onDecodeError?()
            }
            if shouldReqKey {
                self.lock.withLock {
                    self.reassembler.markAwaitingKeyframe()
                }
            }
            if let maxID = abandonedIDs.max() {
                self.sendCumulativeUDPFrameAck(
                    frameID: maxID,
                    hostTimestampUs: hostTs,
                    flags: flags,
                    decodeQueueDepth: self.videoDecoder.pendingQueueDepth
                )
            }
            if shouldReqKey {
                self.requestKeyframeThrottled(now: ProcessInfo.processInfo.systemUptime)
            }
        }
    }

    /// Decrypts and processes one `.encryptedMedia` UDP payload.
    public func ingestEncryptedMedia(_ ciphertext: Data, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let session = sessionProvider?(),
              let plaintext = try? session.decryptMedia(ciphertext),
              let first = plaintext.first,
              let innerType = InnerPayloadType(rawValue: first) else {
            return
        }
        onPacketArrival?(now)

        switch innerType {
        case .udpPathAck:
            let body = plaintext.subdata(in: (plaintext.startIndex + 1)..<plaintext.endIndex)
            if let ackNonce = UDPProbeCodec.decodeNonce(from: body) {
                onUDPPathAck?(ackNonce)
            }

        case .videoShard:
            guard let shard = VideoShardPacket.decodeInner(plaintext) else { return }
            ackAccumulator.noteFrameObserved(shard.frameID)
            let result = lock.withLock { reassembler.ingest(shard, now: now) }

            if let maxAbandoned = result.allAbandonedFrameIDs.max() {
                sendCumulativeUDPFrameAck(
                    frameID: maxAbandoned,
                    hostTimestampUs: 0,
                    flags: [.abandoned],
                    decodeQueueDepth: videoDecoder.pendingQueueDepth
                )
            }
            if let completedFrame = result.completedFrame {
                videoDecoder.decode(completedFrame, reassemblyMs: result.reassemblyMs, completedAt: now)
            }
            if result.shouldRequestKeyframe {
                requestKeyframeThrottled(now: now)
            }

        case .latestFrameNotice:
            let body = plaintext.subdata(in: (plaintext.startIndex + 1)..<plaintext.endIndex)
            guard let notice = LatestFrameNoticePacket.decodeBody(body) else { return }
            let res = lock.withLock {
                reassembler.reconcileLatestHostFrame(hostLatestFrameID: notice.latestFrameID, now: now)
            }
            if let maxDropped = res.allAbandonedFrameIDs.max() {
                sendCumulativeUDPFrameAck(
                    frameID: maxDropped,
                    hostTimestampUs: 0,
                    flags: [.abandoned],
                    decodeQueueDepth: videoDecoder.pendingQueueDepth
                )
            }
            if res.shouldRequestKeyframe {
                requestKeyframeThrottled(now: now)
            }

        case .linkPong:
            if let pong = LinkPong(body: plaintext.dropFirst()) {
                onLinkPong?(pong, now)
            }

        case .audioFrame:
            if let audioPkt = AudioFramePacket.decodeInner(plaintext) {
                onAudioFrame?(audioPkt)
            }

        default:
            break
        }
    }

    /// Marks a decoded frame as presented (or abandoned when no renderer is available) and sends cumulative UDP ACK.
    public func markFramePresented(frameID: UInt32, hostTimestampUs: UInt64, flags: FrameAckFlags = []) {
        sendCumulativeUDPFrameAck(
            frameID: frameID,
            hostTimestampUs: hostTimestampUs,
            flags: flags,
            decodeQueueDepth: videoDecoder.pendingQueueDepth
        )
    }

    /// Marks a decoded frame superseded by a newer frame before display and advances cumulative UDP ACK.
    public func markFrameSuperseded(frameID: UInt32, hostTimestampUs: UInt64) {
        sendCumulativeUDPFrameAck(
            frameID: frameID,
            hostTimestampUs: hostTimestampUs,
            flags: [.superseded],
            decodeQueueDepth: videoDecoder.pendingQueueDepth
        )
    }

    /// Periodic 0.1s maintenance: re-sends latest cumulative ACK, abandons stalled partial frames, and retries keyframe requests.
    public func pollPeriodicMaintenance(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        isPathVerified: Bool = true
    ) {
        guard isPathVerified else { return }

        // 1. Re-send latest cumulative UDP ACK so a single lost ACK never triggers a 1s host stall
        if let session = sessionProvider?() {
            let depth = UInt8(min(255, max(0, videoDecoder.pendingQueueDepth)))
            if let ack = ackAccumulator.latestAckForRetransmit(decodeQueueDepth: depth),
               let encrypted = try? session.encryptMedia(ack.encodeInner()) {
                sendEncryptedUDP?(OuterPacket(type: .encryptedMedia, payload: encrypted))
            }
        }

        // 2. Abandon partial frames whose shards stopped arriving while other traffic continued
        let stallRes = lock.withLock { reassembler.pollStalledFrames(now: now) }
        if let maxDropped = stallRes.allAbandonedFrameIDs.max() {
            sendCumulativeUDPFrameAck(
                frameID: maxDropped,
                hostTimestampUs: 0,
                flags: [.abandoned],
                decodeQueueDepth: videoDecoder.pendingQueueDepth
            )
        }
        if stallRes.shouldRequestKeyframe {
            requestKeyframeThrottled(now: now)
        }

        // 3. Retry keyframe request every 0.25s while awaiting a keyframe and none is actively arriving
        let (awaitingReasm, receivingKey) = lock.withLock {
            (reassembler.isAwaitingKeyframe, reassembler.isReceivingKeyframe(now: now))
        }
        let awaitingAny = awaitingReasm || videoDecoder.isAwaitingKeyframe
        if keyframeScheduler.pollRetry(isAwaitingKeyframe: awaitingAny, isReceivingKeyframe: receivingKey, now: now) {
            onRequestKeyframe?()
        }
    }

    public func updateMaxBufferedFrames(forInFlightLimit limit: Int) {
        lock.withLock {
            reassembler.updateMaxBufferedFrames(forInFlightLimit: limit)
        }
    }

    public func recentLossStats(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> (lossRate: Double, sampleCount: Int) {
        lock.withLock { reassembler.recentLossStats(now: now) }
    }

    public var totalFECRecoveries: Int {
        lock.withLock { reassembler.totalFECRecoveries }
    }

    public var totalFramesDropped: Int {
        lock.withLock { reassembler.totalFramesDropped }
    }

    public var latestProcessedFrameID: UInt32 {
        ackAccumulator.latestProcessedFrameID
    }

    public var localPendingCount: Int {
        ackAccumulator.localPendingCount
    }

    public var pendingDecodeQueueDepth: Int {
        videoDecoder.pendingQueueDepth
    }

    /// Clears all frame-numbered state and resets decoder asynchronously (used on new session or disconnect).
    public func reset() {
        lock.withLock {
            reassembler.reset()
            ackAccumulator.reset()
            keyframeScheduler.reset()
        }
        videoDecoder.reset()
    }

    /// Synchronously clears all frame-numbered state and invalidates VideoToolbox decompression session.
    public func invalidateSync() {
        lock.withLock {
            reassembler.reset()
            ackAccumulator.reset()
            keyframeScheduler.reset()
        }
        videoDecoder.invalidateSync()
    }

    // MARK: - Private Helpers

    private func sendCumulativeUDPFrameAck(
        frameID: UInt32,
        hostTimestampUs: UInt64,
        flags: FrameAckFlags,
        decodeQueueDepth: Int
    ) {
        let depth = UInt8(min(255, max(0, decodeQueueDepth)))
        guard let ack = ackAccumulator.markProcessed(
            frameID: frameID,
            hostTimestampUs: hostTimestampUs,
            flags: flags,
            decodeQueueDepth: depth
        ) else {
            return
        }
        guard let session = sessionProvider?(),
              let encrypted = try? session.encryptMedia(ack.encodeInner()) else {
            return
        }
        sendEncryptedUDP?(OuterPacket(type: .encryptedMedia, payload: encrypted))
    }

    private func requestKeyframeThrottled(now: TimeInterval) {
        if keyframeScheduler.requestNow(now: now) {
            onRequestKeyframe?()
        }
    }
}

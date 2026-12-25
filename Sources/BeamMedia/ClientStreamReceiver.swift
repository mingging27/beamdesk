import Foundation
import CoreVideo
import BeamCore

/// Shared client-side encrypted UDP media receiver used by BOTH the iPad app and `BeamSelfCheck`.
/// Owns the full hot path: E2EE media decryption -> frame reassembly -> VideoToolbox decode -> cumulative UDP frame
/// ACKs, repair requests for lost packets and, when those do not help, keyframe requests.
public final class ClientStreamReceiver: @unchecked Sendable {
    private let lock = NSLock()
    private let reassembler = FrameReassembler()
    private let ackAccumulator = ClientAckAccumulator()
    private let keyframeScheduler: KeyframeRequestScheduler
    private var totalKeyframeRequests = 0
    let videoDecoder = VideoDecoder()

    public var sessionProvider: (@Sendable () -> E2EESession?)?
    public var sendEncryptedUDP: (@Sendable (OuterPacket) -> Void)?
    public var onRequestKeyframe: (@Sendable () -> Void)?
    public var onDecodedFrame: (@Sendable (CVPixelBuffer, DecodedFrameMetadata) -> Void)?
    public var onDecodeError: (@Sendable () -> Void)?
    public var onAudioFrame: (@Sendable (AudioFramePacket) -> Void)?
    public var onUDPPathAck: (@Sendable (UInt64) -> Void)?
    public var onLinkPong: (@Sendable (LinkPong, TimeInterval) -> Void)?
    public var onPacketArrival: (@Sendable (TimeInterval) -> Void)?
    /// How long to wait before repeating something because packets wait in line on the way to the Mac (`UplinkBacklog`).
    public var uplinkPause: (@Sendable (TimeInterval) -> TimeInterval)?

    public init(keyframeMinIntervalSeconds: TimeInterval = 0.25) {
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
                self.markFramePresented(frameID: meta.frameID, flags: [.abandoned])
            }
        }

        videoDecoder.setAbortHandler { [weak self] abandonedIDs, flags, shouldReqKey in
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
                self.sendCumulativeUDPFrameAck(frameID: maxID, flags: flags)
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
            if let nonce = UDPProbeCodec.decodeNonce(from: plaintext.dropFirst()) {
                onUDPPathAck?(nonce)
            }

        case .videoShard:
            guard let shard = VideoShardPacket.decodeInner(plaintext) else { return }
            ackAccumulator.noteFrameObserved(shard.frameID)
            act(on: lock.withLock { reassembler.ingest(shard, now: now) }, now: now)

        case .latestFrameNotice:
            guard let notice = LatestFrameNoticePacket.decodeBody(plaintext.dropFirst()) else { return }
            act(on: lock.withLock { reassembler.hostAnnounced(latestFrameID: notice.latestFrameID, now: now) }, now: now)

        case .linkPong:
            if let pong = LinkPong(body: plaintext.dropFirst()) {
                onLinkPong?(pong, now)
            }
            act(on: lock.withLock { reassembler.somethingElseArrived(now: now) }, now: now)

        case .audioFrame:
            if let audioPkt = AudioFramePacket.decodeInner(plaintext) {
                onAudioFrame?(audioPkt)
            }

        default:
            break
        }
    }

    /// Marks a decoded frame as presented (or abandoned when no renderer is available) and sends cumulative UDP ACK.
    public func markFramePresented(frameID: UInt32, flags: FrameAckFlags = []) {
        sendCumulativeUDPFrameAck(frameID: frameID, flags: flags)
    }

    /// Marks a decoded frame superseded by a newer frame before display and advances cumulative UDP ACK.
    public func markFrameSuperseded(frameID: UInt32) {
        sendCumulativeUDPFrameAck(frameID: frameID, flags: [.superseded])
    }

    /// Periodic 0.1s maintenance: re-sends latest cumulative ACK, gives up on frames that are lost for good, and retries
    /// keyframe requests.
    public func pollPeriodicMaintenance(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        // Re-send latest cumulative UDP ACK so a single lost ACK never triggers a 1s host stall
        if let ack = ackAccumulator.latestAckForRetransmit(at: now, pause: uplinkPause?(now) ?? 0) { send(ack.encodeInner()) }

        act(on: lock.withLock { reassembler.poll(now: now) }, now: now)

        // Retry keyframe request every 0.25s while awaiting a keyframe and none is actively arriving
        let (awaitingReasm, receivingKey) = lock.withLock { (reassembler.isAwaitingKeyframe, reassembler.isReceivingKeyframe) }
        let awaitingAny = awaitingReasm || videoDecoder.isAwaitingKeyframe
        if keyframeScheduler.pollRetry(isAwaitingKeyframe: awaitingAny, isReceivingKeyframe: receivingKey, now: now) {
            requestKeyframe()
        }
    }

    /// Call with every measured round trip. It decides how long to wait for a packet that was asked for.
    public func roundTripMeasured(_ seconds: TimeInterval) {
        lock.withLock { reassembler.roundTrip += (seconds - reassembler.roundTrip) / 8 }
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

    /// Everything that went wrong since the app was started.
    public var totals: [String: Int] {
        lock.withLock {
            [
                "packetsReplacedByParity": reassembler.totalFECRecoveries,
                "framesRepaired": reassembler.totalFramesRepaired,
                "framesLost": reassembler.totalFramesDropped,
                "keyframeRequests": totalKeyframeRequests
            ]
        }
    }

    public var localPendingCount: Int {
        ackAccumulator.localPendingCount
    }

    /// Clears all frame-numbered state and resets decoder asynchronously (used on new session or disconnect).
    public func reset() {
        forgetFrames()
        videoDecoder.reset()
    }

    /// Synchronously clears all frame-numbered state and invalidates VideoToolbox decompression session.
    public func invalidateSync() {
        forgetFrames()
        videoDecoder.invalidateSync()
    }

    private func forgetFrames() {
        lock.withLock {
            reassembler.reset()
            ackAccumulator.reset()
            keyframeScheduler.reset()
        }
    }

    // MARK: - Reacting to what the reassembler found

    private func act(on result: ReassemblyResult, now: TimeInterval) {
        if let newestAbandoned = result.abandonedFrameIDs.last {
            sendCumulativeUDPFrameAck(frameID: newestAbandoned, flags: [.abandoned])
        }
        if !result.missing.isEmpty { send(RepairRequest(frames: result.missing).encodeInner()) }
        for completed in result.completed {
            videoDecoder.decode(completed.frame, reassemblyMs: completed.reassemblyMs, completedAt: now)
        }
        if result.shouldRequestKeyframe {
            requestKeyframeThrottled(now: now)
        }
    }

    private func sendCumulativeUDPFrameAck(frameID: UInt32, flags: FrameAckFlags) {
        if let ack = ackAccumulator.markProcessed(frameID: frameID, flags: flags) { send(ack.encodeInner()) }
    }

    private func send(_ inner: Data) {
        guard let encrypted = try? sessionProvider?()?.encryptMedia(inner) else { return }
        sendEncryptedUDP?(OuterPacket(type: .encryptedMedia, payload: encrypted))
    }

    private func requestKeyframeThrottled(now: TimeInterval) {
        if keyframeScheduler.requestNow(now: now) { requestKeyframe() }
    }

    private func requestKeyframe() {
        lock.withLock { totalKeyframeRequests += 1 }
        onRequestKeyframe?()
    }
}

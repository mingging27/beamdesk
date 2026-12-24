import Foundation
import BeamCore

/// Shared macOS video transmit, ACK, pacing, and quality-control pipeline used by BOTH `HostServer` and `BeamSelfCheck`.
/// Owns: encoded frame -> FEC sharding -> E2EE media encryption -> single ordered UDP send queue -> sending lost packets
/// again -> cumulative UDP ACK processing -> unified `LinkEstimator` -> `CodingQualityController` ->
/// static-screen latest-frame announcements, ACK-stall recovery, and progressive sharpening.
public final class HostStreamPipeline: @unchecked Sendable {
    private let mediaSendQueue: DispatchQueue
    private let stateLock = NSLock()

    public let linkEstimator: LinkEstimator
    public let flowController: InFlightFrameController
    public let qualityController: CodingQualityController
    public let orderedSendQueue: OrderedVideoSendQueue
    public let latestFrameAnnouncer: LatestFrameAnnouncer
    public let sharpener: StaticScreenSharpener

    // Accessed exclusively on `mediaSendQueue`
    private var orderedSendTimer: DispatchSourceTimer?
    private var sentFrames = SentFrameStore()
    /// Of small frames whose other packets have not left yet.
    private var parityToSendLater: [UInt32: OuterPacket] = [:]

    /// Short enough not to notice, and longer than most of the moments in which a radio link loses everything.
    private static let parityDelay: DispatchTimeInterval = .milliseconds(18)

    // Protected by `stateLock`
    private var userConfig: StreamConfig
    private var path: TransportPathKind = .homeWiFi
    private var settling = LinkSettling(startedAt: 0)
    private var latestClientLossRate1s: Double = 0
    private var latestClientLossSampleCount1s: Int = 0

    public var canTransmit: (@Sendable () -> Bool)?
    public var sessionProvider: (@Sendable () -> E2EESession?)?
    public var sendEncryptedUDP: (@Sendable (OuterPacket) -> Void)?
    public var onDrainPendingSlot: (@Sendable () -> Void)?
    public var onApplyQualityDecision: (@Sendable (CodingQualityDecision) -> Void)?
    public var onRequestRecoveryKeyframe: (@Sendable () -> Void)?
    public var onEmitSharpeningPass: (@Sendable (StaticScreenSharpener.SharpenPass) -> Void)?
    public var onTelemetrySample: (@Sendable (_ bytesSent: Int, _ encodeMs: Double, _ width: Int, _ height: Int) -> Void)?
    public var onLog: (@Sendable (String, BeamLogLevel) -> Void)?

    public init(queueLabel: String = "com.beamdesk.host.media.tx", config: StreamConfig = .codingDefault()) {
        self.mediaSendQueue = DispatchQueue(label: queueLabel, qos: .userInteractive)
        self.userConfig = config
        self.linkEstimator = LinkEstimator()
        self.flowController = InFlightFrameController(targetFPS: config.fps, linkEstimator: linkEstimator)
        self.qualityController = CodingQualityController(config: config, linkEstimator: linkEstimator)
        self.orderedSendQueue = OrderedVideoSendQueue()
        self.latestFrameAnnouncer = LatestFrameAnnouncer()
        self.sharpener = StaticScreenSharpener()
    }

    public var inFlightCount: Int {
        flowController.inFlightCount
    }

    public func isSendingKeyframe(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        orderedSendQueue.isSendingKeyframe(at: now)
    }

    public func keyframeBudgetBytes(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Int {
        flowController.keyframeBudgetBytes(
            isCongested: qualityController.isCurrentlyCongested,
            fallbackKbps: qualityController.currentBitrateKbps,
            now: now
        )
    }

    private func sendBytesPerSecond(now: TimeInterval) -> Double {
        PacketPacer.bytesPerSecond(estimate: pacingBytesPerSec(now: now), isCongested: qualityController.isCurrentlyCongested)
    }

    private func pacingBytesPerSec(now: TimeInterval) -> Double {
        flowController.pacingBandwidthBytesPerSec(
            isCongested: qualityController.isCurrentlyCongested,
            fallbackKbps: qualityController.currentBitrateKbps,
            now: now
        )
    }

    /// What to capture and encode with right now: the settings, within what this connection allows and can carry.
    public var effectiveConfig: (config: StreamConfig, longEdgeOverride: Int?) {
        stateLock.withLock { qualityController.effectiveConfig(from: limitedConfigLocked) }
    }

    private var limitedConfigLocked: StreamConfig {
        userConfig.limited(to: path, isSettled: settling.isSettled)
    }

    public func syncFromUserConfig(_ config: StreamConfig) {
        stateLock.withLock {
            userConfig = config
            qualityController.syncFromUserConfig(limitedConfigLocked)
        }
    }

    /// Raises the quality of a connection from outside once its pings have been steady for a while.
    public func linkPingArrived(_ ping: LinkPing, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let raised = stateLock.withLock { () -> CodingQualityDecision? in
            guard path == .tailscale, !settling.isSettled else { return nil }
            settling.pingArrived(at: now, rtt: Double(ping.lastRTTUs) / 1_000_000)
            guard settling.isSettled else { return nil }
            let limits = limitedConfigLocked
            return qualityController.raiseLimits(fps: limits.fps, bitrateKbps: limits.targetBitrateKbps)
        }
        if let raised { onApplyQualityDecision?(raised) }
    }

    public func resetForNewSession(
        config: StreamConfig,
        path: TransportPathKind = .homeWiFi,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        resetSendQueue()
        stateLock.withLock {
            userConfig = config
            self.path = path
            settling = LinkSettling(startedAt: now)
            let limited = limitedConfigLocked
            latestClientLossRate1s = 0
            latestClientLossSampleCount1s = 0
            flowController.reset()
            flowController.updateTargetFPS(limited.fps)
            qualityController.reset(to: limited)
            sharpener.reset()
            latestFrameAnnouncer.reset()
        }
    }

    public func resetOnDisconnect() {
        resetSendQueue()
        stateLock.withLock {
            latestClientLossRate1s = 0
            latestClientLossSampleCount1s = 0
            flowController.reset()
            sharpener.reset()
            latestFrameAnnouncer.reset()
        }
    }

    public func resetSendQueue() {
        mediaSendQueue.sync {
            orderedSendTimer?.cancel()
            orderedSendTimer = nil
            orderedSendQueue.reset()
            sentFrames.removeAll()
            parityToSendLater.removeAll()
        }
    }

    /// Chunks, encrypts, and enqueues an encoded frame onto the single ordered UDP send queue so P-frames never overtake keyframes.
    public func submitEncodedFrame(_ frame: EncodedVideoFrame, encodeMs: Double) {
        if frame.isKeyframe {
            orderedSendQueue.reservePendingKeyframe()
        }
        mediaSendQueue.async { [weak self] in
            guard let self else { return }
            defer {
                if frame.isKeyframe {
                    self.orderedSendQueue.releasePendingKeyframe()
                }
            }
            guard self.canTransmit?() ?? false,
                  let session = self.sessionProvider?() else {
                return
            }

            let fecGroup = self.qualityController.fecGroupSize
            let shards = FrameChunker.chunk(
                frame: frame,
                fecEnabled: self.qualityController.fecEnabled,
                fecGroupSize: frame.isKeyframe ? min(4, fecGroup) : fecGroup
            )
            self.sentFrames.add(shards)
            var packets = Self.encrypt(shards, with: session)
            guard !packets.isEmpty else { return }
            let bytesSent = packets.reduce(0) { $0 + $1.sizeBytes }

            // The packets of a small frame leave together, so whatever hits one of them hits all. The parity packet takes
            // its own chance a moment later.
            if !frame.isKeyframe, let last = shards.last, last.isParity, last.group == 0 {
                self.parityToSendLater[frame.frameID] = packets.removeLast().packet
            }

            let now = ProcessInfo.processInfo.systemUptime
            self.flowController.updateFrameWireBytes(frameID: frame.frameID, wireBytes: bytesSent)
            self.orderedSendQueue.enqueueFrame(
                frameID: frame.frameID,
                isKeyframe: frame.isKeyframe,
                packets: packets,
                bytesPerSecond: self.sendBytesPerSecond(now: now),
                now: now
            )
            self.pumpOrderedSendQueueOnMediaQueue()
            self.onTelemetrySample?(bytesSent, encodeMs, Int(frame.width), Int(frame.height))
        }
    }

    private static func encrypt(_ shards: [VideoShardPacket], with session: E2EESession) -> [(packet: OuterPacket, sizeBytes: Int)] {
        shards.compactMap { shard in
            guard let encrypted = try? session.encryptMedia(shard.encodeInner()) else { return nil }
            let packet = OuterPacket(type: .encryptedMedia, payload: encrypted)
            return (packet, packet.encodedSize)
        }
    }

    /// Lost packets go out ahead of everything that waits in the queue, because the iPad can decode none of that before.
    private func sendAgain(_ request: RepairRequest) {
        mediaSendQueue.async { [weak self] in
            guard let self, self.canTransmit?() ?? false, let session = self.sessionProvider?() else { return }
            let packets = Self.encrypt(request.frames.flatMap { self.sentFrames.shards(for: $0) }, with: session)
            let offsets = PacketPacer.planSendOffsets(
                shardSizes: packets.map(\.sizeBytes),
                isKeyframe: false,
                bytesPerSecond: self.sendBytesPerSecond(now: ProcessInfo.processInfo.systemUptime)
            )
            for (packet, offset) in zip(packets.map(\.packet), offsets) {
                self.mediaSendQueue.asyncAfter(deadline: .now() + offset) { [weak self] in
                    guard let self, self.canTransmit?() ?? false else { return }
                    self.sendEncryptedUDP?(packet)
                }
            }
        }
    }

    public func sendAudioPacket(_ packet: AudioFramePacket) {
        sendAheadOfVideo(packet.encodeInner())
    }

    /// Sends something small without waiting for the video frames that are still being paced out.
    private func sendAheadOfVideo(_ inner: Data) {
        mediaSendQueue.async { [weak self] in
            guard let self, self.canTransmit?() ?? false,
                  let encrypted = try? self.sessionProvider?()?.encryptMedia(inner) else { return }
            self.sendEncryptedUDP?(OuterPacket(type: .encryptedMedia, payload: encrypted))
        }
    }

    /// Handles what the iPad says about the video.
    /// - Returns: the result, if it was an acknowledgement.
    @discardableResult
    public func handleFeedback(
        _ type: InnerPayloadType,
        body: Data,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> InFlightFrameController.AckResult? {
        switch type {
        case .frameAck:
            return FrameAckPacket.decodeBody(body).map { handleFrameAck($0, now: now) }
        case .repairRequest:
            if let request = RepairRequest(body: body) { sendAgain(request) }
            return nil
        default:
            return nil
        }
    }

    /// Processes a cumulative UDP `FrameAckPacket`, evaluates quality via the shared `LinkEstimator`, and drains any waiting slot.
    @discardableResult
    public func handleFrameAck(
        _ ack: FrameAckPacket,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> InFlightFrameController.AckResult {
        let result = flowController.onFrameAck(ack, now: now)
        if result.accepted {
            if result.recoveredFromAckStall {
                onLog?("UDP 회신 회복 확인 (프레임 #\(ack.latestProcessedFrameID)) → 정상 스트리밍 재개", .info)
            }
            evaluateAndApplyQuality(now: now)
            if result.shouldDrainPendingSlot {
                onDrainPendingSlot?()
            }
        }
        return result
    }

    /// Updates recent 1s loss telemetry reported by the client and reacts immediately if severe loss (>= 5% over >= 20 samples).
    public func updateClientLossReport(
        lossRate1s: Double,
        sampleCount1s: Int,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        stateLock.withLock {
            self.latestClientLossRate1s = lossRate1s
            self.latestClientLossSampleCount1s = sampleCount1s
        }
        if sampleCount1s >= 20 && lossRate1s >= 0.05 {
            evaluateAndApplyQuality(now: now)
        }
    }

    /// Single quality-evaluation entry point gathering all inputs for `CodingQualityController.evaluate`.
    private func evaluateAndApplyQuality(now: TimeInterval, isAckStalled: Bool = false) {
        let (isAdaptive, lossRate1s, lossSampleCount1s) = stateLock.withLock {
            (userConfig.adaptiveBitrate, latestClientLossRate1s, latestClientLossSampleCount1s)
        }
        guard isAdaptive else { return }
        onApplyQualityDecision?(qualityController.evaluate(
            now: now,
            lossRate1s: lossRate1s,
            lossSampleCount1s: lossSampleCount1s,
            deferredCaptureRatio1s: flowController.deferredCaptureRatio1s(now: now),
            isAckStalled: isAckStalled
        ))
    }

    /// Periodic 50ms host media sweep: latest-frame announcements, ACK-stall recovery keyframe, and static sharpening.
    public func tickMaintenance(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        enableSharpening: Bool = true
    ) {
        guard canTransmit?() ?? false else { return }

        // 1. Announce latest sent frameID on static screens
        if let notice = latestFrameAnnouncer.nextNoticeIfDue(now: now) {
            sendAheadOfVideo(notice.encodeInner())
        }

        // 2. ACK blackout detection & low-frequency recovery keyframe
        let sendingKey = orderedSendQueue.isSendingKeyframe(at: now)
        if flowController.shouldSendRecoveryKeyframe(now: now, isSendingKeyframe: sendingKey) {
            onLog?("UDP 회신 중단 감지 → 저빈도 회복 키프레임 전송", .warn)
            evaluateAndApplyQuality(now: now, isAckStalled: true)
            onRequestRecoveryKeyframe?()
            return
        }

        // 3. Progressive static-screen sharpening
        guard enableSharpening, !sendingKey else { return }
        if let pass = sharpener.nextPassIfDue(
            now: now,
            bandwidthBytesPerSec: pacingBytesPerSec(now: now),
            inFlightCount: flowController.inFlightCount
        ) {
            onEmitSharpeningPass?(pass)
        }
    }

    private func sendParityLater(ofFrame frameID: UInt32) {
        guard let parity = parityToSendLater.removeValue(forKey: frameID) else { return }
        mediaSendQueue.asyncAfter(deadline: .now() + Self.parityDelay) { [weak self] in
            guard let self, self.canTransmit?() ?? false else { return }
            self.sendEncryptedUDP?(parity)
        }
    }

    // MARK: - Private Ordered Send Queue Pump

    private func pumpOrderedSendQueueOnMediaQueue() {
        guard canTransmit?() ?? false else {
            orderedSendTimer?.cancel()
            orderedSendTimer = nil
            orderedSendQueue.reset()
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let pop = orderedSendQueue.popDueShards(upTo: now)
        for item in pop.shards {
            sendEncryptedUDP?(item.packet)
            if item.isLastShardOfFrame {
                latestFrameAnnouncer.noteFrameSent(frameID: item.frameID, at: now)
                sendParityLater(ofFrame: item.frameID)
            }
        }

        if !pop.completedKeyframeFrameIDs.isEmpty {
            onDrainPendingSlot?()
        }

        if let nextDue = pop.nextDueTime {
            let delay = max(0.0005, nextDue - ProcessInfo.processInfo.systemUptime)
            orderedSendTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: mediaSendQueue)
            timer.schedule(deadline: .now() + delay, leeway: .microseconds(500))
            timer.setEventHandler { [weak self] in
                self?.pumpOrderedSendQueueOnMediaQueue()
            }
            orderedSendTimer = timer
            timer.resume()
        } else {
            orderedSendTimer?.cancel()
            orderedSendTimer = nil
        }
    }
}

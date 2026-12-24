import Foundation
import BeamCore

/// Shared macOS video transmit, ACK, pacing, and quality-control pipeline used by BOTH `HostServer` and `BeamSelfCheck`.
/// Owns: encoded frame -> FEC sharding -> E2EE media encryption -> single ordered UDP send queue ->
/// cumulative UDP ACK processing -> unified `LinkEstimator` -> `CodingQualityController` ->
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

    // Protected by `stateLock`
    private var userConfig: StreamConfig
    private var path: TransportPathKind = .homeWiFi
    private var settling = LinkSettling(startedAt: 0)
    private var currentFECGroupSize: Int = 8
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

    public init(
        queueLabel: String = "com.beamdesk.host.media.tx",
        initialFPS: Int = StreamLimits.maxFPS,
        initialBitrateKbps: Int = StreamLimits.defaultCodingBitrateKbps,
        maxBitrateKbps: Int = StreamLimits.defaultCodingBitrateKbps,
        nativeLongEdge: Int = StreamLimits.codingMaxLongEdge,
        fecEnabled: Bool = true
    ) {
        self.mediaSendQueue = DispatchQueue(label: queueLabel, qos: .userInteractive)
        self.userConfig = StreamConfig(fps: initialFPS, targetBitrateKbps: maxBitrateKbps, fecEnabled: fecEnabled)
        self.linkEstimator = LinkEstimator()
        self.flowController = InFlightFrameController(targetFPS: initialFPS, linkEstimator: linkEstimator)
        self.qualityController = CodingQualityController(
            initialFPS: initialFPS,
            initialBitrateKbps: initialBitrateKbps,
            maxBitrateKbps: maxBitrateKbps,
            nativeLongEdge: nativeLongEdge,
            fecEnabled: fecEnabled,
            linkEstimator: linkEstimator
        )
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
            let config = limitedConfigLocked
            latestClientLossRate1s = 0
            latestClientLossSampleCount1s = 0
            currentFECGroupSize = 8
            flowController.reset()
            flowController.updateTargetFPS(config.fps)
            qualityController.reset(
                fps: config.fps,
                bitrateKbps: config.targetBitrateKbps,
                nativeLongEdge: config.resolutionPreset.maxLongEdge ?? StreamLimits.codingMaxLongEdge,
                fecEnabled: config.fecEnabled
            )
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

            let (fecEnabled, fecGroup) = self.stateLock.withLock {
                (self.qualityController.fecEnabled, self.currentFECGroupSize)
            }
            let effectiveFECGroup = frame.isKeyframe ? min(4, fecGroup) : fecGroup
            let shards = FrameChunker.chunk(frame: frame, fecEnabled: fecEnabled, fecGroupSize: effectiveFECGroup)
            var prepared: [(packet: OuterPacket, sizeBytes: Int)] = []
            prepared.reserveCapacity(shards.count)
            var bytesSent = 0

            for shard in shards {
                let inner = shard.encodeInner()
                guard let encrypted = try? session.encryptMedia(inner) else { continue }
                let outer = OuterPacket(type: .encryptedMedia, payload: encrypted)
                let size = outer.encodedSize
                bytesSent += size
                prepared.append((outer, size))
            }
            guard !prepared.isEmpty else { return }

            let now = ProcessInfo.processInfo.systemUptime
            self.flowController.updateFrameWireBytes(frameID: frame.frameID, wireBytes: bytesSent)

            let pacingBps = self.flowController.pacingBandwidthBytesPerSec(
                isCongested: self.qualityController.isCurrentlyCongested,
                fallbackKbps: self.qualityController.currentBitrateKbps,
                now: now
            )

            _ = self.orderedSendQueue.enqueueFrame(
                frameID: frame.frameID,
                isKeyframe: frame.isKeyframe,
                packets: prepared,
                bandwidthBytesPerSec: pacingBps,
                now: now
            )
            self.pumpOrderedSendQueueOnMediaQueue()
            self.onTelemetrySample?(bytesSent, encodeMs, Int(frame.width), Int(frame.height))
        }
    }

    public func sendAudioPacket(_ packet: AudioFramePacket) {
        mediaSendQueue.async { [weak self] in
            guard let self, self.canTransmit?() ?? false,
                  let session = self.sessionProvider?() else { return }
            let inner = packet.encodeInner()
            guard let encrypted = try? session.encryptMedia(inner) else { return }
            self.sendEncryptedUDP?(OuterPacket(type: .encryptedMedia, payload: encrypted))
        }
    }

    public func sendLatestFrameNotice(_ notice: LatestFrameNoticePacket) {
        mediaSendQueue.async { [weak self] in
            guard let self, self.canTransmit?() ?? false,
                  let session = self.sessionProvider?() else { return }
            guard let encrypted = try? session.encryptMedia(notice.encodeInner()) else { return }
            self.sendEncryptedUDP?(OuterPacket(type: .encryptedMedia, payload: encrypted))
        }
    }

    /// Processes a cumulative UDP `FrameAckPacket`, evaluates quality via the shared `LinkEstimator`, and drains any waiting slot.
    @discardableResult
    public func handleFrameAck(
        _ ack: FrameAckPacket,
        adaptiveEnabled: Bool,
        lossRateOverride: Double? = nil,
        lossSampleCountOverride: Int? = nil,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> InFlightFrameController.AckResult {
        let result = flowController.onFrameAck(ack, now: now)
        if result.accepted {
            if result.recoveredFromAckStall {
                onLog?("UDP 회신 회복 확인 (프레임 #\(ack.latestProcessedFrameID)) → 정상 스트리밍 재개", .info)
            }
            evaluateAndApplyQuality(
                adaptiveEnabled: adaptiveEnabled,
                now: now,
                lossRateOverride: lossRateOverride,
                lossSampleCountOverride: lossSampleCountOverride,
                throughputBytesPerSec: result.measuredThroughputBytesPerSec,
                isAckStalled: false
            )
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
        adaptiveEnabled: Bool,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        stateLock.withLock {
            self.latestClientLossRate1s = lossRate1s
            self.latestClientLossSampleCount1s = sampleCount1s
        }
        if adaptiveEnabled && sampleCount1s >= 20 && lossRate1s >= 0.05 {
            evaluateAndApplyQuality(
                adaptiveEnabled: adaptiveEnabled,
                now: now,
                lossRateOverride: lossRate1s,
                lossSampleCountOverride: sampleCount1s,
                isAckStalled: false
            )
        }
    }

    /// Single quality-evaluation entry point gathering all inputs for `CodingQualityController.evaluate`.
    public func evaluateAndApplyQuality(
        adaptiveEnabled: Bool,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        lossRateOverride: Double? = nil,
        lossSampleCountOverride: Int? = nil,
        throughputBytesPerSec: Double? = nil,
        isAckStalled: Bool = false
    ) {
        guard adaptiveEnabled else { return }
        let (loss1s, lossSamples) = stateLock.withLock {
            (
                lossRateOverride ?? self.latestClientLossRate1s,
                lossSampleCountOverride ?? self.latestClientLossSampleCount1s
            )
        }
        let decision = qualityController.evaluate(
            now: now,
            lossRate1s: loss1s,
            lossSampleCount1s: lossSamples,
            deferredCaptureRatio1s: flowController.deferredCaptureRatio1s(now: now),
            throughputBytesPerSec: throughputBytesPerSec ?? linkEstimator.measuredThroughputBytesPerSec,
            isAckStalled: isAckStalled
        )
        stateLock.withLock {
            self.currentFECGroupSize = decision.fecGroupSize
        }
        onApplyQualityDecision?(decision)
    }

    /// Periodic 50ms host media sweep: latest-frame announcements, ACK-stall recovery keyframe, and static sharpening.
    public func tickMaintenance(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        adaptiveEnabled: Bool,
        enableSharpening: Bool = true
    ) {
        guard canTransmit?() ?? false else { return }

        // 1. Announce latest sent frameID on static screens (bypasses ordered video queue)
        if let notice = latestFrameAnnouncer.nextNoticeIfDue(now: now) {
            sendLatestFrameNotice(notice)
        }

        // 2. ACK blackout detection & low-frequency recovery keyframe
        let sendingKey = orderedSendQueue.isSendingKeyframe(at: now)
        if flowController.shouldSendRecoveryKeyframe(now: now, isSendingKeyframe: sendingKey) {
            onLog?("UDP 회신 중단 감지 → 저빈도 회복 키프레임 전송", .warn)
            evaluateAndApplyQuality(
                adaptiveEnabled: adaptiveEnabled,
                now: now,
                lossRateOverride: 1.0,
                lossSampleCountOverride: 20,
                isAckStalled: true
            )
            onRequestRecoveryKeyframe?()
            return
        }

        // 3. Progressive static-screen sharpening
        guard enableSharpening, !sendingKey else { return }
        let bwBps = flowController.pacingBandwidthBytesPerSec(
            isCongested: qualityController.isCurrentlyCongested,
            fallbackKbps: qualityController.currentBitrateKbps,
            now: now
        )
        if let pass = sharpener.nextPassIfDue(
            now: now,
            bandwidthBytesPerSec: bwBps,
            inFlightCount: flowController.inFlightCount,
            maxBitrateKbps: stateLock.withLock { limitedConfigLocked.targetBitrateKbps }
        ) {
            onEmitSharpeningPass?(pass)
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

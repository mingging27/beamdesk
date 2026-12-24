import Foundation

/// Host-side pre-encode in-flight frame & byte limiter with injectable time for deterministic simulation tests.
/// - Counts in-flight frames strictly via an explicit unacknowledged frame map (NEVER `sentID - ackedID`).
/// - Dynamic frame limit: `ceil(clampedBaseRTT / frameInterval) + 2` where `baseRTT` is the **lower 10% (p10)**
///   of RTT samples in the last 10s, capped at 200ms (preventing self-induced queueing delay from inflating the window).
/// - Additional byte-in-flight cap: `measuredThroughputBytesPerSec * (baseRTT + 60ms)`, while ALWAYS allowing at least 2 frames.
/// - Pre-encode gate: when at/above limit, caller does NOT encode and overwrites a single waiting slot;
///   already-encoded frames are never dropped.
/// - On ACK arrival, immediately signals draining the waiting slot so the final static scene is always sent.
/// - On ACK blackout, measures timeout from `max(lastAckReceivedAt, oldestUnackedSentAt)` so a long static screen
///   followed by new motion is never falsely treated as an ACK stall.
public final class InFlightFrameController: @unchecked Sendable {
    public enum CaptureDecision: Equatable, Sendable {
        case encodeImmediately
        case deferToWaitingSlot
    }

    public struct AckResult: Equatable, Sendable {
        public let accepted: Bool
        public let measuredRTTMs: Double?
        public let ackedFrameSentAt: TimeInterval?
        public let measuredThroughputBytesPerSec: Double?
        public let shouldDrainPendingSlot: Bool
        public let inFlightCount: Int
        public let inFlightBytes: Int
        public let inFlightLimit: Int
        public let inFlightByteLimit: Int?
        public let recoveredFromAckStall: Bool

        public init(
            accepted: Bool,
            measuredRTTMs: Double?,
            ackedFrameSentAt: TimeInterval? = nil,
            measuredThroughputBytesPerSec: Double?,
            shouldDrainPendingSlot: Bool,
            inFlightCount: Int,
            inFlightBytes: Int,
            inFlightLimit: Int,
            inFlightByteLimit: Int?,
            recoveredFromAckStall: Bool
        ) {
            self.accepted = accepted
            self.measuredRTTMs = measuredRTTMs
            self.ackedFrameSentAt = ackedFrameSentAt
            self.measuredThroughputBytesPerSec = measuredThroughputBytesPerSec
            self.shouldDrainPendingSlot = shouldDrainPendingSlot
            self.inFlightCount = inFlightCount
            self.inFlightBytes = inFlightBytes
            self.inFlightLimit = inFlightLimit
            self.inFlightByteLimit = inFlightByteLimit
            self.recoveredFromAckStall = recoveredFromAckStall
        }
    }

    private struct UnackedFrame {
        let sentAt: TimeInterval
        var wireBytes: Int
        let deliveredBytesAtSend: UInt64
        let deliveredTimeAtSend: TimeInterval
        let wasAppLimited: Bool
    }

    public static let maxEffectiveRTTMs: Double = 200.0
    public static let rttWindowSeconds: TimeInterval = 10.0
    public static let byteBudgetHeadroomSeconds: TimeInterval = 0.060
    public static let alwaysAllowedMinFrames: Int = 2

    private let lock = NSLock()
    public let linkEstimator: LinkEstimator
    private var targetFPS: Int
    private let ackStallTimeoutSeconds: TimeInterval
    private let recoveryKeyframeIntervalSeconds: TimeInterval

    /// Explicit map of unacknowledged `frameID -> UnackedFrame` (never computed by subtracting frame IDs).
    private var unackedFrames: [UInt32: UnackedFrame] = [:]
    /// Frames currently submitted to VideoToolbox whose encoded output has not yet been emitted.
    private var pendingEncodeCount: Int = 0
    /// Monotonic generation bumped on every pipeline reconfigure/reset so stale encoder callbacks cannot mutate new counts.
    private var activePipelineGeneration: UInt64 = 0
    private var highestSentFrameID: UInt32 = 0
    private var highestAckedFrameID: UInt32 = 0
    private var captureDecisions1s: [(time: TimeInterval, deferred: Bool)] = []
    private var deliveredBytesTotal: UInt64 = 0
    private var lastKnownFrameBytes: Int = 0

    private var hasPendingFrame: Bool = false
    private var lastRecoveryKeyframeAt: TimeInterval? = nil
    private var isInAckStallRecovery: Bool = false

    public init(
        targetFPS: Int = StreamLimits.maxFPS,
        defaultInitialRTTMs: Double = 30.0,
        ackStallTimeoutSeconds: TimeInterval = 1.0,
        recoveryKeyframeIntervalSeconds: TimeInterval = 1.0,
        linkEstimator: LinkEstimator? = nil
    ) {
        self.linkEstimator = linkEstimator ?? LinkEstimator(defaultInitialRTTMs: defaultInitialRTTMs)
        self.targetFPS = max(1, min(StreamLimits.maxFPS, targetFPS))
        self.ackStallTimeoutSeconds = max(0.2, ackStallTimeoutSeconds)
        self.recoveryKeyframeIntervalSeconds = max(0.25, recoveryKeyframeIntervalSeconds)
    }

    /// Computes `ceil(clampedBaseRTT / frameInterval) + 2` with RTT clamped to `[0, 200ms]`.
    public static func computeInFlightLimit(baseRTTMs: Double, targetFPS: Int) -> Int {
        let fps = max(1, min(StreamLimits.maxFPS, targetFPS))
        let clampedRTT = max(0.0, min(Self.maxEffectiveRTTMs, baseRTTMs))
        let framesInRTT = (clampedRTT * Double(fps)) / 1_000.0
        return max(Self.alwaysAllowedMinFrames, Int(ceil(framesInRTT)) + 2)
    }

    /// Backward-compatible alias calling `computeInFlightLimit(baseRTTMs:targetFPS:)`.
    public static func computeInFlightLimit(medianRTTMs: Double, targetFPS: Int) -> Int {
        computeInFlightLimit(baseRTTMs: medianRTTMs, targetFPS: targetFPS)
    }

    /// Full session reset — call ONLY when a client session connects or disconnects (NOT on mid-session config updates).
    public func reset() {
        linkEstimator.reset()
        lock.withLock {
            unackedFrames.removeAll()
            pendingEncodeCount = 0
            activePipelineGeneration &+= 1
            highestSentFrameID = 0
            highestAckedFrameID = 0
            captureDecisions1s.removeAll()
            deliveredBytesTotal = 0
            lastKnownFrameBytes = 0
            hasPendingFrame = false
            lastRecoveryKeyframeAt = nil
            isInAckStallRecovery = false
        }
    }

    /// Mid-session pipeline reconfigure (call AFTER the old encoder has been invalidated so no old frames enter).
    /// Bumps `activePipelineGeneration` so any late callback from a prior generation is ignored, while preserving
    /// monotonic `highestAckedFrameID`, in-flight wire frames, and RTT/throughput estimators.
    @discardableResult
    public func onPipelineReconfigured(targetFPS: Int) -> UInt64 {
        lock.withLock {
            self.targetFPS = max(1, min(60, targetFPS))
            self.activePipelineGeneration &+= 1
            self.pendingEncodeCount = 0
            self.hasPendingFrame = false
            self.isInAckStallRecovery = false
            self.lastRecoveryKeyframeAt = nil
            return self.activePipelineGeneration
        }
    }

    public var currentPipelineGeneration: UInt64 {
        lock.withLock { activePipelineGeneration }
    }

    public func updateTargetFPS(_ fps: Int) {
        lock.withLock {
            targetFPS = max(1, min(60, fps))
        }
    }

    public var inFlightCount: Int {
        lock.withLock { unackedFrames.count + pendingEncodeCount }
    }

    public var inFlightBytes: Int {
        lock.withLock { currentInFlightBytesLocked() }
    }

    public var pendingFrameWaiting: Bool {
        lock.withLock { hasPendingFrame }
    }

    public var inAckStallRecovery: Bool {
        lock.withLock { isInAckStallRecovery }
    }

    public var measuredThroughputBytesPerSec: Double? {
        linkEstimator.measuredThroughputBytesPerSec
    }

    public func peakThroughputBytesPerSec10s(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double? {
        linkEstimator.peakThroughputBytesPerSec10s(now: now)
    }

    public func pacingBandwidthBytesPerSec(
        isCongested: Bool,
        fallbackKbps: Int,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Double {
        linkEstimator.pacingBandwidthBytesPerSec(isCongested: isCongested, fallbackKbps: fallbackKbps, now: now)
    }

    /// Target maximum keyframe size (`<= 0.5s` of current bandwidth, targeting `~0.20s` capped at 150 KB
    /// so mid-stream recovery keyframes never stall > 500ms; remaining sharpness is filled in by progressive sharpening).
    public func keyframeBudgetBytes(
        isCongested: Bool,
        fallbackKbps: Int,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Int {
        let bw = pacingBandwidthBytesPerSec(isCongested: isCongested, fallbackKbps: fallbackKbps, now: now)
        let target = Int((bw * 0.20).rounded())
        return max(16_000, min(150_000, target))
    }

    /// Fraction of captures in the last 1 second that were deferred to the waiting slot due to transmit gating (`[0.0, 1.0]`).
    public func deferredCaptureRatio1s(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double {
        lock.withLock {
            pruneCaptureDecisionsLocked(now: now)
            guard !captureDecisions1s.isEmpty else { return 0 }
            let deferred = captureDecisions1s.reduce(0) { $0 + ($1.deferred ? 1 : 0) }
            return Double(deferred) / Double(captureDecisions1s.count)
        }
    }

    /// Records a frame entering the asynchronous encoder before a wire `frameID` is assigned in output order.
    /// Ignores submissions from a stale pipeline generation (`generation != currentPipelineGeneration`).
    @discardableResult
    public func didBeginEncoding(fromPendingSlot: Bool = false, generation: UInt64? = nil) -> Bool {
        lock.withLock {
            if let gen = generation, gen != activePipelineGeneration {
                return false
            }
            pendingEncodeCount += 1
            if fromPendingSlot {
                hasPendingFrame = false
            }
            return true
        }
    }

    /// Releases a pending-encode slot when the encoder drops/fails a frame without producing output (zero `frameID` gap).
    /// Ignores callbacks from a stale pipeline generation.
    public func didDropBeforeOutput(generation: UInt64? = nil) {
        lock.withLock {
            if let gen = generation, gen != activePipelineGeneration {
                return
            }
            pendingEncodeCount = max(0, pendingEncodeCount - 1)
        }
    }

    /// Lower 10% (p10) RTT over the last 10 seconds — isolates queue-free base RTT (cached for 0.1s).
    public func baseRTTMs(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double {
        linkEstimator.baseRTTMs(now: now)
    }

    /// Median (p50) RTT over the last 10 seconds (diagnostic/telemetry helper).
    public func medianRTTMs(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double {
        linkEstimator.medianRTTMs(now: now)
    }

    public func currentLimit(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Int {
        lock.withLock {
            return currentLimitLocked(now: now)
        }
    }

    public func currentByteLimit(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Int? {
        lock.withLock {
            return currentByteLimitLocked(now: now)
        }
    }

    /// Pure read check used when draining the waiting slot (does not append a duplicate sample to `captureDecisions1s`).
    public func canEncodeNow(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        isSendingKeyframe: Bool = false
    ) -> Bool {
        guard !isSendingKeyframe else { return false }
        return lock.withLock {
            return canSendMoreLocked(now: now)
        }
    }

    /// Called BEFORE encoding each captured screen frame.
    /// Defers to the waiting slot while a keyframe is being paced out (`isSendingKeyframe == true`),
    /// otherwise permits up to 2 frames and enforces both frame-count and byte-in-flight limits.
    public func onCaptureArrival(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        isSendingKeyframe: Bool = false
    ) -> CaptureDecision {
        lock.withLock {
            pruneCaptureDecisionsLocked(now: now)
            if isSendingKeyframe {
                // Deferrals caused solely by ordered keyframe transmission are excluded from `deferredCaptureRatio1s`
                hasPendingFrame = true
                return .deferToWaitingSlot
            }
            let decision: CaptureDecision
            if canSendMoreLocked(now: now) {
                decision = .encodeImmediately
            } else {
                hasPendingFrame = true
                decision = .deferToWaitingSlot
            }
            captureDecisions1s.append((time: now, deferred: decision == .deferToWaitingSlot))
            return decision
        }
    }

    /// Records that a frame was produced/submitted and will be transmitted over UDP.
    /// Pass `fromPendingEncode: true` when transitioning a frame that was counted via `didBeginEncoding()`.
    /// If `generation` is provided and does not match `currentPipelineGeneration`, the stale callback is ignored cleanly.
    @discardableResult
    public func didSubmitFrame(
        frameID: UInt32,
        wireBytes: Int = 0,
        fromPendingSlot: Bool = false,
        fromPendingEncode: Bool = false,
        isRecoveryKeyframe: Bool = false,
        generation: UInt64? = nil,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        guard frameID != 0 else { return false }
        return lock.withLock {
            if let gen = generation, gen != activePipelineGeneration {
                return false
            }
            if fromPendingEncode {
                pendingEncodeCount = max(0, pendingEncodeCount - 1)
            }
            let effectiveBytes = wireBytes > 0 ? wireBytes : lastKnownFrameBytes
            if wireBytes > 0 {
                lastKnownFrameBytes = wireBytes
            }
            let frameInterval = 1.0 / Double(max(1, targetFPS))
            let lastAckAt = linkEstimator.lastAckTime
            let wasIdle = unackedFrames.isEmpty && (lastAckAt == nil || (now - lastAckAt!) > frameInterval * 2.5)
            let deliveredTimeAnchor = wasIdle ? now : (lastAckAt ?? now)

            unackedFrames[frameID] = UnackedFrame(
                sentAt: now,
                wireBytes: effectiveBytes,
                deliveredBytesAtSend: deliveredBytesTotal,
                deliveredTimeAtSend: deliveredTimeAnchor,
                wasAppLimited: wasIdle
            )
            if frameID > highestSentFrameID {
                highestSentFrameID = frameID
            }
            if fromPendingSlot {
                hasPendingFrame = false
            }
            if isRecoveryKeyframe {
                lastRecoveryKeyframeAt = now
                isInAckStallRecovery = true
            }
            return true
        }
    }

    /// Updates exact encrypted UDP wire bytes once a submitted frame is serialized for transmission.
    public func updateFrameWireBytes(frameID: UInt32, wireBytes: Int) {
        guard frameID != 0, wireBytes > 0 else { return }
        lock.withLock {
            lastKnownFrameBytes = wireBytes
            if var entry = unackedFrames[frameID] {
                entry.wireBytes = wireBytes
                unackedFrames[frameID] = entry
            }
        }
    }

    /// Removes a frame from `unackedFrames` if VideoToolbox failed synchronously before producing output.
    public func cancelUnackedFrame(_ frameID: UInt32) {
        guard frameID != 0 else { return }
        lock.withLock {
            _ = unackedFrames.removeValue(forKey: frameID)
        }
    }

    /// Handles a cumulative UDP `FrameAckPacket` from the iPad client.
    public func onFrameAck(
        _ ack: FrameAckPacket,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> AckResult {
        lock.withLock {
            guard ack.latestProcessedFrameID > highestAckedFrameID,
                  ack.latestProcessedFrameID <= highestSentFrameID else {
                return AckResult(
                    accepted: false,
                    measuredRTTMs: nil,
                    measuredThroughputBytesPerSec: linkEstimator.measuredThroughputBytesPerSec,
                    shouldDrainPendingSlot: false,
                    inFlightCount: unackedFrames.count,
                    inFlightBytes: currentInFlightBytesLocked(),
                    inFlightLimit: currentLimitLocked(now: now),
                    inFlightByteLimit: currentByteLimitLocked(now: now),
                    recoveredFromAckStall: false
                )
            }

            let wasStalled = isInAckStallRecovery
            let ackedEntries = unackedFrames.filter { $0.key <= ack.latestProcessedFrameID }
            let ackedBytes = ackedEntries.values.reduce(0) { $0 + $1.wireBytes }
            let oldestAckedSentAt = ackedEntries.values.map(\.sentAt).min()

            var measuredRTT: Double? = nil
            var ackedSentAt: TimeInterval? = nil
            var sampleBps: Double? = nil
            let isCleanDelivery = !ack.flags.contains(.abandoned) && !ack.flags.contains(.retransmit)

            if isCleanDelivery {
                if ackedBytes > 0 {
                    deliveredBytesTotal &+= UInt64(ackedBytes)
                }

                if let ackedTarget = ackedEntries[ack.latestProcessedFrameID] {
                    ackedSentAt = ackedTarget.sentAt
                    measuredRTT = max(0.0, (now - ackedTarget.sentAt) * 1_000.0)
                    if !ackedTarget.wasAppLimited && deliveredBytesTotal > ackedTarget.deliveredBytesAtSend {
                        let deliveredDelta = Double(deliveredBytesTotal - ackedTarget.deliveredBytesAtSend)
                        let dt = now - ackedTarget.deliveredTimeAtSend
                        if dt >= 0.004 && deliveredDelta > 0 {
                            sampleBps = deliveredDelta / dt
                        }
                    }
                }
            }

            linkEstimator.recordAckDelivery(
                rttMs: measuredRTT,
                frameSentAt: ackedSentAt,
                oldestAckedSentAt: oldestAckedSentAt,
                deliveryRateSampleBps: sampleBps,
                now: now
            )

            highestAckedFrameID = ack.latestProcessedFrameID
            isInAckStallRecovery = false
            lastRecoveryKeyframeAt = nil

            // Cumulative prune: every frame <= latestProcessedFrameID is now acknowledged
            unackedFrames = unackedFrames.filter { $0.key > ack.latestProcessedFrameID }

            let limit = currentLimitLocked(now: now)
            let byteLimit = currentByteLimitLocked(now: now)
            let shouldDrain = hasPendingFrame && canSendMoreLocked(now: now)

            return AckResult(
                accepted: true,
                measuredRTTMs: measuredRTT,
                ackedFrameSentAt: ackedSentAt,
                measuredThroughputBytesPerSec: linkEstimator.measuredThroughputBytesPerSec,
                shouldDrainPendingSlot: shouldDrain,
                inFlightCount: unackedFrames.count,
                inFlightBytes: currentInFlightBytesLocked(),
                inFlightLimit: limit,
                inFlightByteLimit: byteLimit,
                recoveredFromAckStall: wasStalled
            )
        }
    }

    /// Periodic tick: when ACKs have stopped and sending is blocked, permits a low-frequency recovery keyframe.
    public func shouldSendRecoveryKeyframe(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        isSendingKeyframe: Bool = false
    ) -> Bool {
        guard !isSendingKeyframe else { return false }
        return lock.withLock {
            let isBlocked = !unackedFrames.isEmpty && (!canSendMoreLocked(now: now) || isInAckStallRecovery)
            guard isBlocked else { return false }

            let oldestUnackedSentAt = unackedFrames.values.map(\.sentAt).min()
            let referenceTime: TimeInterval
            switch (linkEstimator.lastAckTime, oldestUnackedSentAt) {
            case let (ackT?, unackedT?):
                referenceTime = max(ackT, unackedT)
            case let (ackT?, nil):
                referenceTime = ackT
            case let (nil, unackedT?):
                referenceTime = unackedT
            case (nil, nil):
                referenceTime = now
            }

            guard (now - referenceTime) >= ackStallTimeoutSeconds else {
                return false
            }

            if let lastRec = lastRecoveryKeyframeAt, (now - lastRec) < recoveryKeyframeIntervalSeconds {
                return false
            }

            isInAckStallRecovery = true
            lastRecoveryKeyframeAt = now
            return true
        }
    }

    /// Allows injecting an RTT sample directly (e.g. from initial handshake or tests).
    public func recordRTTSample(rttMs: Double, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        linkEstimator.recordExternalRTTSample(rttMs: rttMs, now: now)
    }

    private func canSendMoreLocked(now: TimeInterval) -> Bool {
        if isInAckStallRecovery { return false }
        let totalInFlight = unackedFrames.count + pendingEncodeCount
        if totalInFlight < Self.alwaysAllowedMinFrames {
            return true
        }
        guard totalInFlight < currentLimitLocked(now: now) else {
            return false
        }
        if let byteLimit = currentByteLimitLocked(now: now) {
            let nextBytes = max(0, lastKnownFrameBytes)
            return (currentInFlightBytesLocked() + nextBytes) <= byteLimit
        }
        return true
    }

    private func pruneCaptureDecisionsLocked(now: TimeInterval) {
        let cutoff = now - 1.0
        if let firstValid = captureDecisions1s.firstIndex(where: { $0.time >= cutoff }) {
            if firstValid > 0 { captureDecisions1s.removeFirst(firstValid) }
        } else if !captureDecisions1s.isEmpty {
            captureDecisions1s.removeAll(keepingCapacity: true)
        }
    }

    private func currentInFlightBytesLocked() -> Int {
        unackedFrames.values.reduce(0) { $0 + $1.wireBytes }
    }

    private func currentLimitLocked(now: TimeInterval) -> Int {
        Self.computeInFlightLimit(baseRTTMs: linkEstimator.baseRTTMs(now: now), targetFPS: targetFPS)
    }

    private func currentByteLimitLocked(now: TimeInterval) -> Int? {
        guard let bps = linkEstimator.measuredThroughputBytesPerSec, bps > 0 else { return nil }
        guard linkEstimator.isRecentlyQueued(now: now, withinSeconds: 1.0) else { return nil }
        let clampedBaseRTTSec = max(0.0, min(Self.maxEffectiveRTTMs, linkEstimator.baseRTTMs(now: now))) / 1_000.0
        let budget = bps * (clampedBaseRTTSec + Self.byteBudgetHeadroomSeconds)
        return max(1, Int(budget.rounded()))
    }
}

import Foundation

/// Flags carried by per-frame cumulative UDP `FrameAckPacket`.
public struct FrameAckFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// Frame was abandoned (e.g., reassembler drop, decode flush, or decode error) rather than presented.
    public static let abandoned = FrameAckFlags(rawValue: 1 << 0)
    /// Client decode queue exceeded 3 frames and was flushed.
    public static let decodeQueueOverflow = FrameAckFlags(rawValue: 1 << 1)
    /// Client hardware decoder reported an error on this frame.
    public static let decodeError = FrameAckFlags(rawValue: 1 << 2)
    /// Frame was superseded by a newer frame in the coalescing draw gate before drawing.
    public static let superseded = FrameAckFlags(rawValue: 1 << 3)
    /// Periodic 0.1s retransmission of the latest cumulative ACK (recovers lost final ACK quickly without skewing RTT/throughput).
    public static let retransmit = FrameAckFlags(rawValue: 1 << 4)
}

/// Compact 15-byte cumulative UDP acknowledgement sent per processed/abandoned frame (`InnerPayloadType.frameAck = 0x36`).
/// Layout: `[type:1][latestProcessedFrameID:4][echoedHostTimestampUs:8][flags:1][decodeQueueDepth:1]`
public struct FrameAckPacket: Sendable, Equatable {
    public static let encodedSize = 15

    public let latestProcessedFrameID: UInt32
    public let echoedHostTimestampUs: UInt64
    public let flags: FrameAckFlags
    public let decodeQueueDepth: UInt8

    public init(
        latestProcessedFrameID: UInt32,
        echoedHostTimestampUs: UInt64 = 0,
        flags: FrameAckFlags = [],
        decodeQueueDepth: UInt8 = 0
    ) {
        self.latestProcessedFrameID = latestProcessedFrameID
        self.echoedHostTimestampUs = echoedHostTimestampUs
        self.flags = flags
        self.decodeQueueDepth = decodeQueueDepth
    }

    public func encodeInner() -> Data {
        var out = Data(capacity: Self.encodedSize)
        out.append(InnerPayloadType.frameAck.rawValue)
        out.appendBigEndian(latestProcessedFrameID)
        out.appendBigEndian(echoedHostTimestampUs)
        out.append(flags.rawValue)
        out.append(decodeQueueDepth)
        return out
    }

    public static func decodeInner(_ data: Data) -> FrameAckPacket? {
        guard data.count >= Self.encodedSize else { return nil }
        let s = data.startIndex
        guard data[s] == InnerPayloadType.frameAck.rawValue,
              let frameID = data.readBigEndianUInt32(at: 1),
              let hostTs = data.readBigEndianUInt64(at: 5) else {
            return nil
        }
        return FrameAckPacket(
            latestProcessedFrameID: frameID,
            echoedHostTimestampUs: hostTs,
            flags: FrameAckFlags(rawValue: data[s + 13]),
            decodeQueueDepth: data[s + 14]
        )
    }

    public static func decodeBody(_ body: Data) -> FrameAckPacket? {
        guard body.count >= Self.encodedSize - 1 else { return nil }
        let s = body.startIndex
        guard let frameID = body.readBigEndianUInt32(at: 0),
              let hostTs = body.readBigEndianUInt64(at: 4) else {
            return nil
        }
        return FrameAckPacket(
            latestProcessedFrameID: frameID,
            echoedHostTimestampUs: hostTs,
            flags: FrameAckFlags(rawValue: body[s + 12]),
            decodeQueueDepth: body[s + 13]
        )
    }
}

/// Process-lifetime strictly monotonic frame ID sequence.
/// Never resets across mid-session encoder reconfigurations so iPad's `FrameReassembler` and `ClientAckAccumulator`
/// never drop newly configured frames or let stale pre-reconfigure ACKs block new frames.
public final class MonotonicFrameSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var counter: UInt32 = 0

    public init(startingAt initial: UInt32 = 0) {
        self.counter = initial
    }

    public var current: UInt32 {
        lock.withLock { counter }
    }

    public func next() -> UInt32 {
        lock.withLock {
            counter &+= 1
            if counter == 0 { counter = 1 }
            return counter
        }
    }
}

/// Ensures strictly increasing presentation timestamps (microseconds) even when re-encoding a buffered/static pixelBuffer.
public final class MonotonicPTSAdjuster: @unchecked Sendable {
    private let lock = NSLock()
    private var lastPTSUs: Int64?
    private var lastWallTime: TimeInterval?

    public init() {}

    public func reset() {
        lock.withLock {
            lastPTSUs = nil
            lastWallTime = nil
        }
    }

    /// Returns a PTS strictly greater than the previously encoded PTS.
    /// When `candidatePTSUs` is older than or equal to `lastPTSUs` (e.g. re-encoding a stored buffer),
    /// advances by the actual elapsed wall time (minimum 1,000 us = 1 ms) so VideoToolbox rate control sees real cadence.
    public func nextPTSUs(
        candidatePTSUs: Int64,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Int64 {
        lock.withLock {
            let result: Int64
            if let prev = lastPTSUs {
                if candidatePTSUs > prev {
                    result = candidatePTSUs
                } else {
                    let elapsedUs: Int64
                    if let prevWall = lastWallTime, now > prevWall {
                        elapsedUs = max(1_000, Int64((now - prevWall) * 1_000_000.0))
                    } else {
                        elapsedUs = 1_000
                    }
                    result = prev + elapsedUs
                }
            } else {
                result = candidatePTSUs
            }
            lastPTSUs = result
            lastWallTime = now
            return result
        }
    }
}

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
    private var targetFPS: Int
    private let defaultInitialRTTMs: Double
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
    private var rttSamples: [(time: TimeInterval, rttMs: Double)] = []
    private var cachedBaseRTTMs: Double? = nil
    private var cachedBaseRTTAt: TimeInterval = -.infinity
    private var cachedBaseRTTSampleCount: Int = 0
    private var throughputWindow10s: [(time: TimeInterval, bytesPerSec: Double)] = []
    private var captureDecisions1s: [(time: TimeInterval, deferred: Bool)] = []
    private var deliveredBytesTotal: UInt64 = 0
    private var measuredThroughputBps: Double? = nil
    private var lastKnownFrameBytes: Int = 0

    private var hasPendingFrame: Bool = false
    private var lastAckReceivedAt: TimeInterval? = nil
    private var consecutiveQueuedAcks: Int = 0
    private var lastQueueingObservedAt: TimeInterval = -.infinity
    private var stallEndedAt: TimeInterval = -.infinity
    private var lastRecoveryKeyframeAt: TimeInterval? = nil
    private var isInAckStallRecovery: Bool = false

    public init(
        targetFPS: Int = StreamLimits.maxFPS,
        defaultInitialRTTMs: Double = 30.0,
        ackStallTimeoutSeconds: TimeInterval = 1.0,
        recoveryKeyframeIntervalSeconds: TimeInterval = 1.0
    ) {
        self.targetFPS = max(1, min(StreamLimits.maxFPS, targetFPS))
        self.defaultInitialRTTMs = max(0, min(Self.maxEffectiveRTTMs, defaultInitialRTTMs))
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
        lock.withLock {
            unackedFrames.removeAll()
            pendingEncodeCount = 0
            activePipelineGeneration &+= 1
            highestSentFrameID = 0
            highestAckedFrameID = 0
            rttSamples.removeAll()
            cachedBaseRTTMs = nil
            cachedBaseRTTAt = -.infinity
            cachedBaseRTTSampleCount = 0
            throughputWindow10s.removeAll()
            captureDecisions1s.removeAll()
            deliveredBytesTotal = 0
            measuredThroughputBps = nil
            lastKnownFrameBytes = 0
            hasPendingFrame = false
            lastAckReceivedAt = nil
            consecutiveQueuedAcks = 0
            lastQueueingObservedAt = -.infinity
            stallEndedAt = -.infinity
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
        lock.withLock { measuredThroughputBps }
    }

    /// Peak measured throughput over the last 10 seconds (used for keyframe pacing when uncongested so quiet intervals don't slow pacing).
    public func peakThroughputBytesPerSec10s(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double? {
        lock.withLock {
            pruneThroughputWindowLocked(now: now)
            return throughputWindow10s.map(\.bytesPerSec).max() ?? measuredThroughputBps
        }
    }

    /// Bandwidth to use for keyframe pacing: 10s peak when NOT congested, recent measured rate ONLY when congested.
    public func pacingBandwidthBytesPerSec(
        isCongested: Bool,
        fallbackKbps: Int,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Double {
        let fallbackBps = max(125_000.0, Double(fallbackKbps) * 125.0)
        return lock.withLock {
            pruneThroughputWindowLocked(now: now)
            if isCongested {
                return measuredThroughputBps ?? fallbackBps
            }
            let peak10s = throughputWindow10s.map(\.bytesPerSec).max() ?? 0
            let recent = measuredThroughputBps ?? 0
            // When NOT congested, never pace slower than the quality controller's active bitrate
            // merely because recent 10s consisted of small app-limited P-frames.
            return max(fallbackBps, max(peak10s, recent))
        }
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
        lock.withLock {
            pruneOldRTTSamplesLocked(now: now)
            return currentBaseRTTLocked(now: now)
        }
    }

    /// Median (p50) RTT over the last 10 seconds (diagnostic/telemetry helper).
    public func medianRTTMs(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double {
        lock.withLock {
            pruneOldRTTSamplesLocked(now: now)
            guard !rttSamples.isEmpty else { return defaultInitialRTTMs }
            let sorted = rttSamples.map(\.rttMs).sorted()
            return LatencyMetricsTracker.percentile(sorted: sorted, p: 0.50)
        }
    }

    public func currentLimit(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Int {
        lock.withLock {
            pruneOldRTTSamplesLocked(now: now)
            return currentLimitLocked(now: now)
        }
    }

    public func currentByteLimit(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Int? {
        lock.withLock {
            pruneOldRTTSamplesLocked(now: now)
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
            pruneOldRTTSamplesLocked(now: now)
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
            pruneOldRTTSamplesLocked(now: now)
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
            let wasIdle = unackedFrames.isEmpty && (lastAckReceivedAt == nil || (now - lastAckReceivedAt!) > frameInterval * 2.5)
            let deliveredTimeAnchor = wasIdle ? now : (lastAckReceivedAt ?? now)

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
            pruneOldRTTSamplesLocked(now: now)

            guard ack.latestProcessedFrameID > highestAckedFrameID,
                  ack.latestProcessedFrameID <= highestSentFrameID else {
                return AckResult(
                    accepted: false,
                    measuredRTTMs: nil,
                    measuredThroughputBytesPerSec: measuredThroughputBps,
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

            // Detect radio/network stall release: >= 250ms silent ACK gap AND the oldest ACKed frame was actually
            // in flight across that >= 250ms stall (distinguishes real radio pauses from quiet typing gaps).
            let oldestAckedSentAt = ackedEntries.values.map(\.sentAt).min()
            if let prevAck = lastAckReceivedAt,
               (now - prevAck) >= StreamLimits.stallGapThresholdSeconds,
               let oldestSent = oldestAckedSentAt,
               (now - oldestSent) >= StreamLimits.stallGapThresholdSeconds {
                stallEndedAt = now
            }

            var measuredRTT: Double? = nil
            var ackedSentAt: TimeInterval? = nil
            let isCleanDelivery = !ack.flags.contains(.abandoned) && !ack.flags.contains(.retransmit)

            if isCleanDelivery {
                if ackedBytes > 0 {
                    deliveredBytesTotal &+= UInt64(ackedBytes)
                }

                if let ackedTarget = ackedEntries[ack.latestProcessedFrameID] {
                    ackedSentAt = ackedTarget.sentAt
                    let rttMs = max(0.0, (now - ackedTarget.sentAt) * 1_000.0)
                    measuredRTT = rttMs

                    // Exclude packets caught inside a radio stall burst from RTT/throughput estimators
                    // so burst-after-stall never inflates baseRTT or poisons measured bandwidth!
                    let caughtInStall = ackedTarget.sentAt <= stallEndedAt
                    if !caughtInStall {
                        let baseBeforeSample = currentBaseRTTLocked(now: now)
                        rttSamples.append((time: now, rttMs: rttMs))
                        if rttSamples.count > 1024 {
                            rttSamples.removeFirst(rttSamples.count - 1024)
                        }
                        let queueDelay = rttMs - baseBeforeSample
                        if queueDelay >= 15.0 {
                            consecutiveQueuedAcks += 1
                            if consecutiveQueuedAcks >= 2 {
                                lastQueueingObservedAt = now
                            }
                        } else if queueDelay >= 8.0 && (now - lastQueueingObservedAt) <= 1.0 {
                            // Keep byte cap engaged while link remains slightly queued under active gating
                            lastQueueingObservedAt = now
                        } else {
                            consecutiveQueuedAcks = 0
                        }

                        // Measure recent delivery throughput when frames were genuinely flowing (not idle/app-limited)
                        if !ackedTarget.wasAppLimited && deliveredBytesTotal > ackedTarget.deliveredBytesAtSend {
                            let deliveredDelta = Double(deliveredBytesTotal - ackedTarget.deliveredBytesAtSend)
                            let dt = now - ackedTarget.deliveredTimeAtSend
                            if dt >= 0.004 && deliveredDelta > 0 {
                                let sampleBps = deliveredDelta / dt
                                if let prev = measuredThroughputBps {
                                    if sampleBps < prev {
                                        measuredThroughputBps = prev * 0.35 + sampleBps * 0.65
                                    } else {
                                        measuredThroughputBps = prev * 0.70 + sampleBps * 0.30
                                    }
                                } else {
                                    measuredThroughputBps = sampleBps
                                }
                                if let latestBps = measuredThroughputBps {
                                    throughputWindow10s.append((time: now, bytesPerSec: latestBps))
                                    pruneThroughputWindowLocked(now: now)
                                }
                            }
                        }
                    }
                }
            }

            highestAckedFrameID = ack.latestProcessedFrameID
            lastAckReceivedAt = now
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
                measuredThroughputBytesPerSec: measuredThroughputBps,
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
    /// Never triggers while a keyframe is already being transmitted (`isSendingKeyframe == true`).
    /// Uses `max(lastAckReceivedAt, oldestUnackedSentAt)` as reference time so a long static screen followed by
    /// new motion is never falsely treated as an ACK stall before `ackStallTimeoutSeconds` have elapsed on the new burst.
    public func shouldSendRecoveryKeyframe(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        isSendingKeyframe: Bool = false
    ) -> Bool {
        guard !isSendingKeyframe else { return false }
        return lock.withLock {
            pruneOldRTTSamplesLocked(now: now)
            let isBlocked = !unackedFrames.isEmpty && (!canSendMoreLocked(now: now) || isInAckStallRecovery)
            guard isBlocked else { return false }

            let oldestUnackedSentAt = unackedFrames.values.map(\.sentAt).min()
            let referenceTime: TimeInterval
            switch (lastAckReceivedAt, oldestUnackedSentAt) {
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
        guard rttMs >= 0 else { return }
        lock.withLock {
            pruneOldRTTSamplesLocked(now: now)
            rttSamples.append((time: now, rttMs: rttMs))
            if rttSamples.count > 1024 {
                rttSamples.removeFirst(rttSamples.count - 1024)
            }
        }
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

    private func pruneThroughputWindowLocked(now: TimeInterval) {
        let cutoff = now - Self.rttWindowSeconds
        if let firstValid = throughputWindow10s.firstIndex(where: { $0.time >= cutoff }) {
            if firstValid > 0 { throughputWindow10s.removeFirst(firstValid) }
        } else if !throughputWindow10s.isEmpty {
            throughputWindow10s.removeAll(keepingCapacity: true)
        }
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

    private func pruneOldRTTSamplesLocked(now: TimeInterval) {
        let cutoff = now - Self.rttWindowSeconds
        if let firstValidIdx = rttSamples.firstIndex(where: { $0.time >= cutoff }) {
            if firstValidIdx > 0 {
                rttSamples.removeFirst(firstValidIdx)
            }
        } else if !rttSamples.isEmpty {
            rttSamples.removeAll(keepingCapacity: true)
        }
    }

    private func currentBaseRTTLocked(now: TimeInterval) -> Double {
        guard !rttSamples.isEmpty else {
            cachedBaseRTTMs = nil
            cachedBaseRTTSampleCount = 0
            return defaultInitialRTTMs
        }
        if let cached = cachedBaseRTTMs,
           cachedBaseRTTSampleCount > 1,
           now >= cachedBaseRTTAt,
           (now - cachedBaseRTTAt) < 0.1 {
            return cached
        }
        let sorted = rttSamples.map(\.rttMs).sorted()
        let value = LatencyMetricsTracker.percentile(sorted: sorted, p: 0.10)
        cachedBaseRTTMs = value
        cachedBaseRTTAt = now
        cachedBaseRTTSampleCount = rttSamples.count
        return value
    }

    private func currentLimitLocked(now: TimeInterval) -> Int {
        Self.computeInFlightLimit(baseRTTMs: currentBaseRTTLocked(now: now), targetFPS: targetFPS)
    }

    private func currentByteLimitLocked(now: TimeInterval) -> Int? {
        guard let bps = measuredThroughputBps, bps > 0 else { return nil }
        // Only bind the throughput-based byte cap when actual link queueing (>= 15ms over base RTT)
        // has been observed recently; when the link is completely unqueued (app-limited small P-frames),
        // enforcing a tiny delivery-rate byte budget would self-strangle an idle high-bandwidth pipe!
        guard (now - lastQueueingObservedAt) <= 1.0 else { return nil }
        let clampedBaseRTTSec = max(0.0, min(Self.maxEffectiveRTTMs, currentBaseRTTLocked(now: now))) / 1_000.0
        let budget = bps * (clampedBaseRTTSec + Self.byteBudgetHeadroomSeconds)
        return max(1, Int(budget.rounded()))
    }
}

/// Client-side cumulative ACK state tracker.
/// Guarantees monotonically increasing `latestProcessedFrameID` across presentation, reassembly drops,
/// decode queue flushes, decode errors, and superseded draw frames, plus 0.1s retransmission of the latest ACK.
public final class ClientAckAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var highestProcessedFrameID: UInt32 = 0
    private var activeFrameIDs: Set<UInt32> = []
    private var lastAckPacket: FrameAckPacket? = nil

    public init() {}

    public func reset() {
        lock.withLock {
            highestProcessedFrameID = 0
            activeFrameIDs.removeAll()
            lastAckPacket = nil
        }
    }

    public func noteFrameObserved(_ frameID: UInt32) {
        guard frameID != 0 else { return }
        lock.withLock {
            if frameID > highestProcessedFrameID {
                activeFrameIDs.insert(frameID)
            }
        }
    }

    public var localPendingCount: Int {
        lock.withLock { activeFrameIDs.count }
    }

    public var latestProcessedFrameID: UInt32 {
        lock.withLock { highestProcessedFrameID }
    }

    /// Marks `frameID` (and implicitly all older frames) as completed or abandoned.
    /// Returns a `FrameAckPacket` to send over UDP whenever the cumulative high-water mark advances.
    public func markProcessed(
        frameID: UInt32,
        hostTimestampUs: UInt64 = 0,
        flags: FrameAckFlags = [],
        decodeQueueDepth: UInt8 = 0
    ) -> FrameAckPacket? {
        guard frameID != 0 else { return nil }
        return lock.withLock {
            activeFrameIDs = activeFrameIDs.filter { $0 > frameID }
            guard frameID > highestProcessedFrameID else { return nil }
            highestProcessedFrameID = frameID
            let pkt = FrameAckPacket(
                latestProcessedFrameID: frameID,
                echoedHostTimestampUs: hostTimestampUs,
                flags: flags,
                decodeQueueDepth: decodeQueueDepth
            )
            lastAckPacket = pkt
            return pkt
        }
    }

    /// Returns the most recent cumulative ACK tagged with `.retransmit` for periodic 0.1s re-sending,
    /// so a lost final ACK recovers in 0.1s instead of waiting for the 1s host ACK-stall timer.
    public func latestAckForRetransmit(decodeQueueDepth: UInt8 = 0) -> FrameAckPacket? {
        lock.withLock {
            guard let last = lastAckPacket, last.latestProcessedFrameID != 0 else { return nil }
            return FrameAckPacket(
                latestProcessedFrameID: last.latestProcessedFrameID,
                echoedHostTimestampUs: last.echoedHostTimestampUs,
                flags: last.flags.union(.retransmit),
                decodeQueueDepth: decodeQueueDepth
            )
        }
    }
}

/// Bounded FIFO decode queue gate for iPad `VideoDecoder`.
/// When pending frames exceed `maxPendingFrames` (3):
/// - If the queue contains a keyframe at index > 0, drops only frames before the most recent keyframe
///   and keeps that keyframe plus all trailing frames (avoiding an unnecessary keyframe request).
/// - Otherwise flushes the entire queue and signals a keyframe request.
public final class DecodeQueueGate<Item>: @unchecked Sendable {
    public struct Entry {
        public let frameID: UInt32
        public let hostTimestampUs: UInt64
        public let isKeyframe: Bool
        public let item: Item

        public init(frameID: UInt32, hostTimestampUs: UInt64, isKeyframe: Bool = false, item: Item) {
            self.frameID = frameID
            self.hostTimestampUs = hostTimestampUs
            self.isKeyframe = isKeyframe
            self.item = item
        }
    }

    public struct EnqueueOutcome {
        public let flushedFrameIDs: [UInt32]
        public let shouldRequestKeyframe: Bool
        public let shouldScheduleDrain: Bool
        public let queueDepth: Int

        public init(
            flushedFrameIDs: [UInt32],
            shouldRequestKeyframe: Bool,
            shouldScheduleDrain: Bool,
            queueDepth: Int
        ) {
            self.flushedFrameIDs = flushedFrameIDs
            self.shouldRequestKeyframe = shouldRequestKeyframe
            self.shouldScheduleDrain = shouldScheduleDrain
            self.queueDepth = queueDepth
        }
    }

    private let lock = NSLock()
    public let maxPendingFrames: Int
    private var queue: [Entry] = []
    private var drainScheduled: Bool = false
    private var awaitingKeyframe: Bool = false

    public init(maxPendingFrames: Int = 3) {
        self.maxPendingFrames = max(1, maxPendingFrames)
    }

    public var pendingCount: Int {
        lock.withLock { queue.count }
    }

    public var isAwaitingKeyframe: Bool {
        lock.withLock { awaitingKeyframe }
    }

    public func enqueue(
        frameID: UInt32,
        hostTimestampUs: UInt64,
        isKeyframe: Bool = false,
        item: Item
    ) -> EnqueueOutcome {
        lock.withLock {
            // After queue flush or decode error, suppress P-frames until a fresh keyframe arrives
            if awaitingKeyframe {
                if isKeyframe {
                    awaitingKeyframe = false
                } else {
                    return EnqueueOutcome(
                        flushedFrameIDs: [frameID],
                        shouldRequestKeyframe: true,
                        shouldScheduleDrain: false,
                        queueDepth: queue.count
                    )
                }
            }

            queue.append(Entry(frameID: frameID, hostTimestampUs: hostTimestampUs, isKeyframe: isKeyframe, item: item))
            if queue.count > maxPendingFrames {
                // Keep the most recent keyframe and all frames after it if doing so reduces queue to <= maxPendingFrames
                if let latestKeyIdx = queue.lastIndex(where: { $0.isKeyframe }), latestKeyIdx > 0 {
                    let flushed = queue[0..<latestKeyIdx].map(\.frameID)
                    queue.removeFirst(latestKeyIdx)
                    let schedule = !drainScheduled
                    drainScheduled = true
                    return EnqueueOutcome(
                        flushedFrameIDs: flushed,
                        shouldRequestKeyframe: false,
                        shouldScheduleDrain: schedule,
                        queueDepth: queue.count
                    )
                }

                let flushed = queue.map(\.frameID)
                queue.removeAll(keepingCapacity: true)
                awaitingKeyframe = true
                return EnqueueOutcome(
                    flushedFrameIDs: flushed,
                    shouldRequestKeyframe: true,
                    shouldScheduleDrain: false,
                    queueDepth: 0
                )
            }
            let schedule = !drainScheduled
            drainScheduled = true
            return EnqueueOutcome(
                flushedFrameIDs: [],
                shouldRequestKeyframe: false,
                shouldScheduleDrain: schedule,
                queueDepth: queue.count
            )
        }
    }

    /// Called when hardware decoder fails on a frame.
    /// Drops any queued P-frames before the next keyframe; if no keyframe is queued, gates out future P-frames until a keyframe arrives.
    @discardableResult
    public func markDecodeError() -> (droppedFrameIDs: [UInt32], shouldRequestKeyframe: Bool) {
        lock.withLock {
            if let keyIdx = queue.lastIndex(where: { $0.isKeyframe }) {
                let dropped = queue[0..<keyIdx].map(\.frameID)
                if keyIdx > 0 {
                    queue.removeFirst(keyIdx)
                }
                awaitingKeyframe = false
                return (dropped, false)
            }
            let dropped = queue.map(\.frameID)
            queue.removeAll(keepingCapacity: true)
            awaitingKeyframe = true
            return (dropped, true)
        }
    }

    /// Pops the next queued frame for decoding, or marks drain idle when empty.
    public func popNext() -> Entry? {
        lock.withLock {
            if queue.isEmpty {
                drainScheduled = false
                return nil
            }
            return queue.removeFirst()
        }
    }

    /// Clears all pending items (e.g. on disconnect) and returns flushed frame IDs.
    @discardableResult
    public func clear() -> [UInt32] {
        lock.withLock {
            let ids = queue.map(\.frameID)
            queue.removeAll(keepingCapacity: false)
            drainScheduled = false
            awaitingKeyframe = false
            return ids
        }
    }
}

/// Coalescing single-slot draw scheduler for `MetalVideoRenderer`.
/// Ensures at most 1 draw request is queued on the main thread at any time and always draws the latest decoded frame.
/// Preserves the maximum `ackedInputID` across superseded undrawn frames so click latency measurements are never lost.
public final class CoalescingDrawGate<Payload>: @unchecked Sendable {
    public struct Slot {
        public let payload: Payload
        public let frameID: UInt32
        public let hostTimestampUs: UInt64
        public let ackedInputID: UInt32

        public init(payload: Payload, frameID: UInt32, hostTimestampUs: UInt64, ackedInputID: UInt32) {
            self.payload = payload
            self.frameID = frameID
            self.hostTimestampUs = hostTimestampUs
            self.ackedInputID = ackedInputID
        }
    }

    public struct SubmitOutcome {
        public let shouldScheduleDraw: Bool
        public let supersededFrameID: UInt32?
        public let supersededHostTimestampUs: UInt64
        public let effectiveAckedInputID: UInt32

        public init(
            shouldScheduleDraw: Bool,
            supersededFrameID: UInt32?,
            supersededHostTimestampUs: UInt64,
            effectiveAckedInputID: UInt32
        ) {
            self.shouldScheduleDraw = shouldScheduleDraw
            self.supersededFrameID = supersededFrameID
            self.supersededHostTimestampUs = supersededHostTimestampUs
            self.effectiveAckedInputID = effectiveAckedInputID
        }
    }

    private let lock = NSLock()
    private var drawScheduled: Bool = false
    private var pendingSlot: Slot? = nil
    private var lastTakenPayload: Payload? = nil

    public init() {}

    public var isDrawScheduled: Bool {
        lock.withLock { drawScheduled }
    }

    public func submit(
        payload: Payload,
        frameID: UInt32,
        hostTimestampUs: UInt64,
        ackedInputID: UInt32
    ) -> SubmitOutcome {
        lock.withLock {
            var supersededID: UInt32? = nil
            var supersededHostTs: UInt64 = 0
            var mergedAckedInputID = ackedInputID

            if let existing = pendingSlot {
                supersededID = existing.frameID
                supersededHostTs = existing.hostTimestampUs
                mergedAckedInputID = max(existing.ackedInputID, ackedInputID)
            }

            pendingSlot = Slot(
                payload: payload,
                frameID: frameID,
                hostTimestampUs: hostTimestampUs,
                ackedInputID: mergedAckedInputID
            )

            let schedule = !drawScheduled
            drawScheduled = true
            return SubmitOutcome(
                shouldScheduleDraw: schedule,
                supersededFrameID: supersededID,
                supersededHostTimestampUs: supersededHostTs,
                effectiveAckedInputID: mergedAckedInputID
            )
        }
    }

    /// Requests a viewport redraw (e.g. zoom/pan) while still respecting the max-1-pending-draw rule.
    public func requestRedraw() -> Bool {
        lock.withLock {
            if drawScheduled { return false }
            drawScheduled = true
            return true
        }
    }

    /// Clears the scheduled flag when the scheduled main-thread draw runs and returns the latest slot to render.
    /// Any new frame arriving *during* draw will schedule at most one follow-up draw.
    public func consumeForDraw() -> (freshSlot: Slot?, fallbackPayload: Payload?) {
        lock.withLock {
            drawScheduled = false
            if let slot = pendingSlot {
                pendingSlot = nil
                lastTakenPayload = slot.payload
                return (slot, slot.payload)
            }
            return (nil, lastTakenPayload)
        }
    }

    public func reset() {
        lock.withLock {
            drawScheduled = false
            pendingSlot = nil
            lastTakenPayload = nil
        }
    }
}

/// Resolves finger touch-down timestamps (`UITouch.timestamp`) safely onto the `systemUptime` clock
/// so click-to-display latency starts from initial touch-down rather than post-gesture-recognition.
public enum TouchTimestampResolver {
    public static func resolve(
        touchTimestamp: TimeInterval?,
        fallbackNow now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        maxLookbackSeconds: TimeInterval = 5.0
    ) -> TimeInterval {
        guard let ts = touchTimestamp, ts > 0, ts <= now, (now - ts) <= maxLookbackSeconds else {
            return now
        }
        return ts
    }
}

/// Compact 5-byte UDP notification carrying the host's latest sent `frameID` (`InnerPayloadType.latestFrameNotice = 0x37`)
/// so iPad detects last-frame loss even when the screen becomes completely static.
public struct LatestFrameNoticePacket: Sendable, Equatable {
    public static let encodedSize = 5
    public let latestFrameID: UInt32

    public init(latestFrameID: UInt32) {
        self.latestFrameID = latestFrameID
    }

    public func encodeInner() -> Data {
        var out = Data(capacity: Self.encodedSize)
        out.append(InnerPayloadType.latestFrameNotice.rawValue)
        out.appendBigEndian(latestFrameID)
        return out
    }

    public static func decodeInner(_ data: Data) -> LatestFrameNoticePacket? {
        guard data.count >= Self.encodedSize,
              data[data.startIndex] == InnerPayloadType.latestFrameNotice.rawValue,
              let fid = data.readBigEndianUInt32(at: 1) else {
            return nil
        }
        return LatestFrameNoticePacket(latestFrameID: fid)
    }

    public static func decodeBody(_ body: Data) -> LatestFrameNoticePacket? {
        guard body.count >= Self.encodedSize - 1,
              let fid = body.readBigEndianUInt32(at: 0) else {
            return nil
        }
        return LatestFrameNoticePacket(latestFrameID: fid)
    }
}

/// Schedules host-side `LatestFrameNoticePacket` announcements after the most recent sent frame:
/// short-interval probes (+60ms, +160ms, +320ms), then every 0.5s while static.
public final class LatestFrameAnnouncer: @unchecked Sendable {
    private let lock = NSLock()
    private let burstOffsets: [TimeInterval] = [0.06, 0.16, 0.32]
    private let steadyInterval: TimeInterval = 0.50

    private var latestFrameID: UInt32 = 0
    private var lastFrameSentAt: TimeInterval? = nil
    private var burstIndexSent: Int = 0
    private var lastNoticeSentAt: TimeInterval? = nil

    public init() {}

    public func reset() {
        lock.withLock {
            latestFrameID = 0
            lastFrameSentAt = nil
            burstIndexSent = 0
            lastNoticeSentAt = nil
        }
    }

    public func noteFrameSent(frameID: UInt32, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard frameID != 0 else { return }
        lock.withLock {
            if frameID >= latestFrameID {
                latestFrameID = frameID
            }
            lastFrameSentAt = now
            burstIndexSent = 0
            lastNoticeSentAt = nil
        }
    }

    /// Returns a `LatestFrameNoticePacket` if a short-burst or 0.5s periodic announcement is due at `now`.
    public func nextNoticeIfDue(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> LatestFrameNoticePacket? {
        lock.withLock {
            guard latestFrameID != 0, let sentAt = lastFrameSentAt else { return nil }
            let elapsedSinceFrame = now - sentAt

            if burstIndexSent < burstOffsets.count {
                if elapsedSinceFrame >= burstOffsets[burstIndexSent] {
                    burstIndexSent += 1
                    lastNoticeSentAt = now
                    return LatestFrameNoticePacket(latestFrameID: latestFrameID)
                }
                return nil
            }

            let lastNotice = lastNoticeSentAt ?? sentAt
            if (now - lastNotice) >= steadyInterval {
                lastNoticeSentAt = now
                return LatestFrameNoticePacket(latestFrameID: latestFrameID)
            }
            return nil
        }
    }
}

/// Micro-batch packet pacer so large keyframes (150KB–300KB+) are spread smoothly across the link
/// rather than dumped in one socket-overflowing burst.
public enum PacketPacer {
    /// Computes per-shard send time offsets (seconds from frame submit).
    /// Small P-frames (`<= maxBurstPackets`) are sent immediately (`0.0` offset).
    public static func planSendOffsets(
        shardSizes: [Int],
        isKeyframe: Bool,
        bandwidthBytesPerSec: Double,
        maxBurstPackets: Int = 6
    ) -> [TimeInterval] {
        guard !shardSizes.isEmpty else { return [] }
        let burst = max(1, maxBurstPackets)
        if !isKeyframe && shardSizes.count <= burst {
            return [TimeInterval](repeating: 0, count: shardSizes.count)
        }

        // Pace slightly above estimated bandwidth (1.15x) so we don't starve the link while eliminating router TX burst drops
        let effectiveRate = max(250_000.0, bandwidthBytesPerSec * 1.15)
        var offsets = [TimeInterval](repeating: 0, count: shardSizes.count)
        var currentOffset: TimeInterval = 0
        var batchBytes = 0
        var batchCount = 0

        for idx in 0..<shardSizes.count {
            offsets[idx] = currentOffset
            batchBytes += max(1, shardSizes[idx])
            batchCount += 1

            if batchCount >= burst && idx + 1 < shardSizes.count {
                currentOffset += Double(batchBytes) / effectiveRate
                batchBytes = 0
                batchCount = 0
            }
        }
        return offsets
    }
}

/// Output-ordered wire frame sequencer for `VideoEncoder`:
/// - Assigns wire `frameID`s strictly in encoded output order (NEVER before encoding), so encoder-dropped frames never create false loss holes on iPad.
/// - Re-arms `forceNextKeyframe` automatically if a forced-keyframe encode drops or fails.
public final class EncoderOutputSequencer: @unchecked Sendable {
    private let lock = NSLock()
    private let sequence = MonotonicFrameSequence()
    private var nextToken: UInt64 = 0
    private var forceNextKeyframe: Bool = true

    public init() {}

    public var currentFrameID: UInt32 { sequence.current }

    public var isKeyframeForcedNext: Bool {
        lock.withLock { forceNextKeyframe }
    }

    public func requestKeyframe() {
        lock.withLock {
            forceNextKeyframe = true
        }
    }

    /// Called before submitting a frame to the encoder. Consumes `forceNextKeyframe` but does NOT allocate a wire `frameID`.
    public func beginSubmit(forceKeyframe: Bool = false) -> (token: UInt64, shouldForceKeyframe: Bool) {
        lock.withLock {
            nextToken &+= 1
            let shouldForce = forceNextKeyframe || forceKeyframe
            forceNextKeyframe = false
            return (nextToken, shouldForce)
        }
    }

    /// Called ONLY when the encoder emits a valid compressed frame; allocates the next strictly sequential wire `frameID`.
    public func allocateOutputFrameID() -> UInt32 {
        sequence.next()
    }

    /// Called when the encoder drops or fails a frame; allocates NO `frameID` and re-arms keyframe if the dropped frame was a forced keyframe.
    public func markDroppedOrFailed(wasForcedKeyframe: Bool) {
        if wasForcedKeyframe {
            lock.withLock {
                forceNextKeyframe = true
            }
        }
    }
}

/// Client-side 0.25s keyframe request scheduler that never silently drops throttled requests
/// and retries every 0.25s while awaiting a keyframe (unless a keyframe is already being received).
public final class KeyframeRequestScheduler: @unchecked Sendable {
    private let lock = NSLock()
    public let minIntervalSeconds: TimeInterval
    private var lastRequestSentAt: TimeInterval = -.infinity
    private var pendingRetry: Bool = false

    public init(minIntervalSeconds: TimeInterval = 0.25) {
        self.minIntervalSeconds = max(0.05, minIntervalSeconds)
    }

    public func reset() {
        lock.withLock {
            lastRequestSentAt = -.infinity
            pendingRetry = false
        }
    }

    /// Attempts an immediate keyframe request; if throttled, arms `pendingRetry` instead of dropping it.
    public func requestNow(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.withLock {
            if (now - lastRequestSentAt) >= minIntervalSeconds {
                lastRequestSentAt = now
                pendingRetry = false
                return true
            }
            pendingRetry = true
            return false
        }
    }

    /// Periodic poll (e.g. every 0.1s): sends a retry request every 0.25s while awaiting a keyframe and not currently receiving one.
    public func pollRetry(
        isAwaitingKeyframe: Bool,
        isReceivingKeyframe: Bool,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        lock.withLock {
            if isReceivingKeyframe {
                pendingRetry = false
                return false
            }
            guard isAwaitingKeyframe || pendingRetry else {
                return false
            }
            if (now - lastRequestSentAt) >= minIntervalSeconds {
                lastRequestSentAt = now
                pendingRetry = false
                return true
            }
            return false
        }
    }
}

/// Single-flight pipeline restart coalescer: ensures only one capture restart executes at a time,
/// coalescing overlapping restart requests so only the most recent configuration runs next.
public final class PipelineRestartCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var isRunning: Bool = false
    private var hasPending: Bool = false

    public init() {}

    /// Returns `true` if caller should enter the restart loop; returns `false` if a restart is already running (coalesced).
    public func requestRestart() -> Bool {
        lock.withLock {
            if isRunning {
                hasPending = true
                return false
            }
            isRunning = true
            hasPending = false
            return true
        }
    }

    /// Called at the end of one restart pass. Returns `true` if another coalesced restart was requested during the pass;
    /// otherwise marks idle and returns `false`.
    public func finishPassAndShouldRepeat() -> Bool {
        lock.withLock {
            if hasPending {
                hasPending = false
                return true
            }
            isRunning = false
            return false
        }
    }

    /// Cancels any queued follow-up restart WITHOUT clearing `isRunning` so an actively executing restart
    /// can NEVER overlap with a newly started restart (`isRunning` is cleared ONLY when `finishPassAndShouldRepeat()` exits).
    public func cancelPending() {
        lock.withLock {
            hasPending = false
        }
    }

    /// Safe alias for `cancelPending()` — never clears `isRunning` while a pass is still executing.
    public func reset() {
        cancelPending()
    }

    public var isCurrentlyRunning: Bool {
        lock.withLock { isRunning }
    }
}

/// Schedules 33ms retries of `lastCapturedBuffer` whenever the hardware encoder drops a frame
/// and no newer capture arrives, preserving attached input IDs and respecting the 1-frame waiting slot.
public final class DroppedFrameRetryController: @unchecked Sendable {
    public struct RetryAction: Equatable, Sendable {
        public let epoch: UInt64
        public let ackedInputID: UInt32
        public let capturedInputIDs: [UInt32]

        public init(epoch: UInt64, ackedInputID: UInt32, capturedInputIDs: [UInt32]) {
            self.epoch = epoch
            self.ackedInputID = ackedInputID
            self.capturedInputIDs = capturedInputIDs
        }
    }

    public let retryIntervalSeconds: TimeInterval

    private let lock = NSLock()
    private var latestCaptureEpoch: UInt64 = 0
    private var highestEncodedEpoch: UInt64 = 0
    private var retryDueAt: TimeInterval? = nil
    private var pendingRetryEpoch: UInt64 = 0
    private var carriedInputIDs: [UInt32] = []
    private var carriedAckedInputID: UInt32 = 0

    public init(retryIntervalSeconds: TimeInterval = 0.033) {
        self.retryIntervalSeconds = max(0.005, retryIntervalSeconds)
    }

    public func reset() {
        lock.withLock {
            latestCaptureEpoch = 0
            highestEncodedEpoch = 0
            retryDueAt = nil
            pendingRetryEpoch = 0
            carriedInputIDs.removeAll(keepingCapacity: true)
            carriedAckedInputID = 0
        }
    }

    /// Registers a new live screen capture, cancels any pending retry for prior epochs,
    /// and carries forward any input IDs from previously dropped frames.
    public func onNewCapture(
        capturedInputIDs: [UInt32],
        ackedInputID: UInt32
    ) -> (epoch: UInt64, capturedInputIDs: [UInt32], ackedInputID: UInt32) {
        lock.withLock {
            latestCaptureEpoch &+= 1
            if latestCaptureEpoch == 0 { latestCaptureEpoch = 1 }
            retryDueAt = nil
            pendingRetryEpoch = 0

            let mergedIDs = carriedInputIDs + capturedInputIDs
            let mergedAck = max(carriedAckedInputID, max(mergedIDs.max() ?? 0, ackedInputID))
            carriedInputIDs.removeAll(keepingCapacity: true)
            carriedAckedInputID = 0
            return (latestCaptureEpoch, mergedIDs, mergedAck)
        }
    }

    /// Records that a frame of `epoch` actually emerged from the encoder.
    /// Cancels any pending retry for this or older epochs so stale screens are never re-sent.
    public func onFrameEncoded(epoch: UInt64) {
        guard epoch > 0 else { return }
        lock.withLock {
            if epoch > highestEncodedEpoch {
                highestEncodedEpoch = epoch
            }
            if pendingRetryEpoch <= highestEncodedEpoch {
                retryDueAt = nil
                pendingRetryEpoch = 0
            }
        }
    }

    /// Records an encoder drop for `epoch`. Preserves attached input IDs and arms a 33ms retry
    /// ONLY if no newer capture arrived and no newer frame has already encoded out.
    @discardableResult
    public func onFrameDropped(
        epoch: UInt64,
        capturedInputIDs: [UInt32],
        ackedInputID: UInt32,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        guard epoch > 0 else { return false }
        return lock.withLock {
            // If this epoch or a newer epoch already encoded out, discard completely!
            guard epoch > highestEncodedEpoch else {
                return false
            }

            // Preserve dropped input IDs for the retry or next live capture
            if !capturedInputIDs.isEmpty {
                for id in capturedInputIDs where !carriedInputIDs.contains(id) {
                    carriedInputIDs.append(id)
                }
            }
            carriedAckedInputID = max(carriedAckedInputID, max(capturedInputIDs.max() ?? 0, ackedInputID))

            // Only arm a 33ms retry if this is STILL the latest captured screen
            guard epoch == latestCaptureEpoch else {
                return false
            }

            pendingRetryEpoch = epoch
            retryDueAt = now + retryIntervalSeconds
            return true
        }
    }

    public func nextRetryDueAt() -> TimeInterval? {
        lock.withLock { retryDueAt }
    }

    /// Pops the scheduled retry action if its 33ms delay has elapsed and the screen is still unencoded.
    public func popRetryIfDue(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> RetryAction? {
        lock.withLock {
            guard let due = retryDueAt else { return nil }
            guard pendingRetryEpoch == latestCaptureEpoch, highestEncodedEpoch < pendingRetryEpoch else {
                retryDueAt = nil
                pendingRetryEpoch = 0
                return nil
            }
            guard now >= due else { return nil }

            retryDueAt = nil
            let epoch = pendingRetryEpoch
            let ids = carriedInputIDs
            let ack = max(carriedAckedInputID, ids.max() ?? 0)
            carriedInputIDs.removeAll(keepingCapacity: true)
            carriedAckedInputID = 0
            return RetryAction(epoch: epoch, ackedInputID: ack, capturedInputIDs: ids)
        }
    }
}

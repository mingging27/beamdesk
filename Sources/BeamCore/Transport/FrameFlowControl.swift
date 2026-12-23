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

/// Host-side pre-encode in-flight frame limiter with injectable time for deterministic simulation tests.
/// - Counts in-flight frames strictly via an explicit unacknowledged frame map (NEVER `sentID - ackedID`).
/// - Clears completely on session reset / reconnect so stale counters can never stall a new session.
/// - Dynamic window: `ceil(clampedMedianRTT / frameInterval) + 2` where median RTT is over the last 10s and capped at 200ms.
/// - Pre-encode gate: when at/above limit, caller does NOT encode and overwrites a single waiting slot;
///   already-encoded frames are never dropped (preserving codec reference chains).
/// - On ACK arrival, immediately signals draining the waiting slot so the final static scene is always sent.
/// - On ACK blackout, permits low-frequency recovery keyframes to probe link recovery.
public final class InFlightFrameController: @unchecked Sendable {
    public enum CaptureDecision: Equatable, Sendable {
        case encodeImmediately
        case deferToWaitingSlot
    }

    public struct AckResult: Equatable, Sendable {
        public let accepted: Bool
        public let measuredRTTMs: Double?
        public let shouldDrainPendingSlot: Bool
        public let inFlightCount: Int
        public let inFlightLimit: Int
        public let recoveredFromAckStall: Bool

        public init(
            accepted: Bool,
            measuredRTTMs: Double?,
            shouldDrainPendingSlot: Bool,
            inFlightCount: Int,
            inFlightLimit: Int,
            recoveredFromAckStall: Bool
        ) {
            self.accepted = accepted
            self.measuredRTTMs = measuredRTTMs
            self.shouldDrainPendingSlot = shouldDrainPendingSlot
            self.inFlightCount = inFlightCount
            self.inFlightLimit = inFlightLimit
            self.recoveredFromAckStall = recoveredFromAckStall
        }
    }

    public static let maxEffectiveRTTMs: Double = 200.0
    public static let rttWindowSeconds: TimeInterval = 10.0

    private let lock = NSLock()
    private var targetFPS: Int
    private let defaultInitialRTTMs: Double
    private let ackStallTimeoutSeconds: TimeInterval
    private let recoveryKeyframeIntervalSeconds: TimeInterval

    /// Explicit map of unacknowledged `frameID -> submittedAt` (never computed by subtracting frame IDs).
    private var unackedFrames: [UInt32: TimeInterval] = [:]
    private var highestAckedFrameID: UInt32 = 0
    private var rttSamples: [(time: TimeInterval, rttMs: Double)] = []
    private var hasPendingFrame: Bool = false
    private var lastAckReceivedAt: TimeInterval? = nil
    private var firstUnackedSentAt: TimeInterval? = nil
    private var lastRecoveryKeyframeAt: TimeInterval? = nil
    private var isInAckStallRecovery: Bool = false

    public init(
        targetFPS: Int = 60,
        defaultInitialRTTMs: Double = 30.0,
        ackStallTimeoutSeconds: TimeInterval = 1.0,
        recoveryKeyframeIntervalSeconds: TimeInterval = 1.0
    ) {
        self.targetFPS = max(1, min(60, targetFPS))
        self.defaultInitialRTTMs = max(0, min(Self.maxEffectiveRTTMs, defaultInitialRTTMs))
        self.ackStallTimeoutSeconds = max(0.2, ackStallTimeoutSeconds)
        self.recoveryKeyframeIntervalSeconds = max(0.25, recoveryKeyframeIntervalSeconds)
    }

    /// Computes `ceil(clampedRTT / frameInterval) + 2` with RTT clamped to `[0, 200ms]`.
    public static func computeInFlightLimit(medianRTTMs: Double, targetFPS: Int) -> Int {
        let fps = max(1, min(60, targetFPS))
        let clampedRTT = max(0.0, min(Self.maxEffectiveRTTMs, medianRTTMs))
        let framesInRTT = (clampedRTT * Double(fps)) / 1_000.0
        return max(2, Int(ceil(framesInRTT)) + 2)
    }

    public func reset() {
        lock.withLock {
            unackedFrames.removeAll()
            highestAckedFrameID = 0
            rttSamples.removeAll()
            hasPendingFrame = false
            lastAckReceivedAt = nil
            firstUnackedSentAt = nil
            lastRecoveryKeyframeAt = nil
            isInAckStallRecovery = false
        }
    }

    public func updateTargetFPS(_ fps: Int) {
        lock.withLock {
            targetFPS = max(1, min(60, fps))
        }
    }

    public var inFlightCount: Int {
        lock.withLock { unackedFrames.count }
    }

    public var pendingFrameWaiting: Bool {
        lock.withLock { hasPendingFrame }
    }

    public var inAckStallRecovery: Bool {
        lock.withLock { isInAckStallRecovery }
    }

    public func medianRTTMs(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double {
        lock.withLock {
            pruneOldRTTSamplesLocked(now: now)
            return currentMedianRTTLocked()
        }
    }

    public func currentLimit(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Int {
        lock.withLock {
            pruneOldRTTSamplesLocked(now: now)
            return currentLimitLocked()
        }
    }

    /// Called BEFORE encoding each captured screen frame.
    /// If at/above the in-flight limit, returns `.deferToWaitingSlot` so the caller overwrites the single waiting slot instead of encoding.
    public func onCaptureArrival(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> CaptureDecision {
        lock.withLock {
            pruneOldRTTSamplesLocked(now: now)
            let limit = currentLimitLocked()
            if unackedFrames.count < limit && !isInAckStallRecovery {
                return .encodeImmediately
            }
            hasPendingFrame = true
            return .deferToWaitingSlot
        }
    }

    /// Records that a frame was submitted to VideoToolbox and will be transmitted over UDP.
    /// Must be called for every encoded frame (already-encoded frames are never dropped).
    public func didSubmitFrame(
        frameID: UInt32,
        fromPendingSlot: Bool = false,
        isRecoveryKeyframe: Bool = false,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard frameID != 0 else { return }
        lock.withLock {
            if unackedFrames.isEmpty {
                firstUnackedSentAt = now
            }
            unackedFrames[frameID] = now
            if fromPendingSlot {
                hasPendingFrame = false
            }
            if isRecoveryKeyframe {
                lastRecoveryKeyframeAt = now
                isInAckStallRecovery = true
            }
        }
    }

    /// Removes a frame from `unackedFrames` if VideoToolbox failed synchronously before producing output.
    public func cancelUnackedFrame(_ frameID: UInt32) {
        guard frameID != 0 else { return }
        lock.withLock {
            unackedFrames.removeValue(forKey: frameID)
            firstUnackedSentAt = unackedFrames.values.min()
        }
    }

    /// Handles a cumulative UDP `FrameAckPacket` from the iPad client.
    public func onFrameAck(
        _ ack: FrameAckPacket,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> AckResult {
        lock.withLock {
            pruneOldRTTSamplesLocked(now: now)

            guard ack.latestProcessedFrameID > highestAckedFrameID else {
                return AckResult(
                    accepted: false,
                    measuredRTTMs: nil,
                    shouldDrainPendingSlot: false,
                    inFlightCount: unackedFrames.count,
                    inFlightLimit: currentLimitLocked(),
                    recoveredFromAckStall: false
                )
            }

            let wasStalled = isInAckStallRecovery
            var measuredRTT: Double? = nil
            if !ack.flags.contains(.abandoned),
               let sentAt = unackedFrames[ack.latestProcessedFrameID] {
                let rttMs = max(0.0, (now - sentAt) * 1_000.0)
                measuredRTT = rttMs
                rttSamples.append((time: now, rttMs: rttMs))
                if rttSamples.count > 1024 {
                    rttSamples.removeFirst(rttSamples.count - 1024)
                }
            }

            highestAckedFrameID = ack.latestProcessedFrameID
            lastAckReceivedAt = now
            isInAckStallRecovery = false
            lastRecoveryKeyframeAt = nil

            // Cumulative prune: every frame <= latestProcessedFrameID is now acknowledged
            unackedFrames = unackedFrames.filter { $0.key > ack.latestProcessedFrameID }
            firstUnackedSentAt = unackedFrames.values.min()

            let limit = currentLimitLocked()
            let shouldDrain = hasPendingFrame && (unackedFrames.count < limit)
            return AckResult(
                accepted: true,
                measuredRTTMs: measuredRTT,
                shouldDrainPendingSlot: shouldDrain,
                inFlightCount: unackedFrames.count,
                inFlightLimit: limit,
                recoveredFromAckStall: wasStalled
            )
        }
    }

    /// Periodic tick (e.g. every 250ms): when ACKs have stopped and sending is blocked,
    /// permits a low-frequency recovery keyframe to probe whether the UDP path has recovered.
    public func shouldSendRecoveryKeyframe(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.withLock {
            pruneOldRTTSamplesLocked(now: now)
            let limit = currentLimitLocked()
            let isBlocked = (unackedFrames.count >= limit) || (isInAckStallRecovery && !unackedFrames.isEmpty)
            guard isBlocked else { return false }

            let referenceTime = lastAckReceivedAt ?? firstUnackedSentAt ?? now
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

    private func currentMedianRTTLocked() -> Double {
        guard !rttSamples.isEmpty else { return defaultInitialRTTMs }
        let sorted = rttSamples.map(\.rttMs).sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 {
            return sorted[mid]
        } else {
            return (sorted[mid - 1] + sorted[mid]) * 0.5
        }
    }

    private func currentLimitLocked() -> Int {
        Self.computeInFlightLimit(medianRTTMs: currentMedianRTTLocked(), targetFPS: targetFPS)
    }
}

/// Client-side cumulative ACK state tracker.
/// Guarantees monotonically increasing `latestProcessedFrameID` across presentation, reassembly drops,
/// decode queue flushes, decode errors, and superseded draw frames, while also tracking active local frames without ID subtraction.
public final class ClientAckAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var highestProcessedFrameID: UInt32 = 0
    private var activeFrameIDs: Set<UInt32> = []

    public init() {}

    public func reset() {
        lock.withLock {
            highestProcessedFrameID = 0
            activeFrameIDs.removeAll()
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
            return FrameAckPacket(
                latestProcessedFrameID: frameID,
                echoedHostTimestampUs: hostTimestampUs,
                flags: flags,
                decodeQueueDepth: decodeQueueDepth
            )
        }
    }
}

/// Bounded FIFO decode queue gate for iPad `VideoDecoder`.
/// When pending frames exceed `maxPendingFrames` (3), flushes the queue and signals a keyframe request
/// while returning all abandoned frame IDs so cumulative UDP ACK advances cleanly.
public final class DecodeQueueGate<Item>: @unchecked Sendable {
    public struct Entry {
        public let frameID: UInt32
        public let hostTimestampUs: UInt64
        public let item: Item

        public init(frameID: UInt32, hostTimestampUs: UInt64, item: Item) {
            self.frameID = frameID
            self.hostTimestampUs = hostTimestampUs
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

    public init(maxPendingFrames: Int = 3) {
        self.maxPendingFrames = max(1, maxPendingFrames)
    }

    public var pendingCount: Int {
        lock.withLock { queue.count }
    }

    public func enqueue(frameID: UInt32, hostTimestampUs: UInt64, item: Item) -> EnqueueOutcome {
        lock.withLock {
            queue.append(Entry(frameID: frameID, hostTimestampUs: hostTimestampUs, item: item))
            if queue.count > maxPendingFrames {
                let flushed = queue.map(\.frameID)
                queue.removeAll(keepingCapacity: true)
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

    /// Clears all pending items (e.g. on disconnect or decode error) and returns flushed frame IDs.
    @discardableResult
    public func clear() -> [UInt32] {
        lock.withLock {
            let ids = queue.map(\.frameID)
            queue.removeAll(keepingCapacity: false)
            drainScheduled = false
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

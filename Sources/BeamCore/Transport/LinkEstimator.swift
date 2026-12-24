import Foundation

/// Single source of truth for link RTT, stall detection, queueing observation, and delivery throughput.
/// UDP ACKs are recorded here once; both `InFlightFrameController` and `CodingQualityController` read from it.
public final class LinkEstimator: @unchecked Sendable {
    public static let rttWindowSeconds: TimeInterval = 10.0
    public static let recentRTTWindowSeconds: TimeInterval = 1.0
    public static let baseRTTCacheTTLSeconds: TimeInterval = 0.1

    public struct RecentRTTStats: Equatable, Sendable {
        public let minRTTMs: Double?
        public let sampleCount: Int
        public let windowSpan: TimeInterval
    }

    private let lock = NSLock()
    private let defaultInitialRTTMs: Double

    private var rttWindow10s: [(time: TimeInterval, rttMs: Double)] = []
    private var rttWindow1s: [(time: TimeInterval, rttMs: Double)] = []
    private var cachedBaseRTTMs: Double? = nil
    private var cachedBaseRTTAt: TimeInterval = -.infinity
    private var cachedBaseRTTSampleCount: Int = 0

    private var throughputWindow10s: [(time: TimeInterval, bytesPerSec: Double)] = []
    private var measuredThroughputBps: Double? = nil

    private var lastAckReceivedAt: TimeInterval? = nil
    private var stallEndedAt: TimeInterval = -.infinity
    private var consecutiveQueuedAcks: Int = 0
    private var lastQueueingObservedAt: TimeInterval = -.infinity

    public init(defaultInitialRTTMs: Double = 30.0) {
        self.defaultInitialRTTMs = max(0, min(200.0, defaultInitialRTTMs))
    }

    public func reset() {
        lock.withLock {
            rttWindow10s.removeAll()
            rttWindow1s.removeAll()
            cachedBaseRTTMs = nil
            cachedBaseRTTAt = -.infinity
            cachedBaseRTTSampleCount = 0
            throughputWindow10s.removeAll()
            measuredThroughputBps = nil
            lastAckReceivedAt = nil
            stallEndedAt = -.infinity
            consecutiveQueuedAcks = 0
            lastQueueingObservedAt = -.infinity
        }
    }

    /// Records a cumulative UDP ACK arrival from `InFlightFrameController`.
    /// Detects radio/network stall release (>= 250ms silent gap on an in-flight frame) and excludes
    /// burst-after-stall packets from RTT/throughput estimators.
    public func recordAckDelivery(
        rttMs: Double?,
        frameSentAt: TimeInterval?,
        oldestAckedSentAt: TimeInterval?,
        deliveryRateSampleBps: Double?,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        lock.withLock {
            pruneWindowsLocked(now: now)

            let refSent = oldestAckedSentAt ?? frameSentAt
            if let prevAck = lastAckReceivedAt,
               (now - prevAck) >= StreamLimits.stallGapThresholdSeconds,
               let sent = refSent,
               (now - sent) >= StreamLimits.stallGapThresholdSeconds {
                stallEndedAt = now
            }

            if let rttMs, rttMs >= 0, let frameSentAt {
                let caughtInStall = frameSentAt <= stallEndedAt
                if !caughtInStall {
                    let baseBeforeSample = currentBaseRTTLocked(now: now)
                    appendRTTSampleLocked(rttMs: rttMs, now: now)

                    let queueDelay = rttMs - baseBeforeSample
                    if queueDelay >= 15.0 {
                        consecutiveQueuedAcks += 1
                        if consecutiveQueuedAcks >= 2 {
                            lastQueueingObservedAt = now
                        }
                    } else if queueDelay >= 8.0 && (now - lastQueueingObservedAt) <= 1.0 {
                        lastQueueingObservedAt = now
                    } else {
                        consecutiveQueuedAcks = 0
                    }

                    if let sampleBps = deliveryRateSampleBps, sampleBps > 0 {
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
                            pruneThroughputLocked(now: now)
                        }
                    }
                }
            }

            lastAckReceivedAt = now
        }
    }

    /// Records a standalone ACK observation (used when `CodingQualityController` is driven directly without `InFlightFrameController`).
    public func recordStandaloneAck(
        rttMs: Double,
        frameSentAt: TimeInterval,
        throughputBytesPerSec: Double? = nil,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard rttMs >= 0 else { return }
        lock.withLock {
            if let prev = lastAckReceivedAt,
               (now - prev) >= StreamLimits.stallGapThresholdSeconds,
               (now - frameSentAt) >= StreamLimits.stallGapThresholdSeconds {
                stallEndedAt = now
            }
            lastAckReceivedAt = now

            if frameSentAt <= stallEndedAt {
                return
            }

            if let bps = throughputBytesPerSec, bps > 0 {
                measuredThroughputBps = bps
                throughputWindow10s.append((time: now, bytesPerSec: bps))
                pruneThroughputLocked(now: now)
            }

            appendRTTSampleLocked(rttMs: rttMs, now: now)
            pruneWindowsLocked(now: now)
        }
    }

    /// Injects an RTT sample directly (e.g. from handshake RTT or tests).
    public func recordExternalRTTSample(rttMs: Double, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard rttMs >= 0 else { return }
        lock.withLock {
            pruneWindowsLocked(now: now)
            appendRTTSampleLocked(rttMs: rttMs, now: now)
        }
    }

    /// Records a directly observed throughput measurement.
    public func recordExternalThroughput(bytesPerSec: Double, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard bytesPerSec > 0 else { return }
        lock.withLock {
            measuredThroughputBps = bytesPerSec
            throughputWindow10s.append((time: now, bytesPerSec: bytesPerSec))
            pruneThroughputLocked(now: now)
        }
    }

    // MARK: - Read-Only Queries

    public var lastAckTime: TimeInterval? {
        lock.withLock { lastAckReceivedAt }
    }

    public var measuredThroughputBytesPerSec: Double? {
        lock.withLock { measuredThroughputBps }
    }

    public var measuredThroughputKbps: Double? {
        lock.withLock { measuredThroughputBps.map { ($0 * 8.0) / 1_000.0 } }
    }

    public func peakThroughputBytesPerSec10s(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double? {
        lock.withLock {
            pruneThroughputLocked(now: now)
            return throughputWindow10s.map(\.bytesPerSec).max() ?? measuredThroughputBps
        }
    }

    /// Lower 10% (p10) RTT over the last 10 seconds, falling back to `defaultInitialRTTMs` before any sample arrives.
    public func baseRTTMs(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double {
        lock.withLock {
            pruneWindowsLocked(now: now)
            return currentBaseRTTLocked(now: now)
        }
    }

    /// Observed lower 10% (p10) RTT over the last 10 seconds, or `nil` if no samples exist yet.
    public func observedBaseRTTMs(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double? {
        lock.withLock {
            pruneWindowsLocked(now: now)
            guard !rttWindow10s.isEmpty else { return nil }
            return currentBaseRTTLocked(now: now)
        }
    }

    /// Median (p50) RTT over the last 10 seconds.
    public func medianRTTMs(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double {
        lock.withLock {
            pruneWindowsLocked(now: now)
            guard !rttWindow10s.isEmpty else { return defaultInitialRTTMs }
            let sorted = rttWindow10s.map(\.rttMs).sorted()
            return LatencyMetricsTracker.percentile(sorted: sorted, p: 0.50)
        }
    }

    /// Lowest RTT, sample count, and time span over the last 1 second (excluding stall-burst packets).
    public func recent1sRTTStats(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> RecentRTTStats {
        lock.withLock {
            pruneWindowsLocked(now: now)
            let minMs = rttWindow1s.map(\.rttMs).min()
            let span: TimeInterval
            if let first = rttWindow1s.first?.time, let last = rttWindow1s.last?.time {
                span = last - first
            } else {
                span = 0
            }
            return RecentRTTStats(minRTTMs: minMs, sampleCount: rttWindow1s.count, windowSpan: span)
        }
    }

    public func isInPostStallGrace(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        graceSeconds: TimeInterval = 0.60
    ) -> Bool {
        lock.withLock { (now - stallEndedAt) < graceSeconds }
    }

    public func isRecentlyQueued(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        withinSeconds: TimeInterval = 1.0
    ) -> Bool {
        lock.withLock { (now - lastQueueingObservedAt) <= withinSeconds }
    }

    /// Pacing bandwidth for keyframe sharding: uses peak 10s delivery rate on clean links so quiet screens
    /// never slow keyframe pacing, and switches to recent throughput under congestion.
    public func pacingBandwidthBytesPerSec(
        isCongested: Bool,
        fallbackKbps: Int,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Double {
        let fallbackBps = max(125_000.0, Double(fallbackKbps) * 125.0)
        return lock.withLock {
            pruneThroughputLocked(now: now)
            if isCongested {
                return measuredThroughputBps ?? fallbackBps
            }
            let peak10s = throughputWindow10s.map(\.bytesPerSec).max() ?? 0
            let recent = measuredThroughputBps ?? 0
            return max(fallbackBps, max(peak10s, recent))
        }
    }

    // MARK: - Private Locked Helpers

    private func appendRTTSampleLocked(rttMs: Double, now: TimeInterval) {
        rttWindow10s.append((time: now, rttMs: rttMs))
        if rttWindow10s.count > 1024 {
            rttWindow10s.removeFirst(rttWindow10s.count - 1024)
        }
        rttWindow1s.append((time: now, rttMs: rttMs))
    }

    private func pruneWindowsLocked(now: TimeInterval) {
        let cutoff10s = now - Self.rttWindowSeconds
        if let idx10 = rttWindow10s.firstIndex(where: { $0.time >= cutoff10s }) {
            if idx10 > 0 { rttWindow10s.removeFirst(idx10) }
        } else if !rttWindow10s.isEmpty {
            rttWindow10s.removeAll(keepingCapacity: true)
        }

        let cutoff1s = now - Self.recentRTTWindowSeconds
        if let idx1 = rttWindow1s.firstIndex(where: { $0.time >= cutoff1s }) {
            if idx1 > 0 { rttWindow1s.removeFirst(idx1) }
        } else if !rttWindow1s.isEmpty {
            rttWindow1s.removeAll(keepingCapacity: true)
        }
    }

    private func pruneThroughputLocked(now: TimeInterval) {
        let cutoff = now - Self.rttWindowSeconds
        if let idx = throughputWindow10s.firstIndex(where: { $0.time >= cutoff }) {
            if idx > 0 { throughputWindow10s.removeFirst(idx) }
        } else if !throughputWindow10s.isEmpty {
            throughputWindow10s.removeAll(keepingCapacity: true)
        }
    }

    private func currentBaseRTTLocked(now: TimeInterval) -> Double {
        guard !rttWindow10s.isEmpty else {
            cachedBaseRTTMs = nil
            cachedBaseRTTSampleCount = 0
            return defaultInitialRTTMs
        }
        if let cached = cachedBaseRTTMs,
           cachedBaseRTTSampleCount > 1,
           now >= cachedBaseRTTAt,
           (now - cachedBaseRTTAt) < Self.baseRTTCacheTTLSeconds {
            return cached
        }
        let sorted = rttWindow10s.map(\.rttMs).sorted()
        let value = LatencyMetricsTracker.percentile(sorted: sorted, p: 0.10)
        cachedBaseRTTMs = value
        cachedBaseRTTAt = now
        cachedBaseRTTSampleCount = rttWindow10s.count
        return value
    }
}

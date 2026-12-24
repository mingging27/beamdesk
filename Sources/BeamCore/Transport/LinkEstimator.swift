import Foundation

/// Single source of truth for link RTT, stall detection, queueing observation, and delivery throughput.
/// UDP ACKs are recorded here once; both `InFlightFrameController` and `CodingQualityController` read from it.
public final class LinkEstimator: @unchecked Sendable {
    static let rttWindowSeconds: TimeInterval = 10.0
    static let recentRTTWindowSeconds: TimeInterval = 1.0
    static let baseRTTCacheTTLSeconds: TimeInterval = 0.1

    /// What the latest acknowledgements say about the line.
    struct Condition {
        /// Even the quickest of the latest frames took longer than usual, so packets have to queue on the way.
        var isQueueing = false
        /// Even the quickest frame of the last second took much longer than usual.
        var isEverythingLate = false
        /// The quickest frame of the last second took hardly longer than usual.
        var isBackToNormal = true
        /// The most that got through in the last second. Less than the line can carry when less was sent.
        var deliveredKbps: Double?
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
    func recordAckDelivery(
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

    // MARK: - Read-Only Queries

    var lastAckTime: TimeInterval? {
        lock.withLock { lastAckReceivedAt }
    }

    var measuredThroughputBytesPerSec: Double? {
        lock.withLock { measuredThroughputBps }
    }

    /// The usual round trip while nothing waits: the lower 10% (p10) in the quietest of the last 10 seconds, or
    /// `defaultInitialRTTMs` before any sample arrives.
    func baseRTTMs(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double {
        lock.withLock {
            pruneWindowsLocked(now: now)
            return currentBaseRTTLocked(now: now)
        }
    }

    func condition(now: TimeInterval) -> Condition {
        lock.withLock {
            pruneWindowsLocked(now: now)
            var condition = Condition(deliveredKbps: mostDeliveredLocked(inLast: 1, now: now).map { $0 * 8 / 1_000 })
            guard let quickest = rttWindow1s.map(\.rttMs).min() else { return condition }
            let usual = currentBaseRTTLocked(now: now)
            condition.isBackToNormal = quickest <= usual + max(25, 0.30 * usual)
            // Packets that piled up during a stall arrive late all at once; that is not congestion.
            if now - stallEndedAt >= 0.60 {
                condition.isQueueing = isEveryRTTLocked(ofLast: 0.4, spanning: 0.25, above: usual + 10, now: now)
                condition.isEverythingLate = isEveryRTTLocked(ofLast: 1, spanning: 0.45, above: usual + max(50, 0.45 * usual), now: now)
            }
            return condition
        }
    }

    /// False when there are too few round trips to tell.
    private func isEveryRTTLocked(ofLast seconds: TimeInterval, spanning span: TimeInterval, above limitMs: Double, now: TimeInterval) -> Bool {
        let latest = rttWindow1s.filter { $0.time >= now - seconds }
        guard latest.count >= 4, let first = latest.first, let last = latest.last, last.time - first.time >= span else { return false }
        return latest.allSatisfy { $0.rttMs > limitMs }
    }

    /// Whether packets waited in a queue somewhere on the way during the last second.
    func isRecentlyQueued(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.withLock { (now - lastQueueingObservedAt) <= 1.0 }
    }

    /// What the line can carry. While packets queue, that is what gets through now. Otherwise less was sent than possible,
    /// and the most that got through in the last 10 seconds is the best guess.
    func capacityBytesPerSec(now: TimeInterval) -> Double? {
        lock.withLock { mostDeliveredLocked(inLast: hasStandingQueueLocked(now: now) ? 1 : Self.rttWindowSeconds, now: now) }
    }

    private func mostDeliveredLocked(inLast seconds: TimeInterval, now: TimeInterval) -> Double? {
        pruneThroughputLocked(now: now)
        return throughputWindow10s.filter { $0.time >= now - seconds }.map(\.bytesPerSec).max() ?? measuredThroughputBps
    }

    /// Whether every one of the latest frames was late. A single lost packet delays only its own frame and those that
    /// wait for it.
    private func hasStandingQueueLocked(now: TimeInterval) -> Bool {
        let latest = rttWindow1s.suffix(3)
        guard latest.count == 3, let quickest = latest.map(\.rttMs).min() else { return false }
        return quickest >= currentBaseRTTLocked(now: now) + 25
    }

    /// Pacing bandwidth for keyframe sharding: uses peak 10s delivery rate on clean links so quiet screens
    /// never slow keyframe pacing, and switches to recent throughput under congestion.
    func pacingBandwidthBytesPerSec(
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
        // Second by second, because a queue that lasts for seconds would otherwise pass for the usual round trip.
        let seconds = Dictionary(grouping: rttWindow10s) { Int($0.time) }.values.filter { $0.count >= 5 }
        let value = (seconds.isEmpty ? [rttWindow10s] : Array(seconds))
            .map { LatencyMetricsTracker.percentile(sorted: $0.map(\.rttMs).sorted(), p: 0.10) }
            .min() ?? defaultInitialRTTMs
        cachedBaseRTTMs = value
        cachedBaseRTTAt = now
        cachedBaseRTTSampleCount = rttWindow10s.count
        return value
    }
}

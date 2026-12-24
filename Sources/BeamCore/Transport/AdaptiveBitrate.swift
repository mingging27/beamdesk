import Foundation

/// Adaptive Bitrate & FEC controller (Step 1 legacy API retained for compatibility).
public struct AdaptiveBitrateDecision: Sendable, Equatable {
    public let targetBitrateKbps: Int
    public let fecEnabled: Bool
    public let fecGroupSize: Int
    public let changed: Bool

    public init(targetBitrateKbps: Int, fecEnabled: Bool, fecGroupSize: Int, changed: Bool) {
        self.targetBitrateKbps = targetBitrateKbps
        self.fecEnabled = fecEnabled
        self.fecGroupSize = fecGroupSize
        self.changed = changed
    }
}

public final class AdaptiveBitrateController {
    public let minBitrateKbps: Int
    public private(set) var maxBitrateKbps: Int
    public private(set) var currentBitrateKbps: Int
    public private(set) var fecEnabled: Bool
    public private(set) var fecGroupSize: Int = 8

    private var baselineRTTMs: Double?
    private var consecutiveCleanTicks: Int = 0

    public init(
        initialBitrateKbps: Int,
        minBitrateKbps: Int = 1_200,
        maxBitrateKbps: Int = 35_000,
        fecEnabled: Bool = true
    ) {
        self.minBitrateKbps = minBitrateKbps
        self.maxBitrateKbps = max(minBitrateKbps, maxBitrateKbps)
        self.currentBitrateKbps = max(minBitrateKbps, min(initialBitrateKbps, maxBitrateKbps))
        self.fecEnabled = fecEnabled
    }

    public func updateBounds(maxBitrateKbps: Int, preferFEC: Bool) {
        self.maxBitrateKbps = max(minBitrateKbps, maxBitrateKbps)
        self.currentBitrateKbps = min(currentBitrateKbps, self.maxBitrateKbps)
        self.fecEnabled = preferFEC
    }

    public func evaluate(rttMs: Double, lossRate: Double) -> AdaptiveBitrateDecision {
        let oldBitrate = currentBitrateKbps
        let oldFEC = fecEnabled
        let oldGroup = fecGroupSize

        if rttMs > 0 {
            if let base = baselineRTTMs {
                baselineRTTMs = min(base * 0.98 + rttMs * 0.02, rttMs < base ? rttMs : base * 1.02)
            } else {
                baselineRTTMs = rttMs
            }
        }

        let rttSpike = (baselineRTTMs != nil) && (rttMs > (baselineRTTMs! * 1.85 + 35.0))

        if lossRate >= 0.03 || rttSpike {
            consecutiveCleanTicks = 0
            currentBitrateKbps = max(minBitrateKbps, Int(Double(currentBitrateKbps) * 0.78))
            fecEnabled = true
            fecGroupSize = 4
        } else if lossRate >= 0.005 {
            consecutiveCleanTicks = 0
            currentBitrateKbps = max(minBitrateKbps, Int(Double(currentBitrateKbps) * 0.92))
            fecEnabled = true
            fecGroupSize = 8
        } else {
            consecutiveCleanTicks += 1
            if consecutiveCleanTicks >= 3 {
                let step = max(300, Int(Double(currentBitrateKbps) * 0.08))
                currentBitrateKbps = min(maxBitrateKbps, currentBitrateKbps + step)
                if consecutiveCleanTicks >= 6 {
                    fecGroupSize = 8
                }
            }
        }

        let changed = (abs(currentBitrateKbps - oldBitrate) >= 250)
            || (fecEnabled != oldFEC)
            || (fecGroupSize != oldGroup)

        return AdaptiveBitrateDecision(
            targetBitrateKbps: currentBitrateKbps,
            fecEnabled: fecEnabled,
            fecGroupSize: fecGroupSize,
            changed: changed
        )
    }
}

/// Output of the Step 3 UDP-ACK-driven Coding quality controller.
public struct CodingQualityDecision: Sendable, Equatable {
    public let targetFPS: Int
    public let targetBitrateKbps: Int
    public let targetLongEdge: Int
    public let fecEnabled: Bool
    public let fecGroupSize: Int
    public let fpsChanged: Bool
    public let bitrateChanged: Bool
    /// True specifically when Stage 2 reduces per-frame quality (bits per frame), distinct from Stage 1's proportional FPS scaling.
    public let perFrameQualityChanged: Bool
    public let resolutionChanged: Bool
    public let congested: Bool

    public var anyChanged: Bool {
        fpsChanged || bitrateChanged || resolutionChanged
    }

    public init(
        targetFPS: Int,
        targetBitrateKbps: Int,
        targetLongEdge: Int,
        fecEnabled: Bool,
        fecGroupSize: Int,
        fpsChanged: Bool,
        bitrateChanged: Bool,
        perFrameQualityChanged: Bool = false,
        resolutionChanged: Bool,
        congested: Bool
    ) {
        self.targetFPS = targetFPS
        self.targetBitrateKbps = targetBitrateKbps
        self.targetLongEdge = targetLongEdge
        self.fecEnabled = fecEnabled
        self.fecGroupSize = fecGroupSize
        self.fpsChanged = fpsChanged
        self.bitrateChanged = bitrateChanged
        self.perFrameQualityChanged = perFrameQualityChanged
        self.resolutionChanged = resolutionChanged
        self.congested = congested
    }
}

/// Step 3 UDP-ACK-driven quality controller for "코딩" mode (injectable time for deterministic fake-link testing).
/// Rules:
/// - Driven strictly by UDP `FrameAckPacket` RTT/throughput (NOT TCP ping).
/// - Declares delay congestion ONLY when even the **lowest RTT in the last 1 second** rises together above base RTT.
/// - Excludes isolated 1–2 RTT spikes and packets caught in a radio/network stall-then-burst (`frameSentAt <= stallEndedAt`).
/// - On congestion, reduces strictly in Coding priority order: **FPS → Bitrate → Resolution**.
/// - Resolution is the last resort and NEVER drops below `minLongEdge = 1920` (preserving crisp VS Code text).
/// - On clean link, recovers slowly in reverse order (`Resolution → Bitrate → FPS`) within 30 seconds.
public final class CodingQualityController: @unchecked Sendable {
    public static let codingMinLongEdge: Int = StreamLimits.codingMinLongEdge
    public static let fpsSteps: [Int] = [StreamLimits.minFPS, 20, 30, 45, StreamLimits.maxFPS]
    public static let stallGapThresholdSeconds: TimeInterval = StreamLimits.stallGapThresholdSeconds

    private let lock = NSLock()

    public let minBitrateKbps: Int
    public private(set) var maxBitrateKbps: Int
    public private(set) var maxFPS: Int
    public private(set) var maxLongEdge: Int
    public let minLongEdge: Int

    public private(set) var currentFPS: Int
    /// Effective encoder bitrate (`AverageBitRate`) — scales proportionally during Stage 1 FPS drops so per-frame sharpness stays constant while network rate actually drops.
    public private(set) var currentBitrateKbps: Int
    /// Per-frame quality level expressed as equivalent 60fps bitrate (stays constant during Stage 1 FPS drops; reduced in Stage 2).
    public private(set) var perFrameQualityKbps: Int
    public private(set) var currentLongEdge: Int
    public private(set) var fecEnabled: Bool
    public private(set) var fecGroupSize: Int = 8

    // UDP ACK timing windows (strictly excluding stall-burst packets)
    private var rttWindow1s: [(time: TimeInterval, rttMs: Double)] = []
    private var baseRTTWindow10s: [(time: TimeInterval, rttMs: Double)] = []
    private var lastAckAt: TimeInterval? = nil
    private var stallEndedAt: TimeInterval = -.infinity
    private var lastBackoffAt: TimeInterval = -.infinity
    private var lastCongestionAt: TimeInterval = -.infinity
    private var lastRecoveryStepAt: TimeInterval = -.infinity
    private var lastMeasuredThroughputKbps: Double? = nil
    private var sustainedDeficitStartAt: TimeInterval? = nil

    public init(
        initialFPS: Int = StreamLimits.maxFPS,
        initialBitrateKbps: Int = StreamLimits.defaultCodingBitrateKbps,
        minBitrateKbps: Int = StreamLimits.minBitrateKbps,
        maxBitrateKbps: Int = StreamLimits.defaultCodingBitrateKbps,
        nativeLongEdge: Int = StreamLimits.codingMaxLongEdge,
        minLongEdge: Int = StreamLimits.codingMinLongEdge,
        fecEnabled: Bool = true
    ) {
        self.minBitrateKbps = max(StreamLimits.minBitrateKbps, minBitrateKbps)
        self.maxBitrateKbps = max(self.minBitrateKbps, maxBitrateKbps)
        self.maxFPS = StreamLimits.clampFPS(initialFPS)
        self.minLongEdge = min(nativeLongEdge, max(StreamLimits.codingMinLongEdge, minLongEdge))
        self.maxLongEdge = max(self.minLongEdge, nativeLongEdge)

        self.currentFPS = self.maxFPS
        self.currentBitrateKbps = max(self.minBitrateKbps, min(initialBitrateKbps, self.maxBitrateKbps))
        self.perFrameQualityKbps = self.currentBitrateKbps
        self.currentLongEdge = self.maxLongEdge
        self.fecEnabled = fecEnabled
    }

    public func reset(
        fps: Int? = nil,
        bitrateKbps: Int? = nil,
        maxBitrateKbps: Int? = nil,
        nativeLongEdge: Int? = nil,
        fecEnabled: Bool? = nil
    ) {
        lock.withLock {
            if let maxB = maxBitrateKbps { self.maxBitrateKbps = max(minBitrateKbps, maxB) }
            if let f = fps { self.maxFPS = StreamLimits.clampFPS(f) }
            if let edge = nativeLongEdge { self.maxLongEdge = max(minLongEdge, edge) }
            if let fec = fecEnabled { self.fecEnabled = fec }

            self.currentFPS = self.maxFPS
            let initB = bitrateKbps ?? self.maxBitrateKbps
            self.currentBitrateKbps = max(minBitrateKbps, min(initB, self.maxBitrateKbps))
            self.perFrameQualityKbps = self.currentBitrateKbps
            self.currentLongEdge = self.maxLongEdge
            self.fecGroupSize = 8

            rttWindow1s.removeAll()
            baseRTTWindow10s.removeAll()
            lastAckAt = nil
            stallEndedAt = -.infinity
            lastBackoffAt = -.infinity
            lastCongestionAt = -.infinity
            lastRecoveryStepAt = -.infinity
            lastMeasuredThroughputKbps = nil
            sustainedDeficitStartAt = nil
        }
    }

    public func updateBounds(maxFPS: Int, maxBitrateKbps: Int, nativeLongEdge: Int, preferFEC: Bool) {
        lock.withLock {
            self.maxFPS = StreamLimits.clampFPS(maxFPS)
            self.maxBitrateKbps = max(minBitrateKbps, maxBitrateKbps)
            self.maxLongEdge = max(minLongEdge, nativeLongEdge)
            self.currentFPS = min(currentFPS, self.maxFPS)
            self.currentBitrateKbps = min(currentBitrateKbps, self.maxBitrateKbps)
            self.perFrameQualityKbps = min(perFrameQualityKbps, self.maxBitrateKbps)
            self.currentLongEdge = max(minLongEdge, min(currentLongEdge, self.maxLongEdge))
            self.fecEnabled = preferFEC
        }
    }

    /// Synchronizes both bounds and current active targets to an explicit user settings change so encoder and controller stay identical.
    public func syncFromUserConfig(_ config: StreamConfig) {
        let edge = config.resolutionPreset.maxLongEdge ?? StreamLimits.codingMaxLongEdge
        lock.withLock {
            self.maxFPS = StreamLimits.clampFPS(config.fps)
            self.maxBitrateKbps = max(minBitrateKbps, config.targetBitrateKbps)
            self.maxLongEdge = max(minLongEdge, edge)
            self.currentFPS = self.maxFPS
            self.currentBitrateKbps = max(minBitrateKbps, min(config.targetBitrateKbps, self.maxBitrateKbps))
            self.perFrameQualityKbps = self.currentBitrateKbps
            self.currentLongEdge = self.maxLongEdge
            self.fecEnabled = config.fecEnabled
            self.sustainedDeficitStartAt = nil
        }
    }

    /// Returns a `StreamConfig` reflecting the quality controller's current FPS, bitrate, FEC, and resolution floor
    /// (used whenever `startCapturePipeline()` restarts so quality drops are preserved instead of resetting to original defaults).
    public func effectiveConfig(from base: StreamConfig) -> (config: StreamConfig, longEdgeOverride: Int?) {
        lock.withLock {
            guard base.adaptiveBitrate else {
                return (base, nil)
            }
            var merged = base
            merged.fps = currentFPS
            merged.targetBitrateKbps = currentBitrateKbps
            merged.fecEnabled = fecEnabled
            let overrideEdge = (currentLongEdge < maxLongEdge) ? currentLongEdge : nil
            return (merged, overrideEdge)
        }
    }

    public var isCurrentlyCongested: Bool {
        lock.withLock { lastCongestionState }
    }

    private var lastCongestionState: Bool = false

    /// Records a clean UDP `FrameAckPacket` delivery.
    /// Automatically detects radio/network stalls (`gap >= 0.25s`) and excludes stall-caught burst packets (`frameSentAt <= stallEndedAt`).
    public func recordUDPAck(
        rttMs: Double,
        frameSentAt: TimeInterval,
        throughputBytesPerSec: Double? = nil,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard rttMs >= 0 else { return }
        lock.withLock {
            if let prev = lastAckAt,
               (now - prev) >= Self.stallGapThresholdSeconds,
               (now - frameSentAt) >= Self.stallGapThresholdSeconds {
                stallEndedAt = now
            }
            lastAckAt = now

            // Packets transmitted before a stall ended carry the radio pause time, NOT standing bandwidth congestion!
            if frameSentAt <= stallEndedAt {
                return
            }

            if let bps = throughputBytesPerSec, bps > 0 {
                lastMeasuredThroughputKbps = (bps * 8.0) / 1_000.0
            }

            rttWindow1s.append((time: now, rttMs: rttMs))
            baseRTTWindow10s.append((time: now, rttMs: rttMs))
            pruneWindowsLocked(now: now)
        }
    }

    /// Evaluates congestion and slow recovery using UDP-ACK metrics and 1-second sliding loss rate.
    /// - `deferredCaptureRatio1s`: fraction of captures deferred by transmit gating in the last 1s;
    ///   throughput-based congestion ONLY activates when `deferredCaptureRatio1s >= 0.30` (never during sparse typing).
    /// - `lossSampleCount1s`: number of frames in the last 1s window; loss rate is ignored for quality reduction when `< 20`.
    public func evaluate(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        lossRate1s: Double = 0,
        lossSampleCount1s: Int = 20,
        deferredCaptureRatio1s: Double = 0,
        throughputBytesPerSec: Double? = nil,
        isAckStalled: Bool = false
    ) -> CodingQualityDecision {
        lock.withLock {
            pruneWindowsLocked(now: now)
            if let bps = throughputBytesPerSec, bps > 0 {
                lastMeasuredThroughputKbps = (bps * 8.0) / 1_000.0
            }

            let oldFPS = currentFPS
            let oldBitrate = currentBitrateKbps
            let oldPerFrameQuality = perFrameQualityKbps
            let oldLongEdge = currentLongEdge

            // 1. Compute base RTT (lower 10% over last 10s) and lowest RTT over the last 1 second
            let baseRTTMs: Double? = {
                guard !baseRTTWindow10s.isEmpty else { return nil }
                let sorted = baseRTTWindow10s.map(\.rttMs).sorted()
                return LatencyMetricsTracker.percentile(sorted: sorted, p: 0.10)
            }()

            let minRTT1s: Double? = rttWindow1s.map(\.rttMs).min()
            let windowSpan1s: TimeInterval = {
                guard let first = rttWindow1s.first?.time, let last = rttWindow1s.last?.time else { return 0 }
                return last - first
            }()

            let inPostStallGrace = (now - stallEndedAt) < 0.60

            // Delay congestion ONLY when the LOWEST delay in the last 1s rose together above baseRTT + margin
            let delayCongested: Bool = {
                guard !inPostStallGrace,
                      let base = baseRTTMs, let min1s = minRTT1s,
                      rttWindow1s.count >= 4, windowSpan1s >= 0.45 else {
                    return false
                }
                let margin = max(35.0, base * 0.45)
                return min1s > (base + margin)
            }()

            // Sustained transmit-limit backpressure (ONLY when >= 30% of captures in the last 1s were actually deferred
            // to the waiting slot by our in-flight limiter — never triggers during quiet/sparse typing!)
            let throughputCongested: Bool = {
                guard !inPostStallGrace,
                      deferredCaptureRatio1s >= 0.30,
                      let measuredKbps = lastMeasuredThroughputKbps,
                      let base = baseRTTMs,
                      let min1s = minRTT1s,
                      (min1s - base) >= 10.0,
                      rttWindow1s.count >= 4,
                      windowSpan1s >= 0.45 else {
                    sustainedDeficitStartAt = nil
                    return false
                }
                let requiredWireKbps = Double(currentBitrateKbps) * 1.06
                if measuredKbps < requiredWireKbps * 0.85 {
                    if sustainedDeficitStartAt == nil {
                        sustainedDeficitStartAt = now
                    }
                    return (now - (sustainedDeficitStartAt ?? now)) >= 0.45
                } else {
                    sustainedDeficitStartAt = nil
                    return false
                }
            }()

            // Ignore loss rate for quality decisions when fewer than 20 frames occurred in the last 1 second
            let effectiveLoss1s = (lossSampleCount1s >= 20) ? lossRate1s : 0.0
            let lossCongested = (effectiveLoss1s >= 0.05) || isAckStalled
            let isCongested = delayCongested || throughputCongested || lossCongested
            lastCongestionState = isCongested

            if isCongested {
                lastCongestionAt = now
                // Fast reaction: act immediately on first congestion, then every 0.35s while still congested
                if (now - lastBackoffAt) >= 0.35 {
                    lastBackoffAt = now
                    applyCodingBackoffLocked(lossRate1s: effectiveLoss1s)
                }
            } else {
                // Slow recovery: require >= 2.0s since last congestion, clean 1s loss (< 1%), and at most 1 step per 1.0s
                let isCleanDelay: Bool = {
                    guard let base = baseRTTMs, let min1s = minRTT1s else { return true }
                    return min1s <= (base + max(25.0, base * 0.30))
                }()

                if effectiveLoss1s < 0.01 && isCleanDelay && (now - lastCongestionAt) >= 2.0 && (now - lastRecoveryStepAt) >= 1.0 {
                    lastRecoveryStepAt = now
                    applyCodingRecoveryLocked()
                }
            }

            return CodingQualityDecision(
                targetFPS: currentFPS,
                targetBitrateKbps: currentBitrateKbps,
                targetLongEdge: currentLongEdge,
                fecEnabled: fecEnabled,
                fecGroupSize: fecGroupSize,
                fpsChanged: currentFPS != oldFPS,
                bitrateChanged: currentBitrateKbps != oldBitrate,
                perFrameQualityChanged: perFrameQualityKbps != oldPerFrameQuality,
                resolutionChanged: currentLongEdge != oldLongEdge,
                congested: isCongested
            )
        }
    }

    /// Strict Coding-mode reduction order: **FPS → Per-Frame Bitrate → Resolution (min 1920)**.
    /// When FPS steps down (60 → 45 → 30), effective `AverageBitRate` scales proportionally with FPS
    /// so each frame retains identical crisp text quality while actually relieving link congestion.
    private func applyCodingBackoffLocked(lossRate1s: Double) {
        if lossRate1s >= 0.05 {
            fecEnabled = true
            fecGroupSize = 4
        }

        // Stage 1: Reduce FPS first (60 -> 45 -> 30) while preserving per-frame sharpness (perFrameQualityKbps unchanged)
        if currentFPS > 30 {
            currentFPS = (currentFPS > 45) ? 45 : 30
            let scaled = Int((Double(perFrameQualityKbps) * Double(currentFPS) / Double(max(1, maxFPS))).rounded())
            currentBitrateKbps = max(minBitrateKbps, min(maxBitrateKbps, scaled))
            return
        }

        // Stage 2: Reduce per-frame Bitrate second (down to minBitrateKbps = 1200)
        if currentBitrateKbps > minBitrateKbps {
            var nextBitrate = Int(Double(currentBitrateKbps) * 0.65)
            if let measuredKbps = lastMeasuredThroughputKbps, measuredKbps > 0 {
                let throughputTarget = Int(measuredKbps * 0.80)
                nextBitrate = min(nextBitrate, throughputTarget)
            }
            currentBitrateKbps = max(minBitrateKbps, nextBitrate)
            perFrameQualityKbps = max(
                minBitrateKbps,
                min(maxBitrateKbps, Int((Double(currentBitrateKbps) * Double(max(1, maxFPS)) / Double(max(1, currentFPS))).rounded()))
            )

            // If bitrate is already very low and still congested, allow FPS to step 30 -> 20 before touching resolution
            if currentBitrateKbps <= 1_800 && currentFPS > 20 {
                currentFPS = 20
            }
            return
        }

        // Extra FPS floor steps (30 -> 20 -> minFPS=15) before ever touching resolution
        if currentFPS > 20 {
            currentFPS = 20
            return
        }
        if currentFPS > StreamLimits.minFPS {
            currentFPS = StreamLimits.minFPS
            return
        }

        // Stage 3: Resolution is the LAST resort — NEVER drops below minLongEdge (1920)!
        if currentLongEdge > minLongEdge {
            let nextEdge = max(minLongEdge, currentLongEdge - 200)
            currentLongEdge = (nextEdge / 2) * 2
        }
    }

    /// Slow recovery in reverse priority order: **Resolution → Bitrate → FPS**.
    private func applyCodingRecoveryLocked() {
        fecGroupSize = 8

        // 1. Restore crisp resolution first
        if currentLongEdge < maxLongEdge {
            let nextEdge = min(maxLongEdge, currentLongEdge + 220)
            currentLongEdge = (nextEdge / 2) * 2
            return
        }

        // 2. Slowly ramp per-frame bitrate up toward maxBitrateKbps (recovers within <= 30s)
        let targetForCurrentFPS = max(
            minBitrateKbps,
            min(maxBitrateKbps, Int((Double(maxBitrateKbps) * Double(currentFPS) / Double(max(1, maxFPS))).rounded()))
        )
        if currentBitrateKbps < targetForCurrentFPS {
            let step = max(600, Int(Double(currentBitrateKbps) * 0.18))
            currentBitrateKbps = min(targetForCurrentFPS, currentBitrateKbps + step)
            perFrameQualityKbps = max(
                minBitrateKbps,
                min(maxBitrateKbps, Int((Double(currentBitrateKbps) * Double(max(1, maxFPS)) / Double(max(1, currentFPS))).rounded()))
            )
            return
        }

        // 3. Restore smooth FPS last (15 -> 20 -> 30 -> 45 -> 60), scaling bitrate proportionally up to maxBitrateKbps
        if currentFPS < maxFPS {
            if currentFPS < 20 {
                currentFPS = min(maxFPS, 20)
            } else if currentFPS < 30 {
                currentFPS = min(maxFPS, 30)
            } else if currentFPS < 45 {
                currentFPS = min(maxFPS, 45)
            } else {
                currentFPS = maxFPS
            }
            let nextBitrate = max(
                minBitrateKbps,
                min(maxBitrateKbps, Int((Double(maxBitrateKbps) * Double(currentFPS) / Double(max(1, maxFPS))).rounded()))
            )
            currentBitrateKbps = nextBitrate
            perFrameQualityKbps = maxBitrateKbps
        }
    }

    private func pruneWindowsLocked(now: TimeInterval) {
        let cutoff1s = now - 1.0
        if let idx1 = rttWindow1s.firstIndex(where: { $0.time >= cutoff1s }) {
            if idx1 > 0 { rttWindow1s.removeFirst(idx1) }
        } else if !rttWindow1s.isEmpty {
            rttWindow1s.removeAll(keepingCapacity: true)
        }

        let cutoff10s = now - 10.0
        if let idx10 = baseRTTWindow10s.firstIndex(where: { $0.time >= cutoff10s }) {
            if idx10 > 0 { baseRTTWindow10s.removeFirst(idx10) }
        } else if !baseRTTWindow10s.isEmpty {
            baseRTTWindow10s.removeAll(keepingCapacity: true)
        }
    }
}

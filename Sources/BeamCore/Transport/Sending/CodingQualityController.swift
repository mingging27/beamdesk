import Foundation

/// Output of the UDP-ACK-driven Coding quality controller.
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

/// UDP-ACK-driven quality controller for "코딩" mode with injectable time for deterministic simulation testing.
/// Rules:
/// - Driven strictly by UDP `FrameAckPacket` RTT/throughput (NOT TCP ping).
/// - Declares delay congestion ONLY when even the **lowest RTT in the last 1 second** rises together above base RTT.
/// - Excludes isolated 1–2 RTT spikes and packets caught in a radio/network stall-then-burst (`frameSentAt <= stallEndedAt`).
/// - On congestion, reduces strictly in Coding priority order: **FPS → Bitrate → Resolution**.
/// - Resolution is the last resort and NEVER drops below `minLongEdge = 1920` (preserving crisp VS Code text).
/// - On clean link, recovers slowly in reverse order (`Resolution → Bitrate → FPS`) within 30 seconds.
public final class CodingQualityController: @unchecked Sendable {
    public static let codingMinLongEdge: Int = StreamLimits.codingMinLongEdge
    public static let stallGapThresholdSeconds: TimeInterval = StreamLimits.stallGapThresholdSeconds

    public let minBitrateKbps: Int
    public let minLongEdge: Int
    public let linkEstimator: LinkEstimator
    private let ownsLinkEstimator: Bool

    private let lock = NSLock()
    private var level: QualityLevel
    private var isCongested = false
    private var lastBackoffAt: TimeInterval = -.infinity
    private var lastCongestionAt: TimeInterval = -.infinity
    private var lastRecoveryStepAt: TimeInterval = -.infinity
    private var sustainedDeficitStartAt: TimeInterval? = nil

    public init(
        initialFPS: Int = StreamLimits.maxFPS,
        initialBitrateKbps: Int = StreamLimits.defaultCodingBitrateKbps,
        minBitrateKbps: Int = StreamLimits.minBitrateKbps,
        maxBitrateKbps: Int = StreamLimits.defaultCodingBitrateKbps,
        nativeLongEdge: Int = StreamLimits.codingMaxLongEdge,
        minLongEdge: Int = StreamLimits.codingMinLongEdge,
        fecEnabled: Bool = true,
        linkEstimator: LinkEstimator? = nil
    ) {
        self.linkEstimator = linkEstimator ?? LinkEstimator()
        self.ownsLinkEstimator = linkEstimator == nil
        self.minBitrateKbps = max(StreamLimits.minBitrateKbps, minBitrateKbps)
        self.minLongEdge = min(nativeLongEdge, max(StreamLimits.codingMinLongEdge, minLongEdge))
        self.level = QualityLevel(
            minBitrateKbps: self.minBitrateKbps,
            minLongEdge: self.minLongEdge,
            maxFPS: initialFPS,
            maxBitrateKbps: maxBitrateKbps,
            maxLongEdge: nativeLongEdge,
            bitrateKbps: initialBitrateKbps,
            fecEnabled: fecEnabled
        )
    }

    // MARK: - Current values

    public var currentFPS: Int { lock.withLock { level.fps } }
    /// Effective encoder bitrate (`AverageBitRate`) — scales proportionally during Stage 1 FPS drops so per-frame sharpness stays constant while network rate actually drops.
    public var currentBitrateKbps: Int { lock.withLock { level.bitrateKbps } }
    public var currentLongEdge: Int { lock.withLock { level.longEdge } }
    public var fecEnabled: Bool { lock.withLock { level.fecEnabled } }
    public var fecGroupSize: Int { lock.withLock { level.fecGroupSize } }
    public var isCurrentlyCongested: Bool { lock.withLock { isCongested } }

    /// Returns a `StreamConfig` reflecting the quality controller's current FPS, bitrate, FEC, and resolution floor
    /// (used whenever the capture restarts so quality drops are preserved instead of resetting to original defaults).
    public func effectiveConfig(from base: StreamConfig) -> (config: StreamConfig, longEdgeOverride: Int?) {
        guard base.adaptiveBitrate else { return (base, nil) }
        let level = lock.withLock { self.level }
        var merged = base
        merged.fps = level.fps
        merged.targetBitrateKbps = level.bitrateKbps
        merged.fecEnabled = level.fecEnabled
        return (merged, level.longEdge < level.maxLongEdge ? level.longEdge : nil)
    }

    // MARK: - Limits

    /// Starts over at full quality for a new session.
    public func reset(fps: Int, bitrateKbps: Int, nativeLongEdge: Int, fecEnabled: Bool) {
        if ownsLinkEstimator {
            linkEstimator.reset()
        }
        lock.withLock {
            setTopLevelLocked(fps: fps, bitrateKbps: bitrateKbps, longEdge: nativeLongEdge, fecEnabled: fecEnabled)
            isCongested = false
            lastBackoffAt = -.infinity
            lastCongestionAt = -.infinity
            lastRecoveryStepAt = -.infinity
        }
    }

    /// Synchronizes both bounds and current active targets to an explicit user settings change so encoder and controller stay identical.
    public func syncFromUserConfig(_ config: StreamConfig) {
        lock.withLock {
            setTopLevelLocked(
                fps: config.fps,
                bitrateKbps: config.targetBitrateKbps,
                longEdge: config.resolutionPreset.maxLongEdge ?? StreamLimits.codingMaxLongEdge,
                fecEnabled: config.fecEnabled
            )
        }
    }

    /// Allows more from now on. Quality that was at its old limit moves up at once; quality that had stepped down keeps
    /// climbing step by step.
    /// - Returns: what changed, or nil when nothing did.
    public func raiseLimits(fps: Int, bitrateKbps: Int) -> CodingQualityDecision? {
        lock.withLock {
            let old = level
            level.raiseLimits(maxFPS: fps, maxBitrateKbps: bitrateKbps)
            let decision = decisionLocked(comparedTo: old)
            return decision.fpsChanged || decision.bitrateChanged ? decision : nil
        }
    }

    private func setTopLevelLocked(fps: Int, bitrateKbps: Int, longEdge: Int, fecEnabled: Bool) {
        level = QualityLevel(
            minBitrateKbps: minBitrateKbps,
            minLongEdge: minLongEdge,
            maxFPS: fps,
            maxBitrateKbps: bitrateKbps,
            maxLongEdge: longEdge,
            bitrateKbps: bitrateKbps,
            fecEnabled: fecEnabled
        )
        sustainedDeficitStartAt = nil
    }

    // MARK: - Reacting to the link

    /// Records a UDP ACK sample when driving `CodingQualityController` standalone (without a shared `LinkEstimator`).
    public func recordUDPAck(
        rttMs: Double,
        frameSentAt: TimeInterval,
        throughputBytesPerSec: Double? = nil,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        linkEstimator.recordStandaloneAck(
            rttMs: rttMs,
            frameSentAt: frameSentAt,
            throughputBytesPerSec: throughputBytesPerSec,
            now: now
        )
    }

    /// Evaluates congestion and slow recovery using shared `LinkEstimator` metrics and 1-second sliding loss rate.
    public func evaluate(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        lossRate1s: Double = 0,
        lossSampleCount1s: Int = 20,
        deferredCaptureRatio1s: Double = 0,
        throughputBytesPerSec: Double? = nil,
        isAckStalled: Bool = false
    ) -> CodingQualityDecision {
        if let bps = throughputBytesPerSec, bps > 0, ownsLinkEstimator {
            linkEstimator.recordExternalThroughput(bytesPerSec: bps, now: now)
        }
        let baseRTTMs = linkEstimator.observedBaseRTTMs(now: now)
        let recent1s = linkEstimator.recent1sRTTStats(now: now)
        let inPostStallGrace = linkEstimator.isInPostStallGrace(now: now)
        let measuredThroughputKbps: Double? = {
            if let bps = throughputBytesPerSec, bps > 0 { return (bps * 8.0) / 1_000.0 }
            return linkEstimator.measuredThroughputKbps
        }()

        return lock.withLock {
            let old = level
            let minRTT1s = recent1s.minRTTMs
            let windowSpan1s = recent1s.windowSpan

            // Delay congestion ONLY when the LOWEST delay in the last 1s rose together above baseRTT + margin
            let delayCongested: Bool = {
                guard !inPostStallGrace,
                      let base = baseRTTMs, let min1s = minRTT1s,
                      recent1s.sampleCount >= 4, windowSpan1s >= 0.45 else {
                    return false
                }
                let margin = max(35.0, base * 0.45)
                return min1s > (base + margin)
            }()

            // Sustained transmit-limit backpressure (ONLY when >= 30% of captures in the last 1s were actually deferred)
            let throughputCongested: Bool = {
                guard !inPostStallGrace,
                      deferredCaptureRatio1s >= 0.30,
                      let measuredKbps = measuredThroughputKbps,
                      let base = baseRTTMs,
                      let min1s = minRTT1s,
                      (min1s - base) >= 10.0,
                      recent1s.sampleCount >= 4,
                      windowSpan1s >= 0.45 else {
                    sustainedDeficitStartAt = nil
                    return false
                }
                let requiredWireKbps = Double(level.bitrateKbps) * 1.06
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
            isCongested = delayCongested || throughputCongested || lossCongested

            if isCongested {
                lastCongestionAt = now
                if (now - lastBackoffAt) >= 0.35 {
                    lastBackoffAt = now
                    level.stepDown(lossRate1s: effectiveLoss1s, measuredThroughputKbps: measuredThroughputKbps)
                }
            } else {
                let isCleanDelay: Bool = {
                    guard let base = baseRTTMs, let min1s = minRTT1s else { return true }
                    return min1s <= (base + max(25.0, base * 0.30))
                }()

                if effectiveLoss1s < 0.01 && isCleanDelay && (now - lastCongestionAt) >= 2.0 && (now - lastRecoveryStepAt) >= 1.0 {
                    lastRecoveryStepAt = now
                    level.stepUp()
                }
            }

            return decisionLocked(comparedTo: old)
        }
    }

    private func decisionLocked(comparedTo old: QualityLevel) -> CodingQualityDecision {
        CodingQualityDecision(
            targetFPS: level.fps,
            targetBitrateKbps: level.bitrateKbps,
            targetLongEdge: level.longEdge,
            fecEnabled: level.fecEnabled,
            fecGroupSize: level.fecGroupSize,
            fpsChanged: level.fps != old.fps,
            bitrateChanged: level.bitrateKbps != old.bitrateKbps,
            perFrameQualityChanged: level.perFrameQualityKbps != old.perFrameQualityKbps,
            resolutionChanged: level.longEdge != old.longEdge,
            congested: isCongested
        )
    }
}

/// The quality in use between a floor and a ceiling, and the order in which it goes down and up again.
private struct QualityLevel {
    let minBitrateKbps: Int
    let minLongEdge: Int
    private(set) var maxFPS: Int
    private(set) var maxBitrateKbps: Int
    let maxLongEdge: Int

    private(set) var fps: Int
    private(set) var bitrateKbps: Int
    /// Per-frame quality level expressed as equivalent `maxFPS` bitrate (stays constant during Stage 1 FPS drops; reduced in Stage 2).
    private(set) var perFrameQualityKbps: Int
    private(set) var longEdge: Int
    private(set) var fecEnabled: Bool
    private(set) var fecGroupSize = 8

    init(minBitrateKbps: Int, minLongEdge: Int, maxFPS: Int, maxBitrateKbps: Int, maxLongEdge: Int, bitrateKbps: Int, fecEnabled: Bool) {
        self.minBitrateKbps = minBitrateKbps
        self.minLongEdge = minLongEdge
        self.maxFPS = StreamLimits.clampFPS(maxFPS)
        self.maxBitrateKbps = max(minBitrateKbps, maxBitrateKbps)
        self.maxLongEdge = max(minLongEdge, maxLongEdge)
        self.fps = self.maxFPS
        self.bitrateKbps = max(minBitrateKbps, min(self.maxBitrateKbps, bitrateKbps))
        self.perFrameQualityKbps = self.bitrateKbps
        self.longEdge = self.maxLongEdge
        self.fecEnabled = fecEnabled
    }

    mutating func raiseLimits(maxFPS: Int, maxBitrateKbps: Int) {
        let wasAtTop = fps == self.maxFPS && bitrateKbps == self.maxBitrateKbps && longEdge == maxLongEdge
        self.maxFPS = StreamLimits.clampFPS(maxFPS)
        self.maxBitrateKbps = max(minBitrateKbps, maxBitrateKbps)
        if wasAtTop {
            fps = self.maxFPS
            bitrateKbps = self.maxBitrateKbps
        }
        updatePerFrameQuality()
    }

    mutating func stepDown(lossRate1s: Double, measuredThroughputKbps: Double?) {
        if lossRate1s >= 0.05 {
            fecEnabled = true
            fecGroupSize = 4
        }

        // Stage 1: Reduce FPS first (60 -> 45 -> 30) while preserving per-frame sharpness (perFrameQualityKbps unchanged)
        if fps > 30 {
            fps = (fps > 45) ? 45 : 30
            bitrateKbps = clampBitrate(Double(perFrameQualityKbps) * Double(fps) / Double(max(1, maxFPS)))
            return
        }

        // Stage 2: Reduce per-frame Bitrate second (down to minBitrateKbps = 1200)
        if bitrateKbps > minBitrateKbps {
            var nextBitrate = Int(Double(bitrateKbps) * 0.65)
            if let measuredKbps = measuredThroughputKbps, measuredKbps > 0 {
                nextBitrate = min(nextBitrate, Int(measuredKbps * 0.80))
            }
            bitrateKbps = max(minBitrateKbps, nextBitrate)
            updatePerFrameQuality()

            // If bitrate is already very low and still congested, allow FPS to step 30 -> 20 before touching resolution
            if bitrateKbps <= 1_800 && fps > 20 {
                fps = 20
            }
            return
        }

        // Extra FPS floor steps (30 -> 20 -> minFPS=15) before ever touching resolution
        if fps > 20 {
            fps = 20
            return
        }
        if fps > StreamLimits.minFPS {
            fps = StreamLimits.minFPS
            return
        }

        // Stage 3: Resolution is the LAST resort — NEVER drops below minLongEdge (1920)!
        if longEdge > minLongEdge {
            longEdge = (max(minLongEdge, longEdge - 200) / 2) * 2
        }
    }

    /// Slow recovery in reverse priority order: **Resolution → Bitrate → FPS**.
    mutating func stepUp() {
        fecGroupSize = 8

        // 1. Restore crisp resolution first
        if longEdge < maxLongEdge {
            longEdge = (min(maxLongEdge, longEdge + 220) / 2) * 2
            return
        }

        // 2. Slowly ramp per-frame bitrate up toward maxBitrateKbps (recovers within <= 30s)
        let targetForCurrentFPS = clampBitrate(Double(maxBitrateKbps) * Double(fps) / Double(max(1, maxFPS)))
        if bitrateKbps < targetForCurrentFPS {
            bitrateKbps = min(targetForCurrentFPS, bitrateKbps + max(600, Int(Double(bitrateKbps) * 0.18)))
            updatePerFrameQuality()
            return
        }

        // 3. Restore smooth FPS last (15 -> 20 -> 30 -> 45 -> 60), scaling bitrate proportionally up to maxBitrateKbps
        if fps < maxFPS {
            fps = min(maxFPS, [20, 30, 45].first { $0 > fps } ?? maxFPS)
            bitrateKbps = clampBitrate(Double(maxBitrateKbps) * Double(fps) / Double(max(1, maxFPS)))
            perFrameQualityKbps = maxBitrateKbps
        }
    }

    private mutating func updatePerFrameQuality() {
        perFrameQualityKbps = clampBitrate(Double(bitrateKbps) * Double(max(1, maxFPS)) / Double(max(1, fps)))
    }

    private func clampBitrate(_ kbps: Double) -> Int {
        max(minBitrateKbps, min(maxBitrateKbps, Int(kbps.rounded())))
    }
}

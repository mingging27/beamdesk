import Foundation

/// Output of the UDP-ACK-driven Coding quality controller.
public struct CodingQualityDecision: Sendable, Equatable {
    public let targetFPS: Int
    public let targetBitrateKbps: Int
    let targetLongEdge: Int
    public let fpsChanged: Bool
    public let bitrateChanged: Bool
    public let resolutionChanged: Bool
}

/// UDP-ACK-driven quality controller for "코딩" mode with injectable time for deterministic simulation testing.
/// Rules:
/// - Driven strictly by UDP `FrameAckPacket` RTT/throughput (NOT TCP ping).
/// - Declares delay congestion ONLY when even the **lowest RTT in the last 1 second** rises together above base RTT.
/// - Excludes isolated 1–2 RTT spikes and packets caught in a radio/network stall-then-burst (`frameSentAt <= stallEndedAt`).
/// - On congestion, reduces strictly in Coding priority order: **FPS → Bitrate → Resolution**.
/// - Resolution is the last resort and NEVER drops below `StreamLimits.codingMinLongEdge` (preserving crisp VS Code text).
/// - On clean link, recovers slowly in reverse order (`Resolution → Bitrate → FPS`) within 30 seconds.
public final class CodingQualityController: @unchecked Sendable {
    private let linkEstimator: LinkEstimator
    private let lock = NSLock()
    private var level: QualityLevel
    private var isCongested = false
    private var lastBackoffAt: TimeInterval = -.infinity
    private var lastCongestionAt: TimeInterval = -.infinity
    private var lastRecoveryStepAt: TimeInterval = -.infinity
    private var sustainedDeficitStartAt: TimeInterval? = nil

    /// - Parameter linkEstimator: the one that `InFlightFrameController` records acknowledgements in.
    public init(config: StreamConfig = .codingDefault(), linkEstimator: LinkEstimator = LinkEstimator()) {
        self.linkEstimator = linkEstimator
        self.level = QualityLevel(topOf: config)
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
    public func reset(to config: StreamConfig) {
        lock.withLock {
            setTopLevelLocked(config)
            isCongested = false
            lastBackoffAt = -.infinity
            lastCongestionAt = -.infinity
            lastRecoveryStepAt = -.infinity
        }
    }

    /// Synchronizes both bounds and current active targets to an explicit user settings change so encoder and controller stay identical.
    public func syncFromUserConfig(_ config: StreamConfig) {
        lock.withLock { setTopLevelLocked(config) }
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

    private func setTopLevelLocked(_ config: StreamConfig) {
        level = QualityLevel(topOf: config)
        sustainedDeficitStartAt = nil
    }

    // MARK: - Reacting to the link

    /// Evaluates congestion and slow recovery using shared `LinkEstimator` metrics and the share of lost packets.
    /// A client that stopped acknowledging (`isAckStalled`) counts as losing everything.
    /// - Parameter lossSampleCount1s: how many packets `lossRate1s` was counted from.
    public func evaluate(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        lossRate1s: Double = 0,
        lossSampleCount1s: Int = 20,
        deferredCaptureRatio1s: Double = 0,
        isAckStalled: Bool = false
    ) -> CodingQualityDecision {
        let baseRTTMs = linkEstimator.observedBaseRTTMs(now: now)
        let recent1s = linkEstimator.recent1sRTTStats(now: now)
        let inPostStallGrace = linkEstimator.isInPostStallGrace(now: now)
        let measuredThroughputKbps = linkEstimator.measuredThroughputKbps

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

            // Every radio link loses a packet now and then. It is repaired, and lower quality would not prevent it.
            let hasLostSeveral = lossRate1s * Double(lossSampleCount1s) > 3.5
            let effectiveLoss1s = isAckStalled ? 1.0 : (hasLostSeveral ? lossRate1s : 0.0)
            isCongested = delayCongested || throughputCongested || effectiveLoss1s >= 0.05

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

                if effectiveLoss1s < 0.02 && isCleanDelay && (now - lastCongestionAt) >= 2.0 && (now - lastRecoveryStepAt) >= 1.0 {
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
            fpsChanged: level.fps != old.fps,
            bitrateChanged: level.bitrateKbps != old.bitrateKbps,
            resolutionChanged: level.longEdge != old.longEdge
        )
    }
}

/// The quality in use between a floor and a ceiling, and the order in which it goes down and up again.
private struct QualityLevel {
    private let minBitrateKbps = StreamLimits.minBitrateKbps
    private let minLongEdge = StreamLimits.codingMinLongEdge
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

    /// The best quality that `config` allows.
    init(topOf config: StreamConfig) {
        maxFPS = StreamLimits.clampFPS(config.fps)
        maxBitrateKbps = max(minBitrateKbps, config.targetBitrateKbps)
        maxLongEdge = max(minLongEdge, config.resolutionPreset.maxLongEdge ?? StreamLimits.codingMaxLongEdge)
        fps = maxFPS
        bitrateKbps = maxBitrateKbps
        perFrameQualityKbps = maxBitrateKbps
        longEdge = maxLongEdge
        fecEnabled = config.fecEnabled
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

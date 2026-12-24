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

/// Decides in "코딩" mode how much the encoder may produce, from what the UDP acknowledgements tell about the line.
///
/// The quality goes down for the reasons in `Trouble`. A late frame, a few lost packets and the burst after a radio
/// stall are none of them.
///
/// It goes down in the order that keeps text readable, **FPS → Bitrate → Resolution**, and never below
/// `StreamLimits.codingMinLongEdge`. It comes back in reverse order within 30 seconds, but only up to what a full line
/// carried (see `LineLimit`).
public final class CodingQualityController: @unchecked Sendable {
    private enum Trouble: String {
        /// Pictures have to wait, and less gets through than the quality needs.
        case lineIsFull
        /// Even the quickest round trip of the last second took much longer than usual.
        case everythingIsLate
        case packetsGetLost
        case clientIsSilent

        /// How long to wait for the effect of a step down before the next one.
        var reactionTime: TimeInterval {
            // The client reports its loss once a second, and one report must not count several times.
            self == .packetsGetLost ? 1 : 0.35
        }
    }

    /// The loss of fewer packets says little about the line: when somebody types, one lost burst is a large share.
    public static let meaningfulPacketCount = 200

    private let linkEstimator: LinkEstimator
    private let lock = NSLock()
    private var level: QualityLevel
    private var lineLimit = LineLimit()
    private var isCongested = false
    private var drops: [Trouble: Int] = [:]
    private var lineFullSince: TimeInterval?
    private var lossySince: TimeInterval?
    private var lastTroubleAt: TimeInterval = -.infinity
    private var lastStepDownAt: TimeInterval = -.infinity
    private var lastStepUpAt: TimeInterval = -.infinity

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
    /// How often the quality went down in this session, by reason. For the connection log.
    public var dropsByReason: [String: Int] {
        Dictionary(uniqueKeysWithValues: lock.withLock { drops }.map { ($0.key.rawValue, $0.value) })
    }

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
            drops = [:]
            lastTroubleAt = -.infinity
            lastStepDownAt = -.infinity
            lastStepUpAt = -.infinity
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
        lineLimit = LineLimit()
        lineFullSince = nil
        lossySince = nil
    }

    // MARK: - Reacting to the link

    /// Adapts the quality to what the shared `LinkEstimator` measured and to the share of lost packets.
    /// - Parameters:
    ///   - lossSampleCount1s: how many packets `lossRate1s` was counted from.
    ///   - deferredCaptureRatio1s: the share of pictures that had to wait because too much was on its way already.
    ///   - isAckStalled: the client stopped acknowledging.
    public func evaluate(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        lossRate1s: Double = 0,
        lossSampleCount1s: Int = meaningfulPacketCount,
        deferredCaptureRatio1s: Double = 0,
        isAckStalled: Bool = false
    ) -> CodingQualityDecision {
        let line = linkEstimator.condition(now: now)
        let loss = lossRate1s * min(1, Double(lossSampleCount1s) / Double(Self.meaningfulPacketCount))

        return lock.withLock {
            let old = level
            let trouble = isAckStalled ? .clientIsSilent : troubleLocked(on: line, loss: loss, waitingShare: deferredCaptureRatio1s, now: now)
            isCongested = trouble != nil
            if trouble != nil { lastTroubleAt = now }
            if trouble == .lineIsFull, let carried = line.deliveredKbps { lineLimit.lineWasFull(carrying: carried, at: now) }
            if loss >= 0.05 || isAckStalled { level.strengthenFEC() }

            let allowedKbps = lineLimit.allowedKbps(at: now)
            if trouble != nil || level.isAbove(allowedKbps) {
                if now - lastStepDownAt >= trouble?.reactionTime ?? 0.35 {
                    lastStepDownAt = now
                    level.stepDown(toward: allowedKbps)
                    if let trouble { drops[trouble, default: 0] += 1 }
                }
            } else if loss < 0.02, line.isBackToNormal, now - lastTroubleAt >= 2, now - lastStepUpAt >= 1 {
                lastStepUpAt = now
                level.stepUp(within: allowedKbps)
            }
            return decisionLocked(comparedTo: old)
        }
    }

    private func troubleLocked(on line: LinkEstimator.Condition, loss: Double, waitingShare: Double, now: TimeInterval) -> Trouble? {
        // A tenth counts at once, a twentieth only when the next report says so too.
        lossySince = loss >= 0.05 ? lossySince ?? now : nil
        let isLossy = loss >= 0.1 || lossySince.map { now - $0 >= 1.5 } ?? false

        let picturesWait = waitingShare >= 0.3
        let carriesTooLittle = line.deliveredKbps.map { $0 < 0.85 * level.wireKbps } ?? false
        lineFullSince = picturesWait && line.isQueueing && carriesTooLittle ? lineFullSince ?? now : nil

        if lineFullSince.map({ now - $0 >= 0.2 }) ?? false { return .lineIsFull }
        if line.isEverythingLate { return picturesWait ? .lineIsFull : .everythingIsLate }
        // The operator of a phone hotspot may throw away what is too much instead of letting it queue.
        if isLossy { return picturesWait ? .lineIsFull : .packetsGetLost }
        return nil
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

/// What a full line carried. The quality returns to just below that, and tries more only after a while: on a line that
/// has not got faster, everything on the screen gets old during a try.
private struct LineLimit {
    private var kbps = Double.infinity
    private var holdsUntil: TimeInterval = -.infinity
    private var holdTime = Self.shortestHoldTime

    private static let shortestHoldTime: TimeInterval = 8
    private static let longestHoldTime: TimeInterval = 60

    mutating func lineWasFull(carrying kbps: Double, at now: TimeInterval) {
        if now >= holdsUntil {
            let isFailedTry = now < holdsUntil + 30
            holdTime = isFailedTry ? min(Self.longestHoldTime, 2 * holdTime) : Self.shortestHoldTime
        }
        self.kbps = kbps
        holdsUntil = now + holdTime
    }

    /// Infinity when nobody knows.
    func allowedKbps(at now: TimeInterval) -> Double {
        now < holdsUntil ? 0.85 * kbps : .infinity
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

    mutating func strengthenFEC() {
        fecEnabled = true
        fecGroupSize = 4
    }

    // MARK: - What the line has to carry

    /// The video with the headers of its packets and the parity packets.
    var wireKbps: Double { Double(bitrateKbps) * wireFactor }
    private var wireFactor: Double { 1.1 * (fecEnabled ? 1 + 1 / Double(fecGroupSize) : 1) }

    func isAbove(_ allowedKbps: Double) -> Bool {
        wireKbps > 1.05 * allowedKbps && bitrateKbps > minBitrateKbps
    }

    // MARK: - Steps

    /// - Parameter allowedKbps: what may go over the line, or infinity when nobody knows.
    mutating func stepDown(toward allowedKbps: Double) {
        // Stage 1: Reduce FPS first (60 -> 45 -> 30) while preserving per-frame sharpness (perFrameQualityKbps unchanged)
        if fps > 30 {
            fps = fps > 45 && Double(bitrate(ofQuality: perFrameQualityKbps, at: 45)) * wireFactor <= allowedKbps ? 45 : 30
            bitrateKbps = bitrate(ofQuality: perFrameQualityKbps, at: fps)
            return
        }

        // Stage 2: Reduce per-frame Bitrate second (down to minBitrateKbps = 1200)
        if bitrateKbps > minBitrateKbps {
            bitrateKbps = clampBitrate(wireKbps > allowedKbps ? allowedKbps / wireFactor : 0.65 * Double(bitrateKbps))
            updatePerFrameQuality()
            return
        }

        // Extra FPS floor steps (30 -> 20 -> minFPS=15) before ever touching resolution
        if fps > StreamLimits.minFPS {
            fps = fps > 20 ? 20 : StreamLimits.minFPS
            return
        }

        // Stage 3: Resolution is the LAST resort — NEVER drops below minLongEdge (1920)!
        if longEdge > minLongEdge {
            longEdge = (max(minLongEdge, longEdge - 200) / 2) * 2
        }
    }

    /// Slow recovery in reverse priority order: **Resolution → Bitrate → FPS**.
    /// - Parameter allowedKbps: what may go over the line, or infinity when nobody knows.
    mutating func stepUp(within allowedKbps: Double) {
        fecGroupSize = 8

        // 1. Restore crisp resolution first, then the extra FPS floor steps (15 -> 20 -> 30), which cost no data
        if longEdge < maxLongEdge {
            longEdge = (min(maxLongEdge, longEdge + 220) / 2) * 2
            return
        }
        if fps < min(30, maxFPS) {
            fps = min(maxFPS, fps < 20 ? 20 : 30)
            updatePerFrameQuality()
            return
        }

        // 2. Slowly ramp per-frame bitrate up toward maxBitrateKbps (recovers within <= 30s)
        let allowedBitrate = clampBitrate(allowedKbps / wireFactor)
        let target = min(allowedBitrate, bitrate(ofQuality: maxBitrateKbps, at: fps))
        if bitrateKbps < target {
            bitrateKbps = min(target, bitrateKbps + max(600, Int(Double(bitrateKbps) * 0.18)))
            updatePerFrameQuality()
            return
        }

        // 3. Restore smooth FPS last (30 -> 45 -> 60), if every frame can stay nearly as sharp
        let nextFPS = min(maxFPS, fps < 45 ? 45 : maxFPS)
        let bitrateThere = bitrate(ofQuality: maxBitrateKbps, at: nextFPS)
        if nextFPS > fps, Double(allowedBitrate) >= 0.75 * Double(bitrateThere) {
            fps = nextFPS
            bitrateKbps = min(allowedBitrate, bitrateThere)
            updatePerFrameQuality()
        }
    }

    private mutating func updatePerFrameQuality() {
        perFrameQualityKbps = clampBitrate(Double(bitrateKbps) * Double(maxFPS) / Double(fps))
    }

    /// With fewer frames a second, fewer bits give each frame the same quality.
    private func bitrate(ofQuality perFrameQualityKbps: Int, at fps: Int) -> Int {
        clampBitrate(Double(perFrameQualityKbps) * Double(fps) / Double(maxFPS))
    }

    private func clampBitrate(_ kbps: Double) -> Int {
        Int(max(Double(minBitrateKbps), min(Double(maxBitrateKbps), kbps)).rounded())
    }
}

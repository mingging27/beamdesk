import Foundation

/// Adaptive Bitrate & FEC controller optimized for cellular LTE/5G and noisy cafe Wi-Fi.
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

    /// Evaluates telemetry feedback (called roughly every 500ms) and computes smooth bitrate/FEC adjustments.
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
            // Congestion or heavy cellular packet loss -> fast multiplicative backoff + strong FEC
            consecutiveCleanTicks = 0
            currentBitrateKbps = max(minBitrateKbps, Int(Double(currentBitrateKbps) * 0.78))
            fecEnabled = true
            fecGroupSize = 4
        } else if lossRate >= 0.005 {
            // Mild packet loss -> gentle backoff + balanced FEC
            consecutiveCleanTicks = 0
            currentBitrateKbps = max(minBitrateKbps, Int(Double(currentBitrateKbps) * 0.92))
            fecEnabled = true
            fecGroupSize = 8
        } else {
            // Clean link -> slowly ramp up bitrate after 3 consecutive clean windows (~1.5s)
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

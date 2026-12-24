import Foundation

/// Single source of truth for stream FPS, bitrate, resolution, stall, and reassembly thresholds.
public enum StreamLimits {
    public static let minFPS: Int = 15
    public static let maxFPS: Int = 60

    public static let minBitrateKbps: Int = 1_200
    public static let defaultCodingBitrateKbps: Int = 12_000
    public static let maxBitrateKbps: Int = 40_000

    public static let codingMaxLongEdge: Int = 2360
    public static let codingMinLongEdge: Int = 1920
    public static let defaultClientWidthPx: Int = 2360
    public static let defaultClientHeightPx: Int = 1640

    public static let stallGapThresholdSeconds: TimeInterval = 0.25
    public static let shardInactivityTimeoutSeconds: TimeInterval = 0.16

    public static func clampFPS(_ fps: Int) -> Int {
        max(minFPS, min(maxFPS, fps))
    }

    public static func clampBitrateKbps(_ kbps: Int) -> Int {
        max(minBitrateKbps, min(maxBitrateKbps, kbps))
    }
}

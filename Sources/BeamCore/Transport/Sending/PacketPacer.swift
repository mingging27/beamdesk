import Foundation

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

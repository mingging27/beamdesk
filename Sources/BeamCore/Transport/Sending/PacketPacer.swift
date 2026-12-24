import Foundation

/// Spreads the packets of large frames, because a link drops part of what arrives in one burst.
public enum PacketPacer {
    private static let packetsPerBurst = 6

    /// How fast packets leave the Mac: faster than the link is known to be. Without congestion, the estimate only says how
    /// much was needed so far, and a large frame would spend most of its delay waiting here. If the link really is
    /// slower, the packets wait at its entrance instead, which takes no longer. (WebRTC uses 2.5 as well.)
    public static func bytesPerSecond(estimate: Double, isCongested: Bool) -> Double {
        max(250_000, estimate * (isCongested ? 1.15 : 2.5))
    }

    /// Returns when to send each packet, in seconds from now. Small frames leave at once.
    public static func planSendOffsets(shardSizes: [Int], isKeyframe: Bool, bytesPerSecond: Double) -> [TimeInterval] {
        guard isKeyframe || shardSizes.count > packetsPerBurst else { return shardSizes.map { _ in 0 } }
        var offsets: [TimeInterval] = []
        var sentBytes = 0
        for (index, size) in shardSizes.enumerated() {
            let startsBurst = index.isMultiple(of: packetsPerBurst)
            offsets.append(startsBurst ? Double(sentBytes) / bytesPerSecond : offsets[index - 1])
            sentBytes += size
        }
        return offsets
    }
}

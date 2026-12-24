import Foundation

/// The packets of the frames sent last, in case the iPad asks for some of them again.
public struct SentFrameStore {
    /// More than `InFlightFrameController` lets out before the iPad has acknowledged the first one.
    private static let keptFrames = 24

    private var frames: [(id: UInt32, shards: [VideoShardPacket])] = []

    public init() {}

    public mutating func add(_ shards: [VideoShardPacket]) {
        guard let id = shards.first?.frameID else { return }
        frames.append((id, shards))
        if frames.count > Self.keptFrames { frames.removeFirst() }
    }

    public mutating func removeAll() {
        frames.removeAll()
    }

    public func shards(for missing: MissingShards) -> [VideoShardPacket] {
        guard let shards = frames.last(where: { $0.id == missing.frameID })?.shards else { return [] }
        guard !missing.dataIndexes.isEmpty else { return shards }
        let wanted = Set(missing.dataIndexes)
        return shards.filter { !$0.isParity && wanted.contains($0.index) }
    }
}

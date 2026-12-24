import Foundation

/// Packets of a frame that did not arrive.
public struct MissingShards: Equatable, Sendable {
    public let frameID: UInt32
    /// Positions of data packets in the frame. Empty when nothing of the frame arrived.
    public let dataIndexes: [UInt16]

    public init(frameID: UInt32, dataIndexes: [UInt16] = []) {
        self.frameID = frameID
        self.dataIndexes = dataIndexes
    }
}

/// Sent by the iPad over UDP to have lost packets sent again.
///
/// Layout: for each frame `[frameID:4][count:1]`, then `[index:2]` for each missing packet.
public struct RepairRequest: Equatable, Sendable {
    public let frames: [MissingShards]

    public init(frames: [MissingShards]) {
        self.frames = frames
    }

    public init?(body: Data) {
        var rest = body
        var frames: [MissingShards] = []
        while !rest.isEmpty {
            guard let frameID = rest.readBigEndianUInt32(at: 0), let count = rest.dropFirst(4).first.map(Int.init) else { return nil }
            rest = rest.dropFirst(5)
            let indexes = (0..<count).compactMap { rest.readBigEndianUInt16(at: 2 * $0) }
            guard indexes.count == count else { return nil }
            rest = rest.dropFirst(2 * count)
            frames.append(MissingShards(frameID: frameID, dataIndexes: indexes))
        }
        guard !frames.isEmpty else { return nil }
        self.frames = frames
    }

    public func encodeInner() -> Data {
        var out = Data([InnerPayloadType.repairRequest.rawValue])
        for frame in frames {
            let indexes = frame.dataIndexes.prefix(Int(UInt8.max))
            out.appendBigEndian(frame.frameID)
            out.append(UInt8(indexes.count))
            indexes.forEach { out.appendBigEndian($0) }
        }
        return out
    }
}

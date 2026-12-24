import Foundation

/// Compact 5-byte UDP notification carrying the host's latest sent `frameID` (`InnerPayloadType.latestFrameNotice = 0x37`)
/// so iPad detects last-frame loss even when the screen becomes completely static.
public struct LatestFrameNoticePacket: Sendable, Equatable {
    public static let encodedSize = 5
    public let latestFrameID: UInt32

    public init(latestFrameID: UInt32) {
        self.latestFrameID = latestFrameID
    }

    public func encodeInner() -> Data {
        var out = Data(capacity: Self.encodedSize)
        out.append(InnerPayloadType.latestFrameNotice.rawValue)
        out.appendBigEndian(latestFrameID)
        return out
    }

    public static func decodeBody(_ body: Data) -> LatestFrameNoticePacket? {
        guard body.count >= Self.encodedSize - 1,
              let fid = body.readBigEndianUInt32(at: 0) else {
            return nil
        }
        return LatestFrameNoticePacket(latestFrameID: fid)
    }
}

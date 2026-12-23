import Foundation

/// Compact low-latency audio packet carrying hardware-encoded AAC-LC frames (48kHz stereo, ~21ms/frame).
public struct AudioFramePacket: Sendable, Equatable {
    public let sequence: UInt32
    public let timestampUs: UInt64
    public let sampleRate: UInt32
    public let channels: UInt8
    public let payload: Data

    public static let headerSize = 18

    public init(sequence: UInt32, timestampUs: UInt64, sampleRate: UInt32 = 48_000, channels: UInt8 = 2, payload: Data) {
        self.sequence = sequence
        self.timestampUs = timestampUs
        self.sampleRate = sampleRate
        self.channels = channels
        self.payload = payload
    }

    public func encodeInner() -> Data {
        var out = Data(capacity: Self.headerSize + payload.count)
        out.append(InnerPayloadType.audioFrame.rawValue)
        out.appendBigEndian(sequence)
        out.appendBigEndian(timestampUs)
        out.appendBigEndian(sampleRate)
        out.append(channels)
        out.append(payload)
        return out
    }

    public static func decodeInner(_ data: Data) -> AudioFramePacket? {
        guard data.count >= Self.headerSize else { return nil }
        let s = data.startIndex
        guard data[s] == InnerPayloadType.audioFrame.rawValue,
              let seq = data.readBigEndianUInt32(at: 1),
              let ts = data.readBigEndianUInt64(at: 5),
              let sr = data.readBigEndianUInt32(at: 13) else {
            return nil
        }
        let ch = data[s + 17]
        let payload = data.subdata(in: (s + Self.headerSize)..<data.endIndex)
        return AudioFramePacket(sequence: seq, timestampUs: ts, sampleRate: sr, channels: ch, payload: payload)
    }
}

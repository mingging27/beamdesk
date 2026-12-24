import Foundation

/// Compact binary wire framing shared across BeamHost and BeamClient (UDP video + TCP control only).
public enum BeamWire {
    public static let magic0: UInt8 = 0x42 // 'B'
    public static let magic1: UInt8 = 0x4D // 'M'
    public static let protocolVersion: UInt8 = 5
    public static let defaultDirectPort: UInt16 = 47920
    public static let maxTCPFrameSize: Int = 4 * 1024 * 1024 // 4 MB safety ceiling
    public static let maxPreAuthTCPBytes: Int = 4 * 1024 // 4 KB strict ceiling before auth completes
    public static let preAuthTimeoutSeconds: TimeInterval = 5.0
    public static let maxUDPPayloadSize: Int = 1140 // Safe below LTE/5G/Tailscale 1280 MTU
}

public enum OuterPacketType: UInt8, Sendable {
    // Unencrypted initial handshake frames (carrying ephemeral X25519 keys + HMAC proofs)
    case clientHello = 0x01
    case serverHello = 0x02
    case authConfirm = 0x03
    case authError = 0x04

    // End-to-end AES-256-GCM encrypted envelopes
    case encryptedControl = 0x10
    case encryptedMedia = 0x11
}

public enum InnerPayloadType: UInt8, Sendable {
    case videoShard = 0x30
    case audioFrame = 0x31
    case inputBinary = 0x32
    case controlJSON = 0x33
    case udpPathProbe = 0x34
    case udpPathAck = 0x35
    case frameAck = 0x36
    case latestFrameNotice = 0x37
}

public struct OuterPacket: Sendable, Equatable {
    public static let headerSize = 4

    public let type: OuterPacketType
    public let payload: Data

    public init(type: OuterPacketType, payload: Data) {
        self.type = type
        self.payload = payload
    }

    /// Exact serialized byte count without allocating a temporary `Data` buffer.
    public var encodedSize: Int {
        Self.headerSize + payload.count
    }

    /// Serializes as `[magic0, magic1, version, type, payload...]` (4-byte header).
    public func encode() -> Data {
        var data = Data(capacity: encodedSize)
        data.append(BeamWire.magic0)
        data.append(BeamWire.magic1)
        data.append(BeamWire.protocolVersion)
        data.append(type.rawValue)
        data.append(payload)
        return data
    }

    public static func decode(_ data: Data) -> OuterPacket? {
        guard data.count >= 4 else { return nil }
        let start = data.startIndex
        guard data[start] == BeamWire.magic0,
              data[start + 1] == BeamWire.magic1,
              data[start + 2] == BeamWire.protocolVersion,
              let type = OuterPacketType(rawValue: data[start + 3]) else {
            return nil
        }
        let payload = data.subdata(in: (start + 4)..<data.endIndex)
        return OuterPacket(type: type, payload: payload)
    }

    /// Wraps encoded packet with a 4-byte big-endian length prefix for TCP stream framing.
    public func encodeTCPFramed() -> Data {
        let raw = encode()
        var framed = Data(capacity: 4 + raw.count)
        framed.appendBigEndian(UInt32(raw.count))
        framed.append(raw)
        return framed
    }
}

/// Stateful incremental deframer for TCP byte streams carrying length-prefixed `OuterPacket`s.
public final class TCPPacketDeframer {
    private var buffer = Data()

    public init() {}

    public func append(_ chunk: Data) -> [OuterPacket] {
        appendChecked(chunk, maxFrameLength: BeamWire.maxTCPFrameSize).packets
    }

    /// Incrementally deframes TCP chunks while enforcing an explicit `maxFrameLength`
    /// (e.g., `BeamWire.maxPreAuthTCPBytes = 4096` before authentication completes).
    public func appendChecked(_ chunk: Data, maxFrameLength: Int) -> (packets: [OuterPacket], exceededLimit: Bool) {
        buffer.append(chunk)
        var packets: [OuterPacket] = []

        while buffer.count >= 4 {
            guard let lengthValue = buffer.readBigEndianUInt32(at: 0) else { break }
            let length = Int(lengthValue)
            if length <= 0 || length > maxFrameLength {
                buffer.removeAll(keepingCapacity: false)
                return (packets, true)
            }
            guard buffer.count >= 4 + length else { break }
            let start = buffer.startIndex
            let frameData = buffer.subdata(in: (start + 4)..<(start + 4 + length))
            buffer.removeFirst(4 + length)
            if let packet = OuterPacket.decode(frameData) {
                packets.append(packet)
            }
        }
        if buffer.count > maxFrameLength + 4 {
            buffer.removeAll(keepingCapacity: false)
            return (packets, true)
        }
        return (packets, false)
    }

    public func reset() {
        buffer.removeAll(keepingCapacity: false)
    }
}

// MARK: - Big-Endian Data Helpers

public extension Data {
    mutating func appendBigEndian(_ value: UInt16) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }

    mutating func appendBigEndian(_ value: UInt32) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }

    mutating func appendBigEndian(_ value: UInt64) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }

    mutating func appendBigEndianFloat(_ value: Float) {
        appendBigEndian(value.bitPattern)
    }

    func readBigEndianUInt16(at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= count else { return nil }
        let idx = startIndex + offset
        return (UInt16(self[idx]) << 8) | UInt16(self[idx + 1])
    }

    func readBigEndianUInt32(at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= count else { return nil }
        let idx = startIndex + offset
        return (UInt32(self[idx]) << 24)
            | (UInt32(self[idx + 1]) << 16)
            | (UInt32(self[idx + 2]) << 8)
            | UInt32(self[idx + 3])
    }

    func readBigEndianUInt64(at offset: Int) -> UInt64? {
        guard offset >= 0, offset + 8 <= count else { return nil }
        let idx = startIndex + offset
        var result: UInt64 = 0
        for i in 0..<8 {
            result = (result << 8) | UInt64(self[idx + i])
        }
        return result
    }

    func readBigEndianFloat(at offset: Int) -> Float? {
        guard let bits = readBigEndianUInt32(at: offset) else { return nil }
        return Float(bitPattern: bits)
    }
}

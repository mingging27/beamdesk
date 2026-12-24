import Foundation

/// Compact binary wire framing shared across BeamHost and BeamClient (UDP video + TCP control only).
public enum BeamWire {
    static let magic0: UInt8 = 0x42 // 'B'
    static let magic1: UInt8 = 0x4D // 'M'
    public static let protocolVersion: UInt8 = 7
    public static let defaultDirectPort: UInt16 = 47920
    public static let maxTCPFrameSize: Int = 4 * 1024 * 1024 // 4 MB safety ceiling
    public static let maxPreAuthTCPBytes: Int = 4 * 1024 // 4 KB strict ceiling before auth completes
    public static let preAuthTimeoutSeconds: TimeInterval = 5.0
    public static let versionMismatchUserMessage: String = "맥과 iPad 앱 버전이 다릅니다. 둘 다 새로 설치하세요"
}

public enum OuterPacketDecodeResult: Sendable, Equatable {
    case packet(OuterPacket)
    case versionMismatch(received: UInt8, expected: UInt8)
    case invalid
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
    case linkPing = 0x38
    case linkPong = 0x39
    case repairRequest = 0x3A
    case numberedInputs = 0x3B
}

public struct OuterPacket: Sendable, Equatable {
    static let headerSize = 4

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
    public func encode(protocolVersion: UInt8 = BeamWire.protocolVersion) -> Data {
        var data = Data(capacity: encodedSize)
        data.append(BeamWire.magic0)
        data.append(BeamWire.magic1)
        data.append(protocolVersion)
        data.append(type.rawValue)
        data.append(payload)
        return data
    }

    /// Decodes a packet while distinguishing protocol version mismatches from unrelated/corrupt bytes.
    static func decodeDetailed(_ data: Data) -> OuterPacketDecodeResult {
        guard data.count >= 4 else { return .invalid }
        let start = data.startIndex
        guard data[start] == BeamWire.magic0,
              data[start + 1] == BeamWire.magic1 else {
            return .invalid
        }
        let receivedVersion = data[start + 2]
        if receivedVersion != BeamWire.protocolVersion {
            return .versionMismatch(received: receivedVersion, expected: BeamWire.protocolVersion)
        }
        guard let type = OuterPacketType(rawValue: data[start + 3]) else {
            return .invalid
        }
        let payload = data.subdata(in: (start + 4)..<data.endIndex)
        return .packet(OuterPacket(type: type, payload: payload))
    }

    public static func decode(_ data: Data) -> OuterPacket? {
        if case let .packet(pkt) = decodeDetailed(data) {
            return pkt
        }
        return nil
    }

    /// Wraps encoded packet with a 4-byte big-endian length prefix for TCP stream framing.
    public func encodeTCPFramed(protocolVersion: UInt8 = BeamWire.protocolVersion) -> Data {
        let raw = encode(protocolVersion: protocolVersion)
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

    /// Incrementally deframes TCP chunks while enforcing an explicit `maxFrameLength`
    /// and surfacing any protocol version mismatch rather than silently discarding it.
    public func appendChecked(_ chunk: Data, maxFrameLength: Int) -> (packets: [OuterPacket], exceededLimit: Bool, versionMismatch: (received: UInt8, expected: UInt8)?) {
        buffer.append(chunk)
        var packets: [OuterPacket] = []
        var mismatch: (received: UInt8, expected: UInt8)?

        while buffer.count >= 4 {
            guard let lengthValue = buffer.readBigEndianUInt32(at: 0) else { break }
            let length = Int(lengthValue)
            if length <= 0 || length > maxFrameLength {
                buffer.removeAll(keepingCapacity: false)
                return (packets, true, mismatch)
            }
            guard buffer.count >= 4 + length else { break }
            let start = buffer.startIndex
            let frameData = buffer.subdata(in: (start + 4)..<(start + 4 + length))
            buffer.removeFirst(4 + length)
            switch OuterPacket.decodeDetailed(frameData) {
            case let .packet(packet):
                packets.append(packet)
            case let .versionMismatch(received, expected):
                if mismatch == nil {
                    mismatch = (received, expected)
                }
            case .invalid:
                break
            }
        }
        if buffer.count > maxFrameLength + 4 {
            buffer.removeAll(keepingCapacity: false)
            return (packets, true, mismatch)
        }
        return (packets, false, mismatch)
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

    /// `nil` also when it is infinite or not a number, which nothing that reads one could use.
    func readBigEndianFloat(at offset: Int) -> Float? {
        guard let value = readBigEndianUInt32(at: offset).map(Float.init(bitPattern:)), value.isFinite else { return nil }
        return value
    }
}

import Foundation
import CryptoKit

public enum BeamCryptoError: Error, LocalizedError, Equatable {
    case invalidKeyLength
    case authenticationFailed
    case invalidCiphertext
    case replayDetected
    case decryptFailed

    public var errorDescription: String? {
        switch self {
        case .invalidKeyLength: return "암호화 키 형식이 올바르지 않습니다."
        case .authenticationFailed: return "PIN 또는 기기 인증에 실패했습니다."
        case .invalidCiphertext: return "손상된 암호화 패킷입니다."
        case .replayDetected: return "중복/재전송 공격 패킷이 차단되었습니다."
        case .decryptFailed: return "패킷 복호화에 실패했습니다."
        }
    }
}

public enum E2EEChannel: UInt32, Sendable {
    case hostToClientControl = 1
    case clientToHostControl = 2
    case hostToClientMedia   = 3
    case clientToHostMedia   = 4
}

public struct ClientHelloPayload: Codable, Sendable {
    public let clientEphemeralPublicKey: Data
    public let clientDeviceID: String
    public let clientDeviceName: String
    public let clientNonce: Data

    public init(clientEphemeralPublicKey: Data, clientDeviceID: String, clientDeviceName: String, clientNonce: Data) {
        self.clientEphemeralPublicKey = clientEphemeralPublicKey
        self.clientDeviceID = clientDeviceID
        self.clientDeviceName = clientDeviceName
        self.clientNonce = clientNonce
    }
}

public struct ServerHelloPayload: Codable, Sendable {
    public let serverEphemeralPublicKey: Data
    public let hostID: String
    public let hostName: String
    public let serverNonce: Data
    public let serverAuthTag: Data

    public init(serverEphemeralPublicKey: Data, hostID: String, hostName: String, serverNonce: Data, serverAuthTag: Data) {
        self.serverEphemeralPublicKey = serverEphemeralPublicKey
        self.hostID = hostID
        self.hostName = hostName
        self.serverNonce = serverNonce
        self.serverAuthTag = serverAuthTag
    }
}

public struct AuthConfirmPayload: Codable, Sendable {
    public let clientAuthTag: Data

    public init(clientAuthTag: Data) {
        self.clientAuthTag = clientAuthTag
    }
}

/// Sliding 2048-packet anti-replay window for unordered UDP media datagrams
/// (accommodates 300KB+ paced keyframes and hotspot burst reordering without false drops).
public struct ReplayWindow: Sendable {
    public static let windowSize: UInt64 = 2048
    private static let wordCount: Int = 32 // 32 * 64 = 2048 bits

    private var maxSeq: UInt64 = 0
    private var words = [UInt64](repeating: 0, count: ReplayWindow.wordCount)
    private var initialized = false

    public init() {}

    /// Returns `true` if the sequence number is fresh and records it; `false` if duplicate or too old.
    public mutating func accept(_ seq: UInt64) -> Bool {
        if !initialized {
            initialized = true
            maxSeq = seq
            clearAllWords()
            setBit(seq)
            return true
        }
        if seq > maxSeq {
            let shift = seq - maxSeq
            if shift >= Self.windowSize {
                clearAllWords()
            } else {
                var s = maxSeq &+ 1
                while s <= seq {
                    clearBit(s)
                    s &+= 1
                }
            }
            maxSeq = seq
            setBit(seq)
            return true
        }
        let diff = maxSeq - seq
        if diff >= Self.windowSize {
            return false
        }
        if isBitSet(seq) {
            return false
        }
        setBit(seq)
        return true
    }

    private mutating func clearAllWords() {
        for i in 0..<Self.wordCount {
            words[i] = 0
        }
    }

    private func isBitSet(_ seq: UInt64) -> Bool {
        let idx = Int((seq >> 6) & 31)
        let mask: UInt64 = 1 << (seq & 63)
        return (words[idx] & mask) != 0
    }

    private mutating func setBit(_ seq: UInt64) {
        let idx = Int((seq >> 6) & 31)
        let mask: UInt64 = 1 << (seq & 63)
        words[idx] |= mask
    }

    private mutating func clearBit(_ seq: UInt64) {
        let idx = Int((seq >> 6) & 31)
        let mask: UInt64 = 1 << (seq & 63)
        words[idx] &= ~mask
    }
}

/// End-to-end encrypted session using X25519 + HKDF-SHA256 + AES-256-GCM (hardware accelerated on Apple Silicon).
public final class E2EESession: @unchecked Sendable {
    public enum Role: Sendable {
        case host
        case client
    }

    private let role: Role
    private let txControlKey: SymmetricKey
    private let rxControlKey: SymmetricKey
    private let txMediaKey: SymmetricKey
    private let rxMediaKey: SymmetricKey

    private let txControlChannel: E2EEChannel
    private let rxControlChannel: E2EEChannel
    private let txMediaChannel: E2EEChannel
    private let rxMediaChannel: E2EEChannel

    private let txControlLock = NSLock()
    private var txControlCounter: UInt64 = 1

    private let rxControlLock = NSLock()
    private var rxControlLastSeq: UInt64 = 0

    private let txMediaLock = NSLock()
    private var txMediaCounter: UInt64 = 1

    private let rxMediaLock = NSLock()
    private var rxMediaWindow = ReplayWindow()

    public init(role: Role, sharedSecret: SharedSecret, transcriptSalt: Data) {
        self.role = role

        let h2cControl = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: transcriptSalt,
            sharedInfo: Data("BeamDesk-H2C-Control-v1".utf8),
            outputByteCount: 32
        )
        let c2hControl = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: transcriptSalt,
            sharedInfo: Data("BeamDesk-C2H-Control-v1".utf8),
            outputByteCount: 32
        )
        let h2cMedia = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: transcriptSalt,
            sharedInfo: Data("BeamDesk-H2C-Media-v1".utf8),
            outputByteCount: 32
        )
        let c2hMedia = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: transcriptSalt,
            sharedInfo: Data("BeamDesk-C2H-Media-v1".utf8),
            outputByteCount: 32
        )

        switch role {
        case .host:
            self.txControlKey = h2cControl
            self.rxControlKey = c2hControl
            self.txMediaKey = h2cMedia
            self.rxMediaKey = c2hMedia
            self.txControlChannel = .hostToClientControl
            self.rxControlChannel = .clientToHostControl
            self.txMediaChannel = .hostToClientMedia
            self.rxMediaChannel = .clientToHostMedia
        case .client:
            self.txControlKey = c2hControl
            self.rxControlKey = h2cControl
            self.txMediaKey = c2hMedia
            self.rxMediaKey = h2cMedia
            self.txControlChannel = .clientToHostControl
            self.rxControlChannel = .hostToClientControl
            self.txMediaChannel = .clientToHostMedia
            self.rxMediaChannel = .hostToClientMedia
        }
    }

    /// Computes mutual authentication HMAC proving knowledge of `authSecret` (Pairing PIN or Trusted Device Token).
    public static func computeAuthTag(
        sharedSecret: SharedSecret,
        authSecret: String,
        transcript: Data,
        label: String
    ) -> Data {
        let authKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data(authSecret.utf8),
            sharedInfo: Data("BeamDesk-Auth-\(label)-v1".utf8),
            outputByteCount: 32
        )
        let mac = HMAC<SHA256>.authenticationCode(for: transcript, using: authKey)
        return Data(mac)
    }

    public static func buildTranscript(
        clientPubKey: Data,
        serverPubKey: Data,
        clientNonce: Data,
        serverNonce: Data,
        clientDeviceID: String,
        hostID: String
    ) -> Data {
        var data = Data()
        data.append(clientPubKey)
        data.append(serverPubKey)
        data.append(clientNonce)
        data.append(serverNonce)
        data.append(Data(clientDeviceID.utf8))
        data.append(Data(hostID.utf8))
        return Data(SHA256.hash(data: data))
    }

    public static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            bytes[i] = UInt8.random(in: 0...255)
        }
        return Data(bytes)
    }

    /// Encrypts a control payload: `[seq: 8B][ciphertext...][tag: 16B]`.
    public func encryptControl(_ plaintext: Data) throws -> Data {
        let seq: UInt64 = txControlLock.withLock {
            let current = txControlCounter
            txControlCounter &+= 1
            return current
        }
        return try seal(plaintext, key: txControlKey, channel: txControlChannel, seq: seq)
    }

    /// Decrypts a control payload with strict monotonic sequence check.
    public func decryptControl(_ packet: Data) throws -> Data {
        guard packet.count >= 24, let seq = packet.readBigEndianUInt64(at: 0) else {
            throw BeamCryptoError.invalidCiphertext
        }
        let plaintext = try open(packet, seq: seq, key: rxControlKey, channel: rxControlChannel)
        let accepted = rxControlLock.withLock { () -> Bool in
            guard seq > rxControlLastSeq else { return false }
            rxControlLastSeq = seq
            return true
        }
        guard accepted else { throw BeamCryptoError.replayDetected }
        return plaintext
    }

    /// Encrypts a media/input UDP datagram: `[seq: 8B][ciphertext...][tag: 16B]`.
    public func encryptMedia(_ plaintext: Data) throws -> Data {
        let seq: UInt64 = txMediaLock.withLock {
            let current = txMediaCounter
            txMediaCounter &+= 1
            return current
        }
        return try seal(plaintext, key: txMediaKey, channel: txMediaChannel, seq: seq)
    }

    /// Decrypts a media/input UDP datagram using the 64-packet sliding anti-replay window.
    public func decryptMedia(_ packet: Data) throws -> Data {
        guard packet.count >= 24, let seq = packet.readBigEndianUInt64(at: 0) else {
            throw BeamCryptoError.invalidCiphertext
        }
        let plaintext = try open(packet, seq: seq, key: rxMediaKey, channel: rxMediaChannel)
        let accepted = rxMediaLock.withLock { rxMediaWindow.accept(seq) }
        guard accepted else { throw BeamCryptoError.replayDetected }
        return plaintext
    }

    private func makeNonce(channel: E2EEChannel, seq: UInt64) throws -> AES.GCM.Nonce {
        var nonceData = Data(capacity: 12)
        nonceData.appendBigEndian(channel.rawValue)
        nonceData.appendBigEndian(seq)
        return try AES.GCM.Nonce(data: nonceData)
    }

    private func seal(_ plaintext: Data, key: SymmetricKey, channel: E2EEChannel, seq: UInt64) throws -> Data {
        let nonce = try makeNonce(channel: channel, seq: seq)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce)
        var out = Data(capacity: 8 + sealed.ciphertext.count + 16)
        out.appendBigEndian(seq)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    private func open(_ packet: Data, seq: UInt64, key: SymmetricKey, channel: E2EEChannel) throws -> Data {
        let nonce = try makeNonce(channel: channel, seq: seq)
        let start = packet.startIndex
        let cipherStart = start + 8
        let tagStart = packet.endIndex - 16
        guard tagStart >= cipherStart else { throw BeamCryptoError.invalidCiphertext }
        let ciphertext = packet.subdata(in: cipherStart..<tagStart)
        let tag = packet.subdata(in: tagStart..<packet.endIndex)
        do {
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            return try AES.GCM.open(box, using: key)
        } catch {
            throw BeamCryptoError.decryptFailed
        }
    }
}


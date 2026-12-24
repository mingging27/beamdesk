import Foundation
import CryptoKit
import Security

public enum BeamCryptoError: Error, LocalizedError, Equatable {
    case invalidKeyLength
    case authenticationFailed
    case invalidCiphertext
    case replayDetected
    case decryptFailed

    public var errorDescription: String? {
        switch self {
        case .invalidKeyLength: return "암호화 키 형식이 올바르지 않습니다."
        case .authenticationFailed: return "256비트 페어링 키 또는 등록 기기 인증에 실패했습니다."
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

/// Identifies whether a handshake uses a 2-minute single-use QR pairing key or the persistent registered device key.
public enum HandshakeAuthMode: UInt8, Codable, Equatable, Sendable {
    case pairing = 1
    case registered = 2
}

/// Unencrypted initial client handshake message; omits iPad device name until encrypted channel is established.
public struct ClientHelloPayload: Codable, Equatable, Sendable {
    public let clientEphemeralPublicKey: Data
    public let clientDeviceID: String
    public let clientNonce: Data
    public let authMode: HandshakeAuthMode

    public init(
        clientEphemeralPublicKey: Data,
        clientDeviceID: String,
        clientNonce: Data,
        authMode: HandshakeAuthMode = .registered
    ) {
        self.clientEphemeralPublicKey = clientEphemeralPublicKey
        self.clientDeviceID = clientDeviceID
        self.clientNonce = clientNonce
        self.authMode = authMode
    }
}

/// Unencrypted initial server handshake message; omits Mac host name until encrypted channel is established.
public struct ServerHelloPayload: Codable, Equatable, Sendable {
    public let serverEphemeralPublicKey: Data
    public let hostID: String
    public let serverNonce: Data
    public let serverAuthTag: Data

    public init(
        serverEphemeralPublicKey: Data,
        hostID: String,
        serverNonce: Data,
        serverAuthTag: Data
    ) {
        self.serverEphemeralPublicKey = serverEphemeralPublicKey
        self.hostID = hostID
        self.serverNonce = serverNonce
        self.serverAuthTag = serverAuthTag
    }
}

/// Final client mutual-auth confirmation (optionally carrying AES-256-GCM encrypted iPad device name so names are NEVER sent plaintext).
public struct AuthConfirmPayload: Codable, Equatable, Sendable {
    public let clientAuthTag: Data
    public let encryptedDeviceName: Data?

    public init(clientAuthTag: Data, encryptedDeviceName: Data? = nil) {
        self.clientAuthTag = clientAuthTag
        self.encryptedDeviceName = encryptedDeviceName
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
            sharedInfo: Data("BeamDesk-H2C-Control-v4".utf8),
            outputByteCount: 32
        )
        let c2hControl = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: transcriptSalt,
            sharedInfo: Data("BeamDesk-C2H-Control-v4".utf8),
            outputByteCount: 32
        )
        let h2cMedia = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: transcriptSalt,
            sharedInfo: Data("BeamDesk-H2C-Media-v4".utf8),
            outputByteCount: 32
        )
        let c2hMedia = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: transcriptSalt,
            sharedInfo: Data("BeamDesk-C2H-Media-v4".utf8),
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

    /// Generates cryptographically secure random bytes using the OS CSPRNG (`SecRandomCopyBytes`).
    public static func randomBytes(_ count: Int) -> Data {
        guard count > 0 else { return Data() }
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "OS CSPRNG (SecRandomCopyBytes) failed with status \(status)")
        return Data(bytes)
    }

    /// Generates a cryptographically secure non-zero 64-bit unsigned integer via `SecRandomCopyBytes`.
    public static func randomNonZeroUInt64() -> UInt64 {
        var value: UInt64 = 0
        repeat {
            let data = randomBytes(8)
            value = data.readBigEndianUInt64(at: 0) ?? 0
        } while value == 0
        return value
    }

    /// Constant-time equality comparison for cryptographic tags/keys (prevents timing side-channels).
    public static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        let lenDiff = a.count ^ b.count
        let maxCount = max(a.count, b.count)
        guard maxCount > 0 else { return lenDiff == 0 }
        var diff: UInt8 = 0
        let aBytes = Array(a)
        let bBytes = Array(b)
        for i in 0..<maxCount {
            let x: UInt8 = i < aBytes.count ? aBytes[i] : 0
            let y: UInt8 = i < bBytes.count ? bBytes[i] : 0
            diff |= (x ^ y)
        }
        return lenDiff == 0 && diff == 0
    }

    /// Computes mutual authentication HMAC proving knowledge of the 256-bit `authKey` (QR pairing key or registered device key).
    public static func computeAuthTag(
        sharedSecret: SharedSecret,
        authKey: Data,
        transcript: Data,
        label: String
    ) -> Data {
        let authDerived = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: authKey,
            sharedInfo: Data("BeamDesk-Auth-\(label)-v4".utf8),
            outputByteCount: 32
        )
        let mac = HMAC<SHA256>.authenticationCode(for: transcript, using: authDerived)
        return Data(mac)
    }

    /// Binds both ephemeral X25519 public keys, fresh CSPRNG nonces, authMode, and length-prefixed opaque IDs into the handshake transcript.
    public static func buildTranscript(
        clientPubKey: Data,
        serverPubKey: Data,
        clientNonce: Data,
        serverNonce: Data,
        clientDeviceID: String,
        hostID: String,
        authMode: HandshakeAuthMode = .registered
    ) -> Data {
        let clientIDData = Data(clientDeviceID.utf8)
        let hostIDData = Data(hostID.utf8)
        var data = Data("BeamDesk-Transcript-v4".utf8)
        data.append(authMode.rawValue)
        data.append(clientPubKey)
        data.append(serverPubKey)
        data.append(clientNonce)
        data.append(serverNonce)
        data.appendBigEndian(UInt16(clamping: clientIDData.count))
        data.append(clientIDData)
        data.appendBigEndian(UInt16(clamping: hostIDData.count))
        data.append(hostIDData)
        return Data(SHA256.hash(data: data))
    }

    /// Encrypts the client device's display name for `AuthConfirmPayload` (bound to `transcript` AAD) so NO name is transmitted in plaintext before auth.
    public static func sealHandshakeDeviceName(
        _ name: String,
        sharedSecret: SharedSecret,
        authKey: Data,
        transcript: Data
    ) -> Data? {
        let key = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: authKey,
            sharedInfo: Data("BeamDesk-HandshakeDeviceName-v4".utf8),
            outputByteCount: 32
        )
        let nonceBytes = randomBytes(12)
        guard let nonce = try? AES.GCM.Nonce(data: nonceBytes),
              let box = try? AES.GCM.seal(Data(name.utf8), using: key, nonce: nonce, authenticating: transcript) else {
            return nil
        }
        return box.combined
    }

    /// Decrypts the client device's display name from `AuthConfirmPayload` after constant-time `clientAuthTag` and transcript AAD verification.
    public static func openHandshakeDeviceName(
        _ combined: Data,
        sharedSecret: SharedSecret,
        authKey: Data,
        transcript: Data
    ) -> String? {
        let key = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: authKey,
            sharedInfo: Data("BeamDesk-HandshakeDeviceName-v4".utf8),
            outputByteCount: 32
        )
        guard let box = try? AES.GCM.SealedBox(combined: combined),
              let plain = try? AES.GCM.open(box, using: key, authenticating: transcript) else {
            return nil
        }
        return String(data: plain, encoding: .utf8)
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

    /// Decrypts a media/input UDP datagram using the 2048-packet sliding anti-replay window.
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

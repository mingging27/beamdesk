import CryptoKit
import Foundation
import Security

/// Why something that arrived was thrown away. Nobody is told, because anyone on the network can send such packets.
public enum BeamCryptoError: Error, Equatable {
    case invalidCiphertext
    case replayDetected
}

/// How the iPad introduces itself, encrypted, once both sides have proved to have the key.
struct DeviceIntroduction: Codable {
    let id: String
    let name: String
    /// Makes sure that nobody can guess the introduction before the iPad sends it. See `E2EESession.pairingNumber(with:)`.
    private let salt: Data

    init(id: String, name: String) {
        self.id = id
        self.name = name
        salt = E2EESession.randomBytes(16)
    }

    /// Goes into the iPad's first message. After that it cannot introduce itself differently any more.
    static func commitment(to introduction: Data) -> Data {
        Data(SHA256.hash(data: introduction))
    }

    /// Short and on one line. Anybody who has seen the QR code can call his iPad whatever he likes.
    var displayName: String {
        let invisible = CharacterSet.controlCharacters.union(.newlines)
        let line = String(String.UnicodeScalarView(name.unicodeScalars.map { invisible.contains($0) ? " " : $0 }))
            .trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? "iPad" : String(line.prefix(40))
    }
}

/// Sliding 2048-packet anti-replay window for unordered UDP media datagrams
/// (accommodates 300KB+ paced keyframes and hotspot burst reordering without false drops).
public struct ReplayWindow: Sendable {
    static let windowSize: UInt64 = 2048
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

/// An encrypted connection after the login, with a key of its own for each direction of each channel.
///
/// Control messages travel over TCP, which loses and reorders nothing. So they carry no number. Both sides count them, as Noise
/// prescribes, and nobody on the way can leave one out, repeat it or change it without being noticed. Datagrams may get lost or
/// overtake each other, so each of them carries its number.
public final class E2EESession: @unchecked Sendable {
    public enum Role: Sendable {
        case host
        case client
    }

    struct Keys {
        let controlToMac, controlToIPad, mediaToMac, mediaToIPad: SymmetricKey
    }

    private let loginHash: Data
    private let controlOut, controlIn, mediaOut, mediaIn: Channel
    private let replayLock = NSLock()
    private var replayWindow = ReplayWindow()

    init(role: Role, keys: Keys, loginHash: Data) {
        self.loginHash = loginHash
        let isMac = role == .host
        controlOut = Channel(key: isMac ? keys.controlToIPad : keys.controlToMac)
        controlIn = Channel(key: isMac ? keys.controlToMac : keys.controlToIPad)
        mediaOut = Channel(key: isMac ? keys.mediaToIPad : keys.mediaToMac)
        mediaIn = Channel(key: isMac ? keys.mediaToMac : keys.mediaToIPad)
    }

    /// Both ends of a connection in this process, for checks and tests.
    public static func pair() throws -> (host: E2EESession, client: E2EESession) {
        let key = randomBytes(PairingKeyCodec.keyByteLength)
        var mac = NoiseHandshake(presharedKey: key), iPad = NoiseHandshake(presharedKey: key)
        let (answer, host, _) = try mac.answer(iPad.hello())
        return (host, try iPad.finish(answer))
    }

    /// Six digits for both screens while pairing. They only match when both belong to the same login.
    ///
    /// Somebody who has a picture of the QR code could sit in the middle, log in on both sides and pass everything on. Then there
    /// are two logins, and he would try out keys until their numbers match, which takes a computer seconds. That is why the
    /// iPad's introduction counts too: it is settled with the first message, but nobody can read it before the answer is given.
    func pairingNumber(with introduction: Data) -> String {
        let number = (Data(SHA256.hash(data: loginHash + introduction)).readBigEndianUInt32(at: 0) ?? 0) % 1_000_000
        return String(format: "%03d %03d", number / 1_000, number % 1_000)
    }

    /// The other side can only read control messages in the order in which they were encrypted.
    func encryptControl(_ plaintext: Data) throws -> Data {
        try controlOut.seal(plaintext).sealed
    }

    /// - Throws: when this is not the next message of the other side, unchanged. The connection has to be closed then.
    func decryptControl(_ sealed: Data) throws -> Data {
        try controlIn.openNext(sealed)
    }

    /// `[number: 8 bytes][encrypted]`
    public func encryptMedia(_ plaintext: Data) throws -> Data {
        let (number, sealed) = try mediaOut.seal(plaintext)
        var out = Data(capacity: 8 + sealed.count)
        out.appendBigEndian(number)
        out.append(sealed)
        return out
    }

    public func decryptMedia(_ packet: Data) throws -> Data {
        guard let number = packet.readBigEndianUInt64(at: 0) else { throw BeamCryptoError.invalidCiphertext }
        let plaintext = try mediaIn.key.open(packet.dropFirst(8), number: number)
        guard replayLock.withLock({ replayWindow.accept(number) }) else { throw BeamCryptoError.replayDetected }
        return plaintext
    }

    /// From the random number generator of the operating system.
    static func randomBytes(_ count: Int) -> Data {
        guard count > 0 else { return Data() }
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "OS CSPRNG (SecRandomCopyBytes) failed with status \(status)")
        return Data(bytes)
    }
}

/// A key and how many messages it was used for.
private final class Channel: @unchecked Sendable {
    let key: SymmetricKey
    private let lock = NSLock()
    private var count: UInt64 = 0

    init(key: SymmetricKey) {
        self.key = key
    }

    func seal(_ plaintext: Data) throws -> (number: UInt64, sealed: Data) {
        let number = lock.withLock {
            defer { count += 1 }
            return count
        }
        return (number, try key.seal(plaintext, number: number))
    }

    func openNext(_ sealed: Data) throws -> Data {
        try lock.withLock {
            let plaintext = try key.open(sealed, number: count)
            count += 1
            return plaintext
        }
    }
}

import CryptoKit
import Foundation

/// How the iPad logs in to the Mac: `Noise_NNpsk0_25519_AESGCM_SHA256` from noiseprotocol.org, the framework that WireGuard,
/// and so Tailscale, is built on. The names of the steps are Noise's own.
///
///     iPad → Mac:  psk, e   shows that the iPad has the secret key, and nothing else to whoever listens
///     Mac → iPad:  e, ee    shows the same about the Mac
///
/// Nobody without the secret key can answer, listen or get in between. Both sides also add a key that is new every time (`e`),
/// so whoever gets hold of the secret key later still cannot read what was recorded before.
struct NoiseHandshake {
    private static let name = Data("Noise_NNpsk0_25519_AESGCM_SHA256".utf8)

    private let ephemeral: Curve25519.KeyAgreement.PrivateKey
    private var chainingKey: Data
    private var cipherKey: SymmetricKey
    /// Covers everything that was sent, so both sides only have the same one when nobody changed anything on the way.
    private(set) var hash: Data

    /// - Parameter prologue: has to be the same on both sides, or the login fails.
    init(presharedKey: Data, prologue: Data = Data("BeamDesk".utf8), ephemeral: Curve25519.KeyAgreement.PrivateKey = .init()) {
        self.ephemeral = ephemeral
        let keys = Self.derive(3, from: presharedKey, chainingKey: Self.name)
        chainingKey = keys[0]
        hash = Self.hash(Self.hash(Self.name, prologue), keys[1])
        cipherKey = SymmetricKey(data: keys[2])
    }

    /// The iPad's first message. The app has nothing to put into it yet.
    mutating func hello(payload: Data = Data()) throws -> Data {
        writeEphemeral() + (try seal(payload))
    }

    /// The Mac's answer, or an error when the first message was not made with the same key.
    mutating func answer(_ hello: Data, payload: Data = Data()) throws -> (message: Data, session: E2EESession) {
        let theirs = try readEphemeral(of: hello)
        _ = try open(hello.dropFirst(Self.keyLength))
        var message = writeEphemeral()
        try mixSharedSecret(with: theirs)
        message += try seal(payload)
        return (message, session(role: .host))
    }

    /// The iPad reads the answer. An error means that whoever sent it does not have the key.
    mutating func finish(_ answer: Data) throws -> E2EESession {
        try mixSharedSecret(with: readEphemeral(of: answer))
        _ = try open(answer.dropFirst(Self.keyLength))
        return session(role: .client)
    }

    // MARK: - Tokens

    private static let keyLength = 32
    /// Of both messages, as long as they carry no payload.
    static let messageLength = keyLength + 16

    private mutating func writeEphemeral() -> Data {
        let mine = ephemeral.publicKey.rawRepresentation
        mixEphemeral(mine)
        return mine
    }

    private mutating func readEphemeral(of message: Data) throws -> Curve25519.KeyAgreement.PublicKey {
        let theirs = Data(message.prefix(Self.keyLength))
        mixEphemeral(theirs)
        return try Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirs)
    }

    private mutating func mixEphemeral(_ key: Data) {
        hash = Self.hash(hash, key)
        mixKey(key)
    }

    private mutating func mixSharedSecret(with theirs: Curve25519.KeyAgreement.PublicKey) throws {
        mixKey(try ephemeral.sharedSecretFromKeyAgreement(with: theirs).withUnsafeBytes { Data($0) })
    }

    // MARK: - What Noise calls the symmetric state

    private mutating func mixKey(_ secret: Data) {
        let keys = Self.derive(2, from: secret, chainingKey: chainingKey)
        chainingKey = keys[0]
        cipherKey = SymmetricKey(data: keys[1])
    }

    /// Every message encrypts one payload with a new key, so the number is always 0.
    private mutating func seal(_ payload: Data) throws -> Data {
        let sealed = try cipherKey.seal(payload, number: 0, authenticating: hash)
        hash = Self.hash(hash, sealed)
        return sealed
    }

    private mutating func open(_ sealed: Data) throws -> Data {
        let payload = try cipherKey.open(sealed, number: 0, authenticating: hash)
        hash = Self.hash(hash, sealed)
        return payload
    }

    /// Noise makes two keys at the end, one for each direction. Two more from the same source are for the datagrams.
    private func session(role: E2EESession.Role) -> E2EESession {
        let keys = Self.derive(4, from: Data(), chainingKey: chainingKey).map { SymmetricKey(data: $0) }
        let number = (hash.readBigEndianUInt32(at: 0) ?? 0) % 1_000_000
        return E2EESession(
            role: role,
            keys: .init(controlToMac: keys[0], controlToIPad: keys[1], mediaToMac: keys[2], mediaToIPad: keys[3]),
            pairingNumber: String(format: "%03d %03d", number / 1_000, number % 1_000)
        )
    }

    private static func derive(_ count: Int, from secret: Data, chainingKey: Data) -> [Data] {
        let bytes = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: secret), salt: chainingKey, info: Data(), outputByteCount: count * 32
        ).withUnsafeBytes { Data($0) }
        return (0..<count).map { bytes.subdata(in: $0 * 32..<($0 + 1) * 32) }
    }

    private static func hash(_ first: Data, _ second: Data) -> Data {
        Data(SHA256.hash(data: first + second))
    }
}

/// AES-256-GCM as Noise uses it: what goes into the nonce is a number that is never used twice with the same key.
extension SymmetricKey {
    /// - Returns: the encrypted text, followed by 16 bytes that prove that it was not changed.
    func seal(_ plaintext: Data, number: UInt64, authenticating context: Data = Data()) throws -> Data {
        let box = try AES.GCM.seal(plaintext, using: self, nonce: Self.nonce(number), authenticating: context)
        return box.ciphertext + box.tag
    }

    func open(_ sealed: Data, number: UInt64, authenticating context: Data = Data()) throws -> Data {
        let box = try AES.GCM.SealedBox(nonce: Self.nonce(number), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
        return try AES.GCM.open(box, using: self, authenticating: context)
    }

    private static func nonce(_ number: UInt64) throws -> AES.GCM.Nonce {
        var bytes = Data(count: 4)
        bytes.appendBigEndian(number)
        return try AES.GCM.Nonce(data: bytes)
    }
}

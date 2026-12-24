import Foundation

/// Where the iPad keeps the key that the Mac gave it. The connection can only save one, so that no failed or faked
/// login can ever delete it.
public protocol ClientDeviceKeyStorage: AnyObject, Sendable {
    func saveDeviceKey(_ keyBase64URL: String, for hostID: UUID) -> KeychainUpsertResult
}

/// The iPad's side of the login and of the encrypted connection after it.
///
/// - Whoever answers without having the key gets nothing: no introduction, no input, no clipboard. The connection is closed,
///   and the stored key stays as it is.
/// - Apart from the login nothing is sent before the Mac has said, encrypted, that it accepts this iPad.
public final class ClientSecureSessionController: @unchecked Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case awaitingServerHello
        case awaitingHostInfo
        case authenticated
    }

    private let transport: any ClientTransportLayer
    private let keyStore: any ClientDeviceKeyStorage
    private let lock = NSLock()
    /// The Mac counts control messages. So one is encrypted and handed on before the next one is encrypted.
    private let controlOrder = NSLock()

    private var phase: Phase = .idle
    private var activeAuthKeyData: Data?
    private var handshake: NoiseHandshake?
    /// Settled with the first message, and sent after the Mac's answer.
    private var introduction = Data()
    private var e2eeSession: E2EESession?
    private var keySaveErrorMessage: String?

    public init(transport: any ClientTransportLayer, keyStore: any ClientDeviceKeyStorage) {
        self.transport = transport
        self.keyStore = keyStore
    }

    var currentPhase: Phase { lock.withLock { phase } }
    public var currentSession: E2EESession? { lock.withLock { e2eeSession } }
    public var isAuthenticated: Bool { lock.withLock { phase == .authenticated } }
    /// While the Mac asks whether to let this iPad in, both show this number.
    var pairingNumber: String? { lock.withLock { e2eeSession?.pairingNumber(with: introduction) } }
    public var lastKeySaveError: String? { lock.withLock { keySaveErrorMessage } }

    // MARK: - Login

    /// The key for this and every later login: from the QR code, or the one that the Mac gave out after that.
    func configureCredentials(authKeyData: Data) {
        lock.withLock { activeAuthKeyData = authKeyData }
    }

    func clearCachedAuthKey() {
        lock.withLock { activeAuthKeyData = nil }
    }

    /// Sends the first message of the login. Does nothing without a key.
    @discardableResult
    func beginHandshake(introducing device: DeviceIntroduction) -> Data? {
        let hello = lock.withLock { () -> Data? in
            guard var handshake = activeAuthKeyData.map({ NoiseHandshake(presharedKey: $0) }),
                  let introduction = try? JSONEncoder().encode(device),
                  let hello = try? handshake.hello(payload: DeviceIntroduction.commitment(to: introduction)) else { return nil }
            self.handshake = handshake
            self.introduction = introduction
            e2eeSession = nil
            phase = .awaitingServerHello
            return hello
        }
        guard let hello else { return nil }
        transport.sendTCP(OuterPacket(type: .clientHello, payload: hello))
        return hello
    }

    /// Returns `false`, with the connection closed, when whoever answered does not have the key.
    func handleServerHello(_ answer: Data) -> Bool {
        let confirm = lock.withLock { () -> Data? in
            guard phase == .awaitingServerHello, var handshake else { return nil }
            self.handshake = nil
            guard let session = try? handshake.finish(answer),
                  let confirm = try? session.encryptControl(introduction) else { return nil }
            e2eeSession = session
            phase = .awaitingHostInfo
            return confirm
        }
        guard let confirm else {
            reset()
            transport.disconnect()
            return false
        }
        transport.sendTCP(OuterPacket(type: .authConfirm, payload: confirm))
        return true
    }

    /// Call when the Mac's `.hostInfo` has arrived, because it only sends that to an iPad that it accepts.
    /// - Returns: the permanent key, if the Mac gave one out. It is stored by then.
    @discardableResult
    func confirmHostInfoAuthenticated(hostID: UUID, grantedDeviceKey: String?) -> Data? {
        var newKeyData: Data?
        var saveErr: String?
        if let grantedDeviceKey, let decoded = PairingKeyCodec.decode256BitKey(grantedDeviceKey) {
            let status = keyStore.saveDeviceKey(grantedDeviceKey, for: hostID)
            if let code = status.errorCode {
                saveErr = KeychainUpsertPolicy.userFacingSaveError(statusCode: code)
            }
            newKeyData = decoded
        }
        lock.withLock {
            guard e2eeSession != nil else { return }
            phase = .authenticated
            keySaveErrorMessage = saveErr
            if let newKeyData { activeAuthKeyData = newKeyData }
        }
        return newKeyData
    }

    /// Forgets the session, but neither key.
    public func reset() {
        lock.withLock {
            handshake = nil
            e2eeSession = nil
            phase = .idle
        }
    }

    // MARK: - Encrypted messages

    /// Returns `false`, without having sent anything, while the Mac has not accepted this iPad.
    @discardableResult
    func sendControl(_ inner: Data) -> Bool {
        controlOrder.withLock {
            guard let encrypted = try? acceptedSession?.encryptControl(inner) else { return false }
            transport.sendTCP(OuterPacket(type: .encryptedControl, payload: encrypted))
            return true
        }
    }

    /// The same over UDP.
    @discardableResult
    func sendDatagram(_ inner: Data) -> Bool {
        guard let encrypted = try? acceptedSession?.encryptMedia(inner) else { return false }
        transport.sendUDP(OuterPacket(type: .encryptedMedia, payload: encrypted))
        return true
    }

    private var acceptedSession: E2EESession? {
        lock.withLock { phase == .authenticated ? e2eeSession : nil }
    }

    /// - Returns: `nil` for something that this version does not know.
    /// - Throws: when this is not the next message of the Mac. Nothing that follows could be read either.
    func decryptControl(_ ciphertext: Data) throws -> ControlMessage? {
        guard let plaintext = try currentSession?.decryptControl(ciphertext),
              plaintext.first == InnerPayloadType.controlJSON.rawValue else { return nil }
        return try? ControlMessage.decodeJSON(plaintext.dropFirst())
    }
}

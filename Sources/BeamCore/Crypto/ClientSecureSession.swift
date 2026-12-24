import Foundation
import CryptoKit

/// Client-side mutual-auth handshake verifier ensuring an unauthenticated peer never gains session access.
/// Guarantees:
/// - ZERO plaintext device name in `ClientHelloPayload` (encrypted inside `AuthConfirmPayload`).
/// - Constant-time `serverAuthTag` verification (`E2EESession.constantTimeEqual`).
/// - NEVER deletes stored keys on authentication failure (signals caller to abort and fall through to next path).
public final class ClientAuthCoordinator: @unchecked Sendable {
    public enum ServerHelloVerification: Sendable {
        case verified(confirmPayload: AuthConfirmPayload, session: E2EESession)
        /// Auth failed (e.g. fake host with wrong key): caller MUST keep stored key intact and fall back to next path if available!
        case failedKeepStoredKey(reason: String)
    }

    private let lock = NSLock()
    private var ephemeralPrivateKey: Curve25519.KeyAgreement.PrivateKey?
    private var clientNonce: Data = Data()
    private var clientDeviceID: String = ""
    private var authMode: HandshakeAuthMode = .registered

    public init() {}

    public func beginHandshake(clientDeviceID: String, authMode: HandshakeAuthMode) -> ClientHelloPayload {
        let priv = Curve25519.KeyAgreement.PrivateKey()
        let nonce = E2EESession.randomBytes(32)
        lock.withLock {
            self.ephemeralPrivateKey = priv
            self.clientNonce = nonce
            self.clientDeviceID = clientDeviceID
            self.authMode = authMode
        }
        return ClientHelloPayload(
            clientEphemeralPublicKey: priv.publicKey.rawRepresentation,
            clientDeviceID: clientDeviceID,
            clientNonce: nonce,
            authMode: authMode
        )
    }

    public func verifyServerHello(
        _ serverHello: ServerHelloPayload,
        authKeyData: Data,
        clientDeviceName: String
    ) -> ServerHelloVerification {
        let (privKey, cNonce, devID, mode) = lock.withLock {
            (ephemeralPrivateKey, clientNonce, clientDeviceID, authMode)
        }
        guard let privKey,
              serverHello.serverNonce.count >= 16,
              authKeyData.count == PairingKeyCodec.keyByteLength,
              let serverPubKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverHello.serverEphemeralPublicKey),
              let sharedSecret = try? privKey.sharedSecretFromKeyAgreement(with: serverPubKey) else {
            return .failedKeepStoredKey(reason: "호스트 암호화 핸드셰이크 응답이 올바르지 않습니다.")
        }

        let transcript = E2EESession.buildTranscript(
            clientPubKey: privKey.publicKey.rawRepresentation,
            serverPubKey: serverHello.serverEphemeralPublicKey,
            clientNonce: cNonce,
            serverNonce: serverHello.serverNonce,
            clientDeviceID: devID,
            hostID: serverHello.hostID,
            authMode: mode
        )

        let expectedServerTag = E2EESession.computeAuthTag(
            sharedSecret: sharedSecret,
            authKey: authKeyData,
            transcript: transcript,
            label: "Server"
        )

        guard E2EESession.constantTimeEqual(serverHello.serverAuthTag, expectedServerTag) else {
            // Keep the stored device key intact so an impersonating host on another Wi-Fi cannot wipe pairing.
            return .failedKeepStoredKey(reason: "호스트 인증 실패: 상대 기기의 키가 일치하지 않습니다.")
        }

        let clientTag = E2EESession.computeAuthTag(
            sharedSecret: sharedSecret,
            authKey: authKeyData,
            transcript: transcript,
            label: "Client"
        )
        let encName = E2EESession.sealHandshakeDeviceName(
            clientDeviceName,
            sharedSecret: sharedSecret,
            authKey: authKeyData,
            transcript: transcript
        )
        let session = E2EESession(role: .client, sharedSecret: sharedSecret, transcriptSalt: transcript)
        return .verified(
            confirmPayload: AuthConfirmPayload(clientAuthTag: clientTag, encryptedDeviceName: encName),
            session: session
        )
    }

    public func reset() {
        lock.withLock {
            ephemeralPrivateKey = nil
            clientNonce = Data()
        }
    }
}

/// Abstract client-side device key persistence so both iPad `KeychainStore` and `BeamCoreTests` share identical auth-failure invariants.
public protocol ClientDeviceKeyStorage: AnyObject, Sendable {
    func saveDeviceKey(_ keyBase64URL: String, for hostID: UUID)
    func saveDeviceKeyWithStatus(_ keyBase64URL: String, for hostID: UUID) -> KeychainUpsertResult
    func deleteDeviceKey(for hostID: UUID)
}

public extension ClientDeviceKeyStorage {
    func saveDeviceKeyWithStatus(_ keyBase64URL: String, for hostID: UUID) -> KeychainUpsertResult {
        saveDeviceKey(keyBase64URL, for: hostID)
        return .added
    }
}

/// Single client-side owner of active E2EE session, auth credentials, handshake verification, and pre-auth send gate.
/// Guarantees:
/// - On `ServerHello` verification failure (wrong `serverAuthTag`, MITM key swap, malformed payload):
///   1. NEVER calls `keyStore.deleteDeviceKey` (stored 256-bit key remains intact).
///   2. NEVER downgrades `authMode` (no PIN retry, no weaker auth fallback).
///   3. Clears any E2EE session, resets handshake state, and immediately calls `transport.disconnect()`.
/// - Blocks ALL input packets and clipboard updates unless mutual auth AND encrypted `.hostInfo` confirmation have completed.
public final class ClientSecureSessionController: @unchecked Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case awaitingServerHello
        case awaitingHostInfo
        case authenticated
        case failedKeepStoredKey(String)
    }

    public enum ServerHelloAction: Sendable {
        case sentAuthConfirm(E2EESession)
        /// Host verification failed: stored key is untouched, auth mode was never downgraded, and transport was disconnected.
        case abortedKeepStoredKey(reason: String)
    }

    private let lock = NSLock()
    private let transport: any ClientTransportLayer
    private let keyStore: any ClientDeviceKeyStorage
    private let authCoordinator = ClientAuthCoordinator()

    private var phase: Phase = .idle
    private var authMode: HandshakeAuthMode = .registered
    private var activeAuthKeyData: Data? = nil
    private var e2eeSession: E2EESession? = nil
    private var autoReconnectSuppressed: Bool = false
    private var keySaveErrorMessage: String? = nil

    public init(transport: any ClientTransportLayer, keyStore: any ClientDeviceKeyStorage) {
        self.transport = transport
        self.keyStore = keyStore
    }

    public var currentPhase: Phase { lock.withLock { phase } }
    public var currentAuthMode: HandshakeAuthMode { lock.withLock { authMode } }
    public var currentSession: E2EESession? { lock.withLock { e2eeSession } }
    public var hasActiveAuthKey: Bool { lock.withLock { activeAuthKeyData != nil } }
    public var isAuthenticated: Bool { lock.withLock { phase == .authenticated && e2eeSession != nil } }
    public var isAutoReconnectSuppressed: Bool { lock.withLock { autoReconnectSuppressed } }
    public var lastKeySaveError: String? { lock.withLock { keySaveErrorMessage } }

    /// Stores the active auth mode and 256-bit key in this single controller before initiating TCP connection.
    public func configureCredentials(authMode: HandshakeAuthMode, authKeyData: Data) {
        lock.withLock {
            self.authMode = authMode
            self.activeAuthKeyData = authKeyData
            self.autoReconnectSuppressed = false
        }
    }

    public func clearCachedAuthKey() {
        lock.withLock {
            self.activeAuthKeyData = nil
        }
    }

    /// Called when the host explicitly sends `.disconnect(reason:)` or `.authError` (e.g. "맥에서 연결을 끊었습니다").
    /// Suppresses automatic reconnects until the user initiates a new connection manually.
    public func handleHostRejectionOrDisconnect(reason: String) {
        lock.withLock {
            self.autoReconnectSuppressed = true
            self.e2eeSession = nil
            self.phase = .failedKeepStoredKey(reason)
        }
        authCoordinator.reset()
        transport.disconnect()
    }

    /// Evaluates whether an unexpected TCP close should trigger automatic reconnect.
    public func shouldAutoReconnectOnUnexpectedClose(autoReconnectSettingEnabled: Bool, userRequestedDisconnect: Bool) -> Bool {
        guard autoReconnectSettingEnabled, !userRequestedDisconnect else { return false }
        return lock.withLock { !autoReconnectSuppressed }
    }

    /// Called when the iPad app returns to foreground. If absence exceeded the biometric lock window (10 min),
    /// disconnects any live connection, clears transient session/key state, suppresses auto-reconnect, and returns `true`.
    @discardableResult
    public func handleForegroundReturn(unlockPolicy: BiometricUnlockPolicy) -> Bool {
        guard unlockPolicy.didReturnToForeground() else { return false }
        let shouldDisconnect: Bool = lock.withLock {
            let hadSession = (phase != .idle) || (e2eeSession != nil)
            self.autoReconnectSuppressed = true
            self.e2eeSession = nil
            self.activeAuthKeyData = nil
            self.phase = .idle
            return hadSession
        }
        authCoordinator.reset()
        if shouldDisconnect {
            transport.disconnect()
        }
        return true
    }

    /// Starts a fresh mutual-auth handshake over TCP using credentials previously stored via `configureCredentials`.
    @discardableResult
    public func beginHandshake(clientDeviceID: String) -> ClientHelloPayload? {
        let creds: (HandshakeAuthMode, Data)? = lock.withLock {
            guard let key = self.activeAuthKeyData else { return nil }
            return (self.authMode, key)
        }
        guard let (mode, keyData) = creds else { return nil }
        return beginHandshake(clientDeviceID: clientDeviceID, authMode: mode, authKeyData: keyData)
    }

    /// Starts a fresh v4 mutual-auth handshake over TCP without exposing any plaintext device name.
    @discardableResult
    public func beginHandshake(
        clientDeviceID: String,
        authMode: HandshakeAuthMode,
        authKeyData: Data
    ) -> ClientHelloPayload {
        let hello = authCoordinator.beginHandshake(clientDeviceID: clientDeviceID, authMode: authMode)
        lock.withLock {
            self.authMode = authMode
            self.activeAuthKeyData = authKeyData
            self.e2eeSession = nil
            self.autoReconnectSuppressed = false
            self.phase = .awaitingServerHello
        }
        if let json = try? JSONEncoder().encode(hello) {
            transport.sendTCP(OuterPacket(type: .clientHello, payload: json))
        }
        return hello
    }

    /// Verifies `ServerHelloPayload` in constant time.
    /// On failure: keeps stored key untouched, never downgrades auth mode, sends NO `AuthConfirm`/input/clipboard, and immediately disconnects!
    public func handleServerHello(_ payload: Data, clientDeviceName: String) -> ServerHelloAction {
        let (currentPhase, keyData) = lock.withLock { (phase, activeAuthKeyData) }
        guard currentPhase == .awaitingServerHello,
              let serverHello = try? JSONDecoder().decode(ServerHelloPayload.self, from: payload),
              let keyData else {
            return abortKeepingStoredKey(reason: "호스트 암호화 핸드셰이크 응답이 올바르지 않습니다.")
        }

        switch authCoordinator.verifyServerHello(serverHello, authKeyData: keyData, clientDeviceName: clientDeviceName) {
        case let .failedKeepStoredKey(reason):
            return abortKeepingStoredKey(reason: reason)

        case let .verified(confirmPayload, session):
            lock.withLock {
                // Provisional session ONLY for decrypting encrypted `.hostInfo` and completing UDP verification;
                // inputs & clipboard remain blocked until `confirmHostInfoAuthenticated` runs!
                self.e2eeSession = session
                self.phase = .awaitingHostInfo
            }
            if let json = try? JSONEncoder().encode(confirmPayload) {
                transport.sendTCP(OuterPacket(type: .authConfirm, payload: json))
            }
            return .sentAuthConfirm(session)
        }
    }

    /// Marks the session as mutually authenticated after the host's AES-GCM encrypted `.hostInfo` decrypts cleanly.
    /// If pairing succeeded and a new 256-bit persistent key was granted, persists it to `keyStore` and upgrades mode to `.registered`.
    @discardableResult
    public func confirmHostInfoAuthenticated(hostID: UUID, grantedDeviceKey: String?) -> Data? {
        var newKeyData: Data? = nil
        var saveErr: String? = nil
        if let grantedDeviceKey, let decoded = PairingKeyCodec.decode256BitKey(grantedDeviceKey) {
            let status = keyStore.saveDeviceKeyWithStatus(grantedDeviceKey, for: hostID)
            if let code = status.errorCode {
                saveErr = KeychainUpsertPolicy.userFacingSaveError(statusCode: code)
            }
            newKeyData = decoded
        }
        lock.withLock {
            guard self.e2eeSession != nil else { return }
            self.phase = .authenticated
            self.keySaveErrorMessage = saveErr
            if let newKeyData {
                self.activeAuthKeyData = newKeyData
                self.authMode = .registered
            }
        }
        return newKeyData
    }

    /// Sends an encrypted input packet ONLY after mutual authentication has succeeded.
    /// Returns `false` and sends ZERO bytes before authentication or after auth failure.
    @discardableResult
    public func sendInputPacket(_ inner: Data, overUDP: Bool) -> Bool {
        let session: E2EESession? = lock.withLock {
            guard phase == .authenticated else { return nil }
            return e2eeSession
        }
        guard let session else { return false }
        if overUDP {
            guard let encrypted = try? session.encryptMedia(inner) else { return false }
            transport.sendUDP(OuterPacket(type: .encryptedMedia, payload: encrypted))
        } else {
            guard let encrypted = try? session.encryptControl(inner) else { return false }
            transport.sendTCP(OuterPacket(type: .encryptedControl, payload: encrypted))
        }
        return true
    }

    /// Sends an encrypted clipboard update ONLY after mutual authentication has succeeded.
    /// Returns `false` and sends ZERO bytes before authentication or after auth failure.
    @discardableResult
    public func sendClipboardUpdate(text: String, originID: String) -> Bool {
        let session: E2EESession? = lock.withLock {
            guard phase == .authenticated else { return nil }
            return e2eeSession
        }
        guard let session,
              let inner = try? ControlMessage.clipboardUpdate(text: text, originID: originID).encodeInner(),
              let encrypted = try? session.encryptControl(inner) else {
            return false
        }
        transport.sendTCP(OuterPacket(type: .encryptedControl, payload: encrypted))
        return true
    }

    /// Encrypts and transmits an inner control payload over TCP using the active E2EE session.
    public func sendEncryptedControl(_ inner: Data) {
        let session = lock.withLock { e2eeSession }
        guard let session, let encrypted = try? session.encryptControl(inner) else { return }
        transport.sendTCP(OuterPacket(type: .encryptedControl, payload: encrypted))
    }

    /// Encrypts and transmits an inner media/probe payload over UDP using the active E2EE session.
    public func sendEncryptedUDP(_ inner: Data) {
        let session = lock.withLock { e2eeSession }
        guard let session, let encrypted = try? session.encryptMedia(inner) else { return }
        transport.sendUDP(OuterPacket(type: .encryptedMedia, payload: encrypted))
    }

    /// Decrypts a received `.encryptedControl` payload with the active E2EE session.
    public func decryptControl(_ ciphertext: Data) -> Data? {
        let session = lock.withLock { e2eeSession }
        return try? session?.decryptControl(ciphertext)
    }

    /// Resets transient handshake/session state WITHOUT touching `keyStore`.
    public func reset() {
        lock.withLock {
            phase = .idle
            e2eeSession = nil
        }
        authCoordinator.reset()
    }

    private func abortKeepingStoredKey(reason: String) -> ServerHelloAction {
        // Keep stored key intact and never downgrade auth mode when a peer fails verification.
        // - NEVER call `keyStore.deleteDeviceKey(...)`
        // - NEVER downgrade `authMode` to PIN or any weaker auth scheme
        // - Clear E2EE session & abort the TCP/UDP connection immediately
        lock.withLock {
            self.e2eeSession = nil
            self.phase = .failedKeepStoredKey(reason)
        }
        authCoordinator.reset()
        transport.disconnect()
        return .abortedKeepStoredKey(reason: reason)
    }
}

import Foundation
import CryptoKit

/// Host-side mutual authentication & pre-auth session-isolation state machine used by `HostServer` and security tests.
/// Guarantees:
/// - Unauthenticated connections NEVER touch the active session.
/// - 6-digit PIN is completely absent; accepts ONLY a valid 2-min single-use 256-bit QR key (with Mac approval)
///   OR the single Keychain-registered iPad's 256-bit key.
/// - Replays are rejected via fresh 32B CSPRNG nonces, ephemeral X25519 keys, and single-use pending handshake consumption.
/// - Constant-time HMAC comparison via `E2EESession.constantTimeEqual`.
public final class HostAuthCoordinator: @unchecked Sendable {
    public struct VerifiedPendingSession: Sendable {
        public let connID: ObjectIdentifier
        public let pathKind: TransportPathKind
        public let clientDeviceID: String
        public let clientDeviceName: String
        let remoteKey: String
        let authMode: HandshakeAuthMode
        let sharedSecret: SharedSecret
        let transcript: Data
    }

    /// Whoever is rejected is told why and disconnected.
    public enum ClientHelloOutcome: Sendable {
        case sendServerHello(ServerHelloPayload)
        case reject(LoginRefusal)
    }

    public enum AuthConfirmOutcome: Sendable {
        case requiresManualApproval(VerifiedPendingSession)
        case readyToCommit(VerifiedPendingSession)
        case reject(LoginRefusal)
    }

    public enum CommitOutcome: Sendable {
        case activated(ActivatedSession)
        case rejected(LoginRefusal)
    }

    public struct ActivatedSession: Sendable {
        public let session: E2EESession
        public let registeredDevice: RegisteredDevice
        /// Only after pairing: the permanent key that the iPad does not know yet.
        public let grantedDeviceKeyBase64URL: String?
        /// The connection that this one replaces.
        public let previousTCPConnIDToClose: ObjectIdentifier?
    }

    /// The one iPad that may use the Mac right now.
    private struct ActiveSession {
        let tcpConnID: ObjectIdentifier
        var udpConnID: ObjectIdentifier?
        let e2ee: E2EESession
        let deviceID: String
        let deviceName: String
        let address: String
    }

    private struct PendingHandshake {
        let pathKind: TransportPathKind
        let clientDeviceID: String
        let authMode: HandshakeAuthMode
        let pairingID: String?
        let authKeyData: Data
        let sharedSecret: SharedSecret
        let transcript: Data
        let expectedClientAuthTag: Data
        let remoteKey: String
        let createdAt: TimeInterval
    }

    private let lock = NSLock()
    let hostID: String
    public let pairingManager: PairingSessionManager
    let preAuthGuard: PreAuthConnectionGuard
    let rateLimiter: AuthRateLimiter

    private var registeredDevice: RegisteredDevice?
    private var pendingHandshakes: [ObjectIdentifier: PendingHandshake] = [:]
    private var liveTCPConnIDs: Set<ObjectIdentifier> = []
    private var active: ActiveSession?
    private let maxConcurrentPendingHandshakes = 8
    private var manualDisconnectCooldowns: [String: Date] = [:]

    public init(
        hostID: String,
        registeredDevice: RegisteredDevice? = nil,
        pairingManager: PairingSessionManager = PairingSessionManager(),
        preAuthGuard: PreAuthConnectionGuard = PreAuthConnectionGuard(),
        rateLimiter: AuthRateLimiter = AuthRateLimiter(maxFailuresBeforeLock: 5)
    ) {
        self.hostID = hostID
        self.registeredDevice = registeredDevice
        self.pairingManager = pairingManager
        self.preAuthGuard = preAuthGuard
        self.rateLimiter = rateLimiter
    }

    var currentRegisteredDevice: RegisteredDevice? {
        lock.withLock { registeredDevice }
    }

    public var currentActiveTCPConnID: ObjectIdentifier? {
        lock.withLock { active?.tcpConnID }
    }

    public var currentActiveUDPConnID: ObjectIdentifier? {
        lock.withLock { active?.udpConnID }
    }

    public var currentSession: E2EESession? {
        lock.withLock { active?.e2ee }
    }

    public var currentActiveClientName: String? {
        lock.withLock { active?.deviceName }
    }

    public var currentActiveClientAddress: String? {
        lock.withLock { active?.address }
    }

    public var currentActiveClientID: String? {
        lock.withLock { active?.deviceID }
    }

    /// Revokes the registered device immediately and returns any active TCP connection ID that must be disconnected.
    @discardableResult
    public func revokeRegisteredDevice() -> ObjectIdentifier? {
        lock.withLock {
            registeredDevice = nil
            pendingHandshakes.removeAll()
            defer { active = nil }
            return active?.tcpConnID
        }
    }

    /// - Returns: the connection that the caller has to close, because too many have not logged in.
    @discardableResult
    public func onTCPConnected(
        connID: ObjectIdentifier,
        from address: String,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> ObjectIdentifier? {
        lock.withLock { _ = liveTCPConnIDs.insert(connID) }
        return preAuthGuard.register(connID: connID, from: address, now: now)
    }

    /// Enforces pre-auth 4 KB ceiling; if exceeded, drops pending state and returns `false` (caller MUST disconnect `connID`).
    public func onIncomingTCPBytes(
        connID: ObjectIdentifier,
        byteCount: Int,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        let allowed = preAuthGuard.recordIncomingBytes(connID: connID, byteCount: byteCount, now: now)
        if !allowed {
            lock.withLock {
                _ = pendingHandshakes.removeValue(forKey: connID)
                _ = liveTCPConnIDs.remove(connID)
            }
        }
        return allowed
    }

    /// Polls connections that exceeded the 5s pre-auth or 60s approval timeout; removes their pending handshake without touching active session.
    public func drainExpiredPreAuthConnections(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [ObjectIdentifier] {
        let expired = preAuthGuard.drainExpiredConnections(now: now)
        if !expired.isEmpty {
            lock.withLock {
                for id in expired {
                    pendingHandshakes.removeValue(forKey: id)
                    liveTCPConnIDs.remove(id)
                }
            }
        }
        return expired
    }

    /// Handles an unauthenticated `ClientHelloPayload` in complete isolation from any active session!
    public func handleClientHello(
        _ hello: ClientHelloPayload,
        pathKind: TransportPathKind,
        remoteKey: String,
        connID: ObjectIdentifier,
        nowDate: Date = Date(),
        nowUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> ClientHelloOutcome {
        // Reject automatic reconnects for 10 seconds after Mac user explicitly disconnected this device
        let inManualCooldown = lock.withLock {
            manualDisconnectCooldowns = manualDisconnectCooldowns.filter { $0.value > nowDate }
            return manualDisconnectCooldowns[hello.clientDeviceID] != nil
        }
        if inManualCooldown {
            return .reject(.endedOnMac)
        }

        // Rate-limit strictly by remote IP (ignoring changing ephemeral port and attacker-supplied clientDeviceID)
        let rateKey = HostBindPolicy.extractRemoteIP(from: remoteKey)
        if let remaining = rateLimiter.lockoutRemainingSeconds(for: rateKey, now: nowDate) {
            return .reject(.tooManyAttempts(retryAfter: Int(ceil(remaining))))
        }

        guard hello.clientNonce.count >= 16,
              let clientPubKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: hello.clientEphemeralPublicKey) else {
            return .reject(.failed)
        }

        let resolvedAuthKey: Data
        let pairingID: String?

        switch hello.authMode {
        case .pairing:
            guard let activePairing = pairingManager.peekActive(now: nowDate) else {
                return .reject(.unknownKey)
            }
            resolvedAuthKey = activePairing.keyData
            pairingID = activePairing.pairingID

        case .registered:
            guard let device = currentRegisteredDevice,
                  device.id == hello.clientDeviceID,
                  let keyData = device.authKeyData else {
                _ = rateLimiter.recordFailure(for: rateKey, now: nowDate)
                return .reject(.unknownKey)
            }
            resolvedAuthKey = keyData
            pairingID = nil
        }

        let serverPrivKey = Curve25519.KeyAgreement.PrivateKey()
        guard let sharedSecret = try? serverPrivKey.sharedSecretFromKeyAgreement(with: clientPubKey) else {
            return .reject(.failed)
        }

        let serverNonce = E2EESession.randomBytes(32)
        let transcript = E2EESession.buildTranscript(
            clientPubKey: hello.clientEphemeralPublicKey,
            serverPubKey: serverPrivKey.publicKey.rawRepresentation,
            clientNonce: hello.clientNonce,
            serverNonce: serverNonce,
            clientDeviceID: hello.clientDeviceID,
            hostID: hostID,
            authMode: hello.authMode
        )

        let serverTag = E2EESession.computeAuthTag(
            sharedSecret: sharedSecret,
            authKey: resolvedAuthKey,
            transcript: transcript,
            label: "Server"
        )
        let expectedClientTag = E2EESession.computeAuthTag(
            sharedSecret: sharedSecret,
            authKey: resolvedAuthKey,
            transcript: transcript,
            label: "Client"
        )

        // Store ONLY in per-connection `pendingHandshakes`! Never touch active session before auth finishes.
        lock.withLock {
            _ = liveTCPConnIDs.insert(connID)
            if pendingHandshakes.count >= maxConcurrentPendingHandshakes,
               let oldest = pendingHandshakes.min(by: { $0.value.createdAt < $1.value.createdAt })?.key {
                pendingHandshakes.removeValue(forKey: oldest)
            }
            pendingHandshakes[connID] = PendingHandshake(
                pathKind: pathKind,
                clientDeviceID: hello.clientDeviceID,
                authMode: hello.authMode,
                pairingID: pairingID,
                authKeyData: resolvedAuthKey,
                sharedSecret: sharedSecret,
                transcript: transcript,
                expectedClientAuthTag: expectedClientTag,
                remoteKey: rateKey,
                createdAt: nowUptime
            )
        }

        // Notice: ZERO plaintext hostName in ServerHelloPayload!
        return .sendServerHello(
            ServerHelloPayload(
                serverEphemeralPublicKey: serverPrivKey.publicKey.rawRepresentation,
                hostID: hostID,
                serverNonce: serverNonce,
                serverAuthTag: serverTag
            )
        )
    }

    /// Verifies `AuthConfirmPayload` in constant time and enforces single-use QR invalidation.
    /// STILL does NOT touch any active session until `commitAuthenticatedSession(...)` runs!
    public func verifyAuthConfirm(
        _ confirm: AuthConfirmPayload,
        connID: ObjectIdentifier,
        nowDate: Date = Date(),
        nowUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> AuthConfirmOutcome {
        // Consume pending handshake entry immediately so replaying AuthConfirm on the same connection ALWAYS fails
        guard let pending = lock.withLock({ pendingHandshakes.removeValue(forKey: connID) }) else {
            return .reject(.failed)
        }

        guard E2EESession.constantTimeEqual(confirm.clientAuthTag, pending.expectedClientAuthTag) else {
            if let lockedSeconds = rateLimiter.recordFailure(for: pending.remoteKey, now: nowDate) {
                return .reject(.tooManyAttempts(retryAfter: Int(lockedSeconds)))
            }
            return .reject(.unknownKey)
        }

        // If this was a QR pairing attempt, atomically consume the single-use QR NOW so it can NEVER be reused!
        if pending.authMode == .pairing {
            guard pairingManager.consumeSingleUse(pairingID: pending.pairingID, now: nowDate) != nil else {
                return .reject(.unknownKey)
            }
        } else {
            // Re-verify registered device wasn't revoked between ClientHello and AuthConfirm
            let stillValid: Bool = lock.withLock {
                guard let reg = registeredDevice,
                      reg.id == pending.clientDeviceID,
                      let keyData = reg.authKeyData else { return false }
                return E2EESession.constantTimeEqual(keyData, pending.authKeyData)
            }
            guard stillValid else { return .reject(.unknownKey) }
        }

        // Decrypt client's friendly name (sent encrypted inside AuthConfirmPayload, NEVER plaintext!)
        let decryptedName: String = {
            if let enc = confirm.encryptedDeviceName,
               let name = E2EESession.openHandshakeDeviceName(
                   enc,
                   sharedSecret: pending.sharedSecret,
                   authKey: pending.authKeyData,
                   transcript: pending.transcript
               ),
               !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return name
            }
            return "iPad (\(PairingPayload.shortFingerprint(for: pending.clientDeviceID)))"
        }()

        let verified = VerifiedPendingSession(
            connID: connID,
            pathKind: pending.pathKind,
            clientDeviceID: pending.clientDeviceID,
            clientDeviceName: decryptedName,
            remoteKey: pending.remoteKey,
            authMode: pending.authMode,
            sharedSecret: pending.sharedSecret,
            transcript: pending.transcript
        )

        if pending.authMode == .pairing {
            preAuthGuard.markAwaitingUserApproval(connID, now: nowUptime)
            return .requiresManualApproval(verified)
        }
        return .readyToCommit(verified)
    }

    /// Commits a verified (and, for QR pairing, Mac-approved) session as the active session.
    /// Verifies that the TCP connection is STILL alive before replacing any key or active session!
    public func commitAuthenticatedSession(
        _ verified: VerifiedPendingSession,
        approved: Bool,
        nowDate: Date = Date()
    ) -> CommitOutcome {
        func reject(_ refusal: LoginRefusal) -> CommitOutcome {
            preAuthGuard.remove(verified.connID)
            return .rejected(refusal)
        }
        guard approved else { return reject(.declinedOnMac) }

        let session = E2EESession(role: .host, sharedSecret: verified.sharedSecret, transcriptSalt: verified.transcript)
        let outcome = lock.withLock { () -> CommitOutcome in
            guard liveTCPConnIDs.contains(verified.connID) else {
                return reject(.failed)
            }
            let device: RegisteredDevice
            var grantedKey: String?
            switch verified.authMode {
            case .pairing:
                // Issue a fresh 256-bit persistent device key (distinct from the burned single-use QR key!)
                // Registering a new device automatically replaces & revokes any previous device key (1 device max).
                let persistentKey = RegisteredDevice.generatePersistentKeyBase64URL()
                device = RegisteredDevice(
                    id: verified.clientDeviceID,
                    name: verified.clientDeviceName,
                    authKeyBase64URL: persistentKey,
                    pairedAt: nowDate,
                    lastConnectedAt: nowDate
                )
                grantedKey = persistentKey
            case .registered:
                guard var existing = registeredDevice, existing.id == verified.clientDeviceID else {
                    return reject(.unknownKey)
                }
                existing.lastConnectedAt = nowDate
                existing.name = verified.clientDeviceName
                device = existing
            }

            let previous = active?.tcpConnID == verified.connID ? nil : active?.tcpConnID
            if let previous { preAuthGuard.remove(previous) }
            preAuthGuard.markAuthenticated(verified.connID)
            registeredDevice = device
            active = ActiveSession(
                tcpConnID: verified.connID,
                e2ee: session,
                deviceID: verified.clientDeviceID,
                deviceName: verified.clientDeviceName,
                address: verified.remoteKey
            )
            return .activated(ActivatedSession(
                session: session,
                registeredDevice: device,
                grantedDeviceKeyBase64URL: grantedKey,
                previousTCPConnIDToClose: previous
            ))
        }
        if case .activated = outcome { rateLimiter.recordSuccess(for: verified.remoteKey) }
        return outcome
    }

    /// Decrypts a control packet ONLY if it arrived on the active session's TCP connection.
    public func decryptActiveControl(_ ciphertext: Data, from connID: ObjectIdentifier) -> (plaintext: Data, session: E2EESession)? {
        guard let session = lock.withLock({ active?.tcpConnID == connID ? active?.e2ee : nil }),
              let plaintext = try? session.decryptControl(ciphertext) else { return nil }
        return (plaintext, session)
    }

    /// Decrypts a datagram ONLY if it comes from the address that logged in over TCP. Somebody on the way could otherwise
    /// hold one back, send it on from elsewhere, and have the video sent there.
    public func decryptActiveUDP(_ ciphertext: Data, from address: String) -> (plaintext: Data, session: E2EESession)? {
        guard let session = lock.withLock({ active?.address == address ? active?.e2ee : nil }),
              let plaintext = try? session.decryptMedia(ciphertext) else { return nil }
        return (plaintext, session)
    }

    /// Sends the video to `connectionID` from now on. Call ONLY after a valid encrypted `.udpPathProbe` decrypted under `expectedSession`.
    public func bindVerifiedUDP(connectionID: ObjectIdentifier, expectedSession: E2EESession) -> Bool {
        lock.withLock {
            guard active?.e2ee === expectedSession else { return false }
            active?.udpConnID = connectionID
            return true
        }
    }

    /// Cleans up a disconnected TCP socket. Returns `true` ONLY if it was the authenticated active session
    /// (unauthenticated disconnects NEVER disrupt the active session!).
    public func onTCPDisconnected(connID: ObjectIdentifier) -> Bool {
        preAuthGuard.remove(connID)
        return lock.withLock {
            _ = liveTCPConnIDs.remove(connID)
            pendingHandshakes.removeValue(forKey: connID)
            guard active?.tcpConnID == connID else { return false }
            active = nil
            return true
        }
    }

    /// Clears the active session (e.g., manual disconnect, idle timeout, or server stop) while preserving `registeredDevice`.
    @discardableResult
    public func clearActiveSession() -> ObjectIdentifier? {
        lock.withLock {
            guard let previous = active?.tcpConnID else { return nil }
            preAuthGuard.remove(previous)
            active = nil
            return previous
        }
    }

    /// Records a Mac-initiated manual disconnect so auto-reconnect attempts from the same device are rejected for 10s.
    public func recordManualHostDisconnect(deviceID: String?, nowDate: Date = Date(), cooldownSeconds: TimeInterval = 10.0) {
        guard let deviceID, !deviceID.isEmpty else { return }
        lock.withLock {
            manualDisconnectCooldowns = manualDisconnectCooldowns.filter { $0.value > nowDate }
            manualDisconnectCooldowns[deviceID] = nowDate.addingTimeInterval(max(1.0, cooldownSeconds))
        }
    }
}

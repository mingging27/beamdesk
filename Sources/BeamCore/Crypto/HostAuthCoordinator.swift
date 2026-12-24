import Foundation
import CryptoKit

/// Shared Host-side Step 5 authentication & session-isolation state machine (used directly by `HostServer` & attack tests).
/// Guarantees:
/// - Unauthenticated connections NEVER touch `activeTCPConnID`, `activeUDPConnID`, or `activeE2EESession`.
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
        public let remoteKey: String
        public let authMode: HandshakeAuthMode
        public let sharedSecret: SharedSecret
        public let transcript: Data
    }

    public enum ClientHelloOutcome: Sendable {
        case sendServerHello(ServerHelloPayload)
        case reject(reason: String, disconnect: Bool)
    }

    public enum AuthConfirmOutcome: Sendable {
        case requiresManualApproval(VerifiedPendingSession)
        case readyToCommit(VerifiedPendingSession)
        case reject(reason: String, disconnect: Bool)
    }

    public struct SessionCommitResult: Sendable {
        public let activated: Bool
        public let session: E2EESession?
        public let previousTCPConnIDToClose: ObjectIdentifier?
        public let updatedRegisteredDevice: RegisteredDevice?
        public let grantedDeviceKeyBase64URL: String?
        public let rejectionReason: String?
    }

    private struct PendingHandshake {
        let connID: ObjectIdentifier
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
    public let hostID: String
    public let pairingManager: PairingSessionManager
    public let preAuthGuard: PreAuthConnectionGuard
    public let rateLimiter: AuthRateLimiter

    private var registeredDevice: RegisteredDevice?
    private var pendingHandshakes: [ObjectIdentifier: PendingHandshake] = [:]
    private var liveTCPConnIDs: Set<ObjectIdentifier> = []
    private var activeTCPConnID: ObjectIdentifier?
    private var activeUDPConnID: ObjectIdentifier?
    private var activeE2EESession: E2EESession?
    private var activeDeviceID: String?
    private var activeDeviceName: String?
    private var activePathKind: TransportPathKind = .homeWiFi
    private var maxConcurrentPendingHandshakes: Int = 8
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

    public var currentRegisteredDevice: RegisteredDevice? {
        lock.withLock { registeredDevice }
    }

    public var currentActiveTCPConnID: ObjectIdentifier? {
        lock.withLock { activeTCPConnID }
    }

    public var currentActiveUDPConnID: ObjectIdentifier? {
        lock.withLock { activeUDPConnID }
    }

    public var currentSession: E2EESession? {
        lock.withLock { activeE2EESession }
    }

    public var currentActiveClientName: String? {
        lock.withLock { activeDeviceName }
    }

    public var currentActiveClientID: String? {
        lock.withLock { activeDeviceID }
    }

    public var currentActivePathKind: TransportPathKind {
        lock.withLock { activePathKind }
    }

    public func setRegisteredDevice(_ device: RegisteredDevice?) {
        lock.withLock {
            self.registeredDevice = device
        }
    }

    /// Revokes the registered device immediately and returns any active TCP connection ID that must be disconnected.
    @discardableResult
    public func revokeRegisteredDevice() -> ObjectIdentifier? {
        lock.withLock {
            registeredDevice = nil
            pendingHandshakes.removeAll()
            let prev = activeTCPConnID
            activeTCPConnID = nil
            activeUDPConnID = nil
            activeE2EESession = nil
            activeDeviceID = nil
            activeDeviceName = nil
            return prev
        }
    }

    public func onTCPConnected(connID: ObjectIdentifier, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        preAuthGuard.register(connID: connID, now: now)
        lock.withLock { _ = liveTCPConnIDs.insert(connID) }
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
        let inManualCooldown: Bool = lock.withLock {
            manualDisconnectCooldowns = manualDisconnectCooldowns.filter { $0.value > nowDate }
            if let until = manualDisconnectCooldowns[hello.clientDeviceID], nowDate < until {
                return true
            }
            return false
        }
        if inManualCooldown {
            return .reject(reason: "맥에서 연결을 끊었습니다", disconnect: true)
        }

        // Rate-limit strictly by remote IP (ignoring changing ephemeral port and attacker-supplied clientDeviceID)
        let rateKey = HostBindPolicy.extractRemoteIP(from: remoteKey)
        if let remaining = rateLimiter.lockoutRemainingSeconds(for: rateKey, now: nowDate) {
            let secs = Int(ceil(remaining))
            return .reject(reason: "보안 잠금 중입니다. \(secs)초 후 다시 시도하세요.", disconnect: true)
        }

        guard hello.clientNonce.count >= 16,
              let clientPubKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: hello.clientEphemeralPublicKey) else {
            return .reject(reason: "유효하지 않은 암호화 핸드셰이크 요청입니다.", disconnect: true)
        }

        let resolvedAuthKey: Data
        let pairingID: String?

        switch hello.authMode {
        case .pairing:
            guard let activePairing = pairingManager.peekActive(now: nowDate) else {
                return .reject(reason: "유효한 QR 페어링 세션이 없거나 2분이 만료되었습니다.", disconnect: true)
            }
            resolvedAuthKey = activePairing.keyData
            pairingID = activePairing.pairingID

        case .registered:
            let reg = lock.withLock { registeredDevice }
            guard let device = reg,
                  device.id == hello.clientDeviceID,
                  let keyData = device.authKeyData else {
                _ = rateLimiter.recordFailure(for: rateKey, now: nowDate)
                return .reject(reason: "등록되지 않았거나 등록 해제된 기기입니다. 맥북에서 QR 페어링을 다시 진행하세요.", disconnect: true)
            }
            resolvedAuthKey = keyData
            pairingID = nil
        }

        let serverPrivKey = Curve25519.KeyAgreement.PrivateKey()
        guard let sharedSecret = try? serverPrivKey.sharedSecretFromKeyAgreement(with: clientPubKey) else {
            return .reject(reason: "암호화 키 합의에 실패했습니다.", disconnect: true)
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
                connID: connID,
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
        let pending = lock.withLock { pendingHandshakes.removeValue(forKey: connID) }
        guard let pending else {
            return .reject(reason: "유효한 진행 중인 인증 세션이 없습니다.", disconnect: true)
        }

        guard E2EESession.constantTimeEqual(confirm.clientAuthTag, pending.expectedClientAuthTag) else {
            let locked = rateLimiter.recordFailure(for: pending.remoteKey, now: nowDate)
            let msg = locked != nil
                ? "인증 실패 누적으로 \(Int(locked!))초간 접속이 차단되었습니다."
                : "인증 키가 일치하지 않습니다."
            return .reject(reason: msg, disconnect: true)
        }

        // If this was a QR pairing attempt, atomically consume the single-use QR NOW so it can NEVER be reused!
        if pending.authMode == .pairing {
            guard pairingManager.consumeSingleUse(pairingID: pending.pairingID, now: nowDate) != nil else {
                return .reject(reason: "QR 코드가 이미 사용되었거나 2분 유효 시간이 만료되었습니다.", disconnect: true)
            }
        } else {
            // Re-verify registered device wasn't revoked between ClientHello and AuthConfirm
            let stillValid: Bool = lock.withLock {
                guard let reg = registeredDevice,
                      reg.id == pending.clientDeviceID,
                      let keyData = reg.authKeyData else { return false }
                return E2EESession.constantTimeEqual(keyData, pending.authKeyData)
            }
            guard stillValid else {
                return .reject(reason: "기기가 등록 해제되었습니다.", disconnect: true)
            }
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
            connID: pending.connID,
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
    ) -> SessionCommitResult {
        guard approved else {
            preAuthGuard.remove(verified.connID)
            return SessionCommitResult(
                activated: false,
                session: nil,
                previousTCPConnIDToClose: nil,
                updatedRegisteredDevice: nil,
                grantedDeviceKeyBase64URL: nil,
                rejectionReason: "맥북 호스트에서 기기 등록을 거절했습니다."
            )
        }

        let isStillLive = lock.withLock { liveTCPConnIDs.contains(verified.connID) }
        guard isStillLive else {
            preAuthGuard.remove(verified.connID)
            return SessionCommitResult(
                activated: false,
                session: nil,
                previousTCPConnIDToClose: nil,
                updatedRegisteredDevice: nil,
                grantedDeviceKeyBase64URL: nil,
                rejectionReason: "승인 전에 iPad 연결이 끊어져 등록이 취소되었습니다."
            )
        }

        rateLimiter.recordSuccess(for: verified.remoteKey)
        let session = E2EESession(role: .host, sharedSecret: verified.sharedSecret, transcriptSalt: verified.transcript)

        return lock.withLock {
            guard liveTCPConnIDs.contains(verified.connID) else {
                preAuthGuard.remove(verified.connID)
                return SessionCommitResult(
                    activated: false,
                    session: nil,
                    previousTCPConnIDToClose: nil,
                    updatedRegisteredDevice: nil,
                    grantedDeviceKeyBase64URL: nil,
                    rejectionReason: "승인 전에 iPad 연결이 끊어져 등록이 취소되었습니다."
                )
            }
            var grantedKey: String? = nil
            let updatedDevice: RegisteredDevice

            if verified.authMode == .pairing {
                // Issue a fresh 256-bit persistent device key (distinct from the burned single-use QR key!)
                // Registering a new device automatically replaces & revokes any previous device key (1 device max).
                let persistentKey = RegisteredDevice.generatePersistentKeyBase64URL()
                updatedDevice = RegisteredDevice(
                    id: verified.clientDeviceID,
                    name: verified.clientDeviceName,
                    authKeyBase64URL: persistentKey,
                    pairedAt: nowDate,
                    lastConnectedAt: nowDate
                )
                registeredDevice = updatedDevice
                grantedKey = persistentKey
            } else {
                guard var existing = registeredDevice, existing.id == verified.clientDeviceID else {
                    preAuthGuard.remove(verified.connID)
                    return SessionCommitResult(
                        activated: false,
                        session: nil,
                        previousTCPConnIDToClose: nil,
                        updatedRegisteredDevice: nil,
                        grantedDeviceKeyBase64URL: nil,
                        rejectionReason: "기기가 등록 해제되었습니다."
                    )
                }
                existing.lastConnectedAt = nowDate
                existing.name = verified.clientDeviceName
                registeredDevice = existing
                updatedDevice = existing
            }

            let prevTCP = (activeTCPConnID != verified.connID) ? activeTCPConnID : nil
            if let old = prevTCP {
                preAuthGuard.remove(old)
            }
            activeTCPConnID = verified.connID
            activeUDPConnID = nil
            activeE2EESession = session
            activeDeviceID = verified.clientDeviceID
            activeDeviceName = verified.clientDeviceName
            activePathKind = verified.pathKind
            preAuthGuard.markAuthenticated(verified.connID)

            return SessionCommitResult(
                activated: true,
                session: session,
                previousTCPConnIDToClose: prevTCP,
                updatedRegisteredDevice: updatedDevice,
                grantedDeviceKeyBase64URL: grantedKey,
                rejectionReason: nil
            )
        }
    }

    /// Decrypts a control packet ONLY if it arrived on the authenticated `activeTCPConnID`.
    public func decryptActiveControl(_ ciphertext: Data, from connID: ObjectIdentifier) -> Data? {
        let session = lock.withLock { () -> E2EESession? in
            guard activeTCPConnID == connID else { return nil }
            return activeE2EESession
        }
        return try? session?.decryptControl(ciphertext)
    }

    /// Decrypts a UDP datagram ONLY using the active authenticated E2EE session (unauthenticated UDP cannot hijack or alter the session).
    public func decryptActiveUDP(_ ciphertext: Data) -> (plaintext: Data, session: E2EESession)? {
        guard let session = lock.withLock({ activeE2EESession }),
              let plaintext = try? session.decryptMedia(ciphertext) else {
            return nil
        }
        return (plaintext, session)
    }

    /// Updates `activeUDPConnID` ONLY after a valid encrypted `.udpPathProbe` decrypted under `expectedSession`.
    public func bindVerifiedUDP(connectionID: ObjectIdentifier, pathKind: TransportPathKind, expectedSession: E2EESession) -> Bool {
        lock.withLock {
            guard activeE2EESession === expectedSession else { return false }
            activeUDPConnID = connectionID
            activePathKind = pathKind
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
            guard activeTCPConnID == connID else { return false }
            activeTCPConnID = nil
            activeUDPConnID = nil
            activeE2EESession = nil
            activeDeviceID = nil
            activeDeviceName = nil
            return true
        }
    }

    /// Clears the active session (e.g., manual disconnect, idle timeout, or server stop) while preserving `registeredDevice`.
    @discardableResult
    public func clearActiveSession() -> ObjectIdentifier? {
        lock.withLock {
            let prev = activeTCPConnID
            if let p = prev { preAuthGuard.remove(p) }
            activeTCPConnID = nil
            activeUDPConnID = nil
            activeE2EESession = nil
            activeDeviceID = nil
            activeDeviceName = nil
            return prev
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

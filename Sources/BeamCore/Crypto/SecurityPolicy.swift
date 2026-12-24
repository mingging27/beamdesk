import Foundation
import CryptoKit

/// The SINGLE registered personal iPad stored securely in macOS Keychain (1 device max; new pairing revokes old key).
public struct RegisteredDevice: Codable, Identifiable, Equatable, Sendable {
    public let id: String               // clientDeviceID (UUID)
    public var name: String             // e.g. "길동의 iPad Air" (received ONLY after E2EE verification)
    public let authKeyBase64URL: String // 256-bit CSPRNG persistent device key (base64url)
    public let pairedAt: Date
    public var lastConnectedAt: Date

    public init(
        id: String,
        name: String,
        authKeyBase64URL: String,
        pairedAt: Date = Date(),
        lastConnectedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.authKeyBase64URL = authKeyBase64URL
        self.pairedAt = pairedAt
        self.lastConnectedAt = lastConnectedAt
    }

    public var authKeyData: Data? {
        PairingKeyCodec.decode256BitKey(authKeyBase64URL)
    }

    public static func generatePersistentKeyBase64URL() -> String {
        PairingKeyCodec.generate256BitKey().base64URL
    }
}

/// Manages single-use 2-minute QR pairing sessions backed by OS CSPRNG 256-bit keys.
public final class PairingSessionManager: @unchecked Sendable {
    public struct ActivePairing: Equatable, Sendable {
        public let pairingID: String
        public let keyData: Data
        public let keyBase64URL: String
        public let createdAt: Date
        public let expiresAt: Date

        public func remainingSeconds(at now: Date) -> TimeInterval {
            max(0, expiresAt.timeIntervalSince(now))
        }
    }

    public static let defaultTTLSeconds: TimeInterval = 120.0 // Strictly 2 minutes

    private let lock = NSLock()
    private let ttlSeconds: TimeInterval
    private var active: ActivePairing? = nil

    public init(ttlSeconds: TimeInterval = PairingSessionManager.defaultTTLSeconds) {
        self.ttlSeconds = max(10.0, ttlSeconds)
    }

    /// Starts a fresh 2-minute single-use QR pairing session (invalidates any previous QR).
    @discardableResult
    public func beginPairing(now: Date = Date()) -> ActivePairing {
        let generated = PairingKeyCodec.generate256BitKey()
        let pid = PairingKeyCodec.encodeBase64URL(E2EESession.randomBytes(16))
        let session = ActivePairing(
            pairingID: pid,
            keyData: generated.raw,
            keyBase64URL: generated.base64URL,
            createdAt: now,
            expiresAt: now.addingTimeInterval(ttlSeconds)
        )
        lock.withLock {
            active = session
        }
        return session
    }

    /// Immediately cancels/wipes the active QR pairing session.
    public func cancelPairing() {
        lock.withLock {
            active = nil
        }
    }

    /// Peeks the active pairing session ONLY if it exists and has not expired (`now < expiresAt`).
    public func peekActive(now: Date = Date()) -> ActivePairing? {
        lock.withLock {
            guard let cur = active else { return nil }
            if now >= cur.expiresAt {
                active = nil
                return nil
            }
            return cur
        }
    }

    /// Atomically consumes and invalidates the single-use QR session (matching `pairingID` if specified).
    /// Subsequent attempts using the same QR are guaranteed to return `nil`.
    public func consumeSingleUse(pairingID: String? = nil, now: Date = Date()) -> ActivePairing? {
        lock.withLock {
            guard let cur = active else { return nil }
            if now >= cur.expiresAt {
                active = nil
                return nil
            }
            if let pid = pairingID, cur.pairingID != pid {
                return nil
            }
            active = nil
            return cur
        }
    }
}

/// Enforces pre-authentication resource limits on every unauthenticated TCP connection:
/// - Max 4 KB total received data before authentication completes
/// - Max 5 seconds timeout before authentication completes (paused ONLY after crypto verifies while awaiting local Mac approval click)
public final class PreAuthConnectionGuard: @unchecked Sendable {
    private struct Entry {
        let connectedAt: TimeInterval
        var bytesReceived: Int = 0
        var awaitingUserApproval: Bool = false
        var approvalStartedAt: TimeInterval? = nil
        var authenticated: Bool = false
    }

    public static let defaultApprovalTimeoutSeconds: TimeInterval = 60.0

    private let lock = NSLock()
    public let maxBytes: Int
    public let timeoutSeconds: TimeInterval
    public let approvalTimeoutSeconds: TimeInterval
    private var entries: [ObjectIdentifier: Entry] = [:]

    public init(
        maxBytes: Int = BeamWire.maxPreAuthTCPBytes,
        timeoutSeconds: TimeInterval = BeamWire.preAuthTimeoutSeconds,
        approvalTimeoutSeconds: TimeInterval = PreAuthConnectionGuard.defaultApprovalTimeoutSeconds
    ) {
        self.maxBytes = max(256, maxBytes)
        self.timeoutSeconds = max(1.0, timeoutSeconds)
        self.approvalTimeoutSeconds = max(5.0, approvalTimeoutSeconds)
    }

    public func register(connID: ObjectIdentifier, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            entries[connID] = Entry(connectedAt: now)
        }
    }

    /// Records incoming bytes on `connID`. Returns `true` if allowed, `false` if pre-auth 4 KB ceiling was exceeded (caller MUST disconnect `connID`).
    public func recordIncomingBytes(
        connID: ObjectIdentifier,
        byteCount: Int,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        lock.withLock {
            var entry = entries[connID] ?? Entry(connectedAt: now)
            if entry.authenticated {
                return true
            }
            if (now - entry.connectedAt) > timeoutSeconds && !entry.awaitingUserApproval {
                entries.removeValue(forKey: connID)
                return false
            }
            entry.bytesReceived += max(0, byteCount)
            if entry.bytesReceived > maxBytes {
                entries.removeValue(forKey: connID)
                return false
            }
            entries[connID] = entry
            return true
        }
    }

    public func isAuthenticated(_ connID: ObjectIdentifier) -> Bool {
        lock.withLock { entries[connID]?.authenticated ?? false }
    }

    /// Called after cryptographic `AuthConfirm` verifies and Host is displaying the local Mac approval prompt.
    public func markAwaitingUserApproval(_ connID: ObjectIdentifier, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            if entries[connID] != nil {
                entries[connID]?.awaitingUserApproval = true
                entries[connID]?.approvalStartedAt = now
            } else {
                entries[connID] = Entry(connectedAt: now, bytesReceived: 0, awaitingUserApproval: true, approvalStartedAt: now, authenticated: false)
            }
        }
    }

    public func markAuthenticated(_ connID: ObjectIdentifier) {
        lock.withLock {
            if entries[connID] != nil {
                entries[connID]?.authenticated = true
                entries[connID]?.awaitingUserApproval = false
                entries[connID]?.approvalStartedAt = nil
            } else {
                entries[connID] = Entry(connectedAt: 0, bytesReceived: 0, awaitingUserApproval: false, approvalStartedAt: nil, authenticated: true)
            }
        }
    }

    public func remove(_ connID: ObjectIdentifier) {
        lock.withLock {
            _ = entries.removeValue(forKey: connID)
        }
    }

    /// Returns all unauthenticated connections that exceeded either the 5s pre-auth deadline or the 60s approval deadline.
    public func drainExpiredConnections(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [ObjectIdentifier] {
        lock.withLock {
            var expired: [ObjectIdentifier] = []
            for (id, entry) in entries where !entry.authenticated {
                if entry.awaitingUserApproval {
                    let started = entry.approvalStartedAt ?? entry.connectedAt
                    if (now - started) >= approvalTimeoutSeconds {
                        expired.append(id)
                    }
                } else if (now - entry.connectedAt) >= timeoutSeconds {
                    expired.append(id)
                }
            }
            for id in expired {
                entries.removeValue(forKey: id)
            }
            return expired
        }
    }
}

/// Progressive brute-force rate limiter protecting Host authentication.
/// Keys strictly on normalized remote IP (5 failures -> 60s -> 5m -> 15m) and automatically prunes stale records.
public final class AuthRateLimiter: @unchecked Sendable {
    private struct AttemptRecord {
        var consecutiveFailures: Int = 0
        var lastFailureAt: Date
        var lockedUntil: Date?
    }

    private let lock = NSLock()
    private var records: [String: AttemptRecord] = [:]
    private let maxFailuresBeforeLock: Int
    private let staleTTLSeconds: TimeInterval

    public init(maxFailuresBeforeLock: Int = 5, staleTTLSeconds: TimeInterval = 3600.0) {
        self.maxFailuresBeforeLock = max(1, maxFailuresBeforeLock)
        self.staleTTLSeconds = max(60.0, staleTTLSeconds)
    }

    public var trackedEntryCount: Int {
        lock.withLock { records.count }
    }

    /// Returns remaining lockout seconds if blocked, or `nil` if allowed.
    public func lockoutRemainingSeconds(for key: String, now: Date = Date()) -> TimeInterval? {
        let ipKey = HostBindPolicy.extractRemoteIP(from: key)
        return lock.withLock {
            pruneStaleLocked(now: now)
            guard let record = records[ipKey], let until = record.lockedUntil else { return nil }
            let remaining = until.timeIntervalSince(now)
            return remaining > 0 ? remaining : nil
        }
    }

    /// Records a failed authentication attempt and returns the new lockout duration if triggered.
    @discardableResult
    public func recordFailure(for key: String, now: Date = Date()) -> TimeInterval? {
        let ipKey = HostBindPolicy.extractRemoteIP(from: key)
        return lock.withLock {
            pruneStaleLocked(now: now)
            var record = records[ipKey] ?? AttemptRecord(consecutiveFailures: 0, lastFailureAt: now, lockedUntil: nil)
            record.consecutiveFailures += 1
            record.lastFailureAt = now
            if record.consecutiveFailures >= maxFailuresBeforeLock {
                let tier = record.consecutiveFailures - maxFailuresBeforeLock
                let duration: TimeInterval
                switch tier {
                case 0: duration = 60        // 1 minute
                case 1: duration = 300       // 5 minutes
                default: duration = 900      // 15 minutes
                }
                record.lockedUntil = now.addingTimeInterval(duration)
                records[ipKey] = record
                return duration
            }
            records[ipKey] = record
            return nil
        }
    }

    public func recordSuccess(for key: String) {
        let ipKey = HostBindPolicy.extractRemoteIP(from: key)
        lock.withLock {
            _ = records.removeValue(forKey: ipKey)
        }
    }

    public func resetAll() {
        lock.withLock {
            records.removeAll()
        }
    }

    private func pruneStaleLocked(now: Date) {
        records = records.filter { _, record in
            if let until = record.lockedUntil, until > now {
                return true
            }
            let referenceDate = record.lockedUntil ?? record.lastFailureAt
            return now.timeIntervalSince(referenceDate) < staleTTLSeconds
        }
    }
}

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

/// Shared iPad-side Step 5 mutual-auth handshake verifier (used directly by `ClientSession` & fake-host attack tests).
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
            // CRITICAL (Spec 8.9): NEVER delete stored key on auth failure!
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

/// Result of an atomic update-first Keychain upsert (`SecItemUpdate`, then `SecItemAdd` ONLY on `errSecItemNotFound`).
public enum KeychainUpsertResult: Equatable, Sendable {
    case updated
    case added
    case failed(statusCode: Int32)

    public var succeeded: Bool {
        switch self {
        case .updated, .added: return true
        case .failed: return false
        }
    }

    public var errorCode: Int32? {
        if case let .failed(code) = self { return code }
        return nil
    }
}

/// Update-first Keychain persistence helper: avoids deleting existing credentials before saving and reports OSStatus errors without leaking key bytes.
public enum KeychainUpsertPolicy {
    public static let successStatus: Int32 = 0           // errSecSuccess
    public static let itemNotFoundStatus: Int32 = -25300 // errSecItemNotFound

    public static func upsert(
        update: () -> Int32,
        add: () -> Int32
    ) -> KeychainUpsertResult {
        let updateStatus = update()
        if updateStatus == successStatus {
            return .updated
        }
        if updateStatus == itemNotFoundStatus {
            let addStatus = add()
            return addStatus == successStatus ? .added : .failed(statusCode: addStatus)
        }
        return .failed(statusCode: updateStatus)
    }

    public static func userFacingSaveError(statusCode: Int32) -> String {
        "Keychain에 접속 키를 저장하지 못했습니다 (오류 코드: \(statusCode)). 다음 실행 시 다시 페어링이 필요할 수 있습니다."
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

/// Shared client-side secure handshake & pre-auth send gate used by both iPad `ClientSession` and Step 5 attack tests ([B]#6, #7).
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
    public var isAuthenticated: Bool { lock.withLock { phase == .authenticated && e2eeSession != nil } }
    public var isAutoReconnectSuppressed: Bool { lock.withLock { autoReconnectSuppressed } }
    public var lastKeySaveError: String? { lock.withLock { keySaveErrorMessage } }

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

    /// Resets transient handshake/session state WITHOUT touching `keyStore`.
    public func reset() {
        lock.withLock {
            phase = .idle
            e2eeSession = nil
        }
        authCoordinator.reset()
    }

    private func abortKeepingStoredKey(reason: String) -> ServerHelloAction {
        // CRITICAL ([B]#6, Spec 8.9):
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

/// iPad local-unlock policy protecting the Keychain-stored 256-bit key against lost-device access (Spec 8.8):
/// - Fresh app launch: requires Touch ID / iPad passcode.
/// - Backgrounded >= 10 minutes (600s): locks and requires Touch ID / passcode again on return.
/// - Short network disconnect auto-reconnect (or < 10 min background): stays unlocked without re-prompting.
public final class BiometricUnlockPolicy: @unchecked Sendable {
    public enum ClockSource: Equatable, Sendable {
        /// Swift ContinuousClock (advances monotonically even while iPad sleeps).
        case continuousClock
        /// Custom injected clock closure for deterministic tests.
        case injected
    }

    public static let defaultReauthBackgroundSeconds: TimeInterval = 600.0 // 10 minutes
    private static let continuousEpoch = ContinuousClock.now

    public static func defaultContinuousTime() -> TimeInterval {
        let elapsed = continuousEpoch.duration(to: ContinuousClock.now)
        return TimeInterval(elapsed.components.seconds) + TimeInterval(elapsed.components.attoseconds) / 1e18
    }

    private let lock = NSLock()
    public let reauthAfterBackgroundSeconds: TimeInterval
    public let clockSource: ClockSource
    private let nowProvider: @Sendable () -> TimeInterval
    private var unlocked: Bool = false
    private var backgroundedAt: TimeInterval? = nil

    public init(
        reauthAfterBackgroundSeconds: TimeInterval = BiometricUnlockPolicy.defaultReauthBackgroundSeconds,
        nowProvider: (@Sendable () -> TimeInterval)? = nil
    ) {
        self.reauthAfterBackgroundSeconds = max(10.0, reauthAfterBackgroundSeconds)
        if let nowProvider {
            self.clockSource = .injected
            self.nowProvider = nowProvider
        } else {
            self.clockSource = .continuousClock
            self.nowProvider = { BiometricUnlockPolicy.defaultContinuousTime() }
        }
    }

    public var isUnlocked: Bool {
        lock.withLock { unlocked }
    }

    public func requiresAuthentication(now: TimeInterval? = nil) -> Bool {
        let t = now ?? nowProvider()
        return lock.withLock {
            if !unlocked { return true }
            if let bgAt = backgroundedAt, (t - bgAt) >= reauthAfterBackgroundSeconds {
                unlocked = false
                backgroundedAt = nil
                return true
            }
            return false
        }
    }

    public func markUnlocked() {
        lock.withLock {
            unlocked = true
            backgroundedAt = nil
        }
    }

    public func lockNow() {
        lock.withLock {
            unlocked = false
            backgroundedAt = nil
        }
    }

    public func didEnterBackground(at now: TimeInterval? = nil) {
        let t = now ?? nowProvider()
        lock.withLock {
            if backgroundedAt == nil {
                backgroundedAt = t
            }
        }
    }

    /// Called when app returns to foreground. Returns `true` if the absence exceeded 10 minutes and keys were locked/wiped.
    @discardableResult
    public func didReturnToForeground(at now: TimeInterval? = nil) -> Bool {
        let t = now ?? nowProvider()
        return lock.withLock {
            guard let bgAt = backgroundedAt else { return false }
            backgroundedAt = nil
            if (t - bgAt) >= reauthAfterBackgroundSeconds {
                unlocked = false
                return true
            }
            return false
        }
    }
}

/// Filters password-manager sensitive/concealed macOS pasteboard items from Mac -> iPad clipboard sync (Spec 8.7).
public enum ClipboardPrivacyFilter {
    /// Standard macOS password manager & transient pasteboard UTIs / markers (nspasteboard.org convention).
    public static let excludedTypeIdentifiers: Set<String> = [
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType",
        "com.agilebits.onepassword",
        "de.petermaurer.TransientPasteboardType",
        "com.typeit4me.clipping",
        "Pasteboard generator type"
    ]

    public static func shouldExcludeFromSync(pasteboardTypeIdentifiers: [String]) -> Bool {
        for raw in pasteboardTypeIdentifiers {
            if excludedTypeIdentifiers.contains(raw) {
                return true
            }
            let lower = raw.lowercased()
            if lower.contains("concealed") || lower.contains("onepassword") || lower.contains("transienttype") {
                return true
            }
        }
        return false
    }
}

/// Tracks Mac-side idle time and triggers automatic disconnect after configurable inactivity (default 30 minutes, Spec 8.12).
public final class IdleDisconnectTracker: @unchecked Sendable {
    public static let defaultTimeoutMinutes: Int = 30

    private let lock = NSLock()
    private var enabled: Bool
    private var timeoutMinutes: Int
    private var isConnected: Bool = false
    private var lastActivityAt: TimeInterval = 0

    public init(enabled: Bool = true, timeoutMinutes: Int = IdleDisconnectTracker.defaultTimeoutMinutes) {
        self.enabled = enabled
        self.timeoutMinutes = max(1, timeoutMinutes)
    }

    public func updatePolicy(enabled: Bool, timeoutMinutes: Int) {
        lock.withLock {
            self.enabled = enabled
            self.timeoutMinutes = max(1, timeoutMinutes)
        }
    }

    public var currentPolicy: (enabled: Bool, timeoutMinutes: Int) {
        lock.withLock { (enabled, timeoutMinutes) }
    }

    public func onSessionConnected(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            isConnected = true
            lastActivityAt = now
        }
    }

    public func onUserInput(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            if isConnected {
                lastActivityAt = max(lastActivityAt, now)
            }
        }
    }

    public func onSessionDisconnected() {
        lock.withLock {
            isConnected = false
            lastActivityAt = 0
        }
    }

    public func shouldDisconnect(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.withLock {
            guard enabled, isConnected else { return false }
            return (now - lastActivityAt) >= TimeInterval(timeoutMinutes * 60)
        }
    }
}

/// Cleans up legacy Step 1–4 PIN, device token, and `trustedDevices` entries from UserDefaults ([B]#1).
public enum LegacyCredentialCleaner {
    public static let legacyMacUserDefaultsKeys: [String] = [
        "beamdesk.host.pin",
        "beamdesk.host.trustedDevices",
        "beamdesk.host.deviceToken",
        "beamdesk.host.authToken",
        "beamdesk.host.requireApproval"
    ]

    public static func purgeMacLegacyDefaults(_ defaults: UserDefaults = .standard) {
        for key in legacyMacUserDefaultsKeys {
            defaults.removeObject(forKey: key)
        }
    }
}

/// Cryptographic helper for echo-free clipboard synchronization.
public enum ClipboardSyncHelper {
    public static func contentHash(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

/// Coordinates QR pairing lifecycle with server start/restart so QR keys are never invalidated by an async start().
public enum HostPairingLifecycle {
    public enum StartResult: Equatable, Sendable {
        case started(PairingSessionManager.ActivePairing)
        case failed(String)
    }

    public static let networkChangedNotice = "네트워크가 바뀌었습니다. 다시 페어링하세요"

    public static func startPairing(
        isServerRunning: () -> Bool,
        startServer: () async throws -> Void,
        beginPairing: () -> PairingSessionManager.ActivePairing
    ) async -> StartResult {
        if !isServerRunning() {
            do {
                try await startServer()
            } catch {
                return .failed(error.localizedDescription)
            }
            guard isServerRunning() else {
                return .failed("호스트 서버를 시작하지 못했습니다.")
            }
        }
        return .started(beginPairing())
    }

    public static func invalidatePairingOnServerRestart(
        hadActivePairing: Bool,
        cancelPairing: () -> Void
    ) -> String? {
        guard hadActivePairing else { return nil }
        cancelPairing()
        return networkChangedNotice
    }
}

/// Runs async termination cleanup (releasing pressed inputs + stopping server) bounded by a strict wall-clock deadline.
public enum GracefulShutdownCoordinator {
    public static let defaultTimeoutSeconds: TimeInterval = 2.0

    /// Returns `true` if `work` finished before `timeoutSeconds`, or `false` if the timeout fired first.
    public static func run(
        timeoutSeconds: TimeInterval = defaultTimeoutSeconds,
        work: @escaping @Sendable () async -> Void
    ) async -> Bool {
        let clampedTimeout = max(0.05, timeoutSeconds)
        return await withCheckedContinuation { continuation in
            final class OnceGate: @unchecked Sendable {
                private let lock = NSLock()
                private var cont: CheckedContinuation<Bool, Never>?
                init(_ c: CheckedContinuation<Bool, Never>) { self.cont = c }
                func resume(_ completed: Bool) {
                    let c = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                        let out = cont
                        cont = nil
                        return out
                    }
                    c?.resume(returning: completed)
                }
            }
            let gate = OnceGate(continuation)
            let workTask = Task {
                await work()
                gate.resume(true)
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + clampedTimeout) {
                workTask.cancel()
                gate.resume(false)
            }
        }
    }
}

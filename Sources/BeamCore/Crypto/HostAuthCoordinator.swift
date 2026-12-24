import Foundation

/// Decides who may use the Mac: whoever has the key of the one registered iPad, or the key from the QR code on the Mac's screen
/// and a click on the Mac.
///
/// - A login changes nothing about the active session until it is complete.
/// - `NoiseHandshake` proves on both sides who has the key, and that nobody repeats an old login.
/// - The key from a QR code works once and for two minutes. The iPad gets another one for later.
public final class HostAuthCoordinator: @unchecked Sendable {
    /// Which of the Mac's keys somebody used.
    enum LoginKey: Equatable, Sendable {
        case registered(RegisteredDevice)
        case pairing(id: String)
    }

    /// Somebody who has proved to have the key.
    public struct VerifiedPendingSession: Sendable {
        public let connID: ObjectIdentifier
        public let pathKind: TransportPathKind
        public let clientDeviceName: String
        let clientDeviceID: String
        public let address: String
        let key: LoginKey
        public let session: E2EESession
        /// The iPad shows the same one while it is pairing.
        public let pairingNumber: String
    }

    /// Whoever is rejected is told why and disconnected.
    public enum ClientHelloOutcome: Sendable {
        case sendServerHello(Data)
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
        let deviceName: String
        let address: String
    }

    /// Between the two messages of the iPad.
    private struct PendingLogin {
        let pathKind: TransportPathKind
        let address: String
        let key: LoginKey
        let session: E2EESession
        /// To what the iPad will say about itself.
        let commitment: Data
    }

    private let lock = NSLock()
    public let pairingManager: PairingSessionManager
    let preAuthGuard: PreAuthConnectionGuard
    let rateLimiter: AuthRateLimiter

    private var registeredDevice: RegisteredDevice?
    private var pendingLogins: [ObjectIdentifier: PendingLogin] = [:]
    private var liveTCPConnIDs: Set<ObjectIdentifier> = []
    private var active: ActiveSession?
    private var noReconnectBefore: Date?

    public init(
        registeredDevice: RegisteredDevice? = nil,
        pairingManager: PairingSessionManager = PairingSessionManager(),
        preAuthGuard: PreAuthConnectionGuard = PreAuthConnectionGuard(),
        rateLimiter: AuthRateLimiter = AuthRateLimiter(maxFailuresBeforeLock: 5)
    ) {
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

    /// Where a control message goes and which session it belongs to. They change together, so ask for both at once.
    public var activeControl: (session: E2EESession, connID: ObjectIdentifier)? {
        lock.withLock { active.map { ($0.e2ee, $0.tcpConnID) } }
    }

    /// Revokes the registered device immediately and returns any active TCP connection ID that must be disconnected.
    @discardableResult
    public func revokeRegisteredDevice() -> ObjectIdentifier? {
        lock.withLock {
            registeredDevice = nil
            pendingLogins.removeAll()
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
                _ = pendingLogins.removeValue(forKey: connID)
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
                    pendingLogins.removeValue(forKey: id)
                    liveTCPConnIDs.remove(id)
                }
            }
        }
        return expired
    }

    /// The first message of a login. Whoever does not have a key learns nothing but that.
    public func handleClientHello(
        _ hello: Data,
        pathKind: TransportPathKind,
        remoteKey: String,
        connID: ObjectIdentifier,
        nowDate: Date = Date()
    ) -> ClientHelloOutcome {
        // Without the port, which is another one every time.
        let address = HostBindPolicy.extractRemoteIP(from: remoteKey)
        if let remaining = rateLimiter.lockoutRemainingSeconds(for: address, now: nowDate) {
            return .reject(.tooManyAttempts(retryAfter: Int(ceil(remaining))))
        }
        for (key, secret) in acceptedKeys(at: nowDate) {
            var handshake = NoiseHandshake(presharedKey: secret)
            guard let (answer, session, commitment) = try? handshake.answer(hello) else { continue }
            if case let .pairing(id) = key, !pairingManager.countLogin(pairingID: id) { return .reject(.unknownKey) }
            return lock.withLock {
                if case .registered = key, let noReconnectBefore, nowDate < noReconnectBefore { return .reject(.endedOnMac) }
                liveTCPConnIDs.insert(connID)
                pendingLogins[connID] = PendingLogin(pathKind: pathKind, address: address, key: key, session: session, commitment: commitment)
                return .sendServerHello(answer)
            }
        }
        return .reject(refusalOfUnknownKey(from: address, at: nowDate))
    }

    private func acceptedKeys(at now: Date) -> [(key: LoginKey, secret: Data)] {
        var keys: [(LoginKey, Data)] = []
        if let device = currentRegisteredDevice, let secret = device.authKeyData { keys.append((.registered(device), secret)) }
        if let pairing = pairingManager.peekActive(now: now) { keys.append((.pairing(id: pairing.pairingID), pairing.keyData)) }
        return keys
    }

    private func refusalOfUnknownKey(from address: String, at now: Date) -> LoginRefusal {
        rateLimiter.recordFailure(for: address, now: now).map { .tooManyAttempts(retryAfter: Int($0)) } ?? .unknownKey
    }

    /// The second message, with which the iPad proves that it understood the Mac's answer and introduces itself. Somebody who
    /// only repeats the first message of an old login gets no further than this.
    public func verifyAuthConfirm(
        _ confirm: Data,
        connID: ObjectIdentifier,
        nowDate: Date = Date(),
        nowUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> AuthConfirmOutcome {
        guard let pending = lock.withLock({ pendingLogins.removeValue(forKey: connID) }) else { return .reject(.failed) }
        guard let introduction = try? pending.session.decryptControl(confirm),
              DeviceIntroduction.commitment(to: introduction) == pending.commitment,
              let device = try? JSONDecoder().decode(DeviceIntroduction.self, from: introduction) else {
            return .reject(refusalOfUnknownKey(from: pending.address, at: nowDate))
        }
        let verified = VerifiedPendingSession(
            connID: connID,
            pathKind: pending.pathKind,
            clientDeviceName: device.displayName,
            clientDeviceID: device.id,
            address: pending.address,
            key: pending.key,
            session: pending.session,
            pairingNumber: pending.session.pairingNumber(with: introduction)
        )
        switch pending.key {
        case .registered:
            return .readyToCommit(verified)
        case let .pairing(id):
            // From now on nobody else can use the QR code, whatever is clicked on the Mac.
            guard pairingManager.consumeSingleUse(pairingID: id, now: nowDate) != nil else { return .reject(.unknownKey) }
            preAuthGuard.markAwaitingUserApproval(connID, now: nowUptime)
            return .requiresManualApproval(verified)
        }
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

        let outcome = lock.withLock { () -> CommitOutcome in
            guard liveTCPConnIDs.contains(verified.connID) else {
                return reject(.failed)
            }
            let device: RegisteredDevice
            var grantedKey: String?
            switch verified.key {
            case .pairing:
                // A new key, because the one from the QR code was on a screen. It replaces the one of the last iPad.
                let persistentKey = RegisteredDevice.generatePersistentKeyBase64URL()
                device = RegisteredDevice(
                    id: verified.clientDeviceID,
                    name: verified.clientDeviceName,
                    authKeyBase64URL: persistentKey,
                    pairedAt: nowDate,
                    lastConnectedAt: nowDate
                )
                grantedKey = persistentKey
            case let .registered(used):
                // It may have been revoked or replaced since the login began.
                guard var existing = registeredDevice, existing.authKeyBase64URL == used.authKeyBase64URL else { return reject(.unknownKey) }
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
                e2ee: verified.session,
                deviceName: verified.clientDeviceName,
                address: verified.address
            )
            return .activated(ActivatedSession(
                session: verified.session,
                registeredDevice: device,
                grantedDeviceKeyBase64URL: grantedKey,
                previousTCPConnIDToClose: previous
            ))
        }
        if case .activated = outcome { rateLimiter.recordSuccess(for: verified.address) }
        return outcome
    }

    /// - Returns: `nil` when `connID` is not the connection of the active session.
    /// - Throws: when this is not the next message of the iPad. Nothing that follows could be read either.
    public func decryptActiveControl(_ ciphertext: Data, from connID: ObjectIdentifier) throws -> (plaintext: Data, session: E2EESession)? {
        guard let active = activeControl, active.connID == connID else { return nil }
        return (try active.session.decryptControl(ciphertext), active.session)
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
            pendingLogins.removeValue(forKey: connID)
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

    /// Call when somebody at the Mac ends the session. For ten seconds the iPad may not come back by itself.
    public func recordManualHostDisconnect(nowDate: Date = Date()) {
        lock.withLock { noReconnectBefore = nowDate.addingTimeInterval(10) }
    }
}

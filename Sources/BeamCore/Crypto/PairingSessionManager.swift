import Foundation

/// The SINGLE registered personal iPad stored securely in macOS Keychain (1 device max; new pairing revokes old key).
public struct RegisteredDevice: Codable, Identifiable, Equatable, Sendable {
    public let id: String               // clientDeviceID (UUID)
    public var name: String             // e.g. "길동의 iPad Air" (received ONLY after E2EE verification)
    let authKeyBase64URL: String // 256-bit CSPRNG persistent device key (base64url)
    let pairedAt: Date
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

    static func generatePersistentKeyBase64URL() -> String {
        PairingKeyCodec.generate256BitKey().base64URL
    }
}

/// Manages single-use 2-minute QR pairing sessions backed by OS CSPRNG 256-bit keys.
public final class PairingSessionManager: @unchecked Sendable {
    public struct ActivePairing: Equatable, Sendable {
        let pairingID: String
        let keyData: Data
        public let keyBase64URL: String
        let createdAt: Date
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
    func peekActive(now: Date = Date()) -> ActivePairing? {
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
    func consumeSingleUse(pairingID: String? = nil, now: Date = Date()) -> ActivePairing? {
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

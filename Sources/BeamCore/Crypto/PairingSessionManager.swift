import Foundation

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

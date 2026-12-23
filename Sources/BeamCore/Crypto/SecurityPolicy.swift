import Foundation
import CryptoKit

/// Represents an approved iPad client with a unique 256-bit persistent device token.
/// Allows 1-tap seamless reconnection without re-entering PIN, while supporting instant per-device revocation.
public struct TrustedDevice: Codable, Identifiable, Equatable, Sendable {
    public let id: String          // clientDeviceID (UUID)
    public var name: String        // e.g. "길동의 iPad Pro"
    public let authToken: String   // 256-bit base64url secret issued by Host after initial PIN approval
    public let pairedAt: Date
    public var lastConnectedAt: Date

    public init(id: String, name: String, authToken: String, pairedAt: Date = Date(), lastConnectedAt: Date = Date()) {
        self.id = id
        self.name = name
        self.authToken = authToken
        self.pairedAt = pairedAt
        self.lastConnectedAt = lastConnectedAt
    }

    public static func generateAuthToken() -> String {
        let bytes = E2EESession.randomBytes(32)
        return bytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Progressive brute-force rate limiter protecting Host PIN authentication over the Internet.
/// Blocks repeated invalid attempts from the same endpoint/device (5 failures -> 60s -> 5m -> 15m).
public final class AuthRateLimiter: @unchecked Sendable {
    private struct AttemptRecord {
        var consecutiveFailures: Int = 0
        var lockedUntil: Date?
    }

    private let lock = NSLock()
    private var records: [String: AttemptRecord] = [:]
    private let maxFailuresBeforeLock: Int

    public init(maxFailuresBeforeLock: Int = 5) {
        self.maxFailuresBeforeLock = max(1, maxFailuresBeforeLock)
    }

    /// Returns remaining lockout seconds if blocked, or `nil` if allowed.
    public func lockoutRemainingSeconds(for key: String, now: Date = Date()) -> TimeInterval? {
        lock.withLock {
            guard let record = records[key], let until = record.lockedUntil else { return nil }
            let remaining = until.timeIntervalSince(now)
            return remaining > 0 ? remaining : nil
        }
    }

    /// Records a failed authentication attempt and returns the new lockout duration if triggered.
    @discardableResult
    public func recordFailure(for key: String, now: Date = Date()) -> TimeInterval? {
        lock.withLock {
            var record = records[key] ?? AttemptRecord()
            record.consecutiveFailures += 1
            if record.consecutiveFailures >= maxFailuresBeforeLock {
                let tier = record.consecutiveFailures - maxFailuresBeforeLock
                let duration: TimeInterval
                switch tier {
                case 0: duration = 60        // 1 minute
                case 1: duration = 300       // 5 minutes
                default: duration = 900      // 15 minutes
                }
                record.lockedUntil = now.addingTimeInterval(duration)
                records[key] = record
                return duration
            }
            records[key] = record
            return nil
        }
    }

    public func recordSuccess(for key: String) {
        lock.withLock {
            _ = records.removeValue(forKey: key)
        }
    }

    public func resetAll() {
        lock.withLock {
            records.removeAll()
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

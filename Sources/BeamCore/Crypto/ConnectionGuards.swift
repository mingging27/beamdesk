import Foundation

/// Keeps TCP connections that have not logged in small, short and few, so that nobody without the key can use the Mac up:
/// - at most 4 KB of data
/// - at most 5 seconds until the login, or 60 while the person at the Mac has to approve the iPad
/// - at most 4 connections from one address and 16 altogether
public final class PreAuthConnectionGuard: @unchecked Sendable {
    private enum State: Equatable {
        case stranger
        /// It has proved to know the key of the QR code.
        case awaitingApproval(since: TimeInterval)
        case authenticated
    }

    private struct Entry {
        let address: String
        let connectedAt: TimeInterval
        var bytesReceived = 0
        var state = State.stranger
    }

    public static let defaultApprovalTimeoutSeconds: TimeInterval = 60.0
    private static let mostStrangers = 16
    private static let mostStrangersPerAddress = 4

    private let lock = NSLock()
    let maxBytes: Int
    let timeoutSeconds: TimeInterval
    let approvalTimeoutSeconds: TimeInterval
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

    var strangerCount: Int { lock.withLock { strangersLocked.count } }

    /// - Returns: the connection that has to be closed when there are too many: the oldest one of whoever has the most.
    @discardableResult
    func register(
        connID: ObjectIdentifier,
        from address: String,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> ObjectIdentifier? {
        lock.withLock {
            entries[connID] = Entry(address: address, connectedAt: now)
            let strangers = strangersLocked
            let countByAddress = Dictionary(grouping: strangers.values, by: \.address).mapValues(\.count)
            guard strangers.count > Self.mostStrangers || countByAddress[address, default: 0] > Self.mostStrangersPerAddress else { return nil }
            let mostFromOne = countByAddress.values.max()
            let oldest = strangers
                .filter { $0.key != connID && countByAddress[$0.value.address] == mostFromOne }
                .min { $0.value.connectedAt < $1.value.connectedAt }?.key
            if let oldest { entries.removeValue(forKey: oldest) }
            return oldest
        }
    }

    private var strangersLocked: [ObjectIdentifier: Entry] { entries.filter { $0.value.state == .stranger } }

    /// Records incoming bytes on `connID`. Returns `true` if allowed, `false` if pre-auth 4 KB ceiling was exceeded (caller MUST disconnect `connID`).
    func recordIncomingBytes(
        connID: ObjectIdentifier,
        byteCount: Int,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        lock.withLock {
            var entry = entries[connID] ?? Entry(address: "", connectedAt: now)
            if entry.state == .authenticated { return true }
            entry.bytesReceived += max(0, byteCount)
            let isTooLate = entry.state == .stranger && now - entry.connectedAt > timeoutSeconds
            guard !isTooLate, entry.bytesReceived <= maxBytes else {
                entries.removeValue(forKey: connID)
                return false
            }
            entries[connID] = entry
            return true
        }
    }

    /// Called after cryptographic `AuthConfirm` verifies and Host is displaying the local Mac approval prompt.
    func markAwaitingUserApproval(_ connID: ObjectIdentifier, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock { entries[connID, default: Entry(address: "", connectedAt: now)].state = .awaitingApproval(since: now) }
    }

    func markAuthenticated(_ connID: ObjectIdentifier) {
        lock.withLock { entries[connID, default: Entry(address: "", connectedAt: 0)].state = .authenticated }
    }

    func remove(_ connID: ObjectIdentifier) {
        lock.withLock {
            _ = entries.removeValue(forKey: connID)
        }
    }

    /// Returns all unauthenticated connections that exceeded either the 5s pre-auth deadline or the 60s approval deadline.
    func drainExpiredConnections(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [ObjectIdentifier] {
        lock.withLock {
            let expired = entries.filter { _, entry in
                switch entry.state {
                case .stranger: return now - entry.connectedAt >= timeoutSeconds
                case let .awaitingApproval(since): return now - since >= approvalTimeoutSeconds
                case .authenticated: return false
                }
            }.map(\.key)
            expired.forEach { entries.removeValue(forKey: $0) }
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

    var trackedEntryCount: Int {
        lock.withLock { records.count }
    }

    /// Returns remaining lockout seconds if blocked, or `nil` if allowed.
    func lockoutRemainingSeconds(for key: String, now: Date = Date()) -> TimeInterval? {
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
    func recordFailure(for key: String, now: Date = Date()) -> TimeInterval? {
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

    func recordSuccess(for key: String) {
        let ipKey = HostBindPolicy.extractRemoteIP(from: key)
        lock.withLock {
            _ = records.removeValue(forKey: ipKey)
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

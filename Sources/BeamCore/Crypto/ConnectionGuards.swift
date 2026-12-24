import Foundation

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

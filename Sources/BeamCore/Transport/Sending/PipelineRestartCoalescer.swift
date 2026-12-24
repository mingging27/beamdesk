import Foundation

/// Single-flight pipeline restart coalescer: ensures only one capture restart executes at a time,
/// coalescing overlapping restart requests so only the most recent configuration runs next.
public final class PipelineRestartCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var isRunning: Bool = false
    private var hasPending: Bool = false

    public init() {}

    /// Returns `true` if caller should enter the restart loop; returns `false` if a restart is already running (coalesced).
    public func requestRestart() -> Bool {
        lock.withLock {
            if isRunning {
                hasPending = true
                return false
            }
            isRunning = true
            hasPending = false
            return true
        }
    }

    /// Called at the end of one restart pass. Returns `true` if another coalesced restart was requested during the pass;
    /// otherwise marks idle and returns `false`.
    public func finishPassAndShouldRepeat() -> Bool {
        lock.withLock {
            if hasPending {
                hasPending = false
                return true
            }
            isRunning = false
            return false
        }
    }

    /// Cancels any queued follow-up restart WITHOUT clearing `isRunning` so an actively executing restart
    /// can NEVER overlap with a newly started restart (`isRunning` is cleared ONLY when `finishPassAndShouldRepeat()` exits).
    public func cancelPending() {
        lock.withLock {
            hasPending = false
        }
    }

    /// Safe alias for `cancelPending()` — never clears `isRunning` while a pass is still executing.
    public func reset() {
        cancelPending()
    }

    public var isCurrentlyRunning: Bool {
        lock.withLock { isRunning }
    }
}

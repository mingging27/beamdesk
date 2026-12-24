import Foundation

/// Runs async termination cleanup (releasing pressed inputs + stopping server) bounded by a strict wall-clock deadline.
public enum GracefulShutdownCoordinator {
    public static let defaultTimeoutSeconds: TimeInterval = 2.0

    /// Returns `true` if `work` finished before `timeoutSeconds`, or `false` if the timeout fired first.
    public static func run(
        timeoutSeconds: TimeInterval = defaultTimeoutSeconds,
        work: @escaping @Sendable () async -> Void
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            let finished = OnceContinuation(continuation)
            let workTask = Task {
                await work()
                finished.resume(returning: true)
            }
            // Not a Task: the cleanup may keep every task thread busy, and the deadline must hold even then.
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds) {
                workTask.cancel()
                finished.resume(returning: false)
            }
        }
    }
}

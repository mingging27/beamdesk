import Foundation

/// Lets several callers answer the same continuation, for example a reply and its timeout. The first answer counts and
/// the rest are ignored.
public final class OnceContinuation<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    public init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = continuation
    }

    public func resume(returning value: Value) {
        let waiting = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: value)
    }
}

import Foundation

/// Runs `work` on the main queue, in the order in which the calls were made. Separate `Task`s do not promise that.
public func onMainQueue(_ work: @escaping @MainActor @Sendable () -> Void) {
    DispatchQueue.main.async {
        MainActor.assumeIsolated(work)
    }
}

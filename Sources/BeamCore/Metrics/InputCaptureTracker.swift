import Foundation

/// Finds out on the Mac which clicks and keys changed the screen, so that only those count for the measured delay.
///
/// Looks at the screen capture alone. However long the picture then takes to the iPad, the input still counts.
public final class InputCaptureTracker: @unchecked Sendable {
    public struct CaptureResolution: Equatable, Sendable {
        public let ackedInputID: UInt32
        public let capturedInputIDs: [UInt32]
    }

    private struct PendingInput {
        let inputID: UInt32
        let injectedAt: TimeInterval
    }

    private static let mostPending = 128

    private let lock = NSLock()
    private let noChangeTimeoutSeconds: TimeInterval
    private var pending: [PendingInput] = []
    /// Of inputs that a frame has captured, until somebody asks.
    private var injectionTimes: [UInt32: TimeInterval] = [:]

    public init(noChangeTimeoutSeconds: TimeInterval = 1.5) {
        self.noChangeTimeoutSeconds = noChangeTimeoutSeconds
    }

    public func reset() {
        lock.withLock {
            pending.removeAll()
            injectionTimes.removeAll()
        }
    }

    public func recordInjectedInput(inputID: UInt32, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard inputID != 0 else { return }
        lock.withLock {
            pending.append(PendingInput(inputID: inputID, injectedAt: now))
            pending = pending.suffix(Self.mostPending)
        }
    }

    /// When the input was carried out, on the Mac's clock. Known once a frame has captured it, and only told once.
    public func takeInjectionTime(of inputID: UInt32) -> TimeInterval? {
        lock.withLock { injectionTimes.removeValue(forKey: inputID) }
    }

    /// Called when Mac captures a new valid screen frame.
    /// Any input injected within the last 1.5s is resolved as captured into this frame.
    public func onFrameCaptured(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> (
        resolution: CaptureResolution,
        expiredNoChangeIDs: [UInt32]
    ) {
        lock.withLock {
            let captured = pending.filter { now - $0.injectedAt <= noChangeTimeoutSeconds }
            let expired = pending.filter { now - $0.injectedAt > noChangeTimeoutSeconds }
            pending.removeAll()
            if injectionTimes.count > Self.mostPending { injectionTimes.removeAll() }
            for input in captured { injectionTimes[input.inputID] = input.injectedAt }
            return (
                CaptureResolution(ackedInputID: captured.last?.inputID ?? 0, capturedInputIDs: captured.map(\.inputID)),
                expired.map(\.inputID)
            )
        }
    }

    /// Periodic sweep for inputs that got NO new screen capture within 1.5s on Mac.
    public func collectExpiredNoChange(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [UInt32] {
        lock.withLock {
            let expired = pending.filter { now - $0.injectedAt >= noChangeTimeoutSeconds }
            pending.removeAll { now - $0.injectedAt >= noChangeTimeoutSeconds }
            return expired.map(\.inputID)
        }
    }
}

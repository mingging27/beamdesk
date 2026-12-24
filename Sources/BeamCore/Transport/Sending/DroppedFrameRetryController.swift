import Foundation

/// Schedules 33ms retries of `lastCapturedBuffer` whenever the hardware encoder drops a frame
/// and no newer capture arrives, preserving attached input IDs and respecting the 1-frame waiting slot.
public final class DroppedFrameRetryController: @unchecked Sendable {
    public struct RetryAction: Equatable, Sendable {
        public let epoch: UInt64
        public let ackedInputID: UInt32
        public let capturedInputIDs: [UInt32]

        public init(epoch: UInt64, ackedInputID: UInt32, capturedInputIDs: [UInt32]) {
            self.epoch = epoch
            self.ackedInputID = ackedInputID
            self.capturedInputIDs = capturedInputIDs
        }
    }

    public let retryIntervalSeconds: TimeInterval

    private let lock = NSLock()
    private var latestCaptureEpoch: UInt64 = 0
    private var highestEncodedEpoch: UInt64 = 0
    private var retryDueAt: TimeInterval? = nil
    private var pendingRetryEpoch: UInt64 = 0
    private var carriedInputIDs: [UInt32] = []
    private var carriedAckedInputID: UInt32 = 0

    public init(retryIntervalSeconds: TimeInterval = 0.033) {
        self.retryIntervalSeconds = max(0.005, retryIntervalSeconds)
    }

    public func reset() {
        lock.withLock {
            latestCaptureEpoch = 0
            highestEncodedEpoch = 0
            retryDueAt = nil
            pendingRetryEpoch = 0
            carriedInputIDs.removeAll(keepingCapacity: true)
            carriedAckedInputID = 0
        }
    }

    /// Registers a new live screen capture, cancels any pending retry for prior epochs,
    /// and carries forward any input IDs from previously dropped frames.
    public func onNewCapture(
        capturedInputIDs: [UInt32],
        ackedInputID: UInt32
    ) -> (epoch: UInt64, capturedInputIDs: [UInt32], ackedInputID: UInt32) {
        lock.withLock {
            latestCaptureEpoch &+= 1
            if latestCaptureEpoch == 0 { latestCaptureEpoch = 1 }
            retryDueAt = nil
            pendingRetryEpoch = 0

            let mergedIDs = carriedInputIDs + capturedInputIDs
            let mergedAck = max(carriedAckedInputID, max(mergedIDs.max() ?? 0, ackedInputID))
            carriedInputIDs.removeAll(keepingCapacity: true)
            carriedAckedInputID = 0
            return (latestCaptureEpoch, mergedIDs, mergedAck)
        }
    }

    /// Records that a frame of `epoch` actually emerged from the encoder.
    /// Cancels any pending retry for this or older epochs so stale screens are never re-sent.
    public func onFrameEncoded(epoch: UInt64) {
        guard epoch > 0 else { return }
        lock.withLock {
            if epoch > highestEncodedEpoch {
                highestEncodedEpoch = epoch
            }
            if pendingRetryEpoch <= highestEncodedEpoch {
                retryDueAt = nil
                pendingRetryEpoch = 0
            }
        }
    }

    /// Records an encoder drop for `epoch`. Preserves attached input IDs and arms a 33ms retry
    /// ONLY if no newer capture arrived and no newer frame has already encoded out.
    @discardableResult
    public func onFrameDropped(
        epoch: UInt64,
        capturedInputIDs: [UInt32],
        ackedInputID: UInt32,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        guard epoch > 0 else { return false }
        return lock.withLock {
            // If this epoch or a newer epoch already encoded out, discard completely!
            guard epoch > highestEncodedEpoch else {
                return false
            }

            // Preserve dropped input IDs for the retry or next live capture
            if !capturedInputIDs.isEmpty {
                for id in capturedInputIDs where !carriedInputIDs.contains(id) {
                    carriedInputIDs.append(id)
                }
            }
            carriedAckedInputID = max(carriedAckedInputID, max(capturedInputIDs.max() ?? 0, ackedInputID))

            // Only arm a 33ms retry if this is STILL the latest captured screen
            guard epoch == latestCaptureEpoch else {
                return false
            }

            pendingRetryEpoch = epoch
            retryDueAt = now + retryIntervalSeconds
            return true
        }
    }

    public func nextRetryDueAt() -> TimeInterval? {
        lock.withLock { retryDueAt }
    }

    /// Pops the scheduled retry action if its 33ms delay has elapsed and the screen is still unencoded.
    public func popRetryIfDue(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> RetryAction? {
        lock.withLock {
            guard let due = retryDueAt else { return nil }
            guard pendingRetryEpoch == latestCaptureEpoch, highestEncodedEpoch < pendingRetryEpoch else {
                retryDueAt = nil
                pendingRetryEpoch = 0
                return nil
            }
            guard now >= due else { return nil }

            retryDueAt = nil
            let epoch = pendingRetryEpoch
            let ids = carriedInputIDs
            let ack = max(carriedAckedInputID, ids.max() ?? 0)
            carriedInputIDs.removeAll(keepingCapacity: true)
            carriedAckedInputID = 0
            return RetryAction(epoch: epoch, ackedInputID: ack, capturedInputIDs: ids)
        }
    }
}

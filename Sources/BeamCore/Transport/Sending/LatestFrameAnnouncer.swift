import Foundation

/// Schedules host-side `LatestFrameNoticePacket` announcements after the most recent sent frame:
/// short-interval probes (+60ms, +160ms, +320ms), then every 0.5s while static.
public final class LatestFrameAnnouncer: @unchecked Sendable {
    private let lock = NSLock()
    private let burstOffsets: [TimeInterval] = [0.06, 0.16, 0.32]
    private let steadyInterval: TimeInterval = 0.50

    private var latestFrameID: UInt32 = 0
    private var lastFrameSentAt: TimeInterval? = nil
    private var burstIndexSent: Int = 0
    private var lastNoticeSentAt: TimeInterval? = nil

    public init() {}

    public func reset() {
        lock.withLock {
            latestFrameID = 0
            lastFrameSentAt = nil
            burstIndexSent = 0
            lastNoticeSentAt = nil
        }
    }

    public func noteFrameSent(frameID: UInt32, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard frameID != 0 else { return }
        lock.withLock {
            if frameID >= latestFrameID {
                latestFrameID = frameID
            }
            lastFrameSentAt = now
            burstIndexSent = 0
            lastNoticeSentAt = nil
        }
    }

    /// Returns a `LatestFrameNoticePacket` if a short-burst or 0.5s periodic announcement is due at `now`.
    public func nextNoticeIfDue(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> LatestFrameNoticePacket? {
        lock.withLock {
            guard latestFrameID != 0, let sentAt = lastFrameSentAt else { return nil }
            let elapsedSinceFrame = now - sentAt

            if burstIndexSent < burstOffsets.count {
                if elapsedSinceFrame >= burstOffsets[burstIndexSent] {
                    burstIndexSent += 1
                    lastNoticeSentAt = now
                    return LatestFrameNoticePacket(latestFrameID: latestFrameID)
                }
                return nil
            }

            let lastNotice = lastNoticeSentAt ?? sentAt
            if (now - lastNotice) >= steadyInterval {
                lastNoticeSentAt = now
                return LatestFrameNoticePacket(latestFrameID: latestFrameID)
            }
            return nil
        }
    }
}

import Foundation

/// Ensures strictly increasing presentation timestamps (microseconds) even when re-encoding a buffered/static pixelBuffer.
public final class MonotonicPTSAdjuster: @unchecked Sendable {
    private let lock = NSLock()
    private var lastPTSUs: Int64?
    private var lastWallTime: TimeInterval?

    public init() {}

    public func reset() {
        lock.withLock {
            lastPTSUs = nil
            lastWallTime = nil
        }
    }

    /// Returns a PTS strictly greater than the previously encoded PTS.
    /// When `candidatePTSUs` is older than or equal to `lastPTSUs` (e.g. re-encoding a stored buffer),
    /// advances by the actual elapsed wall time (minimum 1,000 us = 1 ms) so VideoToolbox rate control sees real cadence.
    public func nextPTSUs(
        candidatePTSUs: Int64,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Int64 {
        lock.withLock {
            let result: Int64
            if let prev = lastPTSUs {
                if candidatePTSUs > prev {
                    result = candidatePTSUs
                } else {
                    let elapsedUs: Int64
                    if let prevWall = lastWallTime, now > prevWall {
                        elapsedUs = max(1_000, Int64((now - prevWall) * 1_000_000.0))
                    } else {
                        elapsedUs = 1_000
                    }
                    result = prev + elapsedUs
                }
            } else {
                result = candidatePTSUs
            }
            lastPTSUs = result
            lastWallTime = now
            return result
        }
    }
}

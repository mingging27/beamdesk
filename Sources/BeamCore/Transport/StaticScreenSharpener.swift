import Foundation

/// Progressive static-screen sharpening scheduler for Coding mode.
/// - Never cancels an already-encoded/in-flight frame (preserving codec references).
/// - After `idleTriggerSeconds` (0.2s) of static screen, schedules small progressive high-quality P-frame passes
///   capped at `<= 0.1s * currentBandwidthBytesPerSec` each, completing within ~0.5s.
/// - Immediately stops scheduling subsequent passes on any new user input or screen change so input latency is never delayed.
public final class StaticScreenSharpener: @unchecked Sendable {
    public struct SharpenPass: Equatable, Sendable {
        public let passIndex: Int
        public let totalPasses: Int
        public let maxFrameBytes: Int
        public let targetBitrateKbps: Int

        public init(passIndex: Int, totalPasses: Int, maxFrameBytes: Int, targetBitrateKbps: Int) {
            self.passIndex = passIndex
            self.totalPasses = totalPasses
            self.maxFrameBytes = maxFrameBytes
            self.targetBitrateKbps = targetBitrateKbps
        }
    }

    private let lock = NSLock()
    public let idleTriggerSeconds: TimeInterval
    public let passIntervalSeconds: TimeInterval
    public let maxPasses: Int
    public let maxFrameBandwidthSeconds: Double

    private var enabled: Bool = true
    private var lastMotionAt: TimeInterval? = nil
    private var needsSharpening: Bool = false
    private var completedPasses: Int = 0
    private var lastPassAt: TimeInterval? = nil
    private var inputPreemptedUntil: TimeInterval = -.infinity

    public init(
        idleTriggerSeconds: TimeInterval = 0.20,
        passIntervalSeconds: TimeInterval = 0.10,
        maxPasses: Int = 3,
        maxFrameBandwidthSeconds: Double = 0.10
    ) {
        self.idleTriggerSeconds = max(0.05, idleTriggerSeconds)
        self.passIntervalSeconds = max(0.05, passIntervalSeconds)
        self.maxPasses = max(1, maxPasses)
        self.maxFrameBandwidthSeconds = max(0.02, min(0.25, maxFrameBandwidthSeconds))
    }

    public func setEnabled(_ enabled: Bool) {
        lock.withLock {
            self.enabled = enabled
            if !enabled {
                needsSharpening = false
                completedPasses = 0
            }
        }
    }

    public func reset() {
        lock.withLock {
            lastMotionAt = nil
            needsSharpening = false
            completedPasses = 0
            lastPassAt = nil
            inputPreemptedUntil = -.infinity
        }
    }

    /// Called whenever ScreenCaptureKit captures a real changing frame.
    /// Stops any remaining passes for the previous static scene and arms sharpening once motion stops for 0.2s.
    public func onScreenChanged(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            lastMotionAt = now
            needsSharpening = enabled
            completedPasses = 0
            lastPassAt = nil
        }
    }

    /// Called immediately when user input arrives on Mac.
    /// Preempts remaining sharpening passes so the incoming input's resulting frame is processed first without delay.
    public func onUserInput(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            needsSharpening = false
            completedPasses = maxPasses
            inputPreemptedUntil = now + idleTriggerSeconds
        }
    }

    /// Returns the next small high-quality P-frame pass if the screen has been static for >= 0.2s
    /// and the pipe is free (`inFlightCount == 0`), else `nil`.
    public func nextPassIfDue(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        bandwidthBytesPerSec: Double,
        inFlightCount: Int,
        maxBitrateKbps: Int = 12_000
    ) -> SharpenPass? {
        lock.withLock {
            guard enabled,
                  needsSharpening,
                  completedPasses < maxPasses,
                  let motionAt = lastMotionAt,
                  (now - motionAt) >= idleTriggerSeconds,
                  now >= inputPreemptedUntil,
                  inFlightCount == 0 else {
                return nil
            }

            if let prevPass = lastPassAt, (now - prevPass) < passIntervalSeconds {
                return nil
            }

            completedPasses += 1
            lastPassAt = now
            if completedPasses >= maxPasses {
                needsSharpening = false
            }

            let safeBps = max(125_000.0, bandwidthBytesPerSec) // at least 1 Mbps floor
            let frameCapBytes = max(4_000, Int(safeBps * maxFrameBandwidthSeconds))
            // Target bitrate corresponds to filling the 0.1s budget across passIntervalSeconds, capped at maxBitrateKbps
            let kbps = min(max(3_000, maxBitrateKbps), max(2_000, Int((Double(frameCapBytes) * 8.0) / passIntervalSeconds / 1_000.0)))

            return SharpenPass(
                passIndex: completedPasses,
                totalPasses: maxPasses,
                maxFrameBytes: frameCapBytes,
                targetBitrateKbps: kbps
            )
        }
    }
}

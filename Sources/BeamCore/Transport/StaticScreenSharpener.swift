import Foundation

/// Progressive static-screen sharpening scheduler for Coding mode.
/// - Never cancels an already-encoded/in-flight frame (preserving codec references).
/// - After `idleTriggerSeconds` (0.2s) of static screen, schedules small progressive high-quality P-frame passes
///   capped at `<= 0.1s * currentBandwidthBytesPerSec` each, completing within ~0.5s.
/// - On user input (`onUserInput`), DEFERS remaining passes by `0.2s` rather than permanently cancelling them,
///   so inputs that produce no screen change (e.g. key-up) never leave a blurry frame behind.
/// - Ignores tiny screen changes (e.g. blinking text cursor with `dirtyAreaRatio < 0.005`) once sharpening is complete.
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
    /// Changes affecting less than 0.5% of screen area (e.g. blinking cursor) do not re-trigger full-screen sharpening.
    public let tinyDirtyAreaThreshold: Double
    /// Tiny P-frame byte threshold when dirty rects are unavailable.
    public let tinyEncodedBytesThreshold: Int

    private var enabled: Bool = true
    private var lastMotionAt: TimeInterval? = nil
    private var needsSharpening: Bool = false
    private var completedPasses: Int = 0
    private var lastPassAt: TimeInterval? = nil
    private var inputDeferredUntil: TimeInterval = -.infinity

    public init(
        idleTriggerSeconds: TimeInterval = 0.20,
        passIntervalSeconds: TimeInterval = 0.10,
        maxPasses: Int = 3,
        maxFrameBandwidthSeconds: Double = 0.10,
        tinyDirtyAreaThreshold: Double = 0.005,
        tinyEncodedBytesThreshold: Int = 1_500
    ) {
        self.idleTriggerSeconds = max(0.05, idleTriggerSeconds)
        self.passIntervalSeconds = max(0.05, passIntervalSeconds)
        self.maxPasses = max(1, maxPasses)
        self.maxFrameBandwidthSeconds = max(0.02, min(0.25, maxFrameBandwidthSeconds))
        self.tinyDirtyAreaThreshold = max(0, tinyDirtyAreaThreshold)
        self.tinyEncodedBytesThreshold = max(0, tinyEncodedBytesThreshold)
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
            inputDeferredUntil = -.infinity
        }
    }

    /// Called whenever ScreenCaptureKit captures a live screen frame.
    /// Tiny updates (such as a blinking text cursor) do not re-trigger full sharpening if the screen is already sharpened.
    public func onScreenChanged(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        dirtyAreaRatio: Double? = nil,
        encodedFrameBytes: Int? = nil
    ) {
        lock.withLock {
            let isTinyChange: Bool = {
                if let ratio = dirtyAreaRatio {
                    return ratio < tinyDirtyAreaThreshold
                }
                if let bytes = encodedFrameBytes {
                    return bytes < tinyEncodedBytesThreshold
                }
                return false
            }()

            if isTinyChange {
                // Tiny update (e.g. blinking text cursor < 0.5% screen area):
                // Never reset in-progress sharpening passes AND never restart completed sharpening.
                return
            }

            lastMotionAt = now
            needsSharpening = enabled
            completedPasses = 0
            lastPassAt = nil
        }
    }

    /// Arms progressive sharpening after a 0.5s-bandwidth-budgeted keyframe so remaining text detail sharpens cleanly.
    public func armAfterBudgetedKeyframe(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            guard enabled else { return }
            lastMotionAt = now
            needsSharpening = true
            completedPasses = 0
            lastPassAt = nil
        }
    }

    /// Called when user input arrives on Mac.
    /// DEFERS remaining sharpening passes by `idleTriggerSeconds` (0.2s) instead of permanently cancelling them,
    /// so non-visual inputs (e.g. key-up) do not leave a blurry image while visual inputs preempt sharpening first.
    public func onUserInput(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            inputDeferredUntil = max(inputDeferredUntil, now + idleTriggerSeconds)
        }
    }

    /// Returns the next small high-quality P-frame pass if the screen has been static for >= 0.2s,
    /// deferral has expired, and the pipe is free (`inFlightCount == 0`), else `nil`.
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
                  now >= inputDeferredUntil,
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

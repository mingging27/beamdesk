import Foundation

/// Progressive static-screen sharpening scheduler for Coding mode.
/// - Never cancels an already-encoded/in-flight frame (preserving codec references).
/// - After `idleTriggerSeconds` (0.2s) of static screen, schedules progressive high-quality P-frame passes, one at a
///   time, until the encoder has nothing left to add.
/// - Gives the encoder the same size limit for every pass of a cycle. The hardware encoder answers a changed limit
///   with frames of 1-12 KB that add no detail (measured with `BeamSelfCheck --sharpness`).
/// - On user input (`onUserInput`), DEFERS remaining passes by `0.2s` rather than permanently cancelling them,
///   so inputs that produce no screen change (e.g. key-up) never leave a blurry frame behind.
/// - Ignores tiny screen changes (e.g. blinking text cursor with `dirtyAreaRatio < 0.005`) once sharpening is complete.
public final class StaticScreenSharpener: @unchecked Sendable {
    public struct SharpenPass: Equatable, Sendable {
        public let passIndex: Int
        public let maxFrameBytes: Int
        /// Monotonic sharpening cycle generation so stale completions from prior motion never count toward a new cycle.
        public let generation: UInt64
        /// Unique reservation token for matching `markPassEncoded` / `cancelPendingPass`.
        public let token: UInt64

        public init(
            passIndex: Int,
            maxFrameBytes: Int,
            generation: UInt64 = 0,
            token: UInt64 = 0
        ) {
            self.passIndex = passIndex
            self.maxFrameBytes = maxFrameBytes
            self.generation = generation
            self.token = token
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
    private var passGeneration: UInt64 = 0
    private var nextPassToken: UInt64 = 0
    private var pendingPass: (token: UInt64, generation: UInt64, claimedAt: TimeInterval)? = nil
    private let pendingPassTimeoutSeconds: TimeInterval = 1.0
    /// The size limit of the current cycle, fixed by its first pass.
    private var cycleLimitBytes: Int?

    /// Every cycle has this many passes, because the first one is often small; more follow only while they still add
    /// something worth sending.
    private static let minPasses = 3
    private static let worthwhileBytes = 20_000

    public var completedPassCount: Int {
        lock.withLock { completedPasses }
    }

    /// - Parameter maxFrameBandwidthSeconds: The encoder takes the limit as an upper bound. With 0.2 s, a full screen
    ///   of dense code was sharp after two or three frames, which took less than 0.1 s each at 8 Mbps and at most
    ///   0.17 s at 3 Mbps. With 0.1 s the text stayed blurred after switching files.
    public init(
        idleTriggerSeconds: TimeInterval = 0.20,
        passIntervalSeconds: TimeInterval = 0.10,
        maxPasses: Int = 5,
        maxFrameBandwidthSeconds: Double = 0.20,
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

    public func reset() {
        lock.withLock {
            lastMotionAt = nil
            needsSharpening = false
            completedPasses = 0
            lastPassAt = nil
            inputDeferredUntil = -.infinity
            pendingPass = nil
            cycleLimitBytes = nil
            passGeneration &+= 1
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
            pendingPass = nil
            cycleLimitBytes = nil
            passGeneration &+= 1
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
            pendingPass = nil
            cycleLimitBytes = nil
            passGeneration &+= 1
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

    /// Proposes the next small high-quality P-frame pass if due and no pass is currently in-flight.
    /// Does NOT increment `completedPasses` here; passes count only after VideoToolbox actually emits an encoded frame.
    /// Callers MUST call `markPassEncoded(_:now:)` ONLY when a frame was actually encoded,
    /// or `cancelPendingPass(_:)` whenever the pass is skipped (e.g. cursor blink < 0.18s) or dropped.
    public func nextPassIfDue(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        bandwidthBytesPerSec: Double,
        inFlightCount: Int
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

            if let pending = pendingPass {
                if pending.generation == passGeneration && (now - pending.claimedAt) < pendingPassTimeoutSeconds {
                    return nil
                }
                pendingPass = nil
            }

            if let prevPass = lastPassAt, (now - prevPass) < passIntervalSeconds {
                return nil
            }

            nextPassToken &+= 1
            if nextPassToken == 0 { nextPassToken = 1 }
            let token = nextPassToken
            let gen = passGeneration
            pendingPass = (token: token, generation: gen, claimedAt: now)

            let safeBps = max(125_000.0, bandwidthBytesPerSec) // at least 1 Mbps floor
            let limit = cycleLimitBytes ?? Int((safeBps * maxFrameBandwidthSeconds).rounded())
            cycleLimitBytes = limit

            return SharpenPass(passIndex: completedPasses + 1, maxFrameBytes: limit, generation: gen, token: token)
        }
    }

    /// Records that `pass` was ACTUALLY encoded by VideoToolbox and advances `completedPasses`.
    public func markPassEncoded(
        _ pass: SharpenPass,
        encodedBytes: Int? = nil,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        lock.withLock {
            if pendingPass?.token == pass.token {
                pendingPass = nil
            }
            guard enabled, pass.generation == passGeneration else { return }
            guard completedPasses < maxPasses else {
                needsSharpening = false
                return
            }
            completedPasses += 1
            lastPassAt = now
            let isStillAdding = (encodedBytes ?? 0) >= Self.worthwhileBytes
            if completedPasses >= maxPasses || (completedPasses >= Self.minPasses && !isStillAdding) {
                needsSharpening = false
            }
        }
    }

    /// Releases a reserved pass that was skipped (e.g. recent cursor capture < 0.18s) or dropped before output,
    /// WITHOUT incrementing `completedPasses`.
    public func cancelPendingPass(_ pass: SharpenPass) {
        lock.withLock {
            if pendingPass?.token == pass.token {
                pendingPass = nil
            }
        }
    }

    /// Releases any in-flight pass reservation (e.g. on capture pipeline stop/reconfigure).
    public func cancelAllPending() {
        lock.withLock {
            pendingPass = nil
        }
    }
}

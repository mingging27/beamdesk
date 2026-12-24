import Foundation

/// Coalescing single-slot draw scheduler for `MetalVideoRenderer`.
/// Ensures at most 1 draw request is queued on the main thread at any time and always draws the latest decoded frame.
/// Preserves the maximum `ackedInputID` across superseded undrawn frames so click latency measurements are never lost.
public final class CoalescingDrawGate<Payload>: @unchecked Sendable {
    public struct Slot {
        public let payload: Payload
        public let frameID: UInt32
        public let hostTimestampUs: UInt64
        public let ackedInputID: UInt32

        public init(payload: Payload, frameID: UInt32, hostTimestampUs: UInt64, ackedInputID: UInt32) {
            self.payload = payload
            self.frameID = frameID
            self.hostTimestampUs = hostTimestampUs
            self.ackedInputID = ackedInputID
        }
    }

    public struct SubmitOutcome {
        public let shouldScheduleDraw: Bool
        public let supersededFrameID: UInt32?
        public let supersededHostTimestampUs: UInt64
        public let effectiveAckedInputID: UInt32

        public init(
            shouldScheduleDraw: Bool,
            supersededFrameID: UInt32?,
            supersededHostTimestampUs: UInt64,
            effectiveAckedInputID: UInt32
        ) {
            self.shouldScheduleDraw = shouldScheduleDraw
            self.supersededFrameID = supersededFrameID
            self.supersededHostTimestampUs = supersededHostTimestampUs
            self.effectiveAckedInputID = effectiveAckedInputID
        }
    }

    private let lock = NSLock()
    private var drawScheduled: Bool = false
    private var pendingSlot: Slot? = nil
    private var lastTakenPayload: Payload? = nil

    public init() {}

    public var isDrawScheduled: Bool {
        lock.withLock { drawScheduled }
    }

    public func submit(
        payload: Payload,
        frameID: UInt32,
        hostTimestampUs: UInt64,
        ackedInputID: UInt32
    ) -> SubmitOutcome {
        lock.withLock {
            var supersededID: UInt32? = nil
            var supersededHostTs: UInt64 = 0
            var mergedAckedInputID = ackedInputID

            if let existing = pendingSlot {
                supersededID = existing.frameID
                supersededHostTs = existing.hostTimestampUs
                mergedAckedInputID = max(existing.ackedInputID, ackedInputID)
            }

            pendingSlot = Slot(
                payload: payload,
                frameID: frameID,
                hostTimestampUs: hostTimestampUs,
                ackedInputID: mergedAckedInputID
            )

            let schedule = !drawScheduled
            drawScheduled = true
            return SubmitOutcome(
                shouldScheduleDraw: schedule,
                supersededFrameID: supersededID,
                supersededHostTimestampUs: supersededHostTs,
                effectiveAckedInputID: mergedAckedInputID
            )
        }
    }

    /// Requests a viewport redraw (e.g. zoom/pan) while still respecting the max-1-pending-draw rule.
    public func requestRedraw() -> Bool {
        lock.withLock {
            if drawScheduled { return false }
            drawScheduled = true
            return true
        }
    }

    /// Clears the scheduled flag when the scheduled main-thread draw runs and returns the latest slot to render.
    /// Any new frame arriving *during* draw will schedule at most one follow-up draw.
    public func consumeForDraw() -> (freshSlot: Slot?, fallbackPayload: Payload?) {
        lock.withLock {
            drawScheduled = false
            if let slot = pendingSlot {
                pendingSlot = nil
                lastTakenPayload = slot.payload
                return (slot, slot.payload)
            }
            return (nil, lastTakenPayload)
        }
    }

    /// Forgets a frame that was not drawn yet but keeps the one on screen for redraws.
    public func dropPending() {
        lock.withLock { pendingSlot = nil }
    }

    public func reset() {
        lock.withLock {
            drawScheduled = false
            pendingSlot = nil
            lastTakenPayload = nil
        }
    }
}

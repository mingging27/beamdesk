import Foundation

/// Lets at most one draw wait for the main thread, and gives it the newest frame. A click that a skipped frame would have
/// shown counts for the frame that replaces it.
public final class CoalescingDrawGate<Payload>: @unchecked Sendable {
    public struct Slot {
        public let payload: Payload
        public let frameID: UInt32
        public let ackedInputID: UInt32
    }

    public struct SubmitOutcome {
        public let shouldScheduleDraw: Bool
        public let supersededFrameID: UInt32?
        public let effectiveAckedInputID: UInt32
    }

    private let lock = NSLock()
    private var drawScheduled: Bool = false
    private var pendingSlot: Slot? = nil
    private var lastTakenPayload: Payload? = nil

    public init() {}

    public var isDrawScheduled: Bool {
        lock.withLock { drawScheduled }
    }

    public func submit(payload: Payload, frameID: UInt32, ackedInputID: UInt32) -> SubmitOutcome {
        lock.withLock {
            defer { drawScheduled = true }
            let superseded = pendingSlot
            let ackedInputID = max(superseded?.ackedInputID ?? 0, ackedInputID)
            pendingSlot = Slot(payload: payload, frameID: frameID, ackedInputID: ackedInputID)
            return SubmitOutcome(
                shouldScheduleDraw: !drawScheduled,
                supersededFrameID: superseded?.frameID,
                effectiveAckedInputID: ackedInputID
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

import Foundation

/// Output-ordered wire frame sequencer for `VideoEncoder`:
/// - Assigns wire `frameID`s strictly in encoded output order (NEVER before encoding), so encoder-dropped frames never create false loss holes on iPad.
/// - Re-arms `forceNextKeyframe` automatically if a forced-keyframe encode drops or fails.
public final class EncoderOutputSequencer: @unchecked Sendable {
    private let lock = NSLock()
    private let sequence = MonotonicFrameSequence()
    private var nextToken: UInt64 = 0
    private var forceNextKeyframe: Bool = true

    public init() {}

    public var currentFrameID: UInt32 { sequence.current }

    public var isKeyframeForcedNext: Bool {
        lock.withLock { forceNextKeyframe }
    }

    public func requestKeyframe() {
        lock.withLock {
            forceNextKeyframe = true
        }
    }

    /// Called before submitting a frame to the encoder. Consumes `forceNextKeyframe` but does NOT allocate a wire `frameID`.
    public func beginSubmit(forceKeyframe: Bool = false) -> (token: UInt64, shouldForceKeyframe: Bool) {
        lock.withLock {
            nextToken &+= 1
            let shouldForce = forceNextKeyframe || forceKeyframe
            forceNextKeyframe = false
            return (nextToken, shouldForce)
        }
    }

    /// Called ONLY when the encoder emits a valid compressed frame; allocates the next strictly sequential wire `frameID`.
    public func allocateOutputFrameID() -> UInt32 {
        sequence.next()
    }

    /// Called when the encoder drops or fails a frame; allocates NO `frameID` and re-arms keyframe if the dropped frame was a forced keyframe.
    public func markDroppedOrFailed(wasForcedKeyframe: Bool) {
        if wasForcedKeyframe {
            lock.withLock {
                forceNextKeyframe = true
            }
        }
    }
}

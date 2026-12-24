import Foundation

/// Process-lifetime strictly monotonic frame ID sequence.
/// Never resets across mid-session encoder reconfigurations so iPad's `FrameReassembler` and `ClientAckAccumulator`
/// never drop newly configured frames or let stale pre-reconfigure ACKs block new frames.
public final class MonotonicFrameSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var counter: UInt32 = 0

    public init(startingAt initial: UInt32 = 0) {
        self.counter = initial
    }

    public var current: UInt32 {
        lock.withLock { counter }
    }

    public func next() -> UInt32 {
        lock.withLock {
            counter &+= 1
            if counter == 0 { counter = 1 }
            return counter
        }
    }
}

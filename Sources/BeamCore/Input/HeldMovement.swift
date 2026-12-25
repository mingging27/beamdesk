import Foundation

/// A movement or scrolling that waits until it may be sent. Those that come in the meantime become one with it, because
/// only the newest position or the sum counts.
struct HeldMovement {
    private var event: InputEvent?
    private var lastTakenAt: TimeInterval = -.infinity

    /// Returns the one that waited until now if the two cannot become one. It has to be sent first.
    mutating func hold(_ movement: InputEvent) -> InputEvent? {
        guard let waiting = event else {
            event = movement
            return nil
        }
        let joined = waiting.joined(with: movement)
        event = joined ?? movement
        return joined == nil ? waiting : nil
    }

    /// Returns what to send now, at least `pause` after the one before.
    mutating func take(at now: TimeInterval, pause: TimeInterval) -> InputEvent? {
        guard event != nil, now - lastTakenAt >= pause else { return nil }
        lastTakenAt = now
        defer { event = nil }
        return event
    }
}

extension InputEvent {
    /// Only takes the pointer or the page somewhere.
    var isMovement: Bool {
        switch self {
        case .mouseMove, .mouseMoveDelta, .scroll: return true
        default: return false
        }
    }

    /// One movement that ends where both together would.
    func joined(with later: InputEvent) -> InputEvent? {
        switch (self, later) {
        case (.mouseMove, .mouseMove):
            return later
        case let (.mouseMoveDelta(dx, dy, _), .mouseMoveDelta(laterDX, laterDY, seq)):
            return .mouseMoveDelta(dx: dx + laterDX, dy: dy + laterDY, seq: seq)
        case let (.scroll(dx, dy, isPrecise, x, _), .scroll(laterDX, laterDY, isLaterPrecise, laterX, laterY))
            where isPrecise == isLaterPrecise && (x < 0) == (laterX < 0):
            return .scroll(dx: dx + laterDX, dy: dy + laterDY, isPrecise: isPrecise, x: laterX, y: laterY)
        default:
            return nil
        }
    }
}

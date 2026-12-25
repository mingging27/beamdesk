import Foundation

/// Finds the clicks that were meant for a window which is no longer there.
///
/// After a click has closed a window, the iPad goes on showing it for a little while. Somebody who sees nothing happen
/// clicks again, and that click would hit whatever was behind the window, like a file on the desktop.
final class ClosedWindowFilter: @unchecked Sendable {
    private struct Click {
        let number: Int
        let button: UInt8
        let place: CGPoint
        /// The Mac tells a moment later which one it was.
        var window: Int?
        var endedAt: TimeInterval?
    }

    /// Until the iPad has the new picture and the person has taken it in. The way there and back comes on top.
    private static let noticedAfter: TimeInterval = 0.3
    /// Nobody hits exactly the same point twice.
    private static let samePlace = 32.0

    private let lock = NSLock()
    private var last: Click?
    private var clicks = 0

    func reset() {
        lock.withLock { last = nil }
    }

    /// Returns a number for `click(_:wentTo:)`.
    func pressed(_ button: UInt8, at place: CGPoint) -> Int {
        lock.withLock {
            clicks += 1
            last = Click(number: clicks, button: button, place: place)
            return clicks
        }
    }

    func click(_ number: Int, wentTo window: Int) {
        lock.withLock {
            if last?.number == number { last?.window = window }
        }
    }

    func released(_ button: UInt8, at place: CGPoint, at now: TimeInterval) {
        lock.withLock {
            guard let click = last, click.button == button else { return }
            if Self.areTheSame(click.place, place) {
                last?.endedAt = now
            } else {
                // That was a drag. It may have moved the window away to get at what is behind it.
                last = nil
            }
        }
    }

    /// - Parameter roundTrip: what a packet to the Mac and its answer take right now.
    /// - Parameter isThere: whether a window with this number is still where the click goes.
    func ignores(_ button: UInt8, at place: CGPoint, at now: TimeInterval, roundTrip: TimeInterval, isThere: (Int) -> Bool) -> Bool {
        let window = lock.withLock { () -> Int? in
            guard let last, last.button == button, Self.areTheSame(last.place, place),
                  let endedAt = last.endedAt, now - endedAt < roundTrip + Self.noticedAfter else { return nil }
            return last.window
        }
        return window.map { !isThere($0) } ?? false
    }

    private static func areTheSame(_ one: CGPoint, _ other: CGPoint) -> Bool {
        hypot(Double(one.x - other.x), Double(one.y - other.y)) <= samePlace
    }
}

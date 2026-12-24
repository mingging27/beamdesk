import Foundation

/// Notices when a modifier key is tapped on its own, so that it can do something else as well. The 한/영 key of a Korean
/// K380, for example, is the right ⌘ for the iPad.
public struct LoneKeyTap {
    private static let longestTap: TimeInterval = 0.4

    private let macKeyCode: UInt16
    private var heldKeys: Set<UInt16> = []
    private var downSince: TimeInterval?

    public init(macKeyCode: UInt16) {
        self.macKeyCode = macKeyCode
    }

    public mutating func keyDown(_ key: UInt16, at now: TimeInterval) {
        heldKeys.insert(key)
        downSince = heldKeys == [macKeyCode] ? now : nil
    }

    /// Returns `true` when `key` is the modifier and nothing else was pressed in the meantime.
    public mutating func keyUp(_ key: UInt16, at now: TimeInterval) -> Bool {
        heldKeys.remove(key)
        guard key == macKeyCode, let since = downSince else { return false }
        downSince = nil
        return now - since <= Self.longestTap
    }

    /// Call for clicks and scrolling, which make the held key an ordinary modifier too.
    public mutating func somethingElseHappened() {
        downSince = nil
    }
}

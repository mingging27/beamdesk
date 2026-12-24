import Foundation

/// The Mac's view of whether the iPad is still there. TCP alone would not tell for hours.
public struct ClientPresence: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case here
        /// Not heard for a while. Nobody may be watching, and a held-down mouse button would stay down.
        case silent
        /// The iPad said that its app is in the background.
        case paused
    }

    /// Longer than the 1.4 s stalls measured on a phone hotspot, so a drag survives them.
    private static let silentAfter: TimeInterval = 3
    private static let goneAfterSilence: TimeInterval = 60
    /// After 10 minutes the iPad asks for Touch ID and logs in again anyway.
    private static let goneAfterPause: TimeInterval = 11 * 60

    public private(set) var status: Status = .here
    private var since: TimeInterval

    public init(at now: TimeInterval) {
        since = now
    }

    /// Call for every authentic packet. It does not end a pause: a packet may have been on its way already.
    public mutating func heard(at now: TimeInterval) {
        guard status != .paused else { return }
        status = .here
        since = now
    }

    public mutating func pause(at now: TimeInterval) {
        status = .paused
        since = now
    }

    public mutating func resume(at now: TimeInterval) {
        status = .here
        since = now
    }

    /// Returns `true` once the iPad has been away for so long that its session should end.
    public mutating func check(at now: TimeInterval) -> Bool {
        if status == .here, now - since >= Self.silentAfter { status = .silent }
        return now - since >= (status == .paused ? Self.goneAfterPause : Self.goneAfterSilence)
    }
}

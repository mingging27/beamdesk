import BeamCore
import Foundation

/// What happened on the Mac, the newest first. It is only kept in memory.
///
/// Something that happens again within a minute does not get another line, but a higher count. Otherwise anybody in the same
/// Wi-Fi could push everything else out of the log by connecting again and again.
public struct ActivityLog {
    public struct Entry: Identifiable, Equatable {
        public let id = UUID()
        public let firstAt: Date
        public fileprivate(set) var latestAt: Date
        public let level: BeamLogLevel
        public let message: String
        public fileprivate(set) var count = 1
    }

    public private(set) var entries: [Entry] = []

    public init() {}

    public mutating func add(_ message: String, level: BeamLogLevel, at now: Date = Date()) {
        if let index = entries.firstIndex(where: { $0.message == message && $0.level == level }),
           now.timeIntervalSince(entries[index].latestAt) < 60 {
            entries[index].latestAt = now
            entries[index].count += 1
            return
        }
        entries.insert(Entry(firstAt: now, latestAt: now, level: level, message: message), at: 0)
        if entries.count > 300 { entries.removeLast(entries.count - 300) }
    }
}

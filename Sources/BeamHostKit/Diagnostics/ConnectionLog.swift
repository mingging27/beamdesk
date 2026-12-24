import Foundation
import BeamCore

/// Writes how each connection did to a file, one line of JSON per report of the iPad, for whoever works on the app. Off
/// unless a folder is named, which `Scripts/install.sh` does. Contains numbers only: no input, no picture, no address.
public final class ConnectionLog: @unchecked Sendable {
    public struct Entry: Encodable, Sendable {
        var at = Date()
        var macVersion = BeamBuildInfo.gitCommit
        let path: TransportPathKind
        /// See `TailscaleRoute`.
        let tailscaleRoute: String?
        /// What the Mac currently aims for.
        let fps: Int
        let kbps: Int
        /// How often the quality went down since the iPad connected, by reason.
        let qualityDrops: [String: Int]
        let report: ConnectionReport

        public init(path: TransportPathKind, tailscaleRoute: String?, fps: Int, kbps: Int, qualityDrops: [String: Int] = [:], report: ConnectionReport) {
            self.path = path
            self.tailscaleRoute = tailscaleRoute
            self.fps = fps
            self.kbps = kbps
            self.qualityDrops = qualityDrops
            self.report = report
        }
    }

    /// The name of the setting that holds the folder.
    public static let folderKey = "connectionLogFolder"
    private static let largestFile = 5_000_000

    private let folder: URL
    private let queue = DispatchQueue(label: "com.beamdesk.host.connectionlog", qos: .utility)
    private var route: (value: String?, foundAt: Date)?
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    public init?(folder: String?) {
        guard let folder, !folder.isEmpty else { return nil }
        self.folder = URL(fileURLWithPath: folder, isDirectory: true)
    }

    /// - Parameter clientAddress: where Tailscale has to look for the iPad. It is not written down.
    func write(_ report: ConnectionReport, path: TransportPathKind, clientAddress: String?, quality: CodingQualityController) {
        let (fps, kbps, drops) = (quality.currentFPS, quality.currentBitrateKbps, quality.dropsByReason)
        queue.async { [self] in
            let route = path == .tailscale ? clientAddress.flatMap(currentRoute) : nil
            append(Entry(path: path, tailscaleRoute: route, fps: fps, kbps: kbps, qualityDrops: drops, report: report))
        }
    }

    func write(_ entry: Entry) {
        queue.async { [self] in append(entry) }
    }

    /// Returns when everything is written.
    func flush() {
        queue.sync {}
    }

    private func currentRoute(to address: String) -> String? {
        if let route, route.foundAt.timeIntervalSinceNow > -15 { return route.value }
        let value = TailscaleRoute.current(to: address)
        route = (value, Date())
        return value
    }

    private func append(_ entry: Entry) {
        guard var line = try? encoder.encode(entry) else { return }
        line.append(UInt8(ascii: "\n"))
        let day = ISO8601DateFormatter.string(from: entry.at, timeZone: .current, formatOptions: .withFullDate)
        let file = folder.appendingPathComponent("connection-\(day).jsonl")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            if let size = try? handle.seekToEnd(), size < Self.largestFile { try? handle.write(contentsOf: line) }
        } else {
            try? line.write(to: file)
        }
    }
}

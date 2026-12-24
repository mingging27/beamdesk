import Foundation

/// What the iPad measures, all in milliseconds.
public enum ConnectionMeasure: String, Sendable {
    /// From a click or key press until the changed picture is visible.
    case clickToDisplay
    /// From a click or key press until the Mac carries it out.
    case inputDelivery
    case roundTrip
    case encode
    /// From the end of encoding until the frame is complete on the iPad, estimated with both clocks.
    case transport
    case reassembly
    case decode
    /// From the end of decoding until the frame is visible.
    case present
    /// Pauses of 50 ms or more in which nothing at all arrived from the Mac.
    case silence
}

/// How the connection did during the last seconds, as the iPad saw it. Contains numbers only, nothing about what was
/// typed or shown.
public struct ConnectionReport: Codable, Equatable, Sendable {
    public struct Spread: Codable, Equatable, Sendable {
        public let count: Int
        public let median: Double
        public let p95: Double
        public let max: Double

        init?(_ values: [Double]) {
            guard let max = values.max() else { return nil }
            let sorted = values.sorted()
            count = values.count
            median = LatencyMetricsTracker.percentile(sorted: sorted, p: 0.5)
            p95 = LatencyMetricsTracker.percentile(sorted: sorted, p: 0.95)
            self.max = max
        }
    }

    public let seconds: Double
    private var measures: [String: Spread] = [:]
    /// Counted since the app was started.
    public var totals: [String: Int] = [:]
    public var iPadVersion = BeamBuildInfo.gitCommit

    public init(seconds: Double, measured: [ConnectionMeasure: [Double]] = [:]) {
        self.seconds = seconds
        for (measure, values) in measured { measures[measure.rawValue] = Spread(values) }
    }

    /// nil when it did not happen.
    public subscript(measure: ConnectionMeasure) -> Spread? { measures[measure.rawValue] }
}

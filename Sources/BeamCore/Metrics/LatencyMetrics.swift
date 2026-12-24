import Foundation

/// Complete snapshot rendered by the iPad Measurement HUD.
public struct MeasurementHUDSnapshot: Equatable, Sendable {
    public var clickToDisplayP50Ms: Double?
    public var clickToDisplayP95Ms: Double?
    public var clickSampleCount: Int = 0
    public var noChangeExcludedCount: Int = 0
    public var pendingCapturedClickWaitMs: Double = 0
    public var pendingCapturedClickCount: Int = 0

    // Stage breakdowns
    public var inputDeliveryMs: Double = 0
    public var encodeMs: Double = 0
    public var estimatedTransportMs: Double = 0
    public var reassemblyMs: Double = 0
    public var decodeMs: Double = 0
    public var presentWaitMs: Double = 0
    public var inFlightFrames: Int = 0

    // Path, RTT, stability & data usage
    public var pathKind: TransportPathKind = .homeWiFi
    public var rttMs: Double = 0
    public var stallCount: Int = 0
    public var sessionBytesTotal: UInt64 = 0
    public var fps: Double = 0
    public var bitrateMbps: Double = 0
    public var codec: VideoCodec = .hevc
    public var width: Int = 0
    public var height: Int = 0

    public init() {}

    public var sessionDataMB: Double {
        Double(sessionBytesTotal) / (1024.0 * 1024.0)
    }
}

/// iPad-side latency & baseline measurement tracker.
/// - Never excludes clicks that Mac confirmed as captured, even if they take 5+ seconds to arrive/display!
/// - Live-tracks wait time of captured-but-not-yet-displayed clicks.
/// - Uses min-RTT NTP-style clock offset sync + exact local reassembly time so transport estimates never go negative.
public final class LatencyMetricsTracker: @unchecked Sendable {
    private struct CapturedClick {
        let sentAt: TimeInterval
        let frameID: UInt32
    }

    private static let mostClickSamples = 200
    private static let mostSentInputs = 256
    private static let mostPresentedFrames = 256
    private static let mostResolvedInputs = 512
    private static let mostValuesPerReport = 4_096
    private static let stallSeconds: TimeInterval = 0.30
    private static let reportedSilence: TimeInterval = 0.05

    private let lock = NSLock()

    // Clicks and keys, by their input ID
    private var sentInputs: [UInt32: TimeInterval] = [:]
    /// Their effect is in a frame that has not been shown yet.
    private var capturedPending: [UInt32: CapturedClick] = [:]
    private var resolvedInputIDs: Set<UInt32> = []
    private var resolvedInputOrder: [UInt32] = []
    private var clickSamplesMs: [Double] = []
    private var noChangeExcludedCount: Int = 0

    // Frames
    private var presentedHistory: [(frameID: UInt32, presentedAt: TimeInterval)] = []
    private var maxPresentedFrameID: UInt32 = 0
    private var lastPresentedAt: TimeInterval?
    private var stallCount: Int = 0
    private var activeStallFlaggedForPending: Bool = false

    // The clocks of both sides (clientTimeSec - hostTimeSec)
    private var minRTTMs: Double = .infinity
    private var estimatedClockOffsetSec: Double?
    private var latestRTTMs: Double = 0

    private var averages: [ConnectionMeasure: Double] = [:]
    private var measured: [ConnectionMeasure: [Double]] = [:]
    private var lastReportAt: TimeInterval?
    private var lastPacketAt: TimeInterval?
    private var sessionBytesTotal: UInt64 = 0

    public init() {}

    public func reset() {
        resetFrameTracking()
        lock.withLock {
            clickSamplesMs.removeAll()
            noChangeExcludedCount = 0
            stallCount = 0
            minRTTMs = .infinity
            estimatedClockOffsetSec = nil
            latestRTTMs = 0
            averages.removeAll()
            measured.removeAll()
            sessionBytesTotal = 0
        }
    }

    /// Resets frame-number tracking for a fresh encrypted session (e.g. after Mac host restart) without erasing session totals.
    public func resetFrameTracking() {
        lock.withLock {
            sentInputs.removeAll()
            capturedPending.removeAll()
            presentedHistory.removeAll()
            maxPresentedFrameID = 0
            resolvedInputIDs.removeAll()
            resolvedInputOrder.removeAll()
            lastPresentedAt = nil
            lastPacketAt = nil
            activeStallFlaggedForPending = false
        }
    }

    // MARK: - What happens

    public func recordBytes(rx: Int = 0, tx: Int = 0) {
        lock.withLock { sessionBytesTotal &+= UInt64(max(0, rx) + max(0, tx)) }
    }

    public func recordInputSent(inputID: UInt32, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard inputID != 0 else { return }
        lock.withLock {
            sentInputs[inputID] = now
            if sentInputs.count > Self.mostSentInputs, let oldest = sentInputs.keys.min() { sentInputs.removeValue(forKey: oldest) }
        }
    }

    /// Processes Mac's capture judgment (`captured == false` means no screen capture on Mac within 1.5s).
    /// Handles TCP/UDP reordering: if the target frame (or a newer frame) was already presented over UDP,
    /// resolves the click immediately instead of leaving it stuck in `capturedPending`.
    /// - Parameter injectedAtUs: when the Mac carried the input out, on its own clock.
    public func onInputCaptureResult(inputID: UInt32, captured: Bool, frameID: UInt32, injectedAtUs: UInt64? = nil) {
        lock.withLock {
            guard inputID != 0, let sentAt = sentInputs.removeValue(forKey: inputID) else { return }
            if let injectedAtUs, let offset = estimatedClockOffsetSec {
                noteLocked(.inputDelivery, max(0, Double(injectedAtUs) / 1_000_000 + offset - sentAt) * 1_000)
            }
            guard !resolvedInputIDs.contains(inputID) else { return }

            if !captured {
                noChangeExcludedCount += 1
                markInputResolvedLocked(inputID)
            } else if frameID != 0, frameID <= maxPresentedFrameID {
                if let presentedAt = presentedHistory.first(where: { $0.frameID >= frameID })?.presentedAt ?? lastPresentedAt {
                    clickBecameVisibleLocked(inputID, sentAt: sentAt, at: presentedAt)
                }
            } else {
                capturedPending[inputID] = CapturedClick(sentAt: sentAt, frameID: frameID)
            }
        }
    }

    /// - Parameter hostTimeUs: when the Mac answered, on its own clock.
    public func recordPong(rttMs: Double, hostTimeUs: UInt64, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard rttMs >= 0 else { return }
        lock.withLock {
            noteLocked(.roundTrip, rttMs)
            latestRTTMs = (latestRTTMs == 0) ? rttMs : (latestRTTMs * 0.7 + rttMs * 0.3)
            // Lock offset to lowest-RTT samples to minimize asymmetric queueing skew
            guard rttMs <= minRTTMs * 1.15 || estimatedClockOffsetSec == nil else { return }
            minRTTMs = min(minRTTMs, rttMs)
            let offset = now - rttMs / 2_000 - Double(hostTimeUs) / 1_000_000
            estimatedClockOffsetSec = estimatedClockOffsetSec.map { $0 * 0.8 + offset * 0.2 } ?? offset
        }
    }

    public func recordPacketArrival(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            if let lastPacketAt, now - lastPacketAt >= Self.reportedSilence { noteLocked(.silence, (now - lastPacketAt) * 1_000) }
            lastPacketAt = now
        }
    }

    public func onFramePresented(
        frameID: UInt32,
        ackedInputID: UInt32,
        encodeMs: Double,
        reassemblyMs: Double,
        decodeMs: Double,
        presentWaitMs: Double,
        hostTimestampUs: UInt64,
        frameCompletedAt: TimeInterval,
        presentedAt: TimeInterval
    ) {
        lock.withLock {
            if let prevPresent = lastPresentedAt, !activeStallFlaggedForPending {
                // Nothing was late while nothing had to change, so a click counts from when it was made.
                let clickWaited = capturedPending.values.map(\.sentAt).min().map { presentedAt - max(prevPresent, $0) >= Self.stallSeconds } ?? false
                let packetsStalled = frameCompletedAt - prevPresent >= Self.stallSeconds && reassemblyMs >= 150
                if clickWaited || packetsStalled { stallCount += 1 }
            }
            lastPresentedAt = presentedAt
            activeStallFlaggedForPending = false

            if frameID != 0 {
                maxPresentedFrameID = max(maxPresentedFrameID, frameID)
                presentedHistory.append((frameID: frameID, presentedAt: presentedAt))
                if presentedHistory.count > Self.mostPresentedFrames { presentedHistory.removeFirst() }
            }

            noteLocked(.encode, encodeMs)
            noteLocked(.reassembly, reassemblyMs)
            noteLocked(.decode, decodeMs)
            noteLocked(.present, max(0, presentWaitMs))
            noteLocked(.transport, transportMsLocked(
                encodedAtHost: Double(hostTimestampUs) / 1_000_000 + encodeMs / 1_000,
                completedAt: frameCompletedAt,
                reassemblyMs: reassemblyMs
            ))

            // NEVER exclude slow clicks!
            for (id, click) in capturedPending where id <= ackedInputID || (click.frameID != 0 && frameID >= click.frameID) {
                capturedPending.removeValue(forKey: id)
                clickBecameVisibleLocked(id, sentAt: click.sentAt, at: presentedAt)
            }
            // The frame may arrive before the Mac's word that it shows the click.
            if ackedInputID != 0, let sentAt = sentInputs[ackedInputID], !resolvedInputIDs.contains(ackedInputID) {
                clickBecameVisibleLocked(ackedInputID, sentAt: sentAt, at: presentedAt)
            }
        }
    }

    /// Periodic tick (e.g. every 100ms) to detect stalls while a captured click is still waiting >= 0.3s.
    public func checkPendingStall(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            guard !activeStallFlaggedForPending,
                  let oldest = capturedPending.values.map(\.sentAt).min(), now - oldest >= Self.stallSeconds else { return }
            stallCount += 1
            activeStallFlaggedForPending = true
        }
    }

    // MARK: - Results

    /// Everything since the last report.
    public func takeReport(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> ConnectionReport {
        lock.withLock {
            defer {
                measured.removeAll()
                lastReportAt = now
            }
            return ConnectionReport(seconds: now - (lastReportAt ?? now), measured: measured)
        }
    }

    public func snapshot(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        pathKind: TransportPathKind,
        inFlightFrames: Int,
        fps: Double,
        bitrateMbps: Double,
        codec: VideoCodec,
        width: Int,
        height: Int
    ) -> MeasurementHUDSnapshot {
        lock.withLock {
            var s = MeasurementHUDSnapshot()
            s.clickSampleCount = clickSamplesMs.count
            if !clickSamplesMs.isEmpty {
                let sorted = clickSamplesMs.sorted()
                s.clickToDisplayP50Ms = Self.percentile(sorted: sorted, p: 0.50)
                s.clickToDisplayP95Ms = Self.percentile(sorted: sorted, p: 0.95)
            }
            s.noChangeExcludedCount = noChangeExcludedCount
            s.pendingCapturedClickCount = capturedPending.count
            if let oldestSentAt = capturedPending.values.map(\.sentAt).min() {
                s.pendingCapturedClickWaitMs = max(0, (now - oldestSentAt) * 1_000.0)
            }
            s.inputDeliveryMs = averages[.inputDelivery] ?? 0
            s.encodeMs = averages[.encode] ?? 0
            s.estimatedTransportMs = averages[.transport] ?? 0
            s.reassemblyMs = averages[.reassembly] ?? 0
            s.decodeMs = averages[.decode] ?? 0
            s.presentWaitMs = averages[.present] ?? 0
            s.inFlightFrames = max(0, inFlightFrames)
            s.pathKind = pathKind
            s.rttMs = latestRTTMs
            s.stallCount = stallCount
            s.sessionBytesTotal = sessionBytesTotal
            s.fps = fps
            s.bitrateMbps = bitrateMbps
            s.codec = codec
            s.width = width
            s.height = height
            return s
        }
    }

    public static func percentile(sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let clamped = max(0.0, min(1.0, p))
        let idx = clamped * Double(sorted.count - 1)
        let lo = Int(floor(idx))
        let hi = Int(ceil(idx))
        if lo == hi { return sorted[lo] }
        let frac = idx - Double(lo)
        return sorted[lo] * (1.0 - frac) + sorted[hi] * frac
    }

    // MARK: - With `lock` held

    private func noteLocked(_ measure: ConnectionMeasure, _ ms: Double) {
        averages[measure] = averages[measure].map { $0 * 0.75 + ms * 0.25 } ?? ms
        if measured[measure, default: []].count < Self.mostValuesPerReport { measured[measure, default: []].append(ms) }
    }

    /// One way, from the end of encoding to the last packet.
    private func transportMsLocked(encodedAtHost: Double, completedAt: TimeInterval, reassemblyMs: Double) -> Double {
        if let offset = estimatedClockOffsetSec, encodedAtHost > 1 {
            let oneWayMs = (completedAt - (encodedAtHost + offset)) * 1_000
            if (0..<15_000).contains(oneWayMs) { return oneWayMs }
        }
        return latestRTTMs / 2 + reassemblyMs
    }

    private func clickBecameVisibleLocked(_ inputID: UInt32, sentAt: TimeInterval, at presentedAt: TimeInterval) {
        let ms = max(0, (presentedAt - sentAt) * 1_000)
        noteLocked(.clickToDisplay, ms)
        clickSamplesMs.append(ms)
        if clickSamplesMs.count > Self.mostClickSamples { clickSamplesMs.removeFirst() }
        markInputResolvedLocked(inputID)
    }

    private func markInputResolvedLocked(_ inputID: UInt32) {
        guard resolvedInputIDs.insert(inputID).inserted else { return }
        resolvedInputOrder.append(inputID)
        if resolvedInputOrder.count > Self.mostResolvedInputs { resolvedInputIDs.remove(resolvedInputOrder.removeFirst()) }
    }
}

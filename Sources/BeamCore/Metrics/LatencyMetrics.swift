import Foundation

/// Mac-side tracker determining whether an injected click/key produced a new ScreenCaptureKit frame
/// within `noChangeTimeoutSeconds` (1.5s).
/// Crucially: ONLY checks Mac capture! Slow arrival or slow display on iPad is NEVER excluded.
public final class InputCaptureTracker: @unchecked Sendable {
    public struct CaptureResolution: Equatable, Sendable {
        public let ackedInputID: UInt32
        public let capturedInputIDs: [UInt32]

        public init(ackedInputID: UInt32, capturedInputIDs: [UInt32]) {
            self.ackedInputID = ackedInputID
            self.capturedInputIDs = capturedInputIDs
        }
    }

    private struct PendingInput {
        let inputID: UInt32
        let injectedAt: TimeInterval
    }

    private let lock = NSLock()
    private let noChangeTimeoutSeconds: TimeInterval
    private var pending: [PendingInput] = []

    public init(noChangeTimeoutSeconds: TimeInterval = 1.5) {
        self.noChangeTimeoutSeconds = noChangeTimeoutSeconds
    }

    public func reset() {
        lock.withLock { pending.removeAll() }
    }

    public func recordInjectedInput(inputID: UInt32, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard inputID != 0 else { return }
        lock.withLock {
            pending.append(PendingInput(inputID: inputID, injectedAt: now))
            if pending.count > 128 {
                pending.removeFirst(pending.count - 128)
            }
        }
    }

    /// Called when Mac captures a new valid screen frame.
    /// Any input injected within the last 1.5s is resolved as captured into this frame.
    public func onFrameCaptured(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> (
        resolution: CaptureResolution,
        expiredNoChangeIDs: [UInt32]
    ) {
        lock.withLock {
            var expired: [UInt32] = []
            var captured: [UInt32] = []

            for item in pending {
                if (now - item.injectedAt) > noChangeTimeoutSeconds {
                    expired.append(item.inputID)
                } else {
                    captured.append(item.inputID)
                }
            }
            pending.removeAll()
            let ackedID = captured.last ?? 0
            return (CaptureResolution(ackedInputID: ackedID, capturedInputIDs: captured), expired)
        }
    }

    /// Periodic sweep for inputs that got NO new screen capture within 1.5s on Mac.
    public func collectExpiredNoChange(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [UInt32] {
        lock.withLock {
            var expired: [UInt32] = []
            var remaining: [PendingInput] = []
            for item in pending {
                if (now - item.injectedAt) >= noChangeTimeoutSeconds {
                    expired.append(item.inputID)
                } else {
                    remaining.append(item)
                }
            }
            pending = remaining
            return expired
        }
    }
}

/// Complete snapshot rendered by the iPad Measurement HUD.
public struct MeasurementHUDSnapshot: Equatable, Sendable {
    public var clickToDisplayP50Ms: Double? = nil
    public var clickToDisplayP95Ms: Double? = nil
    public var lastClickToDisplayMs: Double? = nil
    public var clickSampleCount: Int = 0
    public var noChangeExcludedCount: Int = 0
    public var pendingCapturedClickWaitMs: Double = 0
    public var pendingCapturedClickCount: Int = 0

    // Stage breakdowns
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
    private struct CapturedPendingClick {
        let inputID: UInt32
        let sentAt: TimeInterval
        let targetFrameID: UInt32
    }

    private let lock = NSLock()
    private var sentInputs: [UInt32: TimeInterval] = [:]
    private var capturedPending: [UInt32: CapturedPendingClick] = [:]
    private var presentedHistory: [(frameID: UInt32, presentedAt: TimeInterval)] = []
    private var maxPresentedFrameID: UInt32 = 0
    private var resolvedInputIDs: Set<UInt32> = []
    private var resolvedInputOrder: [UInt32] = []
    private var clickSamplesMs: [Double] = []
    private let maxSamples = 200

    private var lastClickToDisplayMs: Double? = nil
    private var noChangeExcludedCount: Int = 0

    // Stage averages
    private var encodeMsAvg: Double = 0
    private var reassemblyMsAvg: Double = 0
    private var decodeMsAvg: Double = 0
    private var presentWaitMsAvg: Double = 0
    private var estimatedTransportMsAvg: Double = 0

    // NTP-style min-RTT clock offset estimation (clientTimeSec - hostTimeSec)
    private var minRTTMs: Double = .infinity
    private var estimatedClockOffsetSec: Double? = nil
    private var latestRTTMs: Double = 0

    // Stall detector (>= 0.3s gap during active stream or pending captured click)
    private var lastPresentedAt: TimeInterval? = nil
    private var lastActivityAt: TimeInterval? = nil
    private var stallCount: Int = 0
    private var activeStallFlaggedForPending: Bool = false

    // Session cumulative data bytes (RX + TX)
    private var sessionBytesTotal: UInt64 = 0

    public init() {}

    public func reset() {
        lock.withLock {
            sentInputs.removeAll()
            capturedPending.removeAll()
            presentedHistory.removeAll()
            maxPresentedFrameID = 0
            resolvedInputIDs.removeAll()
            resolvedInputOrder.removeAll()
            clickSamplesMs.removeAll()
            lastClickToDisplayMs = nil
            noChangeExcludedCount = 0
            encodeMsAvg = 0
            reassemblyMsAvg = 0
            decodeMsAvg = 0
            presentWaitMsAvg = 0
            estimatedTransportMsAvg = 0
            minRTTMs = .infinity
            estimatedClockOffsetSec = nil
            latestRTTMs = 0
            lastPresentedAt = nil
            lastActivityAt = nil
            stallCount = 0
            activeStallFlaggedForPending = false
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
            lastActivityAt = nil
            activeStallFlaggedForPending = false
        }
    }

    public func recordBytes(rx: Int = 0, tx: Int = 0) {
        lock.withLock {
            if rx > 0 { sessionBytesTotal &+= UInt64(rx) }
            if tx > 0 { sessionBytesTotal &+= UInt64(tx) }
        }
    }

    public func recordInputSent(inputID: UInt32, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard inputID != 0 else { return }
        lock.withLock {
            sentInputs[inputID] = now
            if sentInputs.count > 256 {
                let oldest = sentInputs.keys.sorted().prefix(sentInputs.count - 256)
                for k in oldest { sentInputs.removeValue(forKey: k) }
            }
        }
    }

    /// Processes Mac's capture judgment (`captured == false` means no screen capture on Mac within 1.5s).
    /// Handles TCP/UDP reordering: if the target frame (or a newer frame) was already presented over UDP,
    /// resolves the click immediately instead of leaving it stuck in `capturedPending`.
    public func onInputCaptureResult(inputID: UInt32, captured: Bool, frameID: UInt32) {
        lock.withLock {
            guard inputID != 0 else { return }

            if resolvedInputIDs.contains(inputID) {
                sentInputs.removeValue(forKey: inputID)
                capturedPending.removeValue(forKey: inputID)
                return
            }

            if !captured {
                if sentInputs.removeValue(forKey: inputID) != nil || capturedPending.removeValue(forKey: inputID) != nil {
                    noChangeExcludedCount += 1
                }
                markInputResolvedLocked(inputID)
                return
            }

            if frameID != 0 && frameID <= maxPresentedFrameID {
                let presentedAt = presentedTimeForFrameLocked(targetFrameID: frameID) ?? lastPresentedAt
                if let sentAt = sentInputs.removeValue(forKey: inputID), let presentedAt {
                    let ms = max(0, (presentedAt - sentAt) * 1_000.0)
                    appendClickSampleLocked(ms)
                }
                capturedPending.removeValue(forKey: inputID)
                markInputResolvedLocked(inputID)
                return
            }

            if let sentAt = sentInputs[inputID], capturedPending[inputID] == nil {
                capturedPending[inputID] = CapturedPendingClick(
                    inputID: inputID,
                    sentAt: sentAt,
                    targetFrameID: frameID
                )
            }
        }
    }

    public func updatePingPong(
        rttMs: Double,
        hostTimestampNs: UInt64,
        clientReceiveAt: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard rttMs >= 0 else { return }
        lock.withLock {
            latestRTTMs = (latestRTTMs == 0) ? rttMs : (latestRTTMs * 0.7 + rttMs * 0.3)
            let hostSec = Double(hostTimestampNs) / 1_000_000_000.0
            let halfRTTSec = (rttMs / 2.0) / 1_000.0
            let sampleOffset = (clientReceiveAt - halfRTTSec) - hostSec

            // Lock offset to lowest-RTT samples to minimize asymmetric queueing skew
            if rttMs <= minRTTMs * 1.15 || estimatedClockOffsetSec == nil {
                minRTTMs = min(minRTTMs, rttMs)
                if let prev = estimatedClockOffsetSec {
                    estimatedClockOffsetSec = prev * 0.8 + sampleOffset * 0.2
                } else {
                    estimatedClockOffsetSec = sampleOffset
                }
            }
        }
    }

    public func recordPacketArrival(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            lastActivityAt = now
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
            // 1. Stall detection (>= 0.3s gap when frames are flowing or a captured click was pending)
            if let prevPresent = lastPresentedAt {
                let gap = presentedAt - prevPresent
                let wasWaitingForClick = !capturedPending.isEmpty
                // Only count gaps as stalls if either a captured click was waiting OR packets had stalled mid-flow
                if gap >= 0.30 && (wasWaitingForClick || (lastActivityAt != nil && (frameCompletedAt - prevPresent) >= 0.30 && reassemblyMs >= 150)) {
                    if !activeStallFlaggedForPending {
                        stallCount += 1
                    }
                }
            }
            lastPresentedAt = presentedAt
            activeStallFlaggedForPending = false

            if frameID != 0 {
                if frameID > maxPresentedFrameID {
                    maxPresentedFrameID = frameID
                }
                presentedHistory.append((frameID: frameID, presentedAt: presentedAt))
                if presentedHistory.count > 256 {
                    presentedHistory.removeFirst(presentedHistory.count - 256)
                }
            }

            // 2. Stage averages (EMA)
            encodeMsAvg = smooth(encodeMsAvg, encodeMs)
            reassemblyMsAvg = smooth(reassemblyMsAvg, reassemblyMs)
            decodeMsAvg = smooth(decodeMsAvg, decodeMs)
            presentWaitMsAvg = smooth(presentWaitMsAvg, max(0, presentWaitMs))

            // 3. One-way transport estimation (non-negative, clock-skew compensated)
            let estTransport: Double
            if let offset = estimatedClockOffsetSec, hostTimestampUs > 0 {
                let hostSendSec = (Double(hostTimestampUs) / 1_000_000.0) + (encodeMs / 1_000.0)
                let oneWayMs = (frameCompletedAt - (hostSendSec + offset)) * 1_000.0
                if oneWayMs >= 0 && oneWayMs < 15_000 {
                    estTransport = oneWayMs
                } else {
                    estTransport = max(reassemblyMs, latestRTTMs / 2.0 + reassemblyMs)
                }
            } else {
                estTransport = max(reassemblyMs, latestRTTMs / 2.0 + reassemblyMs)
            }
            estimatedTransportMsAvg = smooth(estimatedTransportMsAvg, max(0, estTransport))

            // 4. Resolve click-to-display latency samples (NEVER exclude slow clicks!)
            var resolvedIDs: [UInt32] = []
            for (id, pending) in capturedPending {
                if (ackedInputID != 0 && id <= ackedInputID) || (pending.targetFrameID != 0 && frameID >= pending.targetFrameID) {
                    let ms = max(0, (presentedAt - pending.sentAt) * 1_000.0)
                    appendClickSampleLocked(ms)
                    resolvedIDs.append(id)
                }
            }
            for id in resolvedIDs {
                capturedPending.removeValue(forKey: id)
                sentInputs.removeValue(forKey: id)
                markInputResolvedLocked(id)
            }

            // Also resolve ackedInputID directly if the video frame beat the TCP inputCaptureResult control packet
            if ackedInputID != 0, let sentAt = sentInputs.removeValue(forKey: ackedInputID) {
                if !resolvedIDs.contains(ackedInputID) && !resolvedInputIDs.contains(ackedInputID) {
                    let ms = max(0, (presentedAt - sentAt) * 1_000.0)
                    appendClickSampleLocked(ms)
                }
                capturedPending.removeValue(forKey: ackedInputID)
                markInputResolvedLocked(ackedInputID)
            }
        }
    }

    /// Periodic tick (e.g. every 100ms) to detect stalls while a captured click is still waiting >= 0.3s.
    public func checkPendingStall(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            guard !activeStallFlaggedForPending else { return }
            if let oldest = capturedPending.values.map(\.sentAt).min(), (now - oldest) >= 0.30 {
                stallCount += 1
                activeStallFlaggedForPending = true
            }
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
            s.lastClickToDisplayMs = lastClickToDisplayMs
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
            s.encodeMs = encodeMsAvg
            s.estimatedTransportMs = estimatedTransportMsAvg
            s.reassemblyMs = reassemblyMsAvg
            s.decodeMs = decodeMsAvg
            s.presentWaitMs = presentWaitMsAvg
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

    private func markInputResolvedLocked(_ inputID: UInt32) {
        if resolvedInputIDs.insert(inputID).inserted {
            resolvedInputOrder.append(inputID)
            if resolvedInputOrder.count > 512 {
                let dropCount = resolvedInputOrder.count - 512
                for old in resolvedInputOrder.prefix(dropCount) {
                    resolvedInputIDs.remove(old)
                }
                resolvedInputOrder.removeFirst(dropCount)
            }
        }
    }

    private func presentedTimeForFrameLocked(targetFrameID: UInt32) -> TimeInterval? {
        for entry in presentedHistory where entry.frameID >= targetFrameID {
            return entry.presentedAt
        }
        return nil
    }

    private func appendClickSampleLocked(_ ms: Double) {
        lastClickToDisplayMs = ms
        clickSamplesMs.append(ms)
        if clickSamplesMs.count > maxSamples {
            clickSamplesMs.removeFirst(clickSamplesMs.count - maxSamples)
        }
    }

    private func smooth(_ old: Double, _ new: Double) -> Double {
        old == 0 ? new : (old * 0.75 + new * 0.25)
    }
}

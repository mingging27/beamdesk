import Foundation
@testable import BeamCore

/// Deterministic seeded PRNG (xorshift64*) so fake-link loss simulations are 100% reproducible.
public struct DeterministicRNG: Sendable {
    private var state: UInt64

    public init(seed: UInt64 = 0xBEEF_CAFE_1234_5678) {
        self.state = seed == 0 ? 1 : seed
    }

    public mutating func nextUInt64() -> UInt64 {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return state &* 2685821657736338717
    }

    public mutating func nextUnitDouble() -> Double {
        Double(nextUInt64() >> 11) / Double(1 << 53)
    }
}

/// One-way simulated network pipe with realistic FIFO serialization (bandwidth limit),
/// propagation delay, reproducible packet loss, stall-burst delivery, and true chronological `sendAt` ordering
/// (so packets enqueued later with an earlier `sendAt` genuinely overtake future-scheduled packets).
public final class SimulatedPipe<Packet> {
    public struct InFlightPacket {
        public let packet: Packet
        public let sizeBytes: Int
        public let sentAt: TimeInterval
        public let deliverAt: TimeInterval
    }

    private struct ScheduledSubmission {
        let seq: UInt64
        let packet: Packet
        let sizeBytes: Int
        let sendAt: TimeInterval
    }

    public var bandwidthMbps: Double
    public var oneWayLatencySeconds: TimeInterval
    public var lossRate: Double
    public var blackoutActive: Bool = false
    /// When set to a future time `> now`, holds all arriving packets until that time and delivers them in a tight burst
    /// (simulating cellular hotspot 0.4s–1.4s radio pauses followed by burst delivery within tens of milliseconds).
    public var stallReleaseAt: TimeInterval = 0
    public var stallBurstSpreadSeconds: TimeInterval = 0.025

    private var rng: DeterministicRNG
    private var serializerBusyUntil: TimeInterval = 0
    private var nextSeq: UInt64 = 0
    private var pendingSubmissions: [ScheduledSubmission] = []
    private var queue: [InFlightPacket] = []

    public private(set) var totalSentPackets: Int = 0
    public private(set) var totalDroppedPackets: Int = 0
    public private(set) var totalDeliveredPackets: Int = 0

    public init(
        bandwidthMbps: Double = 10.0,
        oneWayLatencySeconds: TimeInterval = 0.025,
        lossRate: Double = 0.0,
        seed: UInt64 = 0x1234_5678_9ABC_DEF0
    ) {
        self.bandwidthMbps = max(0.1, bandwidthMbps)
        self.oneWayLatencySeconds = max(0.0, oneWayLatencySeconds)
        self.lossRate = max(0.0, min(1.0, lossRate))
        self.rng = DeterministicRNG(seed: seed)
    }

    public func enqueue(_ packet: Packet, sizeBytes: Int, at sendAt: TimeInterval) {
        nextSeq &+= 1
        pendingSubmissions.append(
            ScheduledSubmission(seq: nextSeq, packet: packet, sizeBytes: max(1, sizeBytes), sendAt: sendAt)
        )
    }

    private func flushSubmissions(upTo now: TimeInterval) {
        guard !pendingSubmissions.isEmpty else { return }
        var ready: [ScheduledSubmission] = []
        var future: [ScheduledSubmission] = []
        future.reserveCapacity(pendingSubmissions.count)
        for sub in pendingSubmissions {
            if sub.sendAt <= now {
                ready.append(sub)
            } else {
                future.append(sub)
            }
        }
        guard !ready.isEmpty else { return }
        pendingSubmissions = future

        // Process strictly in chronological `sendAt` order (tie-break by enqueue sequence)
        ready.sort { ($0.sendAt, $0.seq) < ($1.sendAt, $1.seq) }

        for sub in ready {
            totalSentPackets += 1
            let txStart = max(sub.sendAt, serializerBusyUntil)
            let txDuration = (Double(sub.sizeBytes) * 8.0) / (max(0.1, bandwidthMbps) * 1_000_000.0)
            let txEnd = txStart + txDuration
            serializerBusyUntil = txEnd

            if blackoutActive || (lossRate > 0 && rng.nextUnitDouble() < lossRate) {
                totalDroppedPackets += 1
                continue
            }

            var deliverAt = txEnd + oneWayLatencySeconds
            if stallReleaseAt > sub.sendAt && deliverAt < stallReleaseAt {
                let stalledCount = queue.filter { $0.deliverAt >= stallReleaseAt }.count
                let burstOffset = min(stallBurstSpreadSeconds, Double(stalledCount) * 0.001)
                deliverAt = stallReleaseAt + burstOffset
            }
            queue.append(InFlightPacket(packet: sub.packet, sizeBytes: sub.sizeBytes, sentAt: sub.sendAt, deliverAt: deliverAt))
        }
    }

    public func drainArrivals(upTo now: TimeInterval) -> [InFlightPacket] {
        flushSubmissions(upTo: now)
        guard !queue.isEmpty else { return [] }
        var arrived: [InFlightPacket] = []
        var remaining: [InFlightPacket] = []
        remaining.reserveCapacity(queue.count)
        for item in queue {
            if item.deliverAt <= now {
                arrived.append(item)
                totalDeliveredPackets += 1
            } else {
                remaining.append(item)
            }
        }
        queue = remaining
        arrived.sort { $0.deliverAt < $1.deliverAt }
        return arrived
    }

    public var queuedPacketCount: Int { queue.count + pendingSubmissions.count }

    public func currentQueueBacklogSeconds(at now: TimeInterval) -> TimeInterval {
        flushSubmissions(upTo: now)
        return max(0, serializerBusyUntil - now)
    }

    public func reset() {
        serializerBusyUntil = 0
        nextSeq = 0
        pendingSubmissions.removeAll()
        queue.removeAll()
        totalSentPackets = 0
        totalDroppedPackets = 0
        totalDeliveredPackets = 0
    }
}

/// Bidirectional virtual-clock simulated network link between Host and Client.
public final class SimulatedNetworkLink {
    public let hostToClientUDP: SimulatedPipe<OuterPacket>
    public let clientToHostUDP: SimulatedPipe<OuterPacket>
    public let hostToClientTCP: SimulatedPipe<OuterPacket>
    public let clientToHostTCP: SimulatedPipe<OuterPacket>

    public init(
        downlinkMbps: Double = 10.0,
        uplinkMbps: Double = 10.0,
        rttSeconds: TimeInterval = 0.050,
        udpLossRate: Double = 0.0,
        seed: UInt64 = 0x57EF_2026
    ) {
        let oneWay = max(0, rttSeconds * 0.5)
        self.hostToClientUDP = SimulatedPipe(bandwidthMbps: downlinkMbps, oneWayLatencySeconds: oneWay, lossRate: udpLossRate, seed: seed)
        self.clientToHostUDP = SimulatedPipe(bandwidthMbps: uplinkMbps, oneWayLatencySeconds: oneWay, lossRate: udpLossRate, seed: seed ^ 0xA5A5)
        self.hostToClientTCP = SimulatedPipe(bandwidthMbps: downlinkMbps, oneWayLatencySeconds: oneWay, lossRate: 0.0, seed: seed ^ 0x1111)
        self.clientToHostTCP = SimulatedPipe(bandwidthMbps: uplinkMbps, oneWayLatencySeconds: oneWay, lossRate: 0.0, seed: seed ^ 0x2222)
    }

    public func setRTTSeconds(_ rtt: TimeInterval) {
        let oneWay = max(0, rtt * 0.5)
        hostToClientUDP.oneWayLatencySeconds = oneWay
        clientToHostUDP.oneWayLatencySeconds = oneWay
        hostToClientTCP.oneWayLatencySeconds = oneWay
        clientToHostTCP.oneWayLatencySeconds = oneWay
    }

    public func setDownlinkBandwidthMbps(_ mbps: Double) {
        hostToClientUDP.bandwidthMbps = max(0.1, mbps)
        hostToClientTCP.bandwidthMbps = max(0.1, mbps)
    }
}

/// Protocol-conforming fake `ClientTransportLayer` backed by `SimulatedNetworkLink` for deterministic testing.
public final class FakeClientTransport: ClientTransportLayer, @unchecked Sendable {
    public var onEvent: (@Sendable (ClientLinkID, ClientTransportEvent) -> Void)?
    public var onUDPDatagram: (@Sendable (OuterPacket) -> Void)?
    public var onBytesTransferred: (@Sendable (_ rx: Int, _ tx: Int) -> Void)?

    private let link: SimulatedNetworkLink
    private var nowProvider: () -> TimeInterval
    private var currentLink: ClientLinkID = 0
    public private(set) var isConnected: Bool = false
    public private(set) var isUDPStarted: Bool = false

    public init(link: SimulatedNetworkLink, nowProvider: @escaping () -> TimeInterval) {
        self.link = link
        self.nowProvider = nowProvider
    }

    public func connect(link: ClientLinkID, address: String, port: UInt16) {
        currentLink = link
        isConnected = true
        onEvent?(link, .tcpReady)
    }

    public func startUDP(address: String, port: UInt16) {
        isUDPStarted = true
    }

    public func disconnect() {
        isConnected = false
        isUDPStarted = false
    }

    public func sendTCP(_ packet: OuterPacket) {
        let size = packet.encodeTCPFramed().count
        onBytesTransferred?(0, size)
        link.clientToHostTCP.enqueue(packet, sizeBytes: size, at: nowProvider())
    }

    public func sendUDP(_ packet: OuterPacket) {
        let size = packet.encode().count
        onBytesTransferred?(0, size)
        link.clientToHostUDP.enqueue(packet, sizeBytes: size, at: nowProvider())
    }

    public func pumpIncoming(upTo now: TimeInterval) {
        for pkt in link.hostToClientTCP.drainArrivals(upTo: now) {
            onBytesTransferred?(pkt.sizeBytes, 0)
            onEvent?(currentLink, .tcpPacket(pkt.packet))
        }
        for pkt in link.hostToClientUDP.drainArrivals(upTo: now) {
            onBytesTransferred?(pkt.sizeBytes, 0)
            onUDPDatagram?(pkt.packet)
        }
    }
}

extension ReassemblyResult {
    var completedFrame: EncodedVideoFrame? { completed.last?.frame }
}

extension LinkEstimator {
    /// Records an acknowledgement that arrives at `now`, `rttMs` after its frame was sent.
    func recordAck(rttMs: Double, bytesPerSec: Double? = nil, now: TimeInterval) {
        let sentAt = now - rttMs / 1_000
        recordAckDelivery(rttMs: rttMs, frameSentAt: sentAt, oldestAckedSentAt: sentAt, deliveryRateSampleBps: bytesPerSec, now: now)
    }
}

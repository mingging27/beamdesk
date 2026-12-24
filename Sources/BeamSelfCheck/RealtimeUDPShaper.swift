import Foundation

/// A slow and lossy network between two local sockets: limited bandwidth, a fixed delay one way and random loss.
final class RealtimeUDPShaper: @unchecked Sendable {
    private let queue: DispatchQueue
    private let bandwidthBps: Double
    private let oneWayDelaySeconds: TimeInterval
    private let lossRate: Double
    private var rngState: UInt64
    private let deliver: @Sendable (Data) -> Void

    private var serializerBusyUntil: TimeInterval = 0
    private var pending: [(deliverAt: TimeInterval, data: Data)] = []
    private var head: Int = 0
    private var timer: DispatchSourceTimer?
    private var stopped = false

    init(
        label: String,
        bandwidthMbps: Double,
        oneWayDelaySeconds: TimeInterval,
        lossRate: Double,
        seed: UInt64,
        deliver: @escaping @Sendable (Data) -> Void
    ) {
        self.queue = DispatchQueue(label: "com.beamdesk.selfcheck.shaper.\(label)", qos: .userInteractive)
        self.bandwidthBps = max(100_000.0, bandwidthMbps * 1_000_000.0 / 8.0)
        self.oneWayDelaySeconds = max(0, oneWayDelaySeconds)
        self.lossRate = max(0, min(1, lossRate))
        self.rngState = seed == 0 ? 1 : seed
        self.deliver = deliver
    }

    func send(_ data: Data) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let txStart = max(now, self.serializerBusyUntil)
            let txDur = Double(max(1, data.count + 28)) / self.bandwidthBps
            let txEnd = txStart + txDur
            self.serializerBusyUntil = txEnd

            // Deterministic xorshift64* packet drop
            if self.lossRate > 0 && self.nextUnitDouble() < self.lossRate {
                return
            }

            let deliverAt = txEnd + self.oneWayDelaySeconds
            self.pending.append((deliverAt: deliverAt, data: data))
            self.scheduleNextOnQueue()
        }
    }

    func stop() {
        queue.sync {
            stopped = true
            timer?.cancel()
            timer = nil
            pending.removeAll()
            head = 0
        }
    }

    private func nextUnitDouble() -> Double {
        var x = rngState
        x ^= x >> 12
        x ^= x << 25
        x ^= x >> 27
        rngState = x
        let v = x &* 2685821657736338717
        return Double(v >> 11) / Double(UInt64(1) << 53)
    }

    private func scheduleNextOnQueue() {
        let now = ProcessInfo.processInfo.systemUptime
        while head < pending.count && pending[head].deliverAt <= now + 0.0005 {
            let item = pending[head]
            head += 1
            deliver(item.data)
        }
        if head >= pending.count {
            pending.removeAll(keepingCapacity: true)
            head = 0
            timer?.cancel()
            timer = nil
            return
        }
        if head >= 256 {
            pending.removeFirst(head)
            head = 0
        }

        let delay = max(0.0005, pending[head].deliverAt - ProcessInfo.processInfo.systemUptime)
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + delay, leeway: .microseconds(500))
        t.setEventHandler { [weak self] in
            self?.scheduleNextOnQueue()
        }
        timer = t
        t.resume()
    }
}

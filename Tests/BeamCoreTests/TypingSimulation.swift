import Foundation
@testable import BeamCore

/// Somebody types on the iPad while it reaches the Mac through a phone. Everything between a key press and the changed
/// picture runs on a virtual clock, with the app's own flow control, packets, reassembly and decode queue. Only the
/// phone, the encoder, the decoder, the screen and the program that is typed into are models.
final class TypingSimulation {
    /// What the way through the phone is like.
    struct Network {
        var oneWay: TimeInterval = 0.025
        var jitter: TimeInterval = 0.006
        var megabitsPerSecond = 20.0
        /// The operator lets this much through and throws the rest away, as some do once a data plan is used up.
        var policedMegabitsPerSecond: Double?
        /// Share of all packets that disappear one by one.
        var lossRate = 0.0
        /// Share of the time in which nothing gets through, in pieces of about `outageLength`.
        var outageRate = 0.0
        var outageLength: TimeInterval = 0.015
        /// The phone holds everything back for `stallLength`, then delivers it at once.
        var stallEvery: TimeInterval?
        var stallLength: TimeInterval = 0.4
        /// For a while the phone gets less through to the Mac than usual. Whatever is more than that waits in a long line.
        var narrowUplink: (kilobitsPerSecond: Double, during: ClosedRange<TimeInterval>)?
        /// A phone's radio dozes off when nothing passes for this long, and then listens only once per `wakeEvery`.
        var dozesAfter: TimeInterval?
        var wakeEvery: TimeInterval = 0.16
    }

    /// Pointing is moving the mouse about and clicking. Hammering is clicking as fast as a hand can.
    enum Activity { case typing, scrolling, pointing, hammering }

    struct Result {
        /// From the key press until its effect was on the screen, in milliseconds.
        var delays: [Double] = []
        var keyframes = 0
        var keysPressed = 0
        /// Pictures with something new in them, per second in which the screen moved.
        var picturesPerSecond: Double { Double(picturesShown) / secondsInMotion }
        var picturesShown = 0
        var secondsInMotion = 0.0
        /// How often the quality went down.
        var qualityDrops = 0

        func percentile(_ p: Double) -> Double { LatencyMetricsTracker.percentile(sorted: delays.sorted(), p: p) }
        var summary: String {
            String(
                format: "p50 %.0f  p95 %.0f  p99 %.0f  max %.0f ms  (%d of %d keys, %d keyframes, %.0f pictures/s, %d quality drops)",
                percentile(0.5), percentile(0.95), percentile(0.99), delays.max() ?? 0, delays.count, keysPressed, keyframes,
                secondsInMotion > 0 ? picturesPerSecond : 0.0, qualityDrops
            )
        }
    }

    private enum Direction: Int { case up, down }

    private struct Picture {
        var newestKey: Int
        var isKeyframe = false
    }

    // MARK: - The app's own parts

    private let flow: InFlightFrameController
    private let sendQueue = OrderedVideoSendQueue()
    private var sentFrames = SentFrameStore()
    private var parityToSendLater: [UInt32: VideoShardPacket] = [:]
    private let announcer = LatestFrameAnnouncer()
    private let reassembler = FrameReassembler()
    private let acks = ClientAckAccumulator()
    private let keyframeRequests = KeyframeRequestScheduler(minIntervalSeconds: 0.25)
    private let decodeQueue = DecodeQueueGate<Int>()
    private let drawGate = CoalescingDrawGate<Int>()
    private var backlog = UplinkBacklog()
    private var heldMovement = HeldMovement()

    // MARK: - Models

    private let network: Network
    private let activity: Activity
    private var fps: Int
    private var bitrateKbps: Int
    private let config: StreamConfig
    private let path: TransportPathKind?
    /// nil keeps the quality.
    private let quality: CodingQualityController?
    private var settling = LinkSettling(startedAt: 0)
    private var lastRTT: TimeInterval = 0
    private var reportedLoss = (rate: 0.0, samples: 0)
    private var random = DeterministicRNG(seed: 0x7E57_2026)
    private var events: [(at: TimeInterval, order: Int, run: () -> Void)] = []
    private var order = 0
    private var now: TimeInterval = 0
    private var result = Result()
    private let duration: TimeInterval

    private var credit = (bytes: 0.0, at: 0.0)
    private var busyUntil = [0.0, 0.0]
    private var lastArrival = [0.0, 0.0]
    private var lastRadioActivity: TimeInterval = 0
    private var outages: [ClosedRange<TimeInterval>] = []
    private var stalls: [ClosedRange<TimeInterval>] = []

    private var pressedAt: [TimeInterval] = []
    private var shownKeys = 0

    private var screenKey = -1
    private var isScreenDirty = false
    private var isCaptureScheduled = false
    private var lastCaptureAt: TimeInterval = -1
    private var waitingPicture: Picture?
    private var newestPicture: Picture?
    private var wantsKeyframe = true
    private var lastKeyframeReencodeAt: TimeInterval = -1
    private var frameNumber: UInt32 = 0
    private var pictures: [UInt32: Picture] = [:]
    private var encoderFreeAt: TimeInterval = 0
    private var pumpAt: TimeInterval?
    private var isDecoding = false

    /// Keeps this quality all the time.
    convenience init(_ activity: Activity = .typing, on network: Network, fps: Int = 30, bitrateKbps: Int = 8_000, seconds: TimeInterval = 120) {
        self.init(activity, on: network, config: StreamConfig(fps: fps, targetBitrateKbps: bitrateKbps), path: nil, seconds: seconds)
    }

    /// Adapts the quality as the app does.
    convenience init(_ activity: Activity = .typing, on network: Network, path: TransportPathKind, seconds: TimeInterval = 120) {
        self.init(activity, on: network, config: StreamConfig(), path: path, seconds: seconds)
    }

    private init(_ activity: Activity, on network: Network, config: StreamConfig, path: TransportPathKind?, seconds: TimeInterval) {
        self.network = network
        self.activity = activity
        self.config = config
        self.path = path
        let start = path.map { config.limited(to: $0, isSettled: false) } ?? config
        fps = start.fps
        bitrateKbps = start.targetBitrateKbps
        duration = seconds
        let estimator = LinkEstimator()
        flow = InFlightFrameController(targetFPS: start.fps, linkEstimator: estimator)
        quality = path == nil ? nil : CodingQualityController(config: start, linkEstimator: estimator)
        planTrouble()
    }

    func run() -> Result {
        captureScreen(newestKey: -1)
        every(0.05) { [unowned self] in self.hostMaintenance() }
        every(0.1) { [unowned self] in self.clientMaintenance() }
        every(1) { [unowned self] in
            let loss = self.reassembler.recentLossStats(now: self.now)
            self.sendTCP(bytes: 180) { [unowned self] in self.lossReported(rate: loss.lossRate, samples: loss.sampleCount) }
        }
        ping()
        switch activity {
        case .typing: type(from: 1)
        case .scrolling: scroll(from: 1)
        case .pointing: point(from: 1)
        case .hammering: hammer(from: 1)
        }
        while let next = events.first, next.at <= duration + 3 {
            events.removeFirst()
            now = next.at
            next.run()
        }
        return result
    }

    // MARK: - Clock

    private func at(_ time: TimeInterval, _ run: @escaping () -> Void) {
        order += 1
        let index = events.firstIndex { $0.at > time } ?? events.endIndex
        events.insert((max(time, now), order, run), at: index)
    }

    private func after(_ delay: TimeInterval, _ run: @escaping () -> Void) { at(now + delay, run) }

    private func every(_ interval: TimeInterval, _ run: @escaping () -> Void) {
        after(interval) { [unowned self] in
            run()
            self.every(interval, run)
        }
    }

    private func random(_ range: ClosedRange<Double>) -> Double {
        range.lowerBound + (range.upperBound - range.lowerBound) * random.nextUnitDouble()
    }

    // MARK: - The phone

    private func planTrouble() {
        var time = 1.0
        while network.outageRate > 0, time < duration {
            let length = random(0.5 * network.outageLength...1.5 * network.outageLength)
            time += random(0.2...1.8) * network.outageLength / network.outageRate
            outages.append(time...(time + length))
        }
        time = 1.0
        while let gap = network.stallEvery, time < duration {
            time += random(0.6 * gap...1.4 * gap)
            stalls.append(time...(time + random(0.7 * network.stallLength...1.3 * network.stallLength)))
        }
    }

    /// Carries one packet and returns whether it gets through.
    @discardableResult
    private func send(_ direction: Direction, bytes: Int, _ deliver: @escaping () -> Void) -> Bool {
        let lane = direction.rawValue
        if direction == .down, let limit = network.policedMegabitsPerSecond.map({ $0 * 125_000 }) {
            // At most what fits into a tenth of a second passes at once.
            credit.bytes = min(0.1 * limit, credit.bytes + (now - credit.at) * limit)
            credit.at = now
            guard credit.bytes >= Double(bytes) else { return false }
            credit.bytes -= Double(bytes)
        }
        let startsAt = max(busyUntil[lane], now)
        var bitsPerSecond = network.megabitsPerSecond * 1_000_000
        if direction == .up, let narrow = network.narrowUplink, narrow.during.contains(startsAt) { bitsPerSecond = narrow.kilobitsPerSecond * 1_000 }
        busyUntil[lane] = startsAt + Double(bytes) * 8 / bitsPerSecond
        let atRadio = busyUntil[lane] + network.oneWay * (direction == .down ? 0.6 : 0.1)
        guard random.nextUnitDouble() >= network.lossRate, !outages.contains(where: { $0.contains(atRadio) }) else { return false }
        at(atRadio) { [unowned self] in
            var time = self.now
            if let dozesAfter = self.network.dozesAfter, time - self.lastRadioActivity > dozesAfter {
                // The phone may send at any time, but it hears the network only when it wakes up.
                time = direction == .up ? time + 0.012 : (time / self.network.wakeEvery).rounded(.up) * self.network.wakeEvery
            }
            if let stall = self.stalls.first(where: { $0.contains(time) }) { time = stall.upperBound }
            self.lastRadioActivity = max(self.lastRadioActivity, time)
            let rest = self.network.oneWay * (direction == .down ? 0.4 : 0.9) + self.random(0...self.network.jitter)
            self.lastArrival[lane] = max(self.lastArrival[lane] + 0.00005, time + rest)
            self.at(self.lastArrival[lane], deliver)
        }
        return true
    }

    // MARK: - TCP

    private struct Segment {
        let number: Int
        let bytes: Int
        let deliver: () -> Void
    }

    private var nextSegment = 0
    private var expectedSegment = 0
    private var arrivedSegments: [Int: () -> Void] = [:]
    private var lostSegments: [Int: Segment] = [:]

    /// Everything after a lost segment waits until it was sent again.
    private func sendTCP(bytes: Int, _ deliver: @escaping () -> Void) {
        transmit(Segment(number: nextSegment, bytes: bytes + 60, deliver: deliver))
        nextSegment += 1
    }

    private func transmit(_ segment: Segment) {
        let roundTrip = 2 * network.oneWay
        let gotThrough = send(.up, bytes: segment.bytes) { [unowned self] in
            self.arrivedSegments[segment.number] = segment.deliver
            while let next = self.arrivedSegments.removeValue(forKey: self.expectedSegment) {
                self.expectedSegment += 1
                next()
            }
            // The acknowledgement of a later segment gives the loss of an earlier one away.
            for lost in self.lostSegments.values where lost.number < segment.number {
                self.after(self.network.oneWay + roundTrip / 4) { [unowned self] in self.retransmit(lost.number) }
            }
        }
        if !gotThrough {
            lostSegments[segment.number] = segment
            after(2 * roundTrip + 0.2) { [unowned self] in self.retransmit(segment.number) }
        }
    }

    private func retransmit(_ number: Int) {
        guard let segment = lostSegments.removeValue(forKey: number) else { return }
        transmit(segment)
    }

    // MARK: - Typing

    private func type(from start: TimeInterval) {
        var time = start
        while time < duration {
            for _ in 0..<Int(random(3...8)) {
                let press = time
                at(press) { [unowned self] in self.press() }
                time += random(0.09...0.16)
            }
            time += random(0.15...0.6)
        }
    }

    private func point(from start: TimeInterval) {
        var time = start
        while time < duration {
            let click = time + random(0.4...1.2)
            for movement in stride(from: time, to: click, by: 1.0 / 60) {
                at(movement) { [unowned self] in self.moveMouse() }
            }
            at(click) { [unowned self] in self.press() }
            time = click + random(0.1...0.6)
        }
    }

    private func hammer(from start: TimeInterval) {
        var time = start
        while time < duration {
            let end = min(duration, time + random(1.5...4))
            while time < end {
                at(time) { [unowned self] in self.press() }
                time += random(0.12...0.17)
            }
            time += random(0.5...1.5)
        }
    }

    /// The whole picture changes with every refresh. Counts how old each change is when it becomes visible.
    private func scroll(from start: TimeInterval) {
        for gesture in stride(from: start, to: duration, by: 2) {
            result.secondsInMotion += 1.5
            for step in 0..<90 {
                at(gesture + Double(step) / 60) { [unowned self] in
                    self.pressedAt.append(self.now)
                    self.result.keysPressed += 1
                    self.screenChanged(newestKey: self.pressedAt.count - 1)
                }
            }
        }
    }

    private func press() {
        let key = pressedAt.count
        pressedAt.append(now)
        result.keysPressed += 1
        sendInput { [unowned self] in
            // The program draws the letter and, half of the time, something else a little later.
            self.after(self.random(0.015...0.03)) { [unowned self] in self.screenChanged(newestKey: key) }
            if self.random.nextUnitDouble() < 0.5 {
                self.after(self.random(0.05...0.08)) { [unowned self] in self.screenChanged(newestKey: key) }
            }
        }
        after(0.07) { [unowned self] in self.sendInput {} }
    }

    // MARK: - Clicks, keys and movements, like `InputSender` and `ClientConnection`

    private var effects: [() -> Void] = []
    private var sentInputs: [(input: TrackedInputPacket, at: TimeInterval)] = []
    private var inputsRepeatedAt: TimeInterval = -10
    private var lastInputAt: TimeInterval = -10
    private var lastPingAt: TimeInterval = -10
    private var pause: TimeInterval { backlog.pause(at: now) }
    private var inputOrder = InputOrder()

    private func sendInput(_ effect: @escaping () -> Void) {
        sendHeldMovement(evenIfEarly: true)
        let input = TrackedInputPacket(inputID: UInt32(effects.count), event: .keyDown(macKeyCode: 0))
        effects.append(effect)
        sentInputs.append((input, now))
        lastInputAt = now
        let numbered = NumberedInputs(first: UInt32(sentInputs.count), inputs: [input])
        sendTCP(bytes: 100) { [unowned self] in self.received(numbered) }
        if now - inputsRepeatedAt >= 2 * pause { repeatInputs() }
    }

    private func moveMouse() {
        lastInputAt = now
        _ = heldMovement.hold(.mouseMove(x: 0, y: 0, seq: 0))
        sendHeldMovement()
    }

    private func sendHeldMovement(evenIfEarly: Bool = false) {
        if heldMovement.take(at: now, pause: evenIfEarly ? 0 : pause) != nil { send(.up, bytes: 140) {} }
    }

    private func repeatInputs() {
        let recent = sentInputs.suffix(8).filter { now - $0.at <= 0.3 }
        guard !recent.isEmpty else { return }
        inputsRepeatedAt = now
        let numbered = NumberedInputs(first: UInt32(sentInputs.count - recent.count + 1), inputs: recent.map(\.input))
        send(.up, bytes: 120 + 15 * recent.count) { [unowned self] in self.received(numbered) }
    }

    private func received(_ inputs: NumberedInputs) {
        for input in inputOrder.received(inputs) { effects[Int(input.inputID)]() }
    }

    private func ping() {
        after(now - lastInputAt < 1.5 ? 0.025 : 0.1) { [unowned self] in self.ping() }
        sendHeldMovement()
        if pause == 0, let last = sentInputs.last, now - last.at < 0.1 { repeatInputs() }
        guard now - lastPingAt >= pause else { return }
        lastPingAt = now
        backlog.pingSent(at: now)
        let sentAt = now
        send(.up, bytes: 140) { [unowned self, lastRTT] in
            self.pingArrived(lastRTT: lastRTT)
            let reachedMacAt = self.now
            self.send(.down, bytes: 150) { [unowned self] in self.pongArrived(sentAt: sentAt, reachedMacAt: reachedMacAt) }
        }
    }

    private func pongArrived(sentAt: TimeInterval, reachedMacAt: TimeInterval) {
        lastRTT = now - sentAt
        backlog.pingAnswered(sentAt: sentAt, reachedMacAt: reachedMacAt, at: now)
        reassembler.roundTrip += (lastRTT - reassembler.roundTrip) / 8
        act(on: reassembler.somethingElseArrived(now: now))
    }

    private func pingArrived(lastRTT: TimeInterval) {
        guard let quality, path == .tailscale, !settling.isSettled else { return }
        settling.pingArrived(at: now, rtt: lastRTT)
        guard settling.isSettled else { return }
        let limits = config.limited(to: .tailscale, isSettled: true)
        _ = quality.raiseLimits(fps: limits.fps, bitrateKbps: limits.targetBitrateKbps)
        useQuality(of: quality)
    }

    // MARK: - The Mac

    private func screenChanged(newestKey: Int) {
        screenKey = max(screenKey, newestKey)
        isScreenDirty = true
        guard !isCaptureScheduled else { return }
        isCaptureScheduled = true
        let refresh = 1.0 / 60
        let nextRefresh = (now / refresh).rounded(.up) * refresh
        at(max(nextRefresh, lastCaptureAt + 1 / Double(fps))) { [unowned self] in
            self.isCaptureScheduled = false
            self.isScreenDirty = false
            self.captureScreen(newestKey: self.screenKey)
        }
    }

    private func captureScreen(newestKey: Int) {
        lastCaptureAt = now
        let picture = Picture(newestKey: newestKey)
        newestPicture = picture
        switch flow.onCaptureArrival(now: now, isSendingKeyframe: sendQueue.isSendingKeyframe(at: now)) {
        case .encodeImmediately:
            encode(picture, emptiesSlot: waitingPicture != nil)
        case .deferToWaitingSlot:
            waitingPicture = picture
        }
    }

    private func drainWaitingPicture() {
        guard let picture = waitingPicture,
              flow.canEncodeNow(now: now, isSendingKeyframe: sendQueue.isSendingKeyframe(at: now)) else { return }
        encode(picture, emptiesSlot: true)
    }

    private func encode(_ picture: Picture, emptiesSlot: Bool) {
        waitingPicture = nil
        var picture = picture
        picture.isKeyframe = wantsKeyframe
        wantsKeyframe = false
        flow.didBeginEncoding(fromPendingSlot: emptiesSlot)
        // A keyframe in the middle needs a new encoder session.
        encoderFreeAt = max(encoderFreeAt, now) + (picture.isKeyframe ? 0.035 : 0.013)
        at(encoderFreeAt) { [unowned self] in self.encoded(picture) }
    }

    private func encoded(_ picture: Picture) {
        frameNumber += 1
        pictures[frameNumber] = picture
        let bytes = picture.isKeyframe
            ? flow.keyframeBudgetBytes(isCongested: quality?.isCurrentlyCongested ?? false, fallbackKbps: bitrateKbps, now: now)
            : Int(activity == .typing ? random(1_200...6_000) : random(0.7...1.3) * Double(bitrateKbps * 125 / fps))
        if picture.isKeyframe {
            result.keyframes += 1
            sendQueue.reservePendingKeyframe()
        }
        flow.didSubmitFrame(frameID: frameNumber, wireBytes: bytes, now: now)
        let frame = EncodedVideoFrame(
            frameID: frameNumber,
            timestampUs: UInt64(now * 1_000_000),
            codec: .hevc,
            isKeyframe: picture.isKeyframe,
            width: 2360,
            height: 1534,
            payload: Data(count: bytes)
        )
        var shards = FrameChunker.chunk(frame: frame, fecEnabled: true, fecGroupSize: picture.isKeyframe ? 4 : 8)
        sentFrames.add(shards)
        flow.updateFrameWireBytes(frameID: frameNumber, wireBytes: shards.reduce(0) { $0 + $1.encodeInner().count + 32 })
        if !picture.isKeyframe, shards.last?.group == 0 { parityToSendLater[frameNumber] = shards.removeLast() }
        enqueue(shards, isKeyframe: picture.isKeyframe)
        if picture.isKeyframe { sendQueue.releasePendingKeyframe() }
        pump()
    }

    private var bytesPerSecond: Double {
        let isCongested = quality?.isCurrentlyCongested ?? false
        let estimate = flow.pacingBandwidthBytesPerSec(isCongested: isCongested, fallbackKbps: bitrateKbps, now: now)
        return PacketPacer.bytesPerSecond(estimate: estimate, isCongested: isCongested)
    }

    private func enqueue(_ shards: [VideoShardPacket], isKeyframe: Bool) {
        guard let frameID = shards.first?.frameID else { return }
        let packets = shards.map {
            (packet: OuterPacket(type: .encryptedMedia, payload: $0.encodeInner()), sizeBytes: $0.payload.count + 130)
        }
        sendQueue.enqueueFrame(frameID: frameID, isKeyframe: isKeyframe, packets: packets, bytesPerSecond: bytesPerSecond, now: now)
    }

    private func sendAgain(_ frames: [MissingShards]) {
        let shards = frames.flatMap { sentFrames.shards(for: $0) }
        let sizes = shards.map { $0.payload.count + 130 }
        let offsets = PacketPacer.planSendOffsets(shardSizes: sizes, isKeyframe: false, bytesPerSecond: bytesPerSecond)
        for (index, shard) in shards.enumerated() {
            after(offsets[index]) { [unowned self] in
                self.send(.down, bytes: sizes[index]) { [unowned self] in self.received(shard) }
            }
        }
    }

    private func pump() {
        let due = sendQueue.popDueShards(upTo: now)
        for item in due.shards {
            guard let shard = VideoShardPacket.decodeInner(item.packet.payload) else { continue }
            send(.down, bytes: item.sizeBytes) { [unowned self] in self.received(shard) }
            guard item.isLastShardOfFrame else { continue }
            announcer.noteFrameSent(frameID: item.frameID, at: now)
            if let parity = parityToSendLater.removeValue(forKey: item.frameID) {
                after(0.018) { [unowned self] in
                    self.send(.down, bytes: parity.payload.count + 130) { [unowned self] in self.received(parity) }
                }
            }
        }
        if !due.completedKeyframeFrameIDs.isEmpty { drainWaitingPicture() }
        if let next = due.nextDueTime, pumpAt.map({ $0 > next || $0 <= now }) ?? true {
            pumpAt = next
            at(max(next, now + 0.0005)) { [unowned self] in
                self.pumpAt = nil
                self.pump()
            }
        }
    }

    private func hostMaintenance() {
        if let notice = announcer.nextNoticeIfDue(now: now) {
            send(.down, bytes: 120) { [unowned self] in
                self.act(on: self.reassembler.hostAnnounced(latestFrameID: notice.latestFrameID, now: self.now))
            }
        }
        if flow.shouldSendRecoveryKeyframe(now: now, isSendingKeyframe: sendQueue.isSendingKeyframe(at: now)) {
            adaptQuality(isAckStalled: true)
            sendKeyframeNow()
        }
    }

    private func keyframeRequested() {
        guard !sendQueue.isSendingKeyframe(at: now) else { return }
        wantsKeyframe = true
        if now - lastKeyframeReencodeAt >= 0.15, now - lastCaptureAt >= 0.04 {
            lastKeyframeReencodeAt = now
            sendKeyframeNow()
        }
    }

    private func sendKeyframeNow() {
        guard let picture = waitingPicture ?? newestPicture else { return }
        wantsKeyframe = true
        encode(picture, emptiesSlot: waitingPicture != nil)
    }

    private func received(_ ack: FrameAckPacket) {
        let result = flow.onFrameAck(ack, now: now)
        if result.accepted { adaptQuality() }
        if result.shouldDrainPendingSlot { drainWaitingPicture() }
    }

    private func adaptQuality(isAckStalled: Bool = false) {
        guard let quality else { return }
        _ = quality.evaluate(
            now: now,
            lossRate1s: reportedLoss.rate,
            lossSampleCount1s: reportedLoss.samples,
            deferredCaptureRatio1s: flow.deferredCaptureRatio1s(now: now),
            isAckStalled: isAckStalled
        )
        useQuality(of: quality)
    }

    private func lossReported(rate: Double, samples: Int) {
        reportedLoss = (rate, samples)
        if samples >= 20, rate >= 0.05 { adaptQuality() }
    }

    private func useQuality(of quality: CodingQualityController) {
        if quality.currentBitrateKbps < bitrateKbps { result.qualityDrops += 1 }
        fps = quality.currentFPS
        bitrateKbps = quality.currentBitrateKbps
        flow.updateTargetFPS(fps)
    }

    // MARK: - The iPad

    private func received(_ shard: VideoShardPacket) {
        acks.noteFrameObserved(shard.frameID)
        act(on: reassembler.ingest(shard, now: now))
    }

    private func act(on found: ReassemblyResult) {
        if let newest = found.abandonedFrameIDs.last { acknowledge(newest, flags: .abandoned) }
        if !found.missing.isEmpty {
            send(.up, bytes: 130) { [unowned self] in self.sendAgain(found.missing) }
        }
        for frame in found.completed.map(\.frame) { decode(frame.frameID, isKeyframe: frame.isKeyframe) }
        if found.shouldRequestKeyframe { requestKeyframe() }
    }

    private func requestKeyframe() {
        guard keyframeRequests.requestNow(now: now) else { return }
        sendTCP(bytes: 120) { [unowned self] in self.keyframeRequested() }
    }

    private func clientMaintenance() {
        if let ack = acks.latestAckForRetransmit(at: now, pause: pause) { send(ack) }
        act(on: reassembler.poll(now: now))
        let isWaiting = reassembler.isAwaitingKeyframe || decodeQueue.isAwaitingKeyframe
        if keyframeRequests.pollRetry(isAwaitingKeyframe: isWaiting, isReceivingKeyframe: reassembler.isReceivingKeyframe, now: now) {
            sendTCP(bytes: 120) { [unowned self] in self.keyframeRequested() }
        }
    }

    private func acknowledge(_ frameID: UInt32, flags: FrameAckFlags = []) {
        if let ack = acks.markProcessed(frameID: frameID, flags: flags, at: now) { send(ack) }
    }

    private func send(_ ack: FrameAckPacket) {
        send(.up, bytes: 120) { [unowned self] in self.received(ack) }
    }

    private func decode(_ frameID: UInt32, isKeyframe: Bool) {
        let outcome = decodeQueue.enqueue(frameID: frameID, isKeyframe: isKeyframe, item: Int(frameID))
        if let newest = outcome.flushedFrameIDs.max() { acknowledge(newest, flags: [.abandoned, .decodeQueueOverflow]) }
        if outcome.shouldRequestKeyframe {
            reassembler.markAwaitingKeyframe()
            requestKeyframe()
        }
        if outcome.shouldScheduleDrain, !isDecoding { decodeNext() }
    }

    /// Measured on the iPad Air 4: about 7 ms per frame, one after the other.
    private func decodeNext() {
        guard let entry = decodeQueue.popNext() else {
            isDecoding = false
            return
        }
        isDecoding = true
        after(0.007) { [unowned self] in
            self.draw(entry.frameID)
            self.decodeNext()
        }
    }

    private func draw(_ frameID: UInt32) {
        let outcome = drawGate.submit(payload: Int(frameID), frameID: frameID, ackedInputID: 0)
        if let superseded = outcome.supersededFrameID { acknowledge(superseded, flags: .superseded) }
        guard outcome.shouldScheduleDraw else { return }
        // Drawn before the next refresh, visible one refresh later.
        let refresh = 1.0 / 60
        let drawnAt = ((now + 0.002) / refresh).rounded(.up) * refresh
        at(drawnAt) { [unowned self] in
            guard let slot = self.drawGate.consumeForDraw().freshSlot else { return }
            self.after(refresh) { [unowned self] in self.shown(slot.frameID) }
        }
    }

    private func shown(_ frameID: UInt32) {
        acknowledge(frameID)
        guard let picture = pictures[frameID] else { return }
        if shownKeys <= picture.newestKey { result.picturesShown += 1 }
        while shownKeys <= picture.newestKey {
            result.delays.append((now - pressedAt[shownKeys]) * 1_000)
            shownKeys += 1
        }
    }
}

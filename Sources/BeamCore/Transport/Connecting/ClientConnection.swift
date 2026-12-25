import Foundation

/// Carries out what `ClientLinkMachine` decides: drives the sockets, the login handshake and the UDP check, and
/// reports back what happened.
@MainActor
public final class ClientConnection {
    public nonisolated let transport: any ClientTransportLayer
    public nonisolated let secureSession: ClientSecureSessionController

    public private(set) var status: ClientLinkMachine.Status = .idle
    public var onStatusChanged: ((ClientLinkMachine.Status) -> Void)?
    /// Called before every login, so nothing of the previous session is left when the first packet arrives.
    public var onSessionReset: (() -> Void)?
    /// Every message of the logged-in Mac except `.disconnect`, which only shows up as a status.
    public var onControlMessage: ((ControlMessage) -> Void)?
    /// The permanent key that the Mac hands out once after pairing.
    public var onDeviceKeyGranted: ((Data) -> Void)?

    /// While the Mac asks whether to let this iPad in, both show this number.
    public var pairingNumber: String? { secureSession.pairingNumber }

    private let unlockPolicy: BiometricUnlockPolicy
    private let deviceName: String
    private var machine = ClientLinkMachine()
    private var network = NetworkSnapshot(localAddresses: [], hasTailscaleAddress: false)
    private var hostID = UUID()
    private var clientDeviceID = ""
    private var probeNonce: UInt64 = 0
    private lazy var inputSender = InputSender(session: secureSession)
    private var lastInputAt: TimeInterval = -.infinity
    private var lastPingAt: TimeInterval = -.infinity
    private var ticker: (timer: DispatchSourceTimer, interval: TimeInterval)?
    private nonisolated let pulse = LinkPulse()

    public init(
        transport: any ClientTransportLayer,
        keyStore: any ClientDeviceKeyStorage,
        unlockPolicy: BiometricUnlockPolicy,
        deviceName: String
    ) {
        self.transport = transport
        self.secureSession = ClientSecureSessionController(transport: transport, keyStore: keyStore)
        self.unlockPolicy = unlockPolicy
        self.deviceName = deviceName
        transport.onEvent = { [weak self] link, event in
            onMainQueue { [weak self] in self?.received(event, on: link) }
        }
    }

    // MARK: - What the app asks for

    public func connect(to target: ConnectTarget, hostID: UUID, clientDeviceID: String, authKey: Data) {
        self.hostID = hostID
        self.clientDeviceID = clientDeviceID
        secureSession.configureCredentials(authKeyData: authKey)
        handle(.start(target, network))
    }

    /// Ends the session for good. The Mac is told, so that it does not wait for the iPad to come back.
    public func stop() {
        if status != .idle {
            send(.disconnect(reason: "iPad에서 연결을 종료했습니다."))
        }
        handle(.stop)
    }

    public func networkChanged(_ network: NetworkSnapshot) {
        self.network = network
        handle(.networkChanged(network))
    }

    public func enteredBackground() {
        unlockPolicy.didEnterBackground()
        handle(.enteredBackground)
    }

    /// Returns `true` when the iPad was away for so long that Touch ID has to come first. The connection is closed
    /// and the key forgotten by then.
    public func returnedToForeground() -> Bool {
        guard !unlockPolicy.didReturnToForeground() else {
            handle(.stop)
            secureSession.clearCachedAuthKey()
            return true
        }
        handle(.returnedToForeground)
        return false
    }

    /// Returns `false`, without having sent anything, while the Mac has not accepted this iPad.
    @discardableResult
    public func send(_ message: ControlMessage) -> Bool {
        guard let inner = try? message.encodeInner(), secureSession.sendControl(inner) else { return false }
        switch message {
        case .pasteText, .clipboardUpdate: inputSender.holdBehindTCP()
        case .releaseAllInputs: inputSender.buttonsWereReleased()
        default: break
        }
        return true
    }

    public func send(_ input: TrackedInputPacket) {
        let now = ProcessInfo.processInfo.systemUptime
        inputSender.send(input, at: now, pause: pulse.pause(at: now))
        lastInputAt = now
        updateTicker()
    }

    /// Call for every datagram that could be decrypted: only the paired Mac can produce one.
    public nonisolated func heardFromMac(at now: TimeInterval) {
        pulse.heard(at: now)
    }

    /// Returns the round trip in milliseconds.
    public nonisolated func linkPongReceived(_ pong: LinkPong, at now: TimeInterval) -> Double {
        pulse.answered(pong, at: now) * 1_000
    }

    /// How long to wait before repeating something. 0 unless packets wait in line on the way to the Mac.
    public nonisolated func uplinkPause(at now: TimeInterval) -> TimeInterval {
        pulse.pause(at: now)
    }

    public nonisolated func udpProbeAnswered(nonce: UInt64) {
        onMainQueue { [weak self] in
            guard let self, nonce == self.probeNonce else { return }
            self.handle(.udpAnswered(self.machine.currentLink))
        }
    }

    // MARK: - Running the state machine

    private func handle(_ event: ClientLinkMachine.Event) {
        for action in machine.handle(event, at: ProcessInfo.processInfo.systemUptime) {
            perform(action)
        }
        if case .tick = event, machine.status.isConnected {
            let now = ProcessInfo.processInfo.systemUptime
            let pause = pulse.pause(at: now)
            inputSender.tick(at: now, pause: pause)
            if now - lastPingAt >= pause { sendLinkPing() }
        }
        updateTicker()
        if machine.status != status {
            status = machine.status
            onStatusChanged?(status)
        }
    }

    private func perform(_ action: ClientLinkMachine.Action) {
        switch action {
        case let .open(link, route):
            pulse.reset()
            transport.connect(link: link, address: route.address, port: route.port)
        case .close:
            transport.disconnect()
            secureSession.reset()
        case .beginHandshake:
            inputSender.reset()
            onSessionReset?()
            secureSession.beginHandshake(introducing: DeviceIntroduction(id: clientDeviceID, name: deviceName))
        case let .startUDP(route):
            probeNonce = .random(in: 1 ... .max)
            transport.startUDP(address: route.address, port: route.port)
        case .sendUDPProbe:
            secureSession.sendDatagram(UDPProbeCodec.encodeProbe(nonce: probeNonce))
        case .pauseStream:
            send(.pauseStream)
        case .resumeStream:
            send(.resumeStream)
            sendLinkPing()
        }
    }

    private func sendLinkPing() {
        let now = ProcessInfo.processInfo.systemUptime
        let ping = LinkPing(sentAtUs: UInt64(now * 1_000_000), lastRTTUs: UInt32(clamping: Int(pulse.lastRTT * 1_000_000)))
        lastPingAt = now
        pulse.pingSent(at: now)
        secureSession.sendDatagram(ping.encodeInner())
    }

    /// The radios on the way, in the iPad, the phone and the network, doze off after 0.04-0.1 s without a packet, and the
    /// next one then waits until they wake up. While the iPad is being used, a packet passes often enough to prevent that.
    private var tickInterval: TimeInterval? {
        switch machine.status {
        case .idle, .failed: return nil
        case .connected where ProcessInfo.processInfo.systemUptime - lastInputAt < 1.5: return 0.025
        default: return 0.1
        }
    }

    private func updateTicker() {
        let interval = tickInterval
        guard interval != ticker?.interval else { return }
        ticker?.timer.cancel()
        ticker = nil
        guard let interval else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.handle(.tick(lastHeardAt: self.pulse.lastHeardAt))
            }
        }
        ticker = (timer, interval)
        timer.resume()
    }

    // MARK: - What arrives

    private func received(_ event: ClientTransportEvent, on link: ClientLinkID) {
        switch event {
        case let .tcpWaiting(reason):
            handle(.waiting(link, reason: reason))
        case .tcpReady:
            handle(.tcpReady(link))
        case let .tcpPacket(packet):
            if link == machine.currentLink { received(packet, on: link) }
        case let .tcpClosed(reason), let .udpFailed(reason):
            handle(.routeFailed(link, .unreachable(reason)))
        case .versionMismatch:
            handle(.routeFailed(link, .versionMismatch))
        }
    }

    private func received(_ packet: OuterPacket, on link: ClientLinkID) {
        switch packet.type {
        case .serverHello:
            guard secureSession.currentPhase == .awaitingServerHello else { return }
            if secureSession.handleServerHello(packet.payload) {
                handle(.hostProved(link))
            } else {
                handle(.routeFailed(link, .notOurMac("이 맥의 키를 모르는 기기가 대신 답했습니다.")))
            }
        case .authError:
            // Not encrypted, so it means nothing once the session is.
            guard !secureSession.isAuthenticated else { return }
            handle(.routeFailed(link, .refused(LoginRefusal(payload: packet.payload).message)))
        case .encryptedControl:
            do {
                if let message = try secureSession.decryptControl(packet.payload) { received(message, on: link) }
            } catch {
                handle(.routeFailed(link, .unreachable("맥이 보낸 내용이 오는 길에 바뀌었습니다.")))
            }
        default:
            break
        }
    }

    private func received(_ message: ControlMessage, on link: ClientLinkID) {
        switch message {
        case let .hostInfo(_, _, _, _, _, grantedKey):
            if let key = secureSession.confirmHostInfoAuthenticated(hostID: hostID, grantedDeviceKey: grantedKey) {
                onDeviceKeyGranted?(key)
            }
            onControlMessage?(message)
            handle(.sessionAccepted(link))
        case let .disconnect(reason):
            handle(.hostEndedSession(link, reason: reason))
        default:
            onControlMessage?(message)
        }
    }
}

/// When the Mac was last heard and how long the packets take. Used on the UDP queue and on the main one.
private final class LinkPulse: @unchecked Sendable {
    private let lock = NSLock()
    private var _lastHeardAt: TimeInterval?
    private var _lastRTT: TimeInterval = 0
    private var backlog = UplinkBacklog()

    var lastHeardAt: TimeInterval? { lock.withLock { _lastHeardAt } }
    var lastRTT: TimeInterval { lock.withLock { _lastRTT } }

    func heard(at now: TimeInterval) { lock.withLock { _lastHeardAt = now } }
    func pingSent(at now: TimeInterval) { lock.withLock { backlog.pingSent(at: now) } }
    func pause(at now: TimeInterval) -> TimeInterval { lock.withLock { backlog.pause(at: now) } }

    /// Returns the round trip.
    func answered(_ pong: LinkPong, at now: TimeInterval) -> TimeInterval {
        let sentAt = Double(pong.echoedSentAtUs) / 1_000_000
        return lock.withLock {
            _lastRTT = max(0, now - sentAt)
            backlog.pingAnswered(sentAt: sentAt, reachedMacAt: Double(pong.hostTimeUs) / 1_000_000, at: now)
            return _lastRTT
        }
    }

    func reset() {
        lock.withLock {
            _lastHeardAt = nil
            _lastRTT = 0
            backlog = UplinkBacklog()
        }
    }
}

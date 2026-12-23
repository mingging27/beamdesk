import Foundation
import UIKit
import Network
import CryptoKit
import BeamCore

public enum ClientConnectionState: Equatable {
    case idle
    case connecting(String)
    case authenticating
    case connected
    case reconnecting(attempt: Int)
    case failed(String)
}

/// Complete iPadOS E2EE Dual-Transport Client Session:
/// - Auto-routes Direct (Tailscale/LAN) -> BeamRelay + UDP Hole Punching -> Auto TCP Fallback
/// - X25519 + AES-256-GCM mutual authentication + automatic Keychain Trusted Device Token storage
/// - 0ms XOR-FEC video reassembly -> VideoToolbox -> 120Hz Metal Renderer + Drift-Guarded Audio
/// - NWPathMonitor seamless Wi-Fi <-> 5G auto-reconnect + Bidirectional Clipboard Sync
@MainActor
public final class ClientSession: ObservableObject {
    @Published public var state: ClientConnectionState = .idle
    @Published public var telemetry: StreamTelemetry = StreamTelemetry()
    @Published public var hostName: String = ""
    @Published public var displays: [DisplayInfo] = []
    @Published public var activeConfig: StreamConfig = StreamConfig()
    @Published public var isAudioMuted: Bool = false {
        didSet { audioPlayer.setMuted(isAudioMuted) }
    }
    @Published public var clipboardNotice: String? = nil

    public let transformState = ViewportTransformState()
    public lazy var metalRenderer: MetalVideoRenderer? = MetalVideoRenderer(transformState: transformState)

    private let videoDecoder = VideoDecoder()
    private let audioPlayer = AudioDecoderPlayer()
    private let netQueue = DispatchQueue(label: "com.beamdesk.ipad.net", qos: .userInteractive)
    private let pathMonitor = NWPathMonitor()

    private let stateLock = NSLock()
    private var tcpConn: NWConnection?
    private var udpConn: NWConnection?
    private var punchUDPConn: NWConnection?
    private let deframer = TCPPacketDeframer()
    private let reassembler = FrameReassembler()

    private var e2eeSession: E2EESession?
    private var ephemeralPrivateKey: Curve25519.KeyAgreement.PrivateKey?
    private var clientNonce: Data = Data()
    private var activeHost: SavedHost?
    private var activeAuthSecret: String = ""
    private var clientDeviceID: String = ""
    private var usingRelay: Bool = false
    private var usingTCPFallback: Bool = false
    private var p2pPunched: Bool = false
    private var receivedAnyUDP: Bool = false
    private var userRequestedDisconnect: Bool = false
    private var reconnectAttempt: Int = 0

    private var mouseMoveSeq: UInt32 = 0
    private var lastKeyframeRequestTime: TimeInterval = 0
    private var lastClipboardHash: String = ""
    private var decodeMsAvg: Double = 0
    private var framesRenderedWindow: Int = 0
    private var bytesReceivedWindow: Int = 0
    private var lastRTTMs: Double = 0
    private var lastStatsDate = Date()

    private var pingTimer: Timer?
    private var abrTimer: Timer?
    private var udpFallbackCheckTask: Task<Void, Never>?
    private var relayKeepaliveTimer: Timer?
    private var autoReconnectEnabled: Bool = true
    private var autoClipboardSyncEnabled: Bool = true
    private var notificationObservers: [NSObjectProtocol] = []

    public init() {
        setupMediaOutputs()
        setupClipboardObservers()
        setupNetworkPathMonitor()
    }

    deinit {
        pathMonitor.cancel()
        for obs in notificationObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public func connect(host: SavedHost, settings: ClientSettingsStore) {
        disconnect(userInitiated: false)
        self.userRequestedDisconnect = false
        self.activeHost = host
        self.hostName = host.name
        self.clientDeviceID = settings.clientDeviceID
        self.autoReconnectEnabled = settings.autoReconnect
        self.autoClipboardSyncEnabled = settings.autoClipboardSync
        self.reconnectAttempt = 0

        // Prefer saved 256-bit Trusted Device Token; fall back to 6-digit Pairing PIN on first pair
        if let token = KeychainStore.load(account: KeychainStore.tokenKey(for: host.id)) {
            self.activeAuthSecret = token
        } else if let pin = KeychainStore.load(account: KeychainStore.pinKey(for: host.id)) {
            self.activeAuthSecret = pin
        } else {
            self.state = .failed("저장된 PIN 또는 신뢰 토큰이 없습니다. 호스트 설정에서 PIN을 입력하세요.")
            return
        }

        UIApplication.shared.isIdleTimerDisabled = true
        startConnectionAttempt(host: host)
    }

    public func disconnect(userInitiated: Bool = true) {
        if userInitiated {
            userRequestedDisconnect = true
            sendControlMessage(.disconnect(reason: "iPad 사용자가 연결을 종료했습니다."))
        }

        pingTimer?.invalidate(); pingTimer = nil
        abrTimer?.invalidate(); abrTimer = nil
        relayKeepaliveTimer?.invalidate(); relayKeepaliveTimer = nil
        udpFallbackCheckTask?.cancel(); udpFallbackCheckTask = nil

        stateLock.withLock {
            tcpConn?.cancel(); tcpConn = nil
            udpConn?.cancel(); udpConn = nil
            punchUDPConn?.cancel(); punchUDPConn = nil
            e2eeSession = nil
            deframer.reset()
            reassembler.reset()
            usingTCPFallback = false
            p2pPunched = false
            receivedAnyUDP = false
        }

        videoDecoder.reset()
        audioPlayer.stop()

        if userInitiated {
            UIApplication.shared.isIdleTimerDisabled = false
            state = .idle
        }
    }

    // MARK: - Controls & Input Sending

    public func sendInput(_ event: InputEvent) {
        let isFastUDP: Bool = {
            switch event {
            case .mouseMove, .mouseMoveDelta, .scroll:
                return true
            default:
                return false
            }
        }()

        var inner = Data(capacity: 32)
        inner.append(InnerPayloadType.inputBinary.rawValue)
        inner.append(event.encode())

        if isFastUDP {
            sendEncryptedMediaOrFallback(inner)
        } else {
            sendEncryptedControl(inner)
        }
    }

    public func nextMouseSequence() -> UInt32 {
        mouseMoveSeq &+= 1
        return mouseMoveSeq
    }

    public func updateStreamConfig(_ config: StreamConfig) {
        activeConfig = config
        sendControlMessage(.updateConfig(config))
    }

    public func applyQualityPreset(_ preset: QualityPreset) {
        let updated = preset.apply(to: activeConfig)
        updateStreamConfig(updated)
    }

    public func selectDisplay(_ displayID: UInt32) {
        var updated = activeConfig
        updated.displayID = displayID
        updateStreamConfig(updated)
    }

    public func requestKeyframeNow() {
        sendControlMessage(.requestKeyframe)
    }

    public func pushLocalClipboardNow() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        lastClipboardHash = ClipboardSyncHelper.contentHash(text)
        sendControlMessage(.clipboardUpdate(text: text, originID: clientDeviceID))
        showClipboardNotice("iPad 클립보드 → 맥북 전송됨")
    }

    // MARK: - Smart Routing (Tailscale / Direct LAN / BeamRelay)

    private func startConnectionAttempt(host: SavedHost) {
        switch host.connectionMode {
        case .relay:
            guard !host.relayHost.isEmpty, !host.roomCode.isEmpty else {
                state = .failed("릴레이 서버 주소와 방 코드를 입력하세요.")
                return
            }
            connectViaRelay(host: host)

        case .direct:
            let target = !host.tailscaleHost.isEmpty ? host.tailscaleHost : host.directHost
            guard !target.isEmpty else {
                state = .failed("직접 연결할 호스트 IP/도메인을 입력하세요.")
                return
            }
            connectDirect(address: target, port: host.port, fallbackToRelay: false, host: host)

        case .auto:
            // Try Tailscale first (lowest latency over LTE/5G), then direct LAN, then BeamRelay
            if !host.tailscaleHost.isEmpty {
                connectDirect(address: host.tailscaleHost, port: host.port, fallbackToRelay: true, host: host)
            } else if !host.directHost.isEmpty {
                connectDirect(address: host.directHost, port: host.port, fallbackToRelay: true, host: host)
            } else if !host.relayHost.isEmpty && !host.roomCode.isEmpty {
                connectViaRelay(host: host)
            } else {
                state = .failed("연결 가능한 호스트 주소가 없습니다.")
            }
        }
    }

    private func connectDirect(address: String, port: UInt16, fallbackToRelay: Bool, host: SavedHost) {
        state = .connecting("직접 연결 중 (\(address))...")
        stateLock.withLock {
            usingRelay = false
            usingTCPFallback = false
            p2pPunched = false
            receivedAnyUDP = false
        }

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            state = .failed("잘못된 포트 번호")
            return
        }

        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        tcpOpts.connectionTimeout = 3
        let params = NWParameters(tls: nil, tcp: tcpOpts)
        let conn = NWConnection(host: NWEndpoint.Host(address), port: nwPort, using: params)

        stateLock.withLock {
            tcpConn?.cancel()
            tcpConn = conn
            deframer.reset()
        }

        var didConnect = false
        conn.stateUpdateHandler = { [weak self] nwState in
            guard let self else { return }
            Task { @MainActor in
                switch nwState {
                case .ready:
                    didConnect = true
                    self.startDirectUDP(address: address, port: port)
                    self.beginE2EEHandshake()
                    self.receiveTCPLoop(conn)
                case let .failed(err):
                    if !didConnect && fallbackToRelay && !host.relayHost.isEmpty && !host.roomCode.isEmpty {
                        self.connectViaRelay(host: host)
                    } else if !didConnect && fallbackToRelay && address == host.tailscaleHost && !host.directHost.isEmpty {
                        self.connectDirect(address: host.directHost, port: host.port, fallbackToRelay: true, host: host)
                    } else {
                        self.handleConnectionDropped("연결 실패: \(err.localizedDescription)")
                    }
                case .waiting:
                    if !didConnect && fallbackToRelay && !host.relayHost.isEmpty && !host.roomCode.isEmpty {
                        conn.cancel()
                        self.connectViaRelay(host: host)
                    }
                default:
                    break
                }
            }
        }
        conn.start(queue: netQueue)
    }

    private func startDirectUDP(address: String, port: UInt16) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let udp = NWConnection(host: NWEndpoint.Host(address), port: nwPort, using: .udp)
        stateLock.withLock {
            udpConn?.cancel()
            udpConn = udp
        }
        udp.stateUpdateHandler = { [weak self] s in
            if case .ready = s {
                let probe = OuterPacket(type: .udpPunchProbe, payload: Data()).encode()
                udp.send(content: probe, completion: .idempotent)
                self?.receiveUDPLoop(udp)
            }
        }
        udp.start(queue: netQueue)
    }

    private func connectViaRelay(host: SavedHost) {
        state = .connecting("BeamRelay 인터넷 중계 연결 중...")
        stateLock.withLock {
            usingRelay = true
            usingTCPFallback = false
            p2pPunched = false
            receivedAnyUDP = false
        }

        guard let nwPort = NWEndpoint.Port(rawValue: host.relayPort) else {
            state = .failed("잘못된 릴레이 포트")
            return
        }

        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        tcpOpts.connectionTimeout = 5
        let conn = NWConnection(host: NWEndpoint.Host(host.relayHost), port: nwPort, using: NWParameters(tls: nil, tcp: tcpOpts))

        stateLock.withLock {
            tcpConn?.cancel()
            tcpConn = conn
            deframer.reset()
        }

        conn.stateUpdateHandler = { [weak self] nwState in
            guard let self else { return }
            Task { @MainActor in
                switch nwState {
                case .ready:
                    let reg = RelayControlMessage.register(
                        role: .client,
                        roomCode: host.roomCode,
                        deviceName: UIDevice.current.name
                    )
                    if let json = try? JSONEncoder().encode(reg) {
                        self.sendRawTCP(OuterPacket(type: .relayControl, payload: json))
                    }
                    self.startRelayUDP(host: host)
                    self.receiveTCPLoop(conn)
                case let .failed(err):
                    self.handleConnectionDropped("릴레이 연결 실패: \(err.localizedDescription)")
                default:
                    break
                }
            }
        }
        conn.start(queue: netQueue)
    }

    private func startRelayUDP(host: SavedHost) {
        guard let nwPort = NWEndpoint.Port(rawValue: host.relayPort) else { return }
        let udp = NWConnection(host: NWEndpoint.Host(host.relayHost), port: nwPort, using: .udp)
        stateLock.withLock {
            udpConn?.cancel()
            udpConn = udp
        }
        udp.stateUpdateHandler = { [weak self] s in
            if case .ready = s {
                self?.sendRelayUDPBind(roomCode: host.roomCode)
                self?.receiveUDPLoop(udp)
            }
        }
        udp.start(queue: netQueue)

        relayKeepaliveTimer?.invalidate()
        relayKeepaliveTimer = Timer.scheduledTimer(withTimeInterval: 12, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.sendRelayUDPBind(roomCode: host.roomCode)
            }
        }
    }

    private func sendRelayUDPBind(roomCode: String) {
        let codeBytes = Data(roomCode.utf8)
        var payload = Data(capacity: 2 + codeBytes.count)
        payload.append(UInt8(min(codeBytes.count, 255)))
        payload.append(codeBytes.prefix(255))
        payload.append(0x02) // client
        let pkt = OuterPacket(type: .relayUDPBind, payload: payload).encode()
        stateLock.withLock { udpConn }?.send(content: pkt, completion: .idempotent)
    }

    private func attemptUDPHolePunch(host: String, port: UInt16) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .udp)
        stateLock.withLock {
            punchUDPConn?.cancel()
            punchUDPConn = conn
        }
        conn.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            if case .ready = s {
                let probe = OuterPacket(type: .udpPunchProbe, payload: Data()).encode()
                for i in 0..<5 {
                    self.netQueue.asyncAfter(deadline: .now() + .milliseconds(i * 150)) {
                        conn.send(content: probe, completion: .idempotent)
                    }
                }
                self.receivePunchUDPLoop(conn)
            }
        }
        conn.start(queue: netQueue)
    }

    // MARK: - E2EE Mutual Authentication Handshake

    private func beginE2EEHandshake() {
        state = .authenticating
        let privKey = Curve25519.KeyAgreement.PrivateKey()
        let nonce = E2EESession.randomBytes(16)
        self.ephemeralPrivateKey = privKey
        self.clientNonce = nonce

        let hello = ClientHelloPayload(
            clientEphemeralPublicKey: privKey.publicKey.rawRepresentation,
            clientDeviceID: clientDeviceID,
            clientDeviceName: UIDevice.current.name,
            clientNonce: nonce
        )
        if let json = try? JSONEncoder().encode(hello) {
            sendRawTCP(OuterPacket(type: .clientHello, payload: json))
        }
    }

    private func handleServerHello(_ payload: Data) {
        guard let serverHello = try? JSONDecoder().decode(ServerHelloPayload.self, from: payload),
              let privKey = ephemeralPrivateKey,
              let serverPubKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverHello.serverEphemeralPublicKey),
              let sharedSecret = try? privKey.sharedSecretFromKeyAgreement(with: serverPubKey) else {
            state = .failed("호스트 암호화 핸드셰이크 응답이 올바르지 않습니다.")
            return
        }

        let transcript = E2EESession.buildTranscript(
            clientPubKey: privKey.publicKey.rawRepresentation,
            serverPubKey: serverHello.serverEphemeralPublicKey,
            clientNonce: clientNonce,
            serverNonce: serverHello.serverNonce,
            clientDeviceID: clientDeviceID,
            hostID: serverHello.hostID
        )

        // Verify Host proves knowledge of PIN/Token (blocks fake MITM servers!)
        let expectedServerTag = E2EESession.computeAuthTag(
            sharedSecret: sharedSecret,
            authSecret: activeAuthSecret,
            transcript: transcript,
            label: "Server"
        )

        if serverHello.serverAuthTag != expectedServerTag {
            // If trusted token was revoked on Host, automatically fall back to saved PIN once
            if let host = activeHost,
               let savedPIN = KeychainStore.load(account: KeychainStore.pinKey(for: host.id)),
               savedPIN != activeAuthSecret {
                KeychainStore.delete(account: KeychainStore.tokenKey(for: host.id))
                activeAuthSecret = savedPIN
                beginE2EEHandshake()
                return
            }
            state = .failed("호스트 인증 실패: PIN 번호를 확인하거나 맥북에서 신뢰 상태를 확인하세요.")
            disconnect(userInitiated: false)
            return
        }

        let clientTag = E2EESession.computeAuthTag(
            sharedSecret: sharedSecret,
            authSecret: activeAuthSecret,
            transcript: transcript,
            label: "Client"
        )

        let session = E2EESession(role: .client, sharedSecret: sharedSecret, transcriptSalt: transcript)
        stateLock.withLock {
            self.e2eeSession = session
        }

        let confirm = AuthConfirmPayload(clientAuthTag: clientTag)
        if let json = try? JSONEncoder().encode(confirm) {
            sendRawTCP(OuterPacket(type: .authConfirm, payload: json))
        }
    }

    // MARK: - Receive Loops

    nonisolated private func receiveTCPLoop(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 131_072) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                let packets = self.stateLock.withLock { self.deframer.append(data) }
                for pkt in packets {
                    self.dispatchIncomingTCPPacket(pkt)
                }
            }
            if isComplete || error != nil {
                Task { @MainActor in
                    self.handleConnectionDropped("호스트와의 연결이 끊어졌습니다.")
                }
                return
            }
            self.receiveTCPLoop(conn)
        }
    }

    nonisolated private func receiveUDPLoop(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, let outer = OuterPacket.decode(data) {
                if outer.type == .relayForwardUDP {
                    if let inner = OuterPacket.decode(outer.payload), inner.type == .encryptedMedia {
                        self.stateLock.withLock { self.receivedAnyUDP = true }
                        self.handleEncryptedMedia(inner.payload)
                    }
                } else if outer.type == .encryptedMedia {
                    self.stateLock.withLock { self.receivedAnyUDP = true }
                    self.handleEncryptedMedia(outer.payload)
                } else if outer.type == .udpPunchAck {
                    self.stateLock.withLock { self.receivedAnyUDP = true }
                }
            }
            if error == nil {
                self.receiveUDPLoop(conn)
            }
        }
    }

    nonisolated private func receivePunchUDPLoop(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, let outer = OuterPacket.decode(data) {
                if outer.type == .udpPunchProbe || outer.type == .udpPunchAck {
                    if outer.type == .udpPunchProbe {
                        conn.send(content: OuterPacket(type: .udpPunchAck, payload: Data()).encode(), completion: .idempotent)
                    }
                    self.stateLock.withLock {
                        self.p2pPunched = true
                        self.receivedAnyUDP = true
                    }
                    Task { @MainActor in
                        self.telemetry.transportMode = "P2P UDP E2EE (홀펀칭)"
                    }
                } else if outer.type == .encryptedMedia {
                    self.stateLock.withLock { self.receivedAnyUDP = true }
                    self.handleEncryptedMedia(outer.payload)
                }
            }
            if error == nil {
                self.receivePunchUDPLoop(conn)
            }
        }
    }

    nonisolated private func dispatchIncomingTCPPacket(_ pkt: OuterPacket) {
        switch pkt.type {
        case .relayControl:
            if let msg = try? JSONDecoder().decode(RelayControlMessage.self, from: pkt.payload) {
                Task { @MainActor in self.handleRelayControl(msg) }
            }
        case .serverHello:
            Task { @MainActor in self.handleServerHello(pkt.payload) }
        case .authError:
            let errText = String(data: pkt.payload, encoding: .utf8) ?? "인증 오류"
            Task { @MainActor in
                self.state = .failed(errText)
                self.disconnect(userInitiated: false)
            }
        case .encryptedControl:
            handleEncryptedControl(pkt.payload)
        case .encryptedMedia:
            // Media delivered via TCP fallback (or initial keyframe before UDP ready)
            handleEncryptedMedia(pkt.payload)
        default:
            break
        }
    }

    private func handleRelayControl(_ msg: RelayControlMessage) {
        switch msg {
        case let .registered(_, peerOnline):
            if peerOnline {
                beginE2EEHandshake()
            } else {
                state = .connecting("맥북 호스트 온라인 대기 중...")
            }
        case let .peerJoined(role, _):
            if role == .host {
                beginE2EEHandshake()
            }
        case let .peerEndpoint(host, port):
            attemptUDPHolePunch(host: host, port: port)
        case .peerDisconnected:
            handleConnectionDropped("맥북 호스트가 릴레이에서 오프라인이 되었습니다.")
        case let .error(reason):
            state = .failed("릴레이 오류: \(reason)")
        default:
            break
        }
    }

    nonisolated private func handleEncryptedControl(_ ciphertext: Data) {
        let session = stateLock.withLock { self.e2eeSession }
        guard let session,
              let plaintext = try? session.decryptControl(ciphertext),
              let first = plaintext.first,
              InnerPayloadType(rawValue: first) == .controlJSON else {
            return
        }
        let json = plaintext.subdata(in: (plaintext.startIndex + 1)..<plaintext.endIndex)
        guard let msg = try? ControlMessage.decodeJSON(json) else { return }

        Task { @MainActor in
            self.handleControlMessage(msg)
        }
    }

    private func handleControlMessage(_ msg: ControlMessage) {
        switch msg {
        case let .hostInfo(name, displayList, cfg, audioSR, audioCh, _, grantedToken):
            self.hostName = name
            self.displays = displayList
            self.activeConfig = cfg
            self.reconnectAttempt = 0
            self.state = .connected
            self.telemetry.codec = cfg.codec
            self.telemetry.transportMode = usingRelay ? "Relay UDP E2EE" : "Direct UDP E2EE"

            if let token = grantedToken, let host = activeHost {
                KeychainStore.save(token, account: KeychainStore.tokenKey(for: host.id))
                self.activeAuthSecret = token
            }

            if cfg.audioEnabled {
                audioPlayer.start(sampleRate: Double(audioSR), channels: UInt32(audioCh))
            }

            startTelemetryTimers()
            scheduleUDPFallbackWatchdog()

        case let .pong(clientTs, _):
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if nowNs >= clientTs {
                let rtt = Double(nowNs - clientTs) / 1_000_000.0
                lastRTTMs = (lastRTTMs == 0) ? rtt : (lastRTTMs * 0.7 + rtt * 0.3)
                telemetry.rttMs = lastRTTMs
            }

        case let .clipboardUpdate(text, originID):
            guard autoClipboardSyncEnabled, originID != clientDeviceID else { return }
            let hash = ClipboardSyncHelper.contentHash(text)
            guard hash != lastClipboardHash else { return }
            lastClipboardHash = hash
            UIPasteboard.general.string = text
            showClipboardNotice("맥북 클립보드 동기화됨")

        case let .disconnect(reason):
            state = .failed(reason)
            disconnect(userInitiated: false)

        default:
            break
        }
    }

    nonisolated private func handleEncryptedMedia(_ ciphertext: Data) {
        let session = stateLock.withLock { self.e2eeSession }
        guard let session,
              let plaintext = try? session.decryptMedia(ciphertext),
              let first = plaintext.first,
              let innerType = InnerPayloadType(rawValue: first) else {
            return
        }

        stateLock.withLock { bytesReceivedWindow += ciphertext.count }

        switch innerType {
        case .videoShard:
            guard let shard = VideoShardPacket.decodeInner(plaintext) else { return }
            let result = stateLock.withLock { reassembler.ingest(shard) }

            if let completedFrame = result.completedFrame {
                videoDecoder.decode(completedFrame)
            }
            if result.shouldRequestKeyframe {
                let now = ProcessInfo.processInfo.systemUptime
                let shouldSend = stateLock.withLock { () -> Bool in
                    if now - lastKeyframeRequestTime >= 0.30 {
                        lastKeyframeRequestTime = now
                        return true
                    }
                    return false
                }
                if shouldSend {
                    Task { @MainActor in self.requestKeyframeNow() }
                }
            }

        case .audioFrame:
            if let audioPkt = AudioFramePacket.decodeInner(plaintext) {
                audioPlayer.enqueue(audioPkt)
            }

        default:
            break
        }
    }

    // MARK: - Media Outputs, Timers, Auto-Reconnect & Clipboard

    private func setupMediaOutputs() {
        videoDecoder.setOutputHandler { [weak self] pixelBuffer, _, decodeMs in
            guard let self else { return }
            self.metalRenderer?.render(pixelBuffer: pixelBuffer)
            self.stateLock.withLock {
                self.framesRenderedWindow += 1
                self.decodeMsAvg = self.decodeMsAvg * 0.8 + decodeMs * 0.2
            }
        }
    }

    private func startTelemetryTimers() {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.sendControlMessage(.ping(clientTimestampNs: DispatchTime.now().uptimeNanoseconds))
            }
        }

        abrTimer?.invalidate()
        lastStatsDate = Date()
        abrTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.publishTelemetryAndABR()
            }
        }
    }

    private func publishTelemetryAndABR() {
        let now = Date()
        let elapsed = max(0.1, now.timeIntervalSince(lastStatsDate))
        lastStatsDate = now

        let (frames, bytes, decMs, lossRate, fecCount) = stateLock.withLock { () -> (Int, Int, Double, Double, Int) in
            let f = framesRenderedWindow
            let b = bytesReceivedWindow
            framesRenderedWindow = 0
            bytesReceivedWindow = 0
            return (f, b, decodeMsAvg, reassembler.estimatedLossRate, reassembler.totalFECRecoveries)
        }

        let fps = Double(frames) / elapsed
        let mbps = (Double(bytes) * 8.0) / (elapsed * 1_000_000.0)

        telemetry.fps = fps
        telemetry.bitrateMbps = mbps
        telemetry.decodeMs = decMs
        telemetry.packetLossPercent = lossRate * 100.0
        telemetry.fecRecovered = fecCount

        sendControlMessage(.abrFeedback(
            rttMs: lastRTTMs,
            lossRate: lossRate,
            receivedFPS: fps,
            decodeMs: decMs,
            fecRecovered: fecCount
        ))
    }

    /// If strict cafe/corporate Wi-Fi blocks UDP for > 2.5s, seamlessly switch media to TCP_NODELAY fallback.
    private func scheduleUDPFallbackWatchdog() {
        udpFallbackCheckTask?.cancel()
        udpFallbackCheckTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self else { return }
            let gotUDP = self.stateLock.withLock { self.receivedAnyUDP }
            if !gotUDP && self.state == .connected {
                self.stateLock.withLock { self.usingTCPFallback = true }
                self.telemetry.transportMode = self.usingRelay ? "Relay TCP Fallback" : "Direct TCP Fallback"
                self.sendControlMessage(.transportSwitch(useTCPFallback: true))
            }
        }
    }

    private func handleConnectionDropped(_ reason: String) {
        guard !userRequestedDisconnect else { return }
        if autoReconnectEnabled, let host = activeHost, reconnectAttempt < 5 {
            reconnectAttempt += 1
            let attempt = reconnectAttempt
            state = .reconnecting(attempt: attempt)
            let delaySec = min(8.0, pow(1.8, Double(attempt - 1)))
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delaySec * 1_000_000_000))
                guard let self, !self.userRequestedDisconnect else { return }
                self.startConnectionAttempt(host: host)
            }
        } else {
            state = .failed(reason)
            disconnect(userInitiated: false)
        }
    }

    private func setupNetworkPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .reconnecting = self.state, let host = self.activeHost, !self.userRequestedDisconnect {
                    self.startConnectionAttempt(host: host)
                }
            }
        }
        pathMonitor.start(queue: netQueue)
    }

    private func setupClipboardObservers() {
        let o1 = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.syncClipboardIfChanged()
            }
        }
        let o2 = NotificationCenter.default.addObserver(
            forName: UIPasteboard.changedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.syncClipboardIfChanged()
            }
        }
        notificationObservers = [o1, o2]
    }

    private func syncClipboardIfChanged() {
        guard state == .connected, autoClipboardSyncEnabled else { return }
        guard let text = UIPasteboard.general.string, !text.isEmpty, text.utf8.count <= 512 * 1024 else { return }
        let hash = ClipboardSyncHelper.contentHash(text)
        guard hash != lastClipboardHash else { return }
        lastClipboardHash = hash
        sendControlMessage(.clipboardUpdate(text: text, originID: clientDeviceID))
    }

    private func showClipboardNotice(_ text: String) {
        clipboardNotice = text
        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if self.clipboardNotice == text { self.clipboardNotice = nil }
        }
    }

    // MARK: - Low-Level Send Helpers

    private func sendControlMessage(_ msg: ControlMessage) {
        guard let inner = try? msg.encodeInner() else { return }
        sendEncryptedControl(inner)
    }

    private func sendEncryptedControl(_ inner: Data) {
        let session = stateLock.withLock { self.e2eeSession }
        guard let session, let encrypted = try? session.encryptControl(inner) else { return }
        sendRawTCP(OuterPacket(type: .encryptedControl, payload: encrypted))
    }

    private func sendEncryptedMediaOrFallback(_ inner: Data) {
        let (session, useTCP, useRelay, punched, pConn, uConn, room) = stateLock.withLock {
            (self.e2eeSession, self.usingTCPFallback, self.usingRelay, self.p2pPunched, self.punchUDPConn, self.udpConn, self.activeHost?.roomCode ?? "")
        }
        guard let session, let encrypted = try? session.encryptMedia(inner) else { return }
        let outer = OuterPacket(type: .encryptedMedia, payload: encrypted)

        if useTCP {
            sendRawTCP(outer)
        } else if punched, let pConn {
            pConn.send(content: outer.encode(), completion: .idempotent)
        } else if useRelay, let uConn {
            let innerBytes = outer.encode()
            let codeBytes = Data(room.utf8)
            var relayPayload = Data(capacity: 2 + codeBytes.count + innerBytes.count)
            relayPayload.append(UInt8(min(codeBytes.count, 255)))
            relayPayload.append(codeBytes.prefix(255))
            relayPayload.append(0x02) // client
            relayPayload.append(innerBytes)
            uConn.send(content: OuterPacket(type: .relayForwardUDP, payload: relayPayload).encode(), completion: .idempotent)
        } else if let uConn {
            uConn.send(content: outer.encode(), completion: .idempotent)
        } else {
            sendRawTCP(outer)
        }
    }

    private func sendRawTCP(_ packet: OuterPacket) {
        let conn = stateLock.withLock { self.tcpConn }
        conn?.send(content: packet.encodeTCPFramed(), completion: .idempotent)
    }
}

import Foundation
import Network
import CryptoKit
import BeamCore

public struct PendingPairingRequest: Identifiable, Sendable {
    public let id: UUID
    public let clientDeviceID: String
    public let clientDeviceName: String
    public let remoteAddress: String
    private let continuation: CheckedContinuation<Bool, Never>

    public init(
        clientDeviceID: String,
        clientDeviceName: String,
        remoteAddress: String,
        continuation: CheckedContinuation<Bool, Never>
    ) {
        self.id = UUID()
        self.clientDeviceID = clientDeviceID
        self.clientDeviceName = clientDeviceName
        self.remoteAddress = remoteAddress
        self.continuation = continuation
    }

    public func resolve(approved: Bool) {
        continuation.resume(returning: approved)
    }
}

public protocol HostServerDelegate: AnyObject, Sendable {
    func hostServerDidLog(_ message: String, level: String)
    func hostServerClientConnected(deviceID: String, deviceName: String, transport: String)
    func hostServerClientDisconnected(reason: String)
    func hostServerTelemetryUpdated(_ telemetry: StreamTelemetry)
    func hostServerDidUpdateConfig(_ config: StreamConfig)
    func hostServerDidReceiveRemoteClipboard(_ text: String, originID: String)
    func hostServerRelayStateChanged(_ state: RelayHostBridge.State)
    func hostServerTrustDevice(_ device: TrustedDevice)
    func hostServerRequestManualApproval(deviceID: String, deviceName: String, remoteAddress: String) async -> Bool
}

/// Commercial-grade Dual-Transport E2EE Host Server:
/// - Direct TCP (`TCP_NODELAY`) + UDP listener (LAN / Tailscale / Port-Forward)
/// - Built-in `BeamRelay` bridge + UDP Hole Punching for Internet/CGNAT traversal
/// - X25519 + AES-256-GCM E2EE + Trusted Device Token + Brute-Force Rate Limiter
/// - Automatic UDP -> TCP media failover when strict firewalls block UDP
public final class HostServer: @unchecked Sendable {
    private let netQueue = DispatchQueue(label: "com.beamdesk.host.network", qos: .userInteractive)
    private let mediaSendQueue = DispatchQueue(label: "com.beamdesk.host.media.tx", qos: .userInteractive)

    private let captureEngine = ScreenCaptureEngine()
    private let inputInjector = InputInjector()
    private let rateLimiter = AuthRateLimiter(maxFailuresBeforeLock: 5)
    private let relayBridge = RelayHostBridge()

    private let stateLock = NSLock()
    private var tcpListener: NWListener?
    private var udpListener: NWListener?
    private var directClientTCP: NWConnection?
    private var directClientUDP: NWConnection?
    private var punchUDPConn: NWConnection?
    private var useRelayTransport: Bool = false
    private var useTCPMediaFallback: Bool = false
    private var isP2PPunched: Bool = false

    private var e2eeSession: E2EESession?
    private var pendingHandshake: PendingHandshakeState?
    private let directDeframer = TCPPacketDeframer()

    private var hostID: String
    private var hostName: String
    private var pairingPIN: String
    private var requireManualApproval: Bool = false
    private var trustedDevices: [String: TrustedDevice] = [:]
    private var streamConfig: StreamConfig = StreamConfig()
    private var availableDisplays: [DisplayInfo] = []
    private var listenPort: UInt16 = BeamWire.defaultDirectPort

    private var abrController: AdaptiveBitrateController
    private var currentFECGroupSize: Int = 8
    private var currentBitrateBytesAccum: Int = 0
    private var currentFramesSentAccum: Int = 0
    private var lastEncodeMs: Double = 0
    private var lastStatsTick = Date()
    private var telemetry = StreamTelemetry()
    private var isStreaming = false
    private var activeClientName: String?

    public weak var delegate: HostServerDelegate?

    private struct PendingHandshakeState {
        let clientHello: ClientHelloPayload
        let sharedSecret: SharedSecret
        let transcript: Data
        let expectedClientAuthTag: Data
        let usedTrustedToken: Bool
        let remoteKey: String
        let viaRelay: Bool
    }

    public init(hostID: String, hostName: String, pairingPIN: String) {
        self.hostID = hostID
        self.hostName = hostName
        self.pairingPIN = pairingPIN
        self.abrController = AdaptiveBitrateController(initialBitrateKbps: 10_000)
        setupRelayCallbacks()
    }

    public func updateSecuritySettings(
        pairingPIN: String,
        requireManualApproval: Bool,
        trustedDevices: [TrustedDevice]
    ) {
        stateLock.withLock {
            self.pairingPIN = pairingPIN
            self.requireManualApproval = requireManualApproval
            self.trustedDevices = Dictionary(uniqueKeysWithValues: trustedDevices.map { ($0.id, $0) })
        }
    }

    public func updateStreamConfig(_ config: StreamConfig) {
        let needsRestart = stateLock.withLock { () -> Bool in
            let prev = self.streamConfig
            self.streamConfig = config
            self.abrController.updateBounds(maxBitrateKbps: config.targetBitrateKbps, preferFEC: config.fecEnabled)
            return self.isStreaming && (
                prev.displayID != config.displayID ||
                prev.codec != config.codec ||
                prev.fps != config.fps ||
                prev.resolutionPreset != config.resolutionPreset ||
                prev.audioEnabled != config.audioEnabled ||
                prev.showCursor != config.showCursor
            )
        }

        captureEngine.updateBitrate(kbps: config.targetBitrateKbps)

        if needsRestart {
            Task { [weak self] in
                await self?.startCapturePipeline()
            }
        }
    }

    public func start(
        port: UInt16,
        config: StreamConfig,
        relayEnabled: Bool,
        relayHost: String,
        relayPort: UInt16,
        roomCode: String
    ) async throws {
        await stop()

        let displays = (try? await ScreenCaptureEngine.availableDisplays()) ?? []
        stateLock.withLock {
            self.listenPort = port
            self.streamConfig = config
            self.availableDisplays = displays
            self.abrController = AdaptiveBitrateController(
                initialBitrateKbps: config.targetBitrateKbps,
                maxBitrateKbps: config.targetBitrateKbps,
                fecEnabled: config.fecEnabled
            )
        }

        try startDirectListeners(port: port)

        if relayEnabled && !relayHost.trimmingCharacters(in: .whitespaces).isEmpty && !roomCode.isEmpty {
            relayBridge.connect(relayHost: relayHost, relayPort: relayPort, roomCode: roomCode, hostName: hostName)
            delegate?.hostServerDidLog("인터넷 릴레이 연결 시도: \(relayHost):\(relayPort) (방: \(roomCode))", level: "INFO")
        }

        delegate?.hostServerDidLog("BeamDesk 호스트 서버 시작 (TCP/UDP 포트 \(port))", level: "INFO")
    }

    public func stop() async {
        await disconnectClient(reason: "호스트가 서버를 중지했습니다.")
        relayBridge.disconnect()
        stateLock.withLock {
            tcpListener?.cancel()
            tcpListener = nil
            udpListener?.cancel()
            udpListener = nil
        }
        delegate?.hostServerDidLog("BeamDesk 호스트 서버 중지됨", level: "INFO")
    }

    public func disconnectActiveClient(reason: String = "맥북 호스트에서 연결을 종료했습니다.") {
        Task { [weak self] in
            await self?.disconnectClient(reason: reason)
        }
    }

    public func sendLocalClipboard(_ text: String) {
        let msg = ControlMessage.clipboardUpdate(text: text, originID: hostID)
        sendControlMessage(msg)
    }

    // MARK: - Direct TCP & UDP Listeners

    private func startDirectListeners(port: UInt16) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "BeamHost", code: -1, userInfo: [NSLocalizedDescriptionKey: "잘못된 포트 번호: \(port)"])
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        let tcpParams = NWParameters(tls: nil, tcp: tcpOptions)
        tcpParams.allowLocalEndpointReuse = true

        let tListener = try NWListener(using: tcpParams, on: nwPort)
        tListener.newConnectionHandler = { [weak self] conn in
            self?.handleIncomingDirectTCP(conn)
        }
        tListener.stateUpdateHandler = { [weak self] state in
            if case let .failed(err) = state {
                self?.delegate?.hostServerDidLog("TCP 리스너 오류: \(err.localizedDescription)", level: "ERROR")
            }
        }
        tListener.start(queue: netQueue)

        let udpParams = NWParameters.udp
        udpParams.allowLocalEndpointReuse = true
        let uListener = try NWListener(using: udpParams, on: nwPort)
        uListener.newConnectionHandler = { [weak self] udpConn in
            self?.handleIncomingDirectUDP(udpConn)
        }
        uListener.start(queue: netQueue)

        stateLock.withLock {
            self.tcpListener = tListener
            self.udpListener = uListener
        }
    }

    private func handleIncomingDirectTCP(_ conn: NWConnection) {
        let remoteDesc = "\(conn.endpoint)"
        delegate?.hostServerDidLog("직접 연결 요청 수신: \(remoteDesc)", level: "INFO")

        stateLock.withLock {
            directClientTCP?.cancel()
            directClientTCP = conn
            directDeframer.reset()
            useRelayTransport = false
            useTCPMediaFallback = false
            isP2PPunched = false
            e2eeSession = nil
            pendingHandshake = nil
        }

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.receiveDirectTCPLoop(conn, remoteKey: remoteDesc)
            case let .failed(err):
                Task { await self.disconnectClient(reason: "네트워크 오류: \(err.localizedDescription)") }
            case .cancelled:
                break
            default:
                break
            }
        }
        conn.start(queue: netQueue)
    }

    private func handleIncomingDirectUDP(_ conn: NWConnection) {
        conn.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                self?.receiveDirectUDPLoop(conn)
            }
        }
        conn.start(queue: netQueue)
    }

    private func receiveDirectTCPLoop(_ conn: NWConnection, remoteKey: String) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                let packets = self.stateLock.withLock { self.directDeframer.append(data) }
                for pkt in packets {
                    self.handleControlPacket(pkt, viaRelay: false, remoteKey: remoteKey)
                }
            }
            if isComplete || error != nil {
                Task { await self.disconnectClient(reason: "클라이언트 연결이 종료되었습니다.") }
                return
            }
            self.receiveDirectTCPLoop(conn, remoteKey: remoteKey)
        }
    }

    private func receiveDirectUDPLoop(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, let pkt = OuterPacket.decode(data) {
                switch pkt.type {
                case .udpPunchProbe:
                    let ack = OuterPacket(type: .udpPunchAck, payload: Data()).encode()
                    conn.send(content: ack, completion: .idempotent)
                    self.stateLock.withLock {
                        self.directClientUDP = conn
                        self.isP2PPunched = true
                    }
                case .encryptedMedia:
                    self.stateLock.withLock {
                        if self.directClientUDP == nil {
                            self.directClientUDP = conn
                        }
                    }
                    self.handleEncryptedMediaDatagram(pkt.payload)
                default:
                    break
                }
            }
            if error == nil {
                self.receiveDirectUDPLoop(conn)
            }
        }
    }

    // MARK: - Relay Callbacks & UDP Hole Punching

    private func setupRelayCallbacks() {
        relayBridge.onStateChanged = { [weak self] state in
            self?.delegate?.hostServerRelayStateChanged(state)
        }
        relayBridge.onControlPacket = { [weak self] pkt in
            self?.handleControlPacket(pkt, viaRelay: true, remoteKey: "relay-peer")
        }
        relayBridge.onUDPDatagram = { [weak self] pkt in
            if pkt.type == .encryptedMedia {
                self?.handleEncryptedMediaDatagram(pkt.payload)
            }
        }
        relayBridge.onPeerUDPEndpoint = { [weak self] host, port in
            self?.attemptUDPHolePunch(host: host, port: port)
        }
        relayBridge.onPeerDisconnected = { [weak self] in
            Task { await self?.disconnectClient(reason: "릴레이 상대 연결이 끊어졌습니다.") }
        }
    }

    private func attemptUDPHolePunch(host: String, port: UInt16) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        delegate?.hostServerDidLog("P2P UDP 홀펀칭 시도: \(host):\(port)", level: "INFO")

        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .udp)
        stateLock.withLock {
            punchUDPConn?.cancel()
            punchUDPConn = conn
        }
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state {
                let probe = OuterPacket(type: .udpPunchProbe, payload: Data()).encode()
                // Burst 5 probes spaced 150ms apart to punch through cone NAT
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

    private func receivePunchUDPLoop(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, let pkt = OuterPacket.decode(data) {
                if pkt.type == .udpPunchProbe || pkt.type == .udpPunchAck {
                    if pkt.type == .udpPunchProbe {
                        conn.send(content: OuterPacket(type: .udpPunchAck, payload: Data()).encode(), completion: .idempotent)
                    }
                    let promoted = self.stateLock.withLock { () -> Bool in
                        if !self.isP2PPunched {
                            self.isP2PPunched = true
                            self.directClientUDP = conn
                            self.telemetry.transportMode = "P2P UDP E2EE (홀펀칭)"
                            return true
                        }
                        return false
                    }
                    if promoted {
                        self.delegate?.hostServerDidLog("P2P UDP 홀펀칭 성공! 릴레이 없이 직접 스트리밍으로 전환됨", level: "SUCCESS")
                    }
                } else if pkt.type == .encryptedMedia {
                    self.handleEncryptedMediaDatagram(pkt.payload)
                }
            }
            if error == nil {
                self.receivePunchUDPLoop(conn)
            }
        }
    }

    // MARK: - E2EE Handshake & Control Dispatch

    private func handleControlPacket(_ packet: OuterPacket, viaRelay: Bool, remoteKey: String) {
        switch packet.type {
        case .clientHello:
            handleClientHello(packet.payload, viaRelay: viaRelay, remoteKey: remoteKey)
        case .authConfirm:
            handleAuthConfirm(packet.payload, viaRelay: viaRelay)
        case .encryptedControl:
            handleEncryptedControl(packet.payload)
        case .encryptedMedia:
            // Client sent media/input over TCP fallback
            handleEncryptedMediaDatagram(packet.payload)
        default:
            break
        }
    }

    private func handleClientHello(_ payload: Data, viaRelay: Bool, remoteKey: String) {
        guard let hello = try? JSONDecoder().decode(ClientHelloPayload.self, from: payload) else {
            sendRawControl(OuterPacket(type: .authError, payload: Data("잘못된 핸드셰이크 요청입니다.".utf8)), viaRelay: viaRelay)
            return
        }

        let rateKey = "\(remoteKey)#\(hello.clientDeviceID)"
        if let remaining = rateLimiter.lockoutRemainingSeconds(for: rateKey) {
            let secs = Int(ceil(remaining))
            delegate?.hostServerDidLog("차단된 기기 접속 시도 거절 (\(hello.clientDeviceName), \(secs)초 남음)", level: "WARN")
            sendRawControl(OuterPacket(type: .authError, payload: Data("보안 잠금 중입니다. \(secs)초 후 다시 시도하세요.".utf8)), viaRelay: viaRelay)
            return
        }

        guard let clientPubKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: hello.clientEphemeralPublicKey) else {
            sendRawControl(OuterPacket(type: .authError, payload: Data("유효하지 않은 암호화 키입니다.".utf8)), viaRelay: viaRelay)
            return
        }

        let serverPrivKey = Curve25519.KeyAgreement.PrivateKey()
        guard let sharedSecret = try? serverPrivKey.sharedSecretFromKeyAgreement(with: clientPubKey) else {
            sendRawControl(OuterPacket(type: .authError, payload: Data("키 합의에 실패했습니다.".utf8)), viaRelay: viaRelay)
            return
        }

        let serverNonce = E2EESession.randomBytes(16)
        let (pin, trusted) = stateLock.withLock {
            (self.pairingPIN, self.trustedDevices[hello.clientDeviceID])
        }

        let authSecret = trusted?.authToken ?? pin
        let usedTrustedToken = (trusted != nil)

        let transcript = E2EESession.buildTranscript(
            clientPubKey: hello.clientEphemeralPublicKey,
            serverPubKey: serverPrivKey.publicKey.rawRepresentation,
            clientNonce: hello.clientNonce,
            serverNonce: serverNonce,
            clientDeviceID: hello.clientDeviceID,
            hostID: hostID
        )

        let serverTag = E2EESession.computeAuthTag(
            sharedSecret: sharedSecret,
            authSecret: authSecret,
            transcript: transcript,
            label: "Server"
        )
        let expectedClientTag = E2EESession.computeAuthTag(
            sharedSecret: sharedSecret,
            authSecret: authSecret,
            transcript: transcript,
            label: "Client"
        )

        stateLock.withLock {
            self.useRelayTransport = viaRelay
            self.pendingHandshake = PendingHandshakeState(
                clientHello: hello,
                sharedSecret: sharedSecret,
                transcript: transcript,
                expectedClientAuthTag: expectedClientTag,
                usedTrustedToken: usedTrustedToken,
                remoteKey: rateKey,
                viaRelay: viaRelay
            )
        }

        let response = ServerHelloPayload(
            serverEphemeralPublicKey: serverPrivKey.publicKey.rawRepresentation,
            hostID: hostID,
            hostName: hostName,
            serverNonce: serverNonce,
            serverAuthTag: serverTag
        )
        if let json = try? JSONEncoder().encode(response) {
            sendRawControl(OuterPacket(type: .serverHello, payload: json), viaRelay: viaRelay)
        }
    }

    private func handleAuthConfirm(_ payload: Data, viaRelay: Bool) {
        guard let confirm = try? JSONDecoder().decode(AuthConfirmPayload.self, from: payload) else { return }

        let (pending, manualApprovalRequired) = stateLock.withLock { () -> (PendingHandshakeState?, Bool) in
            let p = self.pendingHandshake
            self.pendingHandshake = nil
            return (p, self.requireManualApproval)
        }
        guard let pending else { return }

        // Constant-time comparison of HMAC auth tag
        guard constantTimeEqual(confirm.clientAuthTag, pending.expectedClientAuthTag) else {
            let locked = rateLimiter.recordFailure(for: pending.remoteKey)
            let msg: String
            if let locked {
                msg = "인증 실패 누적: \(Int(locked))초간 접속이 차단되었습니다."
            } else {
                msg = "PIN 번호 또는 신뢰 토큰이 일치하지 않습니다."
            }
            delegate?.hostServerDidLog("인증 실패 (\(pending.clientHello.clientDeviceName)) - \(msg)", level: "WARN")
            sendRawControl(OuterPacket(type: .authError, payload: Data(msg.utf8)), viaRelay: viaRelay)
            return
        }

        Task { [weak self] in
            guard let self else { return }

            // If this is a brand-new device and manual approval is enabled, ask the user in Mac GUI
            if !pending.usedTrustedToken && manualApprovalRequired {
                let approved = await self.delegate?.hostServerRequestManualApproval(
                    deviceID: pending.clientHello.clientDeviceID,
                    deviceName: pending.clientHello.clientDeviceName,
                    remoteAddress: pending.remoteKey
                ) ?? true
                if !approved {
                    self.delegate?.hostServerDidLog("사용자가 연결을 거절함: \(pending.clientHello.clientDeviceName)", level: "WARN")
                    self.sendRawControl(OuterPacket(type: .authError, payload: Data("맥북 호스트에서 연결 요청을 거절했습니다.".utf8)), viaRelay: viaRelay)
                    return
                }
            }

            self.rateLimiter.recordSuccess(for: pending.remoteKey)

            // Issue or refresh 256-bit Trusted Device Token for seamless future 1-tap reconnects
            var grantedToken: String?
            if !pending.usedTrustedToken {
                let newToken = TrustedDevice.generateAuthToken()
                let newDevice = TrustedDevice(
                    id: pending.clientHello.clientDeviceID,
                    name: pending.clientHello.clientDeviceName,
                    authToken: newToken
                )
                self.stateLock.withLock {
                    self.trustedDevices[newDevice.id] = newDevice
                }
                self.delegate?.hostServerTrustDevice(newDevice)
                grantedToken = newToken
            } else if var existing = self.stateLock.withLock({ self.trustedDevices[pending.clientHello.clientDeviceID] }) {
                existing.lastConnectedAt = Date()
                existing.name = pending.clientHello.clientDeviceName
                self.stateLock.withLock { self.trustedDevices[existing.id] = existing }
                self.delegate?.hostServerTrustDevice(existing)
            }

            let session = E2EESession(role: .host, sharedSecret: pending.sharedSecret, transcriptSalt: pending.transcript)
            let displays = (try? await ScreenCaptureEngine.availableDisplays()) ?? self.stateLock.withLock { self.availableDisplays }

            let (cfg, port, transportLabel) = self.stateLock.withLock { () -> (StreamConfig, UInt16, String) in
                self.e2eeSession = session
                self.availableDisplays = displays
                self.activeClientName = pending.clientHello.clientDeviceName
                self.inputInjector.resetSequence()
                let mode = pending.viaRelay ? "Relay E2EE" : "Direct UDP E2EE"
                self.telemetry.transportMode = mode
                return (self.streamConfig, self.listenPort, mode)
            }

            self.delegate?.hostServerDidLog(
                "E2EE 인증 완료: \(pending.clientHello.clientDeviceName) (\(pending.usedTrustedToken ? "신뢰된 기기" : "신규 PIN 페어링"))",
                level: "SUCCESS"
            )
            self.delegate?.hostServerClientConnected(
                deviceID: pending.clientHello.clientDeviceID,
                deviceName: pending.clientHello.clientDeviceName,
                transport: transportLabel
            )

            // Send encrypted HostInfo including grantedDeviceToken
            let infoMsg = ControlMessage.hostInfo(
                hostName: self.hostName,
                displays: displays,
                activeConfig: cfg,
                audioSampleRate: 48_000,
                audioChannels: 2,
                directUDPPort: port,
                grantedDeviceToken: grantedToken
            )
            self.sendControlMessage(infoMsg)

            await self.startCapturePipeline()
        }
    }

    private func handleEncryptedControl(_ ciphertext: Data) {
        let session = stateLock.withLock { self.e2eeSession }
        guard let session, let plaintext = try? session.decryptControl(ciphertext), let typeByte = plaintext.first else {
            return
        }
        guard let innerType = InnerPayloadType(rawValue: typeByte) else { return }
        let body = plaintext.subdata(in: (plaintext.startIndex + 1)..<plaintext.endIndex)

        switch innerType {
        case .inputBinary:
            if let ev = InputEvent.decode(body) {
                inputInjector.handle(ev)
            }
        case .controlJSON:
            if let msg = try? ControlMessage.decodeJSON(body) {
                handleControlMessage(msg)
            }
        default:
            break
        }
    }

    private func handleEncryptedMediaDatagram(_ ciphertext: Data) {
        let session = stateLock.withLock { self.e2eeSession }
        guard let session, let plaintext = try? session.decryptMedia(ciphertext), let typeByte = plaintext.first else {
            return
        }
        guard let innerType = InnerPayloadType(rawValue: typeByte) else { return }
        let body = plaintext.subdata(in: (plaintext.startIndex + 1)..<plaintext.endIndex)

        if innerType == .inputBinary, let ev = InputEvent.decode(body) {
            inputInjector.handle(ev)
        }
    }

    private func handleControlMessage(_ msg: ControlMessage) {
        switch msg {
        case let .ping(clientTs):
            let nowNs = DispatchTime.now().uptimeNanoseconds
            sendControlMessage(.pong(clientTimestampNs: clientTs, serverTimestampNs: nowNs))

        case .requestKeyframe:
            captureEngine.requestKeyframe()

        case let .updateConfig(newConfig):
            delegate?.hostServerDidUpdateConfig(newConfig)
            updateStreamConfig(newConfig)

        case let .abrFeedback(rttMs, lossRate, receivedFPS, decodeMs, fecRecovered):
            let decision = stateLock.withLock { () -> AdaptiveBitrateDecision? in
                self.telemetry.rttMs = rttMs
                self.telemetry.packetLossPercent = lossRate * 100.0
                self.telemetry.decodeMs = decodeMs
                self.telemetry.fecRecovered = fecRecovered
                if receivedFPS > 0 { self.telemetry.fps = receivedFPS }
                guard self.streamConfig.adaptiveBitrate else { return nil }
                let dec = self.abrController.evaluate(rttMs: rttMs, lossRate: lossRate)
                self.currentFECGroupSize = dec.fecGroupSize
                return dec
            }
            if let decision, decision.changed {
                captureEngine.updateBitrate(kbps: decision.targetBitrateKbps)
            }

        case let .clipboardUpdate(text, originID):
            let enabled = stateLock.withLock { self.streamConfig.clipboardSyncEnabled }
            if enabled {
                delegate?.hostServerDidReceiveRemoteClipboard(text, originID: originID)
            }

        case let .transportSwitch(useFallback):
            stateLock.withLock {
                self.useTCPMediaFallback = useFallback
                if useFallback {
                    self.telemetry.transportMode = self.useRelayTransport ? "Relay TCP Fallback" : "Direct TCP Fallback"
                } else if self.isP2PPunched {
                    self.telemetry.transportMode = "P2P UDP E2EE (홀펀칭)"
                } else {
                    self.telemetry.transportMode = self.useRelayTransport ? "Relay UDP E2EE" : "Direct UDP E2EE"
                }
            }
            delegate?.hostServerDidLog(useFallback ? "UDP 차단 감지 → 암호화 TCP 폴백 모드로 전환" : "저지연 UDP 스트리밍 모드 복귀", level: "INFO")
            captureEngine.requestKeyframe()

        case let .disconnect(reason):
            Task { [weak self] in
                await self?.disconnectClient(reason: reason)
            }

        default:
            break
        }
    }

    // MARK: - Capture & Media Transmission

    private func startCapturePipeline() async {
        let cfg = stateLock.withLock { self.streamConfig }
        do {
            let started = try await captureEngine.start(
                config: cfg,
                onVideoFrame: { [weak self] frame, encodeMs in
                    self?.transmitVideoFrame(frame, encodeMs: encodeMs)
                },
                onAudioPacket: { [weak self] audioPkt in
                    self?.transmitAudioPacket(audioPkt)
                },
                onError: { [weak self] err in
                    self?.delegate?.hostServerDidLog("화면 캡처 오류: \(err.localizedDescription)", level: "ERROR")
                }
            )
            inputInjector.updateDisplay(displayID: started.displayID)
            stateLock.withLock {
                self.isStreaming = true
                self.telemetry.codec = cfg.codec
                self.telemetry.width = started.width
                self.telemetry.height = started.height
            }
            delegate?.hostServerDidLog("스트리밍 시작: \(started.width)×\(started.height) @ \(cfg.fps)fps (\(cfg.codec.rawValue))", level: "SUCCESS")
        } catch {
            delegate?.hostServerDidLog("화면 캡처 시작 실패 (화면 기록 권한 확인 필요): \(error.localizedDescription)", level: "ERROR")
        }
    }

    private func transmitVideoFrame(_ frame: EncodedVideoFrame, encodeMs: Double) {
        mediaSendQueue.async { [weak self] in
            guard let self else { return }
            let (session, fecEnabled, fecGroup, useTCP, useRelay, udpConn) = self.stateLock.withLock {
                (self.e2eeSession, self.streamConfig.fecEnabled, self.currentFECGroupSize, self.useTCPMediaFallback, self.useRelayTransport, self.directClientUDP)
            }
            guard let session else { return }

            let shards = FrameChunker.chunk(frame: frame, fecEnabled: fecEnabled && !useTCP, fecGroupSize: fecGroup)
            var bytesSent = 0

            for shard in shards {
                let inner = shard.encodeInner()
                guard let encrypted = try? session.encryptMedia(inner) else { continue }
                let outer = OuterPacket(type: .encryptedMedia, payload: encrypted)
                bytesSent += encrypted.count

                if useTCP {
                    self.sendRawControl(outer, viaRelay: useRelay)
                } else if let udpConn {
                    udpConn.send(content: outer.encode(), completion: .idempotent)
                } else if useRelay {
                    self.relayBridge.sendUDPForward(outer)
                } else {
                    // Before direct UDP endpoint registers, fall back to TCP temporarily so first keyframe renders immediately!
                    self.sendRawControl(outer, viaRelay: false)
                }
            }

            self.recordTelemetry(bytesSent: bytesSent, encodeMs: encodeMs, width: Int(frame.width), height: Int(frame.height))
        }
    }

    private func transmitAudioPacket(_ packet: AudioFramePacket) {
        mediaSendQueue.async { [weak self] in
            guard let self else { return }
            let (session, useTCP, useRelay, udpConn) = self.stateLock.withLock {
                (self.e2eeSession, self.useTCPMediaFallback, self.useRelayTransport, self.directClientUDP)
            }
            guard let session else { return }
            let inner = packet.encodeInner()
            guard let encrypted = try? session.encryptMedia(inner) else { return }
            let outer = OuterPacket(type: .encryptedMedia, payload: encrypted)

            if useTCP {
                self.sendRawControl(outer, viaRelay: useRelay)
            } else if let udpConn {
                udpConn.send(content: outer.encode(), completion: .idempotent)
            } else if useRelay {
                self.relayBridge.sendUDPForward(outer)
            }
        }
    }

    private func recordTelemetry(bytesSent: Int, encodeMs: Double, width: Int, height: Int) {
        let now = Date()
        let snapshot: StreamTelemetry? = stateLock.withLock {
            currentBitrateBytesAccum += bytesSent
            currentFramesSentAccum += 1
            lastEncodeMs = lastEncodeMs * 0.8 + encodeMs * 0.2
            let elapsed = now.timeIntervalSince(lastStatsTick)
            guard elapsed >= 1.0 else { return nil }

            let mbps = (Double(currentBitrateBytesAccum) * 8.0) / (elapsed * 1_000_000.0)
            let fps = Double(currentFramesSentAccum) / elapsed
            currentBitrateBytesAccum = 0
            currentFramesSentAccum = 0
            lastStatsTick = now

            telemetry.bitrateMbps = mbps
            if telemetry.fps == 0 { telemetry.fps = fps } else { telemetry.fps = fps }
            telemetry.encodeMs = lastEncodeMs
            telemetry.width = width
            telemetry.height = height
            return telemetry
        }

        if let snapshot {
            delegate?.hostServerTelemetryUpdated(snapshot)
        }
    }

    private func sendControlMessage(_ msg: ControlMessage) {
        let (session, viaRelay) = stateLock.withLock { (self.e2eeSession, self.useRelayTransport) }
        guard let session,
              let inner = try? msg.encodeInner(),
              let encrypted = try? session.encryptControl(inner) else {
            return
        }
        sendRawControl(OuterPacket(type: .encryptedControl, payload: encrypted), viaRelay: viaRelay)
    }

    private func sendRawControl(_ packet: OuterPacket, viaRelay: Bool) {
        if viaRelay {
            relayBridge.sendTCPPacket(packet)
        } else {
            let conn = stateLock.withLock { self.directClientTCP }
            conn?.send(content: packet.encodeTCPFramed(), completion: .idempotent)
        }
    }

    private func disconnectClient(reason: String) async {
        let hadClient = stateLock.withLock { () -> Bool in
            let wasConnected = (e2eeSession != nil || directClientTCP != nil)
            e2eeSession = nil
            pendingHandshake = nil
            isStreaming = false
            isP2PPunched = false
            activeClientName = nil
            directClientTCP?.cancel()
            directClientTCP = nil
            directClientUDP?.cancel()
            directClientUDP = nil
            punchUDPConn?.cancel()
            punchUDPConn = nil
            directDeframer.reset()
            return wasConnected
        }
        await captureEngine.stop()
        if hadClient {
            delegate?.hostServerClientDisconnected(reason: reason)
        }
    }

    private func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) {
            diff |= (x ^ y)
        }
        return diff == 0
    }
}

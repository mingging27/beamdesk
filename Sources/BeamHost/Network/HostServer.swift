import Foundation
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
    func hostServerClientConnected(deviceID: String, deviceName: String, pathKind: TransportPathKind)
    func hostServerClientDisconnected(reason: String)
    func hostServerTelemetryUpdated(_ telemetry: StreamTelemetry)
    func hostServerDidUpdateConfig(_ config: StreamConfig)
    func hostServerDidReceiveRemoteClipboard(_ text: String, originID: String)
    func hostServerTrustDevice(_ device: TrustedDevice)
    func hostServerRequestManualApproval(deviceID: String, deviceName: String, remoteAddress: String) async -> Bool
}

/// Host session orchestrator cleanly separated from `HostTransportLayer`.
/// - UDP-only video streaming (starts ONLY after encrypted UDP path probe is verified; never falls back to TCP).
/// - Strict single ordered UDP video shard queue (`OrderedVideoSendQueue`) so P-frames never overtake paced keyframes.
/// - Tracks Mac-side 1.5s input capture judgment via `InputCaptureTracker`.
public final class HostServer: @unchecked Sendable {
    private let mediaSendQueue = DispatchQueue(label: "com.beamdesk.host.media.tx", qos: .userInteractive)
    private let sweepQueue = DispatchQueue(label: "com.beamdesk.host.capture.sweep", qos: .utility)

    private let transport: HostTransportLayer
    private let streamGate = HostStreamGate()
    private let flowController = InFlightFrameController(targetFPS: 60)
    private let qualityController = CodingQualityController(initialFPS: 60, initialBitrateKbps: 12_000, maxBitrateKbps: 12_000)
    private let orderedSendQueue = OrderedVideoSendQueue()
    private let restartCoalescer = PipelineRestartCoalescer()
    private let sharpener = StaticScreenSharpener()
    private let latestFrameAnnouncer = LatestFrameAnnouncer()
    private let captureEngine = ScreenCaptureEngine()
    private let inputInjector = InputInjector()
    private let inputCaptureTracker = InputCaptureTracker(noChangeTimeoutSeconds: 1.5)
    private let rateLimiter = AuthRateLimiter(maxFailuresBeforeLock: 5)

    private let stateLock = NSLock()
    private var activeTCPConnID: ObjectIdentifier?
    private var activeUDPConnID: ObjectIdentifier?
    private var activePathKind: TransportPathKind = .homeWiFi
    private var e2eeSession: E2EESession?
    private var pendingHandshake: PendingHandshakeState?
    private var noChangeSweepTimer: DispatchSourceTimer?
    // Accessed exclusively on `mediaSendQueue`
    private var orderedSendTimer: DispatchSourceTimer?

    private var hostID: String
    private var hostName: String
    private var pairingPIN: String
    /// Locked ON until Step 5 security overhaul completes.
    private var requireManualApproval: Bool = true
    private var trustedDevices: [String: TrustedDevice] = [:]
    private var streamConfig: StreamConfig = StreamConfig.codingDefault()
    private var clientPixelSize: (width: Int, height: Int) = (
        CodingResolutionCalculator.defaultClientWidthPx,
        CodingResolutionCalculator.defaultClientHeightPx
    )
    private var availableDisplays: [DisplayInfo] = []
    private var listenPort: UInt16 = BeamWire.defaultDirectPort

    private var currentFECGroupSize: Int = 8
    private var latestClientLossRate1s: Double = 0
    private var latestClientLossSampleCount1s: Int = 0
    private var sessionGeneration: UInt64 = 0
    private var sweepTickCount: Int = 0
    private var currentBitrateBytesAccum: Int = 0
    private var currentFramesSentAccum: Int = 0
    private var lastEncodeMs: Double = 0
    private var lastStatsTick = Date()
    private var telemetry = StreamTelemetry()
    private var isStreaming = false
    private var activeClientName: String?

    public weak var delegate: HostServerDelegate?

    private struct PendingHandshakeState {
        let connID: ObjectIdentifier
        let pathKind: TransportPathKind
        let clientHello: ClientHelloPayload
        let sharedSecret: SharedSecret
        let transcript: Data
        let expectedClientAuthTag: Data
        let usedTrustedToken: Bool
        let remoteKey: String
    }

    public init(
        hostID: String,
        hostName: String,
        pairingPIN: String,
        transport: HostTransportLayer = DirectHostTransport()
    ) {
        self.hostID = hostID
        self.hostName = hostName
        self.pairingPIN = pairingPIN
        self.transport = transport
        setupTransportCallbacks()
    }

    public func updateSecuritySettings(
        pairingPIN: String,
        trustedDevices: [TrustedDevice]
    ) {
        stateLock.withLock {
            self.pairingPIN = pairingPIN
            self.requireManualApproval = true // Locked ON until Step 5
            self.trustedDevices = Dictionary(uniqueKeysWithValues: trustedDevices.map { ($0.id, $0) })
        }
    }

    public func updateStreamConfig(_ config: StreamConfig) {
        var sanitized = config
        sanitized.fps = max(15, min(60, config.fps))

        let needsRestart = stateLock.withLock { () -> Bool in
            let prev = self.streamConfig
            self.streamConfig = sanitized
            // Keep encoder and qualityController completely synchronized on explicit user config updates
            self.qualityController.syncFromUserConfig(sanitized)
            return self.isStreaming && (
                prev.displayID != sanitized.displayID ||
                prev.codec != sanitized.codec ||
                prev.resolutionPreset != sanitized.resolutionPreset ||
                prev.audioEnabled != sanitized.audioEnabled ||
                prev.showCursor != sanitized.showCursor
            )
        }

        captureEngine.updateFPS(sanitized.fps)
        captureEngine.updateBitrate(kbps: sanitized.targetBitrateKbps)

        if needsRestart {
            scheduleCapturePipelineRestart()
        }
    }

    public func start(
        port: UInt16,
        config: StreamConfig,
        bindAddresses: [(ip: String, pathKind: TransportPathKind)]
    ) async throws {
        await stop()

        var sanitized = config
        sanitized.fps = max(15, min(60, config.fps))
        let displays = (try? await ScreenCaptureEngine.availableDisplays()) ?? []

        stateLock.withLock {
            self.listenPort = port
            self.streamConfig = sanitized
            self.availableDisplays = displays
            self.qualityController.reset(
                fps: sanitized.fps,
                bitrateKbps: sanitized.targetBitrateKbps,
                maxBitrateKbps: sanitized.targetBitrateKbps,
                nativeLongEdge: sanitized.resolutionPreset.maxLongEdge ?? CodingResolutionCalculator.iPadAir4MaxLongEdge,
                fecEnabled: sanitized.fecEnabled
            )
        }

        try transport.start(port: port, bindAddresses: bindAddresses)
        startNoChangeSweepTimer()
        delegate?.hostServerDidLog("BeamDesk 호스트 시작 (UDP 전용 영상 · TCP 제어 · 포트 \(port))", level: "INFO")
    }

    public func stop() async {
        stopNoChangeSweepTimer()
        await disconnectClient(reason: "호스트가 서버를 중지했습니다.")
        transport.stop()
        delegate?.hostServerDidLog("BeamDesk 호스트 서버 중지됨", level: "INFO")
    }

    public func disconnectActiveClient(reason: String = "맥북 호스트에서 연결을 종료했습니다.") {
        Task { [weak self] in
            await self?.disconnectClient(reason: reason)
        }
    }

    public func sendLocalClipboard(_ text: String) {
        sendControlMessage(.clipboardUpdate(text: text, originID: hostID))
    }

    // MARK: - Transport Wiring

    private func setupTransportCallbacks() {
        transport.onLog = { [weak self] msg, level in
            self?.delegate?.hostServerDidLog(msg, level: level)
        }
        transport.onControlPacket = { [weak self] packet, pathKind, remoteKey, connID in
            self?.handleControlPacket(packet, pathKind: pathKind, remoteKey: remoteKey, connID: connID)
        }
        transport.onControlDisconnected = { [weak self] connID, reason in
            guard let self else { return }
            let isActive = self.stateLock.withLock { self.activeTCPConnID == connID }
            if isActive {
                Task { await self.disconnectClient(reason: reason) }
            }
        }
        transport.onUDPDatagram = { [weak self] packet, pathKind, udpID in
            self?.handleUDPDatagram(packet, pathKind: pathKind, udpID: udpID)
        }
    }

    // MARK: - E2EE Handshake & Control Dispatch

    private func handleControlPacket(_ packet: OuterPacket, pathKind: TransportPathKind, remoteKey: String, connID: ObjectIdentifier) {
        switch packet.type {
        case .clientHello:
            handleClientHello(packet.payload, pathKind: pathKind, remoteKey: remoteKey, connID: connID)
        case .authConfirm:
            handleAuthConfirm(packet.payload, connID: connID)
        case .encryptedControl:
            handleEncryptedControl(packet.payload, connID: connID)
        default:
            // Video/media over TCP is strictly rejected in UDP-only mode
            break
        }
    }

    private func handleClientHello(_ payload: Data, pathKind: TransportPathKind, remoteKey: String, connID: ObjectIdentifier) {
        guard let hello = try? JSONDecoder().decode(ClientHelloPayload.self, from: payload) else {
            transport.sendControl(OuterPacket(type: .authError, payload: Data("잘못된 핸드셰이크 요청입니다.".utf8)), to: connID)
            return
        }

        let rateKey = "\(remoteKey)#\(hello.clientDeviceID)"
        if let remaining = rateLimiter.lockoutRemainingSeconds(for: rateKey) {
            let secs = Int(ceil(remaining))
            delegate?.hostServerDidLog("차단된 기기 접속 시도 거절 (\(hello.clientDeviceName), \(secs)초 남음)", level: "WARN")
            transport.sendControl(OuterPacket(type: .authError, payload: Data("보안 잠금 중입니다. \(secs)초 후 다시 시도하세요.".utf8)), to: connID)
            return
        }

        guard let clientPubKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: hello.clientEphemeralPublicKey) else {
            transport.sendControl(OuterPacket(type: .authError, payload: Data("유효하지 않은 암호화 키입니다.".utf8)), to: connID)
            return
        }

        let serverPrivKey = Curve25519.KeyAgreement.PrivateKey()
        guard let sharedSecret = try? serverPrivKey.sharedSecretFromKeyAgreement(with: clientPubKey) else {
            transport.sendControl(OuterPacket(type: .authError, payload: Data("키 합의에 실패했습니다.".utf8)), to: connID)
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
            self.activeTCPConnID = connID
            self.activePathKind = pathKind
            self.e2eeSession = nil
            self.activeUDPConnID = nil
            self.streamGate.reset()
            self.pendingHandshake = PendingHandshakeState(
                connID: connID,
                pathKind: pathKind,
                clientHello: hello,
                sharedSecret: sharedSecret,
                transcript: transcript,
                expectedClientAuthTag: expectedClientTag,
                usedTrustedToken: usedTrustedToken,
                remoteKey: rateKey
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
            transport.sendControl(OuterPacket(type: .serverHello, payload: json), to: connID)
        }
    }

    private func handleAuthConfirm(_ payload: Data, connID: ObjectIdentifier) {
        guard let confirm = try? JSONDecoder().decode(AuthConfirmPayload.self, from: payload) else { return }

        let (pending, manualApprovalRequired) = stateLock.withLock { () -> (PendingHandshakeState?, Bool) in
            guard let p = self.pendingHandshake, p.connID == connID else { return (nil, true) }
            self.pendingHandshake = nil
            return (p, self.requireManualApproval)
        }
        guard let pending else { return }

        guard constantTimeEqual(confirm.clientAuthTag, pending.expectedClientAuthTag) else {
            let locked = rateLimiter.recordFailure(for: pending.remoteKey)
            let msg = locked != nil
                ? "인증 실패 누적: \(Int(locked!))초간 접속이 차단되었습니다."
                : "PIN 번호 또는 신뢰 토큰이 일치하지 않습니다."
            delegate?.hostServerDidLog("인증 실패 (\(pending.clientHello.clientDeviceName)) - \(msg)", level: "WARN")
            transport.sendControl(OuterPacket(type: .authError, payload: Data(msg.utf8)), to: connID)
            return
        }

        Task { [weak self] in
            guard let self else { return }

            if !pending.usedTrustedToken && manualApprovalRequired {
                let approved = await self.delegate?.hostServerRequestManualApproval(
                    deviceID: pending.clientHello.clientDeviceID,
                    deviceName: pending.clientHello.clientDeviceName,
                    remoteAddress: pending.remoteKey
                ) ?? false
                if !approved {
                    self.delegate?.hostServerDidLog("사용자가 연결을 거절함: \(pending.clientHello.clientDeviceName)", level: "WARN")
                    self.transport.sendControl(OuterPacket(type: .authError, payload: Data("맥북 호스트에서 연결 요청을 거절했습니다.".utf8)), to: connID)
                    return
                }
            }

            self.rateLimiter.recordSuccess(for: pending.remoteKey)

            var grantedToken: String?
            if !pending.usedTrustedToken {
                let newToken = TrustedDevice.generateAuthToken()
                let newDevice = TrustedDevice(
                    id: pending.clientHello.clientDeviceID,
                    name: pending.clientHello.clientDeviceName,
                    authToken: newToken
                )
                self.stateLock.withLock { self.trustedDevices[newDevice.id] = newDevice }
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

            self.resetOrderedSendQueue()
            let (cfg, port) = self.stateLock.withLock { () -> (StreamConfig, UInt16) in
                self.e2eeSession = session
                self.availableDisplays = displays
                self.activeClientName = pending.clientHello.clientDeviceName
                self.activePathKind = pending.pathKind
                self.sessionGeneration &+= 1
                self.latestClientLossRate1s = 0
                self.latestClientLossSampleCount1s = 0
                self.flowController.reset()
                self.flowController.updateTargetFPS(self.streamConfig.fps)
                self.qualityController.reset(
                    fps: self.streamConfig.fps,
                    bitrateKbps: self.streamConfig.targetBitrateKbps,
                    maxBitrateKbps: self.streamConfig.targetBitrateKbps,
                    nativeLongEdge: self.streamConfig.resolutionPreset.maxLongEdge ?? CodingResolutionCalculator.iPadAir4MaxLongEdge,
                    fecEnabled: self.streamConfig.fecEnabled
                )
                self.sharpener.reset()
                self.latestFrameAnnouncer.reset()
                self.inputInjector.releaseAllAndReset()
                self.inputCaptureTracker.reset()
                self.telemetry = StreamTelemetry()
                self.telemetry.pathKind = pending.pathKind
                self.telemetry.transportMode = "\(pending.pathKind.rawValue) · UDP 확인 대기"
                self.streamGate.markAuthenticatedAwaitingUDP()
                return (self.streamConfig, self.listenPort)
            }

            self.delegate?.hostServerDidLog(
                "E2EE 인증 완료 (\(pending.pathKind.rawValue)): \(pending.clientHello.clientDeviceName) — UDP 경로 확인 대기 중",
                level: "INFO"
            )

            // Send HostInfo; capture/streaming starts ONLY after encrypted UDP path probe succeeds!
            let infoMsg = ControlMessage.hostInfo(
                hostName: self.hostName,
                displays: displays,
                activeConfig: cfg,
                audioSampleRate: 48_000,
                audioChannels: 2,
                directUDPPort: port,
                pathKind: pending.pathKind,
                grantedDeviceToken: grantedToken
            )
            self.sendControlMessage(infoMsg)
        }
    }

    private func handleEncryptedControl(_ ciphertext: Data, connID: ObjectIdentifier) {
        let session = stateLock.withLock { () -> E2EESession? in
            guard self.activeTCPConnID == connID else { return nil }
            return self.e2eeSession
        }
        guard let session,
              let plaintext = try? session.decryptControl(ciphertext),
              let typeByte = plaintext.first,
              let innerType = InnerPayloadType(rawValue: typeByte) else {
            return
        }
        let body = plaintext.subdata(in: (plaintext.startIndex + 1)..<plaintext.endIndex)

        switch innerType {
        case .inputBinary:
            if let tracked = TrackedInputPacket.decodeBody(body) {
                injectAndTrack(tracked)
            }
        case .controlJSON:
            if let msg = try? ControlMessage.decodeJSON(body) {
                handleControlMessage(msg)
            }
        default:
            break
        }
    }

    private func handleUDPDatagram(_ packet: OuterPacket, pathKind: TransportPathKind, udpID: ObjectIdentifier) {
        guard packet.type == .encryptedMedia else { return }
        let session = stateLock.withLock { self.e2eeSession }
        guard let session,
              let plaintext = try? session.decryptMedia(packet.payload),
              let typeByte = plaintext.first,
              let innerType = InnerPayloadType(rawValue: typeByte) else {
            return
        }
        let body = plaintext.subdata(in: (plaintext.startIndex + 1)..<plaintext.endIndex)

        switch innerType {
        case .udpPathProbe:
            guard let nonce = UDPProbeCodec.decodeNonce(from: body) else { return }
            let ackPlain = UDPProbeCodec.encodeAck(nonce: nonce)
            if let ackEnc = try? session.encryptMedia(ackPlain) {
                transport.sendUDP(OuterPacket(type: .encryptedMedia, payload: ackEnc), to: udpID)
            }

            let becameVerified = streamGate.markUDPVerified(path: pathKind, connectionID: udpID)
            let (clientName, devID) = stateLock.withLock { () -> (String, String) in
                self.activeUDPConnID = udpID
                self.activePathKind = pathKind
                self.telemetry.pathKind = pathKind
                self.telemetry.transportMode = "\(pathKind.rawValue) · UDP E2EE"
                return (self.activeClientName ?? "iPad", "")
            }

            if becameVerified {
                delegate?.hostServerDidLog("UDP 경로 확인 완료 [\(pathKind.rawValue)] → 영상 스트리밍 시작", level: "SUCCESS")
                delegate?.hostServerClientConnected(deviceID: devID, deviceName: clientName, pathKind: pathKind)
                scheduleCapturePipelineRestart()
            }

        case .inputBinary:
            guard streamGate.canSendVideoOverUDP else { return }
            if let tracked = TrackedInputPacket.decodeBody(body) {
                injectAndTrack(tracked)
            }

        case .frameAck:
            guard streamGate.canSendVideoOverUDP else { return }
            guard let ack = FrameAckPacket.decodeBody(body) else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let result = flowController.onFrameAck(ack, now: now)
            if result.accepted {
                let (adaptiveEnabled, loss1s, lossSamples) = stateLock.withLock { () -> (Bool, Double, Int) in
                    self.telemetry.inFlightFrames = result.inFlightCount
                    if let rtt = result.measuredRTTMs {
                        self.telemetry.rttMs = (self.telemetry.rttMs == 0) ? rtt : (self.telemetry.rttMs * 0.7 + rtt * 0.3)
                    }
                    return (self.streamConfig.adaptiveBitrate, self.latestClientLossRate1s, self.latestClientLossSampleCount1s)
                }
                if result.recoveredFromAckStall {
                    delegate?.hostServerDidLog("UDP 회신 회복 확인 (프레임 #\(ack.latestProcessedFrameID)) → 정상 스트리밍 재개", level: "INFO")
                }
                if let rtt = result.measuredRTTMs, let sentAt = result.ackedFrameSentAt {
                    qualityController.recordUDPAck(
                        rttMs: rtt,
                        frameSentAt: sentAt,
                        throughputBytesPerSec: result.measuredThroughputBytesPerSec,
                        now: now
                    )
                }
                if adaptiveEnabled {
                    let decision = qualityController.evaluate(
                        now: now,
                        lossRate1s: loss1s,
                        lossSampleCount1s: lossSamples,
                        deferredCaptureRatio1s: flowController.deferredCaptureRatio1s(now: now),
                        throughputBytesPerSec: result.measuredThroughputBytesPerSec,
                        isAckStalled: false
                    )
                    applyQualityDecision(decision)
                }
                if result.shouldDrainPendingSlot {
                    captureEngine.drainPendingSlotIfReady()
                }
            }

        default:
            break
        }
    }

    private func injectAndTrack(_ tracked: TrackedInputPacket) {
        sharpener.onUserInput(now: ProcessInfo.processInfo.systemUptime)
        inputInjector.handle(tracked.event)
        if tracked.inputID != 0 && tracked.event.isMeasurableClickOrKey {
            inputCaptureTracker.recordInjectedInput(inputID: tracked.inputID)
        }
    }

    private func handleControlMessage(_ msg: ControlMessage) {
        switch msg {
        case let .clientDisplayMetrics(widthPx, heightPx):
            guard widthPx >= 320, heightPx >= 320 else { return }
            let shouldRestart = stateLock.withLock { () -> Bool in
                let changed = (clientPixelSize.width != widthPx || clientPixelSize.height != heightPx)
                clientPixelSize = (widthPx, heightPx)
                return changed && isStreaming && streamConfig.resolutionPreset == .codingFit
            }
            if shouldRestart {
                scheduleCapturePipelineRestart()
            }

        case let .ping(clientTs):
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let inFlight = flowController.inFlightCount
            sendControlMessage(.pong(clientTimestampNs: clientTs, serverTimestampNs: nowNs, hostInFlightFrames: inFlight))

        case .requestKeyframe:
            captureEngine.requestKeyframe()

        case let .updateConfig(newConfig):
            delegate?.hostServerDidUpdateConfig(newConfig)
            updateStreamConfig(newConfig)

        case let .abrFeedback(_, lossRate, receivedFPS, decodeMs, fecRecovered, _, lossSampleCount1s):
            // Step 3: ABR is driven by UDP FrameAckPacket, NOT TCP ping RTT.
            // Store client's 1-second sliding loss rate & sample count (loss ignored if < 20 frames in 1s).
            let inFlight = flowController.inFlightCount
            let adaptiveEnabled = stateLock.withLock { () -> Bool in
                self.latestClientLossRate1s = lossRate
                self.latestClientLossSampleCount1s = lossSampleCount1s
                self.telemetry.packetLossPercent = lossRate * 100.0
                self.telemetry.decodeMs = decodeMs
                self.telemetry.fecRecovered = fecRecovered
                self.telemetry.inFlightFrames = inFlight
                if receivedFPS > 0 { self.telemetry.fps = receivedFPS }
                return self.streamConfig.adaptiveBitrate
            }
            if adaptiveEnabled && lossSampleCount1s >= 20 && lossRate >= 0.05 {
                let now = ProcessInfo.processInfo.systemUptime
                let decision = qualityController.evaluate(
                    now: now,
                    lossRate1s: lossRate,
                    lossSampleCount1s: lossSampleCount1s,
                    deferredCaptureRatio1s: flowController.deferredCaptureRatio1s(now: now),
                    throughputBytesPerSec: flowController.measuredThroughputBytesPerSec,
                    isAckStalled: false
                )
                applyQualityDecision(decision)
            }

        case let .clipboardUpdate(text, originID):
            let enabled = stateLock.withLock { self.streamConfig.clipboardSyncEnabled }
            if enabled {
                delegate?.hostServerDidReceiveRemoteClipboard(text, originID: originID)
            }

        case .releaseAllInputs:
            inputInjector.releaseAllAndReset()

        case let .disconnect(reason):
            Task { [weak self] in
                await self?.disconnectClient(reason: reason)
            }

        default:
            break
        }
    }

    private func applyQualityDecision(_ decision: CodingQualityDecision) {
        let shouldRestartResolution = stateLock.withLock { () -> Bool in
            self.currentFECGroupSize = decision.fecGroupSize
            if decision.resolutionChanged {
                return self.isStreaming
            }
            return false
        }
        if decision.fpsChanged {
            captureEngine.updateFPS(decision.targetFPS)
        }
        if decision.bitrateChanged {
            captureEngine.updateBitrate(kbps: decision.targetBitrateKbps)
        }
        if shouldRestartResolution {
            scheduleCapturePipelineRestart()
        }
    }

    // MARK: - Single-Flight Capture Pipeline & Ordered UDP Transmission

    private func scheduleCapturePipelineRestart() {
        guard restartCoalescer.requestRestart() else { return }
        Task { [weak self] in
            guard let self else { return }
            while true {
                await self.performCapturePipelineStart()
                if !self.restartCoalescer.finishPassAndShouldRepeat() {
                    break
                }
            }
        }
    }

    private func performCapturePipelineStart() async {
        guard streamGate.canSendVideoOverUDP else { return }
        let (baseCfg, clientPx, startSessionGen) = stateLock.withLock {
            (self.streamConfig, self.clientPixelSize, self.sessionGeneration)
        }
        // Always use CodingQualityController's CURRENT fps, bitrate, FEC, and resolution override across restarts!
        let (effectiveCfg, longEdgeOverride) = qualityController.effectiveConfig(from: baseCfg)

        // NOTE ([A]#2): `flowController.onPipelineReconfigured` now runs INSIDE `captureEngine.start(...)`
        // strictly AFTER `await stop()` invalidates the old encoder so no stale frames can leak `pendingEncodeCount`.
        do {
            let started = try await captureEngine.start(
                config: effectiveCfg,
                clientPixelSize: clientPx,
                overrideMaxLongEdge: longEdgeOverride,
                inputCaptureTracker: inputCaptureTracker,
                flowController: flowController,
                sharpener: sharpener,
                isSendingKeyframeProvider: { [weak self] in
                    self?.orderedSendQueue.isSendingKeyframe() ?? false
                },
                keyframeBudgetProvider: { [weak self] in
                    guard let self else { return 64_000 }
                    let fallbackKbps = self.qualityController.currentBitrateKbps
                    return self.flowController.keyframeBudgetBytes(
                        isCongested: self.qualityController.isCurrentlyCongested,
                        fallbackKbps: fallbackKbps
                    )
                },
                onVideoFrame: { [weak self] frame, encodeMs in
                    self?.transmitVideoFrameOverUDP(frame, encodeMs: encodeMs)
                },
                onAudioPacket: { [weak self] audioPkt in
                    self?.transmitAudioPacketOverUDP(audioPkt)
                },
                onFrameCaptured: { [weak self] frameID, _, capturedIDs, expiredIDs in
                    guard let self else { return }
                    if frameID != 0 {
                        for id in capturedIDs {
                            self.sendControlMessage(.inputCaptureResult(inputID: id, captured: true, frameID: frameID))
                        }
                    }
                    for id in expiredIDs {
                        self.sendControlMessage(.inputCaptureResult(inputID: id, captured: false, frameID: 0))
                    }
                },
                onError: { [weak self] err in
                    self?.delegate?.hostServerDidLog("화면 캡처 오류: \(err.localizedDescription)", level: "ERROR")
                }
            )

            // [A]#3: If the client disconnected or a new session superseded this one WHILE capture was starting,
            // stop capture IMMEDIATELY instead of leaving an orphaned stream running!
            let stillActiveSession = stateLock.withLock {
                self.sessionGeneration == startSessionGen && self.streamGate.canSendVideoOverUDP
            }
            guard stillActiveSession else {
                await captureEngine.stop()
                return
            }

            inputInjector.updateDisplay(displayID: started.displayID)
            stateLock.withLock {
                self.isStreaming = true
                self.telemetry.codec = effectiveCfg.codec
                self.telemetry.width = started.width
                self.telemetry.height = started.height
            }
            delegate?.hostServerDidLog(
                "UDP 스트리밍 시작: \(started.width)×\(started.height) @ \(effectiveCfg.fps)fps / \(effectiveCfg.targetBitrateKbps)kbps (\(effectiveCfg.codec.rawValue))",
                level: "SUCCESS"
            )
        } catch {
            delegate?.hostServerDidLog("화면 캡처 시작 실패 (화면 기록 권한 확인 필요): \(error.localizedDescription)", level: "ERROR")
        }
    }

    private func transmitVideoFrameOverUDP(_ frame: EncodedVideoFrame, encodeMs: Double) {
        if frame.isKeyframe {
            orderedSendQueue.reservePendingKeyframe()
        }
        mediaSendQueue.async { [weak self] in
            guard let self else { return }
            defer {
                if frame.isKeyframe {
                    self.orderedSendQueue.releasePendingKeyframe()
                }
            }
            guard self.streamGate.canSendVideoOverUDP else { return }
            let (session, fecEnabled, fecGroup, udpID) = self.stateLock.withLock {
                (self.e2eeSession, self.qualityController.fecEnabled, self.currentFECGroupSize, self.activeUDPConnID)
            }
            guard let session, udpID != nil else { return }

            let effectiveFECGroup = frame.isKeyframe ? min(4, fecGroup) : fecGroup
            let shards = FrameChunker.chunk(frame: frame, fecEnabled: fecEnabled, fecGroupSize: effectiveFECGroup)
            var prepared: [(packet: OuterPacket, sizeBytes: Int)] = []
            prepared.reserveCapacity(shards.count)
            var bytesSent = 0

            for shard in shards {
                let inner = shard.encodeInner()
                guard let encrypted = try? session.encryptMedia(inner) else { continue }
                let outer = OuterPacket(type: .encryptedMedia, payload: encrypted)
                let size = outer.encode().count
                bytesSent += size
                prepared.append((outer, size))
            }
            guard !prepared.isEmpty else { return }

            let now = ProcessInfo.processInfo.systemUptime
            self.flowController.updateFrameWireBytes(frameID: frame.frameID, wireBytes: bytesSent)

            // Use 10-second peak throughput for pacing when uncongested so quiet intervals don't stall keyframes;
            // drop to recent throughput ONLY when actively congested.
            let pacingBps = self.flowController.pacingBandwidthBytesPerSec(
                isCongested: self.qualityController.isCurrentlyCongested,
                fallbackKbps: self.qualityController.currentBitrateKbps,
                now: now
            )

            _ = self.orderedSendQueue.enqueueFrame(
                frameID: frame.frameID,
                isKeyframe: frame.isKeyframe,
                packets: prepared,
                bandwidthBytesPerSec: pacingBps,
                now: now
            )
            self.pumpOrderedSendQueueOnMediaQueue()
            self.recordTelemetry(bytesSent: bytesSent, encodeMs: encodeMs, width: Int(frame.width), height: Int(frame.height))
        }
    }

    /// Pumps the single FIFO `OrderedVideoSendQueue` on `mediaSendQueue` in strict frame/shard order.
    private func pumpOrderedSendQueueOnMediaQueue() {
        guard streamGate.canSendVideoOverUDP,
              let udpID = stateLock.withLock({ self.activeUDPConnID }) else {
            orderedSendTimer?.cancel()
            orderedSendTimer = nil
            orderedSendQueue.reset()
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let pop = orderedSendQueue.popDueShards(upTo: now)
        for item in pop.shards {
            transport.sendUDP(item.packet, to: udpID)
            if item.isLastShardOfFrame {
                latestFrameAnnouncer.noteFrameSent(frameID: item.frameID, at: now)
            }
        }

        if !pop.completedKeyframeFrameIDs.isEmpty {
            // Keyframe's final shard has left the wire: immediately encode any frame waiting in pendingSlot
            captureEngine.drainPendingSlotIfReady()
        }

        if let nextDue = pop.nextDueTime {
            let delay = max(0.0005, nextDue - ProcessInfo.processInfo.systemUptime)
            orderedSendTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: mediaSendQueue)
            timer.schedule(deadline: .now() + delay, leeway: .microseconds(500))
            timer.setEventHandler { [weak self] in
                self?.pumpOrderedSendQueueOnMediaQueue()
            }
            orderedSendTimer = timer
            timer.resume()
        } else {
            orderedSendTimer?.cancel()
            orderedSendTimer = nil
        }
    }

    private func resetOrderedSendQueue() {
        mediaSendQueue.sync {
            orderedSendTimer?.cancel()
            orderedSendTimer = nil
            orderedSendQueue.reset()
        }
    }

    private func transmitAudioPacketOverUDP(_ packet: AudioFramePacket) {
        mediaSendQueue.async { [weak self] in
            guard let self, self.streamGate.canSendVideoOverUDP else { return }
            let (session, udpID) = self.stateLock.withLock { (self.e2eeSession, self.activeUDPConnID) }
            guard let session, let udpID else { return }
            let inner = packet.encodeInner()
            guard let encrypted = try? session.encryptMedia(inner) else { return }
            self.transport.sendUDP(OuterPacket(type: .encryptedMedia, payload: encrypted), to: udpID)
        }
    }

    private func startNoChangeSweepTimer() {
        stopNoChangeSweepTimer()
        let timer = DispatchSource.makeTimerSource(queue: sweepQueue)
        // 50ms tick drives: latest-frame notices (+60/160/320ms, 0.5s), progressive sharpening (0.2s idle),
        // ACK-stall recovery keyframes, and 250ms no-change click sweeps.
        timer.schedule(deadline: .now() + 0.05, repeating: 0.05)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let tick = self.stateLock.withLock { () -> Int in
                self.sweepTickCount &+= 1
                return self.sweepTickCount
            }

            if tick % 5 == 0 {
                let expired = self.inputCaptureTracker.collectExpiredNoChange(at: now)
                for id in expired {
                    self.sendControlMessage(.inputCaptureResult(inputID: id, captured: false, frameID: 0))
                }
            }

            guard self.streamGate.canSendVideoOverUDP else { return }

            // 1. Announce latest sent frameID on static screens (bypasses ordered video queue!)
            if let notice = self.latestFrameAnnouncer.nextNoticeIfDue(now: now) {
                self.sendLatestFrameNoticeOverUDP(notice)
            }

            // 2. ACK blackout detection & low-frequency recovery keyframe (skipped if already sending a keyframe)
            let sendingKey = self.orderedSendQueue.isSendingKeyframe(at: now)
            if self.flowController.shouldSendRecoveryKeyframe(now: now, isSendingKeyframe: sendingKey) {
                self.delegate?.hostServerDidLog("UDP 회신 중단 감지 → 저빈도 회복 키프레임 전송", level: "WARN")
                let adaptiveEnabled = self.stateLock.withLock { self.streamConfig.adaptiveBitrate }
                if adaptiveEnabled {
                    let dec = self.qualityController.evaluate(
                        now: now,
                        lossRate1s: 1.0,
                        lossSampleCount1s: 20,
                        deferredCaptureRatio1s: self.flowController.deferredCaptureRatio1s(now: now),
                        throughputBytesPerSec: self.flowController.measuredThroughputBytesPerSec,
                        isAckStalled: true
                    )
                    self.applyQualityDecision(dec)
                }
                self.captureEngine.sendRecoveryKeyframe()
                return
            }

            // 3. Progressive static-screen sharpening (0.2s after motion stops, <= 0.1s bandwidth per frame)
            guard !sendingKey else { return }
            let maxKbps = self.stateLock.withLock { self.streamConfig.targetBitrateKbps }
            let bwBps = self.flowController.pacingBandwidthBytesPerSec(
                isCongested: self.qualityController.isCurrentlyCongested,
                fallbackKbps: self.qualityController.currentBitrateKbps,
                now: now
            )
            if let pass = self.sharpener.nextPassIfDue(
                now: now,
                bandwidthBytesPerSec: bwBps,
                inFlightCount: self.flowController.inFlightCount,
                maxBitrateKbps: maxKbps
            ) {
                self.captureEngine.emitSharpeningPass(pass)
            }
        }
        timer.resume()
        stateLock.withLock { noChangeSweepTimer = timer }
    }

    /// Sends `LatestFrameNoticePacket` immediately over UDP, bypassing `OrderedVideoSendQueue`.
    private func sendLatestFrameNoticeOverUDP(_ notice: LatestFrameNoticePacket) {
        mediaSendQueue.async { [weak self] in
            guard let self, self.streamGate.canSendVideoOverUDP else { return }
            let (session, udpID) = self.stateLock.withLock { (self.e2eeSession, self.activeUDPConnID) }
            guard let session, let udpID else { return }
            guard let encrypted = try? session.encryptMedia(notice.encodeInner()) else { return }
            self.transport.sendUDP(OuterPacket(type: .encryptedMedia, payload: encrypted), to: udpID)
        }
    }

    private func stopNoChangeSweepTimer() {
        let t = stateLock.withLock { () -> DispatchSourceTimer? in
            let prev = noChangeSweepTimer
            noChangeSweepTimer = nil
            return prev
        }
        t?.cancel()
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
            telemetry.fps = fps
            telemetry.encodeMs = lastEncodeMs
            telemetry.width = width
            telemetry.height = height
            telemetry.inFlightFrames = flowController.inFlightCount
            return telemetry
        }

        if let snapshot {
            delegate?.hostServerTelemetryUpdated(snapshot)
        }
    }

    private func sendControlMessage(_ msg: ControlMessage) {
        let (session, connID) = stateLock.withLock { (self.e2eeSession, self.activeTCPConnID) }
        guard let session,
              let connID,
              let inner = try? msg.encodeInner(),
              let encrypted = try? session.encryptControl(inner) else {
            return
        }
        transport.sendControl(OuterPacket(type: .encryptedControl, payload: encrypted), to: connID)
    }

    private func disconnectClient(reason: String) async {
        resetOrderedSendQueue()
        let (hadClient, tcpID) = stateLock.withLock { () -> (Bool, ObjectIdentifier?) in
            let wasConnected = (e2eeSession != nil || activeTCPConnID != nil)
            let prevTCP = activeTCPConnID
            e2eeSession = nil
            pendingHandshake = nil
            isStreaming = false
            activeClientName = nil
            activeTCPConnID = nil
            activeUDPConnID = nil
            sessionGeneration &+= 1
            latestClientLossRate1s = 0
            latestClientLossSampleCount1s = 0
            flowController.reset()
            sharpener.reset()
            latestFrameAnnouncer.reset()
            // [A]#3: Cancel queued follow-up only; NEVER clear `isRunning` while an active restart pass is executing!
            restartCoalescer.cancelPending()
            streamGate.reset()
            inputCaptureTracker.reset()
            return (wasConnected, prevTCP)
        }
        if let tcpID {
            transport.disconnectControl(connectionID: tcpID)
        }
        // Release ALL held mouse buttons and keyboard keys on Mac immediately on disconnect!
        inputInjector.releaseAllAndReset()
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

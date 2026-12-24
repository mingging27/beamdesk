import Foundation
import CryptoKit
import BeamCore

public struct PendingPairingRequest: Identifiable, Sendable {
    private final class OnceResolver: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Never>?
        init(_ continuation: CheckedContinuation<Bool, Never>) {
            self.continuation = continuation
        }
        func resolve(_ approved: Bool) {
            let cont = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                let c = continuation
                continuation = nil
                return c
            }
            cont?.resume(returning: approved)
        }
    }

    public let id: UUID
    public let connectionID: ObjectIdentifier
    public let clientDeviceID: String
    public let clientDeviceName: String
    public let remoteAddress: String
    private let resolver: OnceResolver

    public init(
        connectionID: ObjectIdentifier,
        clientDeviceID: String,
        clientDeviceName: String,
        remoteAddress: String,
        continuation: CheckedContinuation<Bool, Never>
    ) {
        self.id = UUID()
        self.connectionID = connectionID
        self.clientDeviceID = clientDeviceID
        self.clientDeviceName = clientDeviceName
        self.remoteAddress = remoteAddress
        self.resolver = OnceResolver(continuation)
    }

    public func resolve(approved: Bool) {
        resolver.resolve(approved)
    }
}

public protocol HostServerDelegate: AnyObject, Sendable {
    func hostServerDidLog(_ message: String, level: String)
    func hostServerClientConnected(deviceID: String, deviceName: String, pathKind: TransportPathKind)
    func hostServerClientDisconnected(reason: String)
    func hostServerTelemetryUpdated(_ telemetry: StreamTelemetry)
    func hostServerDidUpdateConfig(_ config: StreamConfig)
    func hostServerDidReceiveRemoteClipboard(_ text: String, originID: String)
    func hostServerRegisteredDeviceUpdated(_ device: RegisteredDevice?)
    func hostServerPairingSessionConsumed()
    func hostServerRequestManualApproval(connectionID: ObjectIdentifier, deviceID: String, deviceName: String, remoteAddress: String) async -> Bool
    func hostServerCancelPendingApproval(for connectionID: ObjectIdentifier, reason: String)
}

/// Host session orchestrator cleanly separated from `HostTransportLayer`.
/// - Step 5 Personal Security: zero 6-digit PIN; 256-bit CSPRNG 2-min single-use QR pairing + Mac approval;
///   single Keychain-backed registered device; strict pre-auth isolation (`HostAuthCoordinator`);
///   4 KB / 5 s pre-auth connection ceiling; zero plaintext names before auth; 30-min idle auto-disconnect.
/// - UDP-only video streaming (starts ONLY after encrypted UDP path probe is verified; never falls back to TCP).
/// - Strict single ordered UDP video shard queue (`OrderedVideoSendQueue`) so P-frames never overtake paced keyframes.
public final class HostServer: @unchecked Sendable {
    private let mediaSendQueue = DispatchQueue(label: "com.beamdesk.host.media.tx", qos: .userInteractive)
    private let controlSender = SerializedControlSender(label: "com.beamdesk.host.control.tx")
    private let sweepQueue = DispatchQueue(label: "com.beamdesk.host.capture.sweep", qos: .utility)

    private let transport: HostTransportLayer
    private let authCoordinator: HostAuthCoordinator
    private let idleDisconnectTracker = IdleDisconnectTracker(enabled: true, timeoutMinutes: IdleDisconnectTracker.defaultTimeoutMinutes)
    private let streamGate = HostStreamGate()
    private let flowController = InFlightFrameController(targetFPS: StreamLimits.maxFPS)
    private let qualityController = CodingQualityController(
        initialFPS: StreamLimits.maxFPS,
        initialBitrateKbps: StreamLimits.defaultCodingBitrateKbps,
        maxBitrateKbps: StreamLimits.defaultCodingBitrateKbps
    )
    private let orderedSendQueue = OrderedVideoSendQueue()
    private let restartCoalescer = PipelineRestartCoalescer()
    private let sharpener = StaticScreenSharpener()
    private let latestFrameAnnouncer = LatestFrameAnnouncer()
    private let captureEngine = ScreenCaptureEngine()
    private let inputInjector = InputInjector()
    private let inputCaptureTracker = InputCaptureTracker(noChangeTimeoutSeconds: 1.5)

    private let stateLock = NSLock()
    private var noChangeSweepTimer: DispatchSourceTimer?
    // Accessed exclusively on `mediaSendQueue`
    private var orderedSendTimer: DispatchSourceTimer?

    private var hostID: String
    private var hostName: String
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

    public weak var delegate: HostServerDelegate?

    public init(
        hostID: String,
        hostName: String,
        registeredDevice: RegisteredDevice? = nil,
        transport: HostTransportLayer = DirectHostTransport()
    ) {
        self.hostID = hostID
        self.hostName = hostName
        self.authCoordinator = HostAuthCoordinator(hostID: hostID, registeredDevice: registeredDevice)
        self.transport = transport
        setupTransportCallbacks()
    }

    // MARK: - Step 5 Pairing, Device Registration & Idle Policy

    public func beginPairing(now: Date = Date()) -> PairingSessionManager.ActivePairing {
        authCoordinator.pairingManager.beginPairing(now: now)
    }

    public func cancelPairing() {
        authCoordinator.pairingManager.cancelPairing()
    }

    public func activePairingSession(now: Date = Date()) -> PairingSessionManager.ActivePairing? {
        authCoordinator.pairingManager.peekActive(now: now)
    }

    public func updateRegisteredDevice(_ device: RegisteredDevice?) {
        authCoordinator.setRegisteredDevice(device)
    }

    public func revokeRegisteredDevice() {
        let activeTCP = authCoordinator.revokeRegisteredDevice()
        delegate?.hostServerRegisteredDeviceUpdated(nil)
        Task { [weak self] in
            guard let self else { return }
            if let activeTCP {
                self.transport.disconnectControl(connectionID: activeTCP)
            }
            await self.disconnectClient(reason: "호스트에서 iPad 등록을 해제했습니다.")
        }
    }

    public func updateIdleDisconnectPolicy(enabled: Bool, timeoutMinutes: Int) {
        idleDisconnectTracker.updatePolicy(enabled: enabled, timeoutMinutes: timeoutMinutes)
    }

    public func updateStreamConfig(_ config: StreamConfig) {
        var sanitized = config
        sanitized.fps = StreamLimits.clampFPS(config.fps)

        let needsRestart = stateLock.withLock { () -> Bool in
            let prev = self.streamConfig
            self.streamConfig = sanitized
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

        // Mac is the single source of truth: push authoritative config to iPad on every change.
        if authCoordinator.currentActiveTCPConnID != nil {
            sendControlMessage(.configSync(activeConfig: sanitized, audioSampleRate: 48_000, audioChannels: 2))
        }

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
        sanitized.fps = StreamLimits.clampFPS(config.fps)
        let displays = (try? await ScreenCaptureEngine.availableDisplays()) ?? []

        stateLock.withLock {
            self.listenPort = port
            self.streamConfig = sanitized
            self.availableDisplays = displays
            self.qualityController.reset(
                fps: sanitized.fps,
                bitrateKbps: sanitized.targetBitrateKbps,
                maxBitrateKbps: sanitized.targetBitrateKbps,
                nativeLongEdge: sanitized.resolutionPreset.maxLongEdge ?? StreamLimits.codingMaxLongEdge,
                fecEnabled: sanitized.fecEnabled
            )
        }

        try transport.start(port: port, bindAddresses: bindAddresses)
        startNoChangeSweepTimer()
        delegate?.hostServerDidLog("BeamDesk 호스트 시작 (256비트 키 E2EE · UDP 전용 영상 · 포트 \(port))", level: "INFO")
    }

    public func releaseAllInputsImmediately() {
        inputInjector.releaseAllAndReset()
    }

    public func stop() async {
        inputInjector.releaseAllAndReset()
        stopNoChangeSweepTimer()
        cancelPairing()
        await disconnectClient(reason: "호스트가 서버를 중지했습니다.")
        transport.stop()
        delegate?.hostServerDidLog("BeamDesk 호스트 서버 중지됨", level: "INFO")
    }

    public func disconnectActiveClient(reason: String = "맥에서 연결을 끊었습니다") {
        Task { [weak self] in
            await self?.disconnectActiveClientGracefully(reason: reason, recordManualCooldown: true)
        }
    }

    /// Sends `.disconnect(reason:)` before closing TCP (waiting up to 0.3s for flush) and applies a 10s
    /// reconnect cooldown so iPad does not auto-reconnect after an explicit host disconnect or idle timeout.
    public func disconnectActiveClientGracefully(reason: String, recordManualCooldown: Bool = true) async {
        let deviceID = authCoordinator.currentActiveClientID
        if recordManualCooldown {
            authCoordinator.recordManualHostDisconnect(deviceID: deviceID)
        }
        await sendControlMessageAndWait(.disconnect(reason: reason), timeoutSeconds: 0.3)
        await disconnectClient(reason: reason)
    }

    public func sendLocalClipboard(_ text: String) {
        // NEVER log clipboard contents (Spec 8.11)
        sendControlMessage(.clipboardUpdate(text: text, originID: hostID))
    }

    // MARK: - Transport Wiring

    private func setupTransportCallbacks() {
        transport.onLog = { [weak self] msg, level in
            self?.delegate?.hostServerDidLog(msg, level: level)
        }
        transport.onControlConnected = { [weak self] connID, _, _ in
            self?.authCoordinator.onTCPConnected(connID: connID)
        }
        transport.onPreAuthBytesReceived = { [weak self] connID, count in
            self?.authCoordinator.onIncomingTCPBytes(connID: connID, byteCount: count) ?? false
        }
        transport.onControlPacket = { [weak self] packet, pathKind, remoteKey, connID in
            self?.handleControlPacket(packet, pathKind: pathKind, remoteKey: remoteKey, connID: connID)
        }
        transport.onControlDisconnected = { [weak self] connID, reason in
            guard let self else { return }
            self.delegate?.hostServerCancelPendingApproval(for: connID, reason: "승인 전에 iPad 연결이 끊어졌습니다.")
            // Unauthenticated connection closing MUST NOT disconnect the active session!
            if self.authCoordinator.onTCPDisconnected(connID: connID) {
                Task { await self.disconnectClient(reason: reason) }
            }
        }
        transport.onUDPDatagram = { [weak self] packet, pathKind, udpID in
            self?.handleUDPDatagram(packet, pathKind: pathKind, udpID: udpID)
        }
    }

    // MARK: - E2EE Mutual Handshake & Control Dispatch (Strict Pre-Auth Isolation)

    private func handleControlPacket(_ packet: OuterPacket, pathKind: TransportPathKind, remoteKey: String, connID: ObjectIdentifier) {
        switch packet.type {
        case .clientHello:
            handleClientHello(packet.payload, pathKind: pathKind, remoteKey: remoteKey, connID: connID)
        case .authConfirm:
            handleAuthConfirm(packet.payload, connID: connID)
        case .encryptedControl:
            handleEncryptedControl(packet.payload, connID: connID)
        default:
            break
        }
    }

    private func handleClientHello(_ payload: Data, pathKind: TransportPathKind, remoteKey: String, connID: ObjectIdentifier) {
        guard let hello = try? JSONDecoder().decode(ClientHelloPayload.self, from: payload) else {
            transport.sendControl(OuterPacket(type: .authError, payload: Data("잘못된 핸드셰이크 요청입니다.".utf8)), to: connID)
            transport.disconnectControl(connectionID: connID)
            return
        }

        // CRITICAL ([B]#2): NEVER touches activeTCPConnID / activeUDPConnID / e2eeSession before auth completes!
        switch authCoordinator.handleClientHello(hello, pathKind: pathKind, remoteKey: remoteKey, connID: connID) {
        case let .sendServerHello(serverHello):
            if let json = try? JSONEncoder().encode(serverHello) {
                transport.sendControl(OuterPacket(type: .serverHello, payload: json), to: connID)
            }
        case let .reject(reason, shouldDisconnect):
            delegate?.hostServerDidLog("인증 요청 거절: \(reason)", level: "WARN")
            transport.sendControl(OuterPacket(type: .authError, payload: Data(reason.utf8)), to: connID)
            if shouldDisconnect {
                transport.disconnectControl(connectionID: connID)
            }
        }
    }

    private func handleAuthConfirm(_ payload: Data, connID: ObjectIdentifier) {
        guard let confirm = try? JSONDecoder().decode(AuthConfirmPayload.self, from: payload) else {
            transport.disconnectControl(connectionID: connID)
            return
        }

        let outcome = authCoordinator.verifyAuthConfirm(confirm, connID: connID)
        switch outcome {
        case let .reject(reason, shouldDisconnect):
            delegate?.hostServerDidLog("인증 실패: \(reason)", level: "WARN")
            transport.sendControl(OuterPacket(type: .authError, payload: Data(reason.utf8)), to: connID)
            if shouldDisconnect {
                transport.disconnectControl(connectionID: connID)
            }

        case let .requiresManualApproval(verified):
            // Single-use QR has now been consumed -> immediately hide QR in UI!
            delegate?.hostServerPairingSessionConsumed()
            Task { [weak self] in
                guard let self else { return }
                let approved = await self.delegate?.hostServerRequestManualApproval(
                    connectionID: verified.connID,
                    deviceID: verified.clientDeviceID,
                    deviceName: verified.clientDeviceName,
                    remoteAddress: verified.remoteKey
                ) ?? false
                await self.finalizeAuthenticatedConnection(verified, approved: approved)
            }

        case let .readyToCommit(verified):
            Task { [weak self] in
                await self?.finalizeAuthenticatedConnection(verified, approved: true)
            }
        }
    }

    private func finalizeAuthenticatedConnection(_ verified: HostAuthCoordinator.VerifiedPendingSession, approved: Bool) async {
        let commit = authCoordinator.commitAuthenticatedSession(verified, approved: approved)
        guard commit.activated, let updatedDevice = commit.updatedRegisteredDevice else {
            let reason = commit.rejectionReason ?? "연결 요청이 거절되었습니다."
            delegate?.hostServerDidLog("연결 미승인/거절: \(reason)", level: "WARN")
            transport.sendControl(OuterPacket(type: .authError, payload: Data(reason.utf8)), to: verified.connID)
            transport.disconnectControl(connectionID: verified.connID)
            return
        }

        // Lift pre-auth 4KB/5s ceiling for the newly verified socket
        transport.markControlAuthenticated(connectionID: verified.connID)

        // Close any previously active TCP session cleanly AFTER the new session has been verified
        if let prevTCP = commit.previousTCPConnIDToClose {
            transport.disconnectControl(connectionID: prevTCP)
            await captureEngine.stop()
        }

        // Persist single registered device into macOS Keychain (replacing any prior device)
        delegate?.hostServerRegisteredDeviceUpdated(updatedDevice)

        let displays = (try? await ScreenCaptureEngine.availableDisplays()) ?? stateLock.withLock { self.availableDisplays }
        resetOrderedSendQueue()

        let (cfg, port) = stateLock.withLock { () -> (StreamConfig, UInt16) in
            self.availableDisplays = displays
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
            self.idleDisconnectTracker.onSessionConnected()
            self.telemetry = StreamTelemetry()
            self.telemetry.pathKind = verified.pathKind
            self.telemetry.transportMode = "\(verified.pathKind.rawValue) · UDP 확인 대기"
            self.streamGate.markAuthenticatedAwaitingUDP()
            return (self.streamConfig, self.listenPort)
        }

        delegate?.hostServerDidLog(
            "E2EE 상호 인증 완료 (\(verified.pathKind.rawValue)): \(verified.clientDeviceName) — UDP 경로 확인 대기 중",
            level: "INFO"
        )

        // Host name & newly issued 256-bit persistent key are transmitted ONLY inside AES-256-GCM encrypted control channel!
        let infoMsg = ControlMessage.hostInfo(
            hostName: self.hostName,
            displays: displays,
            activeConfig: cfg,
            audioSampleRate: 48_000,
            audioChannels: 2,
            directUDPPort: port,
            pathKind: verified.pathKind,
            grantedDeviceKey: commit.grantedDeviceKeyBase64URL
        )
        sendControlMessage(infoMsg)
    }

    private func handleEncryptedControl(_ ciphertext: Data, connID: ObjectIdentifier) {
        guard let plaintext = authCoordinator.decryptActiveControl(ciphertext, from: connID),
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
        // CRITICAL (Spec 8.5): Unauthenticated UDP cannot decrypt under `activeE2EESession` and NEVER alters activeUDPConnID!
        guard let decrypted = authCoordinator.decryptActiveUDP(packet.payload),
              let typeByte = decrypted.plaintext.first,
              let innerType = InnerPayloadType(rawValue: typeByte) else {
            return
        }
        transport.markUDPValidPacket(connectionID: udpID)
        let session = decrypted.session
        let body = decrypted.plaintext.subdata(in: (decrypted.plaintext.startIndex + 1)..<decrypted.plaintext.endIndex)

        switch innerType {
        case .udpPathProbe:
            guard let nonce = UDPProbeCodec.decodeNonce(from: body) else { return }
            let ackPlain = UDPProbeCodec.encodeAck(nonce: nonce)
            if let ackEnc = try? session.encryptMedia(ackPlain) {
                transport.sendUDP(OuterPacket(type: .encryptedMedia, payload: ackEnc), to: udpID)
            }

            guard authCoordinator.bindVerifiedUDP(connectionID: udpID, pathKind: pathKind, expectedSession: session) else {
                return
            }
            let becameVerified = streamGate.markUDPVerified(path: pathKind, connectionID: udpID)
            let clientName = authCoordinator.currentActiveClientName ?? "iPad"
            let devID = authCoordinator.currentActiveClientID ?? ""
            stateLock.withLock {
                self.telemetry.pathKind = pathKind
                self.telemetry.transportMode = "\(pathKind.rawValue) · UDP E2EE"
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
        let now = ProcessInfo.processInfo.systemUptime
        // NEVER log input keystrokes or unicode text (Spec 8.11)
        idleDisconnectTracker.onUserInput(at: now)
        sharpener.onUserInput(now: now)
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

        case let .updateConfigPatch(patch):
            let merged = stateLock.withLock { patch.applied(to: self.streamConfig) }
            updateStreamConfig(merged)
            delegate?.hostServerDidUpdateConfig(merged)

        case let .updateConfig(newConfig):
            updateStreamConfig(newConfig)
            delegate?.hostServerDidUpdateConfig(newConfig)

        case let .abrFeedback(_, lossRate, receivedFPS, decodeMs, fecRecovered, _, lossSampleCount1s):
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
            // NEVER log clipboard text (Spec 8.11)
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
        let (effectiveCfg, longEdgeOverride) = qualityController.effectiveConfig(from: baseCfg)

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
            guard let session = self.authCoordinator.currentSession,
                  self.authCoordinator.currentActiveUDPConnID != nil else { return }
            let (fecEnabled, fecGroup) = self.stateLock.withLock {
                (self.qualityController.fecEnabled, self.currentFECGroupSize)
            }

            let effectiveFECGroup = frame.isKeyframe ? min(4, fecGroup) : fecGroup
            let shards = FrameChunker.chunk(frame: frame, fecEnabled: fecEnabled, fecGroupSize: effectiveFECGroup)
            var prepared: [(packet: OuterPacket, sizeBytes: Int)] = []
            prepared.reserveCapacity(shards.count)
            var bytesSent = 0

            for shard in shards {
                let inner = shard.encodeInner()
                guard let encrypted = try? session.encryptMedia(inner) else { continue }
                let outer = OuterPacket(type: .encryptedMedia, payload: encrypted)
                let size = outer.encodedSize
                bytesSent += size
                prepared.append((outer, size))
            }
            guard !prepared.isEmpty else { return }

            let now = ProcessInfo.processInfo.systemUptime
            self.flowController.updateFrameWireBytes(frameID: frame.frameID, wireBytes: bytesSent)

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

    private func pumpOrderedSendQueueOnMediaQueue() {
        guard streamGate.canSendVideoOverUDP,
              let udpID = authCoordinator.currentActiveUDPConnID else {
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
            guard let session = self.authCoordinator.currentSession,
                  let udpID = self.authCoordinator.currentActiveUDPConnID else { return }
            let inner = packet.encodeInner()
            guard let encrypted = try? session.encryptMedia(inner) else { return }
            self.transport.sendUDP(OuterPacket(type: .encryptedMedia, payload: encrypted), to: udpID)
        }
    }

    private func startNoChangeSweepTimer() {
        stopNoChangeSweepTimer()
        let timer = DispatchSource.makeTimerSource(queue: sweepQueue)
        timer.schedule(deadline: .now() + 0.05, repeating: 0.05)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let tick = self.stateLock.withLock { () -> Int in
                self.sweepTickCount &+= 1
                return self.sweepTickCount
            }

            // 0a. Enforce 5s pre-auth & 60s approval timeout on unauthenticated TCP connections, and reap stale UDP connections
            if tick % 5 == 0 {
                self.transport.sweepStaleUDPConnections(activeConnectionID: self.authCoordinator.currentActiveUDPConnID)

                let expiredPreAuth = self.authCoordinator.drainExpiredPreAuthConnections(now: now)
                for staleConnID in expiredPreAuth {
                    self.delegate?.hostServerCancelPendingApproval(for: staleConnID, reason: "승인 대기 시간(60초)이 초과되었습니다.")
                    self.delegate?.hostServerDidLog("인증/승인 제한 시간 초과 연결 종료", level: "WARN")
                    self.transport.disconnectControl(connectionID: staleConnID)
                }

                // 0b. Enforce configurable 30-minute idle auto-disconnect using the same graceful disconnect path
                if self.idleDisconnectTracker.shouldDisconnect(now: now) {
                    let mins = self.idleDisconnectTracker.currentPolicy.timeoutMinutes
                    self.idleDisconnectTracker.onSessionDisconnected()
                    self.delegate?.hostServerDidLog("\(mins)분간 입력이 없어 보안을 위해 연결을 자동 종료합니다.", level: "INFO")
                    self.disconnectActiveClient(reason: "\(mins)분간 입력이 없어 맥북 호스트가 연결을 종료했습니다.")
                    return
                }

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

            // 2. ACK blackout detection & low-frequency recovery keyframe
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

            // 3. Progressive static-screen sharpening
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

    private func sendLatestFrameNoticeOverUDP(_ notice: LatestFrameNoticePacket) {
        mediaSendQueue.async { [weak self] in
            guard let self, self.streamGate.canSendVideoOverUDP else { return }
            guard let session = self.authCoordinator.currentSession,
                  let udpID = self.authCoordinator.currentActiveUDPConnID else { return }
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

    private func sendControlMessageAndWait(_ msg: ControlMessage, timeoutSeconds: Double = 0.3) async {
        guard let inner = try? msg.encodeInner() else { return }
        final class OnceResume: @unchecked Sendable {
            private let lock = NSLock()
            private var resumed = false
            func tryResume() -> Bool {
                lock.withLock {
                    guard !resumed else { return false }
                    resumed = true
                    return true
                }
            }
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = OnceResume()
            let finish: @Sendable () -> Void = {
                if once.tryResume() {
                    continuation.resume()
                }
            }
            controlSender.encryptAndSend(
                sessionProvider: { [weak self] in self?.authCoordinator.currentSession },
                innerData: inner,
                send: { [weak self] packet in
                    guard let self, let connID = self.authCoordinator.currentActiveTCPConnID else {
                        finish()
                        return
                    }
                    self.transport.sendControl(packet, to: connID, completion: finish)
                },
                onSkipped: finish
            )
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + max(0.05, timeoutSeconds), execute: finish)
        }
    }

    private func sendControlMessage(_ msg: ControlMessage) {
        guard let inner = try? msg.encodeInner() else { return }
        controlSender.encryptAndSend(
            sessionProvider: { [weak self] in self?.authCoordinator.currentSession },
            innerData: inner,
            send: { [weak self] packet in
                guard let self, let connID = self.authCoordinator.currentActiveTCPConnID else { return }
                self.transport.sendControl(packet, to: connID)
            }
        )
    }

    private func disconnectClient(reason: String) async {
        resetOrderedSendQueue()
        let prevTCP = authCoordinator.clearActiveSession()
        let hadSession = stateLock.withLock { () -> Bool in
            let was = (prevTCP != nil || isStreaming)
            isStreaming = false
            sessionGeneration &+= 1
            latestClientLossRate1s = 0
            latestClientLossSampleCount1s = 0
            flowController.reset()
            sharpener.reset()
            latestFrameAnnouncer.reset()
            restartCoalescer.cancelPending()
            streamGate.reset()
            inputCaptureTracker.reset()
            idleDisconnectTracker.onSessionDisconnected()
            return was
        }
        if let prevTCP {
            transport.disconnectControl(connectionID: prevTCP)
        }
        inputInjector.releaseAllAndReset()
        await captureEngine.stop()
        if hadSession {
            delegate?.hostServerClientDisconnected(reason: reason)
        }
    }
}

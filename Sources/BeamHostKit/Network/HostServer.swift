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
    func hostServerDidLog(_ message: String, level: BeamLogLevel)
    func hostServerClientConnected(deviceID: String, deviceName: String, pathKind: TransportPathKind)
    func hostServerClientDisconnected(reason: String)
    func hostServerTelemetryUpdated(_ telemetry: StreamTelemetry)
    func hostServerDidUpdateConfig(_ config: StreamConfig)
    func hostServerDidReceiveRemoteClipboard(_ text: String, originID: String)
    func hostServerRegisteredDeviceUpdated(_ device: RegisteredDevice?)
    func hostServerPairingSessionConsumed()
    func hostServerRequestManualApproval(connectionID: ObjectIdentifier, deviceID: String, deviceName: String, remoteAddress: String) async -> Bool
    func hostServerCancelPendingApproval(for connectionID: ObjectIdentifier, reason: String)
    func hostServerDidEncounterVersionMismatch(_ message: String)
}

public extension HostServerDelegate {
    func hostServerDidEncounterVersionMismatch(_ message: String) {}
}

/// Host session orchestrator cleanly separated from `HostTransportLayer`.
/// - Personal security: 256-bit CSPRNG 2-min single-use QR pairing + Mac approval;
///   single Keychain-backed registered device; strict pre-auth isolation (`HostAuthCoordinator`);
///   4 KB / 5 s pre-auth connection ceiling; zero plaintext names before auth; 30-min idle auto-disconnect.
/// - UDP-only video streaming (starts ONLY after encrypted UDP path probe is verified; never falls back to TCP).
/// - Strict single ordered UDP video shard queue (`OrderedVideoSendQueue`) so P-frames never overtake paced keyframes.
public final class HostServer: @unchecked Sendable {
    internal let controlSender = SerializedControlSender(label: "com.beamdesk.host.control.tx")
    private let sweepQueue = DispatchQueue(label: "com.beamdesk.host.capture.sweep", qos: .utility)

    internal let transport: HostTransportLayer
    internal let authCoordinator: HostAuthCoordinator
    internal let idleDisconnectTracker = IdleDisconnectTracker(enabled: true, timeoutMinutes: IdleDisconnectTracker.defaultTimeoutMinutes)
    private let streamGate = HostStreamGate()
    internal let mediaPipeline = HostStreamPipeline(queueLabel: "com.beamdesk.host.media.tx")
    private let captureCoalescer = PipelineRestartCoalescer()
    internal let captureEngine: any ScreenCapturing
    internal let inputInjector: any RemoteInputInjecting
    internal let inputCaptureTracker = InputCaptureTracker(noChangeTimeoutSeconds: 1.5)

    /// Every change of session happens under this lock, so cleaning up after one can never undo the start of the
    /// next. `stateLock` may be taken inside it, never the other way round.
    private let sessionLock = NSLock()
    internal let stateLock = NSLock()
    private var captureTask: Task<Void, Never>?
    private var captureRetry: Task<Void, Never>?
    private var captureBackoff = RetryBackoff()
    private var hasSentCaptureNotice = false
    private var noChangeSweepTimer: DispatchSourceTimer?

    private var hostID: String
    private var hostName: String
    internal var streamConfig: StreamConfig = StreamConfig.codingDefault()
    internal var clientPixelSize: (width: Int, height: Int) = (
        CodingResolutionCalculator.defaultClientWidthPx,
        CodingResolutionCalculator.defaultClientHeightPx
    )
    private var availableDisplays: [DisplayInfo] = []
    private var listenPort: UInt16 = BeamWire.defaultDirectPort

    private var sweepTickCount: Int = 0
    private var currentBitrateBytesAccum: Int = 0
    private var currentFramesSentAccum: Int = 0
    private var lastEncodeMs: Double = 0
    private var lastStatsTick = Date()
    internal var telemetry = StreamTelemetry()
    internal var isStreaming = false
    /// Only while a session is streaming.
    private var presence: ClientPresence?

    public weak var delegate: HostServerDelegate?

    public init(
        hostID: String,
        hostName: String,
        registeredDevice: RegisteredDevice? = nil,
        transport: HostTransportLayer = DirectHostTransport(),
        captureEngine: any ScreenCapturing = ScreenCaptureEngine(),
        inputInjector: any RemoteInputInjecting = InputInjector()
    ) {
        self.hostID = hostID
        self.hostName = hostName
        self.authCoordinator = HostAuthCoordinator(hostID: hostID, registeredDevice: registeredDevice)
        self.transport = transport
        self.captureEngine = captureEngine
        self.inputInjector = inputInjector
        setupMediaPipelineCallbacks()
        setupTransportCallbacks()
    }

    private func setupMediaPipelineCallbacks() {
        mediaPipeline.canTransmit = { [weak self] in
            guard let self else { return false }
            return self.streamGate.canSendVideoOverUDP && self.authCoordinator.currentActiveUDPConnID != nil
        }
        mediaPipeline.sessionProvider = { [weak self] in
            self?.authCoordinator.currentSession
        }
        mediaPipeline.sendEncryptedUDP = { [weak self] packet in
            guard let self, let udpID = self.authCoordinator.currentActiveUDPConnID else { return }
            self.transport.sendUDP(packet, to: udpID)
        }
        mediaPipeline.onDrainPendingSlot = { [weak self] in
            self?.captureEngine.drainPendingSlotIfReady()
        }
        mediaPipeline.onApplyQualityDecision = { [weak self] decision in
            self?.applyQualityDecision(decision)
        }
        mediaPipeline.onRequestRecoveryKeyframe = { [weak self] in
            self?.captureEngine.sendRecoveryKeyframe()
        }
        mediaPipeline.onEmitSharpeningPass = { [weak self] pass in
            self?.captureEngine.emitSharpeningPass(pass)
        }
        mediaPipeline.onTelemetrySample = { [weak self] bytesSent, encodeMs, width, height in
            self?.recordTelemetry(bytesSent: bytesSent, encodeMs: encodeMs, width: width, height: height)
        }
        mediaPipeline.onLog = { [weak self] msg, level in
            self?.delegate?.hostServerDidLog(msg, level: level)
        }
    }

    // MARK: - Pairing, Device Registration & Idle Policy

    public func beginPairing(now: Date = Date()) -> PairingSessionManager.ActivePairing {
        authCoordinator.pairingManager.beginPairing(now: now)
    }

    public func cancelPairing() {
        authCoordinator.pairingManager.cancelPairing()
    }

    public func revokeRegisteredDevice() {
        endSession(reason: "호스트에서 iPad 등록을 해제했습니다.") {
            authCoordinator.revokeRegisteredDevice()
        }
        delegate?.hostServerRegisteredDeviceUpdated(nil)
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
            return self.isStreaming && (
                prev.displayID != sanitized.displayID ||
                prev.codec != sanitized.codec ||
                prev.resolutionPreset != sanitized.resolutionPreset ||
                prev.audioEnabled != sanitized.audioEnabled ||
                prev.showCursor != sanitized.showCursor
            )
        }
        mediaPipeline.syncFromUserConfig(sanitized)

        let current = mediaPipeline.effectiveConfig.config
        captureEngine.updateFPS(current.fps)
        captureEngine.updateBitrate(kbps: current.targetBitrateKbps)

        // Mac is the single source of truth: push authoritative config to iPad on every change.
        if authCoordinator.currentActiveTCPConnID != nil {
            sendControlMessage(.configSync(activeConfig: sanitized, audioSampleRate: 48_000, audioChannels: 2))
        }

        if needsRestart {
            refreshCapture()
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
        let displays = (try? await captureEngine.availableDisplays()) ?? []

        stateLock.withLock {
            self.listenPort = port
            self.streamConfig = sanitized
            self.availableDisplays = displays
        }
        mediaPipeline.resetForNewSession(config: sanitized)

        try transport.start(port: port, bindAddresses: bindAddresses)
        startNoChangeSweepTimer()
        delegate?.hostServerDidLog("BeamDesk 호스트 시작 (256비트 키 E2EE · UDP 전용 영상 · 포트 \(port))", level: .info)
    }

    /// Follows the Mac's own addresses, for example when Tailscale is switched on later.
    public func updateBindAddresses(_ addresses: [(ip: String, pathKind: TransportPathKind)]) {
        transport.updateBindAddresses(addresses)
    }

    public func releaseAllInputsImmediately() {
        inputInjector.releaseAllAndReset()
    }

    /// - Parameter goodbye: shown on the iPad, which then does not try to come back. Without one it reconnects by
    ///   itself as soon as the server runs again.
    public func stop(sayingGoodbye goodbye: String? = nil) async {
        inputInjector.releaseAllAndReset()
        if let goodbye, authCoordinator.currentActiveTCPConnID != nil {
            await sendControlMessageAndWait(.disconnect(reason: goodbye), timeoutSeconds: 0.3)
        }
        stopNoChangeSweepTimer()
        cancelPairing()
        endSession(reason: "호스트가 서버를 중지했습니다.") { authCoordinator.clearActiveSession() }
        transport.stop()
        await refreshCapture()?.value
        delegate?.hostServerDidLog("BeamDesk 호스트 서버 중지됨", level: .info)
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
        endSession(reason: reason) { authCoordinator.clearActiveSession() }
    }

    public func sendLocalClipboard(_ text: String) {
        // Never log clipboard contents to protect user secrets.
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
            self.endSession(reason: reason) {
                self.authCoordinator.onTCPDisconnected(connID: connID) ? connID : nil
            }
        }
        transport.onUDPDatagram = { [weak self] packet, pathKind, udpID in
            self?.handleUDPDatagram(packet, pathKind: pathKind, udpID: udpID)
        }
        transport.onProtocolVersionMismatch = { [weak self] _, _ in
            self?.delegate?.hostServerDidEncounterVersionMismatch(BeamWire.versionMismatchUserMessage)
        }
    }

    // MARK: - E2EE Mutual Handshake (Strict Pre-Auth Isolation)

    internal func handleClientHello(_ payload: Data, pathKind: TransportPathKind, remoteKey: String, connID: ObjectIdentifier) {
        guard let hello = try? JSONDecoder().decode(ClientHelloPayload.self, from: payload) else {
            transport.sendControl(OuterPacket(type: .authError, payload: Data("잘못된 핸드셰이크 요청입니다.".utf8)), to: connID)
            transport.disconnectControl(connectionID: connID)
            return
        }

        // Never mutate activeTCPConnID / activeUDPConnID / e2eeSession before mutual auth completes.
        switch authCoordinator.handleClientHello(hello, pathKind: pathKind, remoteKey: remoteKey, connID: connID) {
        case let .sendServerHello(serverHello):
            if let json = try? JSONEncoder().encode(serverHello) {
                transport.sendControl(OuterPacket(type: .serverHello, payload: json), to: connID)
            }
        case let .reject(reason, shouldDisconnect):
            delegate?.hostServerDidLog("인증 요청 거절: \(reason)", level: .warn)
            transport.sendControl(OuterPacket(type: .authError, payload: Data(reason.utf8)), to: connID)
            if shouldDisconnect {
                transport.disconnectControl(connectionID: connID)
            }
        }
    }

    internal func handleAuthConfirm(_ payload: Data, connID: ObjectIdentifier) {
        guard let confirm = try? JSONDecoder().decode(AuthConfirmPayload.self, from: payload) else {
            transport.disconnectControl(connectionID: connID)
            return
        }

        let outcome = authCoordinator.verifyAuthConfirm(confirm, connID: connID)
        switch outcome {
        case let .reject(reason, shouldDisconnect):
            delegate?.hostServerDidLog("인증 실패: \(reason)", level: .warn)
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
        let commit = sessionLock.withLock { () -> HostAuthCoordinator.SessionCommitResult in
            let commit = authCoordinator.commitAuthenticatedSession(verified, approved: approved)
            if commit.activated { prepareForNewSession(pathKind: verified.pathKind) }
            return commit
        }
        guard commit.activated, let updatedDevice = commit.updatedRegisteredDevice else {
            let reason = commit.rejectionReason ?? "연결 요청이 거절되었습니다."
            delegate?.hostServerDidLog("연결 미승인/거절: \(reason)", level: .warn)
            transport.sendControl(OuterPacket(type: .authError, payload: Data(reason.utf8)), to: verified.connID)
            transport.disconnectControl(connectionID: verified.connID)
            return
        }

        // Lift pre-auth 4KB/5s ceiling for the newly verified socket
        transport.markControlAuthenticated(connectionID: verified.connID)

        // The connection that this one replaces, and its stream
        if let previous = commit.previousTCPConnIDToClose {
            transport.disconnectControl(connectionID: previous)
        }
        refreshCapture()

        // Persist single registered device into macOS Keychain (replacing any prior device)
        delegate?.hostServerRegisteredDeviceUpdated(updatedDevice)

        let displays = try? await captureEngine.availableDisplays()
        let (cfg, port, knownDisplays) = stateLock.withLock { () -> (StreamConfig, UInt16, [DisplayInfo]) in
            if let displays { availableDisplays = displays }
            return (streamConfig, listenPort, availableDisplays)
        }
        guard authCoordinator.currentSession === commit.session else { return }

        delegate?.hostServerDidLog(
            "E2EE 상호 인증 완료 (\(verified.pathKind.rawValue)): \(verified.clientDeviceName) — UDP 경로 확인 대기 중",
            level: .info
        )

        // Host name & newly issued 256-bit persistent key are transmitted ONLY inside AES-256-GCM encrypted control channel!
        sendControlMessage(.hostInfo(
            hostName: self.hostName,
            displays: knownDisplays,
            activeConfig: cfg,
            audioSampleRate: 48_000,
            audioChannels: 2,
            directUDPPort: port,
            pathKind: verified.pathKind,
            grantedDeviceKey: commit.grantedDeviceKeyBase64URL
        ))
    }

    /// Call with `sessionLock` held.
    private func prepareForNewSession(pathKind: TransportPathKind) {
        let cfg = stateLock.withLock { () -> StreamConfig in
            telemetry = StreamTelemetry()
            telemetry.pathKind = pathKind
            telemetry.transportMode = "\(pathKind.rawValue) · UDP 확인 대기"
            return streamConfig
        }
        inputInjector.releaseAllAndReset()
        inputCaptureTracker.reset()
        idleDisconnectTracker.onSessionConnected()
        streamGate.markAuthenticatedAwaitingUDP()
        mediaPipeline.resetForNewSession(config: cfg, path: pathKind)
    }

    /// Ends the active session. `clear` removes it from the coordinator and returns its TCP connection, or nil when
    /// there was nothing to end.
    internal func endSession(reason: String, clear: () -> ObjectIdentifier?) {
        let ended = sessionLock.withLock { () -> (tcp: ObjectIdentifier, wasStreaming: Bool)? in
            guard let tcp = clear() else { return nil }
            let wasStreaming = streamGate.canSendVideoOverUDP
            streamGate.reset()
            stateLock.withLock { presence = nil }
            mediaPipeline.resetOnDisconnect()
            inputCaptureTracker.reset()
            idleDisconnectTracker.onSessionDisconnected()
            inputInjector.releaseAllAndReset()
            return (tcp, wasStreaming)
        }
        guard let ended else { return }
        transport.disconnectControl(connectionID: ended.tcp)
        refreshCapture()
        if ended.wasStreaming {
            delegate?.hostServerClientDisconnected(reason: reason)
        }
    }

    private func handleUDPDatagram(_ packet: OuterPacket, pathKind: TransportPathKind, udpID: ObjectIdentifier) {
        guard packet.type == .encryptedMedia else { return }
        // Unauthenticated UDP packets cannot decrypt under the active E2EE session and never alter activeUDPConnID.
        guard let decrypted = authCoordinator.decryptActiveUDP(packet.payload),
              let typeByte = decrypted.plaintext.first,
              let innerType = InnerPayloadType(rawValue: typeByte) else {
            return
        }
        transport.markUDPValidPacket(connectionID: udpID)
        updatePresence { $0.heard(at: ProcessInfo.processInfo.systemUptime) }
        let session = decrypted.session
        let body = decrypted.plaintext.subdata(in: (decrypted.plaintext.startIndex + 1)..<decrypted.plaintext.endIndex)

        switch innerType {
        case .udpPathProbe:
            guard let nonce = UDPProbeCodec.decodeNonce(from: body) else { return }
            let ackPlain = UDPProbeCodec.encodeAck(nonce: nonce)
            if let ackEnc = try? session.encryptMedia(ackPlain) {
                transport.sendUDP(OuterPacket(type: .encryptedMedia, payload: ackEnc), to: udpID)
            }

            let becameVerified = sessionLock.withLock {
                authCoordinator.bindVerifiedUDP(connectionID: udpID, pathKind: pathKind, expectedSession: session)
                    && streamGate.markUDPVerified(path: pathKind)
            }
            guard becameVerified else { return }
            stateLock.withLock {
                self.presence = ClientPresence(at: ProcessInfo.processInfo.systemUptime)
                self.telemetry.pathKind = pathKind
                self.telemetry.transportMode = "\(pathKind.rawValue) · UDP E2EE"
            }
            delegate?.hostServerDidLog("UDP 경로 확인 완료 [\(pathKind.rawValue)] → 영상 스트리밍 시작", level: .success)
            delegate?.hostServerClientConnected(
                deviceID: authCoordinator.currentActiveClientID ?? "",
                deviceName: authCoordinator.currentActiveClientName ?? "iPad",
                pathKind: pathKind
            )
            refreshCapture()

        case .linkPing:
            guard let ping = LinkPing(body: body) else { return }
            mediaPipeline.linkPingArrived(ping)
            let pong = LinkPong(
                echoedSentAtUs: ping.sentAtUs,
                hostTimeUs: DispatchTime.now().uptimeNanoseconds / 1_000,
                inFlightFrames: UInt8(clamping: mediaPipeline.inFlightCount)
            )
            if let encrypted = try? session.encryptMedia(pong.encodeInner()) {
                transport.sendUDP(OuterPacket(type: .encryptedMedia, payload: encrypted), to: udpID)
            }

        case .inputBinary:
            guard streamGate.canSendVideoOverUDP else { return }
            if let tracked = TrackedInputPacket.decodeBody(body) {
                injectAndTrack(tracked)
            }

        case .frameAck:
            guard streamGate.canSendVideoOverUDP else { return }
            guard let ack = FrameAckPacket.decodeBody(body) else { return }
            let adaptiveEnabled = stateLock.withLock { self.streamConfig.adaptiveBitrate }
            let result = mediaPipeline.handleFrameAck(ack, adaptiveEnabled: adaptiveEnabled)
            if result.accepted {
                stateLock.withLock {
                    self.telemetry.inFlightFrames = result.inFlightCount
                    if let rtt = result.measuredRTTMs {
                        self.telemetry.rttMs = (self.telemetry.rttMs == 0) ? rtt : (self.telemetry.rttMs * 0.7 + rtt * 0.3)
                    }
                }
            }

        default:
            break
        }
    }

    private func applyQualityDecision(_ decision: CodingQualityDecision) {
        let shouldRestartResolution = stateLock.withLock { () -> Bool in
            decision.resolutionChanged && self.isStreaming
        }
        if decision.fpsChanged {
            captureEngine.updateFPS(decision.targetFPS)
        }
        if decision.bitrateChanged {
            captureEngine.updateBitrate(kbps: decision.targetBitrateKbps)
        }
        if shouldRestartResolution {
            refreshCapture()
        }
    }

    // MARK: - Capture

    /// Somebody is watching: the UDP path works and the iPad is neither silent nor in the background.
    private var isStreamWanted: Bool {
        streamGate.canSendVideoOverUDP && stateLock.withLock { presence?.status == .here }
    }

    /// Applies `change` to what is known about the iPad and holds or restarts the stream accordingly.
    internal func updatePresence(_ change: (inout ClientPresence) -> Void) {
        let transition = stateLock.withLock { () -> (before: ClientPresence.Status, after: ClientPresence.Status)? in
            guard var updated = presence else { return nil }
            let before = updated.status
            change(&updated)
            presence = updated
            return before == updated.status ? nil : (before, updated.status)
        }
        guard let transition else { return }
        if transition.after == .here {
            // Whatever was on its way before the break is lost or outdated, so it must not hold back new frames.
            mediaPipeline.flowController.forgetUnackedFrames()
        } else {
            inputInjector.releaseAllAndReset()
        }
        refreshCapture()
    }

    /// Makes the screen capture match the session: running while somebody is watching, stopped otherwise.
    /// One pass runs at a time and always looks at the newest state, so a stop that belongs to the last session can
    /// never switch off the next one. The returned task ends when the capture matches.
    @discardableResult
    internal func refreshCapture() -> Task<Void, Never>? {
        stateLock.withLock {
            guard captureCoalescer.requestRestart() else { return captureTask }
            let task = Task { [weak self] in
                while let self {
                    await self.matchCaptureToSession()
                    guard self.captureCoalescer.finishPassAndShouldRepeat() else { return }
                }
            }
            captureTask = task
            return task
        }
    }

    private func matchCaptureToSession() async {
        guard isStreamWanted else {
            await captureEngine.stop()
            stateLock.withLock {
                isStreaming = false
                hasSentCaptureNotice = false
            }
            return
        }
        let clientPx = stateLock.withLock { self.clientPixelSize }
        let (effectiveCfg, longEdgeOverride) = mediaPipeline.effectiveConfig

        do {
            let request = CaptureRequest(
                config: effectiveCfg,
                clientPixelWidth: clientPx.width,
                clientPixelHeight: clientPx.height,
                maxLongEdge: longEdgeOverride
            )
            let started = try await captureEngine.start(request, hooks: makeCaptureHooks())
            inputInjector.updateDisplay(displayID: started.displayID)
            let hadNotice = stateLock.withLock { () -> Bool in
                self.isStreaming = true
                self.telemetry.codec = effectiveCfg.codec
                self.telemetry.width = started.width
                self.telemetry.height = started.height
                defer { hasSentCaptureNotice = false }
                return hasSentCaptureNotice
            }
            if hadNotice { sendControlMessage(.hostNotice(nil)) }
            delegate?.hostServerDidLog(
                "UDP 스트리밍 시작: \(started.width)×\(started.height) @ \(effectiveCfg.fps)fps / \(effectiveCfg.targetBitrateKbps)kbps (\(effectiveCfg.codec.rawValue))",
                level: .success
            )
        } catch {
            retryCapture(after: error)
        }
    }

    private func makeCaptureHooks() -> CaptureHooks {
        CaptureHooks(
            flowController: mediaPipeline.flowController,
            sharpener: mediaPipeline.sharpener,
            inputCaptureTracker: inputCaptureTracker,
            isSendingKeyframe: { [weak self] in
                self?.mediaPipeline.isSendingKeyframe() ?? false
            },
            keyframeBudgetBytes: { [weak self] in
                self?.mediaPipeline.keyframeBudgetBytes() ?? 64_000
            },
            onVideoFrame: { [weak self] frame, encodeMs in
                self?.mediaPipeline.submitEncodedFrame(frame, encodeMs: encodeMs)
            },
            onAudioPacket: { [weak self] audioPkt in
                self?.mediaPipeline.sendAudioPacket(audioPkt)
            },
            onFrameCaptured: { [weak self] frameID, capturedIDs, noChangeIDs in
                guard let self else { return }
                if frameID != 0 {
                    for id in capturedIDs {
                        self.sendControlMessage(.inputCaptureResult(inputID: id, captured: true, frameID: frameID))
                    }
                }
                for id in noChangeIDs {
                    self.sendControlMessage(.inputCaptureResult(inputID: id, captured: false, frameID: 0))
                }
            },
            onCaptureStopped: { [weak self] error, userStopped in
                guard let self else { return }
                if userStopped {
                    self.disconnectActiveClient(reason: "맥에서 화면 공유를 멈췄습니다.")
                } else {
                    self.retryCapture(after: error)
                }
            }
        )
    }

    private func retryCapture(after error: Error) {
        let (delay, isFirst, shouldTell) = stateLock.withLock { () -> (TimeInterval, Bool, Bool) in
            let delay = captureBackoff.nextDelay(at: ProcessInfo.processInfo.systemUptime)
            let isFirst = captureBackoff.recentFailures == 1
            let shouldTell = !isFirst && !hasSentCaptureNotice
            if shouldTell { hasSentCaptureNotice = true }
            return (delay, isFirst, shouldTell)
        }
        if isFirst {
            delegate?.hostServerDidLog("화면 캡처 오류, 다시 시도합니다: \(error.localizedDescription)", level: .error)
        }
        if shouldTell {
            let notice = "맥 화면을 가져오지 못하고 있습니다. 맥의 시스템 설정 → 개인정보 보호 및 보안 → 화면 기록에서 BeamDesk를 허용해 주세요."
            delegate?.hostServerDidLog(notice, level: .error)
            sendControlMessage(.hostNotice(notice))
        }
        let retry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            if !Task.isCancelled { self?.refreshCapture() }
        }
        stateLock.withLock {
            captureRetry?.cancel()
            captureRetry = retry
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
                    self.delegate?.hostServerDidLog("인증/승인 제한 시간 초과 연결 종료", level: .warn)
                    self.transport.disconnectControl(connectionID: staleConnID)
                }

                // 0b. Enforce configurable 30-minute idle auto-disconnect using the same graceful disconnect path
                if self.idleDisconnectTracker.shouldDisconnect(now: now) {
                    let mins = self.idleDisconnectTracker.currentPolicy.timeoutMinutes
                    self.idleDisconnectTracker.onSessionDisconnected()
                    self.delegate?.hostServerDidLog("\(mins)분간 입력이 없어 보안을 위해 연결을 자동 종료합니다.", level: .info)
                    self.disconnectActiveClient(reason: "\(mins)분간 입력이 없어 맥북 호스트가 연결을 종료했습니다.")
                    return
                }

                let expired = self.inputCaptureTracker.collectExpiredNoChange(at: now)
                for id in expired {
                    self.sendControlMessage(.inputCaptureResult(inputID: id, captured: false, frameID: 0))
                }
            }

            var isGone = false
            self.updatePresence { isGone = $0.check(at: now) }
            if isGone {
                self.endSession(reason: "iPad와 연결이 끊어졌습니다.") { self.authCoordinator.clearActiveSession() }
            }
            guard self.isStreamWanted else { return }

            let adaptiveEnabled = self.stateLock.withLock { self.streamConfig.adaptiveBitrate }
            self.mediaPipeline.tickMaintenance(now: now, adaptiveEnabled: adaptiveEnabled)
        }
        timer.resume()
        stateLock.withLock { noChangeSweepTimer = timer }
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
            telemetry.inFlightFrames = mediaPipeline.inFlightCount
            return telemetry
        }

        if let snapshot {
            delegate?.hostServerTelemetryUpdated(snapshot)
        }
    }
}

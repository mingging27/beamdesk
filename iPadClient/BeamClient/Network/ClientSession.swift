import Foundation
import UIKit
import Network
import CryptoKit
import BeamCore

public enum ClientConnectionState: Equatable {
    case idle
    case connecting(String)
    case authenticating
    case verifyingUDP(String)
    case connected
    case reconnecting(attempt: Int)
    case failed(String)
}

/// Lock-protected hot-path state shared safely between background UDP/TCP network threads and `@MainActor` UI.
private final class ClientHotPathState: @unchecked Sendable {
    let lock = NSLock()
    let reassembler = FrameReassembler(maxBufferedFrames: 20)
    let ackAccumulator = ClientAckAccumulator()
    let keyframeScheduler = KeyframeRequestScheduler(minIntervalSeconds: 0.25)
    var e2eeSession: E2EESession?
    var expectedUDPProbeNonce: UInt64 = 0
    var udpPathVerified: Bool = false
    var framesPresentedWindow: Int = 0
    var bytesReceivedWindow: Int = 0
    var hostReportedInFlightFrames: Int = 0
    var latestWidth: Int = 0
    var latestHeight: Int = 0
}

/// iPadOS Client Session cleanly separated from `ClientTransportLayer`.
/// - UDP-only video streaming (verifies encrypted UDP probe/ack before entering `.connected`; zero TCP video fallback).
/// - Full Step 1 Measurement HUD (`LatencyMetricsTracker`: click->display p50/p95, no-change exclusions, live pending click wait, stage breakdown, stalls, data usage).
@MainActor
public final class ClientSession: ObservableObject {
    @Published public var state: ClientConnectionState = .idle
    @Published public var hud: MeasurementHUDSnapshot = MeasurementHUDSnapshot()
    @Published public var hostName: String = ""
    @Published public var displays: [DisplayInfo] = []
    @Published public var activeConfig: StreamConfig = StreamConfig.codingDefault()
    @Published public var isAudioMuted: Bool = false {
        didSet { audioPlayer.setMuted(isAudioMuted) }
    }
    @Published public var clipboardNotice: String? = nil
    @Published public private(set) var metalRendererError: String? = nil

    public nonisolated let transformState = ViewportTransformState()
    public let metalRenderer: MetalVideoRenderer?
    /// Synchronous hook invoked before non-text input (click, drag, arrow, shortcut, virtual bar)
    /// so `RemoteInputSurfaceView` commits and resets any active Korean soft-keyboard IME buffer first ([A]#4).
    public var onBeforeNonTextInput: (() -> Void)?

    private nonisolated let transport: any ClientTransportLayer
    private nonisolated let videoDecoder = VideoDecoder()
    private nonisolated let audioPlayer = AudioDecoderPlayer()
    private nonisolated let metrics = LatencyMetricsTracker()
    private nonisolated let hot = ClientHotPathState()
    private nonisolated let inputRoutePolicy = InputRoutePolicy()

    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "com.beamdesk.ipad.pathmonitor", qos: .utility)

    private var ephemeralPrivateKey: Curve25519.KeyAgreement.PrivateKey?
    private var clientNonce: Data = Data()
    private var activeHost: SavedHost?
    private var activeTargetAddress: String = ""
    private var activePathKind: TransportPathKind = .homeWiFi
    private var activeAuthSecret: String = ""
    private var clientDeviceID: String = ""
    private var userRequestedDisconnect: Bool = false
    private var reconnectAttempt: Int = 0

    private var mouseMoveSeq: UInt32 = 0
    private var inputIDCounter: UInt32 = 0
    private var lastClipboardHash: String = ""
    private var latestFPS: Double = 0
    private var latestBitrateMbps: Double = 0
    private var lastStatsDate = Date()

    private var pingTimer: Timer?
    private var abrTimer: Timer?
    private var hudRefreshTimer: Timer?
    private var ackRetransmitTimer: DispatchSourceTimer?
    private let ackRetransmitQueue = DispatchQueue(label: "com.beamdesk.ipad.ackretransmit", qos: .userInteractive)
    private var udpVerifyTask: Task<Void, Never>?
    private var autoReconnectEnabled: Bool = true
    private var autoClipboardSyncEnabled: Bool = true
    private var notificationObservers: [NSObjectProtocol] = []

    public init(transport: any ClientTransportLayer = DirectClientTransport()) {
        self.transport = transport
        do {
            self.metalRenderer = try MetalVideoRenderer(transformState: transformState)
            self.metalRendererError = nil
        } catch {
            self.metalRenderer = nil
            self.metalRendererError = error.localizedDescription
        }
        setupTransportCallbacks()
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
        self.metrics.reset()
        self.hud = MeasurementHUDSnapshot()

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
        hudRefreshTimer?.invalidate(); hudRefreshTimer = nil
        ackRetransmitTimer?.cancel(); ackRetransmitTimer = nil
        udpVerifyTask?.cancel(); udpVerifyTask = nil

        transport.disconnect()

        hot.lock.withLock {
            hot.e2eeSession = nil
            hot.reassembler.reset()
            hot.ackAccumulator.reset()
            hot.keyframeScheduler.reset()
            hot.udpPathVerified = false
            hot.expectedUDPProbeNonce = 0
            hot.hostReportedInFlightFrames = 0
            hot.framesPresentedWindow = 0
            hot.bytesReceivedWindow = 0
        }
        inputRoutePolicy.reset()

        videoDecoder.reset()
        metalRenderer?.reset()
        audioPlayer.stop()

        if userInitiated {
            UIApplication.shared.isIdleTimerDisabled = false
            state = .idle
        }
    }

    public func resetMeasurements() {
        metrics.reset()
        refreshHUDSnapshot()
    }

    // MARK: - Controls & Input Sending

    public func sendInput(_ event: InputEvent, occurredAt: TimeInterval? = nil) {
        switch event {
        case .mouseDown, .keyDown, .systemShortcut:
            onBeforeNonTextInput?()
        default:
            break
        }
        let route = inputRoutePolicy.route(for: event)

        let inputID: UInt32
        if event.isMeasurableClickOrKey {
            inputIDCounter &+= 1
            if inputIDCounter == 0 { inputIDCounter = 1 }
            inputID = inputIDCounter
            let resolvedAt = TouchTimestampResolver.resolve(touchTimestamp: occurredAt)
            metrics.recordInputSent(inputID: inputID, at: resolvedAt)
        } else {
            inputID = 0
        }

        let inner = TrackedInputPacket(inputID: inputID, event: event).encodeInner()
        switch route {
        case .fastUDP:
            sendEncryptedUDP(inner)
        case .orderedTCP:
            sendEncryptedControl(inner)
        }
    }

    /// Instructs Mac to release every held mouse button and keyboard key immediately (e.g. when app goes to background).
    public func releaseAllRemoteInputs() {
        inputRoutePolicy.reset()
        guard state == .connected else { return }
        sendControlMessage(.releaseAllInputs)
    }

    public func nextMouseSequence() -> UInt32 {
        mouseMoveSeq &+= 1
        return mouseMoveSeq
    }

    public func updateStreamConfig(_ config: StreamConfig) {
        var sanitized = config
        sanitized.fps = max(15, min(60, config.fps))
        activeConfig = sanitized
        sendControlMessage(.updateConfig(sanitized))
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

    // MARK: - Direct Routing (Home Wi-Fi / Tailscale)

    private func startConnectionAttempt(host: SavedHost) {
        switch host.connectionMode {
        case .homeWiFi:
            guard !host.directHost.isEmpty else {
                state = .failed("집 Wi-Fi 주소가 설정되지 않았습니다.")
                return
            }
            connectToAddress(host.directHost, port: host.port, pathKind: .homeWiFi)

        case .tailscale:
            guard !host.tailscaleHost.isEmpty else {
                state = .failed("Tailscale 주소가 설정되지 않았습니다.")
                return
            }
            connectToAddress(host.tailscaleHost, port: host.port, pathKind: .tailscale)

        case .auto:
            if !host.directHost.isEmpty {
                connectToAddress(host.directHost, port: host.port, pathKind: .homeWiFi)
            } else if !host.tailscaleHost.isEmpty {
                connectToAddress(host.tailscaleHost, port: host.port, pathKind: .tailscale)
            } else {
                state = .failed("연결할 집 Wi-Fi 또는 Tailscale 주소가 없습니다.")
            }
        }
    }

    private func connectToAddress(_ address: String, port: UInt16, pathKind: TransportPathKind) {
        activeTargetAddress = address
        activePathKind = NetworkDiscovery.isTailscaleCGNAT(address) ? .tailscale : pathKind
        state = .connecting("\(activePathKind.rawValue) 연결 중 (\(address))...")
        hot.lock.withLock {
            hot.udpPathVerified = false
            hot.expectedUDPProbeNonce = 0
        }
        transport.connect(address: address, port: port, timeoutSeconds: 3)
    }

    // MARK: - Transport Callbacks

    private func setupTransportCallbacks() {
        let hotState = self.hot
        let metricsTracker = self.metrics

        transport.onBytesTransferred = { rx, tx in
            metricsTracker.recordBytes(rx: rx, tx: tx)
            if rx > 0 {
                hotState.lock.withLock { hotState.bytesReceivedWindow += rx }
            }
        }

        transport.onTCPReady = { [weak self] in
            Task { @MainActor [weak self] in
                self?.beginE2EEHandshake()
            }
        }

        transport.onTCPPacket = { [weak self] pkt in
            self?.dispatchIncomingTCPPacket(pkt)
        }

        transport.onTCPClosed = { [weak self] reason in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .connecting = self.state,
                   let host = self.activeHost,
                   host.connectionMode == .auto,
                   self.activePathKind == .homeWiFi,
                   !host.tailscaleHost.isEmpty {
                    self.connectToAddress(host.tailscaleHost, port: host.port, pathKind: .tailscale)
                    return
                }
                self.handleConnectionDropped(reason)
            }
        }

        transport.onUDPReady = { [weak self] in
            Task { @MainActor [weak self] in
                self?.startUDPVerificationLoop()
            }
        }

        transport.onUDPDatagram = { [weak self] pkt in
            if pkt.type == .encryptedMedia {
                self?.handleEncryptedMedia(pkt.payload)
            }
        }

        transport.onUDPFailed = { [weak self] errMsg in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.hot.lock.withLock({ self.hot.udpPathVerified }) {
                    self.state = .failed("UDP 경로 확인 실패: \(errMsg)")
                    self.disconnect(userInitiated: false)
                }
            }
        }
    }

    // MARK: - E2EE Handshake & UDP Path Verification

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
            transport.sendTCP(OuterPacket(type: .clientHello, payload: json))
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

        let expectedServerTag = E2EESession.computeAuthTag(
            sharedSecret: sharedSecret,
            authSecret: activeAuthSecret,
            transcript: transcript,
            label: "Server"
        )

        if serverHello.serverAuthTag != expectedServerTag {
            if let host = activeHost,
               let savedPIN = KeychainStore.load(account: KeychainStore.pinKey(for: host.id)),
               savedPIN != activeAuthSecret {
                KeychainStore.delete(account: KeychainStore.tokenKey(for: host.id))
                activeAuthSecret = savedPIN
                beginE2EEHandshake()
                return
            }
            state = .failed("호스트 인증 실패: PIN 번호 또는 신뢰 상태를 확인하세요.")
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
        hot.lock.withLock { hot.e2eeSession = session }

        let confirm = AuthConfirmPayload(clientAuthTag: clientTag)
        if let json = try? JSONEncoder().encode(confirm) {
            transport.sendTCP(OuterPacket(type: .authConfirm, payload: json))
        }
    }

    private func startUDPVerificationLoop() {
        udpVerifyTask?.cancel()
        let nonce = UInt64.random(in: 1...UInt64.max)
        hot.lock.withLock {
            hot.expectedUDPProbeNonce = nonce
            hot.udpPathVerified = false
        }

        udpVerifyTask = Task { [weak self] in
            guard let self else { return }
            let probeInner = UDPProbeCodec.encodeProbe(nonce: nonce)
            for _ in 0..<12 {
                if Task.isCancelled { return }
                if self.hot.lock.withLock({ self.hot.udpPathVerified }) { return }
                self.sendEncryptedUDP(probeInner)
                try? await Task.sleep(nanoseconds: 250_000_000)
            }

            guard !Task.isCancelled else { return }
            let verified = self.hot.lock.withLock { self.hot.udpPathVerified }
            if !verified {
                let addr = self.activeTargetAddress
                let port = self.activeHost?.port ?? BeamWire.defaultDirectPort
                self.state = .failed("UDP 경로 확인 실패 (\(addr):\(port) 응답 없음). 영상은 UDP 전용이므로 방화벽·Wi-Fi/Tailscale UDP 도달 여부를 확인하세요.")
                self.disconnect(userInitiated: false)
            }
        }
    }

    // MARK: - Packet Dispatch

    nonisolated private func dispatchIncomingTCPPacket(_ pkt: OuterPacket) {
        switch pkt.type {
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
        default:
            break
        }
    }

    nonisolated private func handleEncryptedControl(_ ciphertext: Data) {
        let session = hot.lock.withLock { hot.e2eeSession }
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
        case let .hostInfo(name, displayList, cfg, audioSR, audioCh, udpPort, pathKind, grantedToken):
            self.hostName = name
            self.displays = displayList
            self.activeConfig = cfg
            self.activePathKind = pathKind
            self.reconnectAttempt = 0

            if let token = grantedToken, let host = activeHost {
                KeychainStore.save(token, account: KeychainStore.tokenKey(for: host.id))
                self.activeAuthSecret = token
            }

            let nativeBounds = UIScreen.main.nativeBounds
            let pxW = Int(max(nativeBounds.width, nativeBounds.height).rounded())
            let pxH = Int(min(nativeBounds.width, nativeBounds.height).rounded())
            sendControlMessage(.clientDisplayMetrics(widthPx: pxW, heightPx: pxH))

            if cfg.audioEnabled {
                audioPlayer.start(sampleRate: Double(audioSR), channels: UInt32(audioCh))
            } else {
                audioPlayer.stop()
            }

            self.state = .verifyingUDP("\(pathKind.rawValue) UDP 경로 확인 중...")
            transport.startUDP(address: activeTargetAddress, port: udpPort)

        case let .inputCaptureResult(inputID, captured, frameID):
            metrics.onInputCaptureResult(inputID: inputID, captured: captured, frameID: frameID)

        case let .pong(clientTs, serverTs, hostInFlightFrames):
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if nowNs >= clientTs {
                let rtt = Double(nowNs - clientTs) / 1_000_000.0
                metrics.updatePingPong(rttMs: rtt, hostTimestampNs: serverTs)
                let limit = InFlightFrameController.computeInFlightLimit(medianRTTMs: rtt, targetFPS: activeConfig.fps)
                hot.lock.withLock {
                    hot.reassembler.updateMaxBufferedFrames(forInFlightLimit: limit)
                    hot.hostReportedInFlightFrames = max(0, hostInFlightFrames)
                }
            } else {
                hot.lock.withLock {
                    hot.hostReportedInFlightFrames = max(0, hostInFlightFrames)
                }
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
        let session = hot.lock.withLock { hot.e2eeSession }
        guard let session,
              let plaintext = try? session.decryptMedia(ciphertext),
              let first = plaintext.first,
              let innerType = InnerPayloadType(rawValue: first) else {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        metrics.recordPacketArrival(at: now)

        switch innerType {
        case .udpPathAck:
            let body = plaintext.subdata(in: (plaintext.startIndex + 1)..<plaintext.endIndex)
            guard let ackNonce = UDPProbeCodec.decodeNonce(from: body) else { return }
            let matched = hot.lock.withLock { () -> Bool in
                guard !hot.udpPathVerified, ackNonce == hot.expectedUDPProbeNonce else { return false }
                hot.udpPathVerified = true
                return true
            }
            if matched {
                Task { @MainActor in
                    self.udpVerifyTask?.cancel()
                    self.udpVerifyTask = nil
                    self.state = .connected
                    self.startTelemetryTimers()
                }
            }

        case .videoShard:
            guard let shard = VideoShardPacket.decodeInner(plaintext) else { return }
            hot.ackAccumulator.noteFrameObserved(shard.frameID)
            let result = hot.lock.withLock { () -> ReassemblyResult in
                return hot.reassembler.ingest(shard, now: now)
            }

            if let maxAbandoned = result.allAbandonedFrameIDs.max() {
                sendCumulativeUDPFrameAck(
                    frameID: maxAbandoned,
                    hostTimestampUs: 0,
                    flags: [.abandoned],
                    decodeQueueDepth: videoDecoder.pendingQueueDepth
                )
            }

            if let completedFrame = result.completedFrame {
                videoDecoder.decode(completedFrame, reassemblyMs: result.reassemblyMs, completedAt: now)
            }
            if result.shouldRequestKeyframe {
                requestKeyframeThrottled(now: now)
            }

        case .latestFrameNotice:
            let body = plaintext.subdata(in: (plaintext.startIndex + 1)..<plaintext.endIndex)
            guard let notice = LatestFrameNoticePacket.decodeBody(body) else { return }
            let res = hot.lock.withLock {
                hot.reassembler.reconcileLatestHostFrame(hostLatestFrameID: notice.latestFrameID, now: now)
            }
            if let maxDropped = res.allAbandonedFrameIDs.max() {
                sendCumulativeUDPFrameAck(
                    frameID: maxDropped,
                    hostTimestampUs: 0,
                    flags: [.abandoned],
                    decodeQueueDepth: videoDecoder.pendingQueueDepth
                )
            }
            if res.shouldRequestKeyframe {
                requestKeyframeThrottled(now: now)
            }

        case .audioFrame:
            if let audioPkt = AudioFramePacket.decodeInner(plaintext) {
                audioPlayer.enqueue(audioPkt)
            }

        default:
            break
        }
    }

    // MARK: - Media Outputs, Timers & Clipboard

    private func setupMediaOutputs() {
        let renderer = self.metalRenderer
        let metricsTracker = self.metrics
        let hotState = self.hot
        let decoder = self.videoDecoder

        videoDecoder.setOutputHandler { [weak self] pixelBuffer, meta in
            if let renderer {
                renderer.render(pixelBuffer: pixelBuffer, metadata: meta)
            } else {
                // Metal failed to initialize; still advance cumulative UDP ACK so host does not stall
                self?.sendCumulativeUDPFrameAck(
                    frameID: meta.frameID,
                    hostTimestampUs: meta.hostTimestampUs,
                    flags: [.abandoned],
                    decodeQueueDepth: decoder.pendingQueueDepth
                )
            }
        }

        videoDecoder.setAbortHandler { [weak self] abandonedIDs, hostTs, flags, shouldReqKey in
            guard let self else { return }
            if shouldReqKey {
                self.hot.lock.withLock {
                    self.hot.reassembler.markAwaitingKeyframe()
                }
            }
            if let maxID = abandonedIDs.max() {
                self.sendCumulativeUDPFrameAck(
                    frameID: maxID,
                    hostTimestampUs: hostTs,
                    flags: flags,
                    decodeQueueDepth: decoder.pendingQueueDepth
                )
            }
            if shouldReqKey {
                self.requestKeyframeThrottled(now: ProcessInfo.processInfo.systemUptime)
            }
        }

        renderer?.onFrameSuperseded = { [weak self] frameID, hostTs in
            self?.sendCumulativeUDPFrameAck(
                frameID: frameID,
                hostTimestampUs: hostTs,
                flags: [.superseded],
                decodeQueueDepth: decoder.pendingQueueDepth
            )
        }

        renderer?.onFramePresented = { [weak self] meta, presentedAt in
            let presentWaitMs = max(0, (presentedAt - meta.decodedAt) * 1_000.0)
            metricsTracker.onFramePresented(
                frameID: meta.frameID,
                ackedInputID: meta.ackedInputID,
                encodeMs: meta.encodeMs,
                reassemblyMs: meta.reassemblyMs,
                decodeMs: meta.decodeMs,
                presentWaitMs: presentWaitMs,
                hostTimestampUs: meta.hostTimestampUs,
                frameCompletedAt: meta.frameCompletedAt,
                presentedAt: presentedAt
            )
            hotState.lock.withLock {
                hotState.framesPresentedWindow += 1
                hotState.latestWidth = meta.width
                hotState.latestHeight = meta.height
            }
            self?.sendCumulativeUDPFrameAck(
                frameID: meta.frameID,
                hostTimestampUs: meta.hostTimestampUs,
                flags: [],
                decodeQueueDepth: decoder.pendingQueueDepth
            )
        }
    }

    nonisolated private func sendCumulativeUDPFrameAck(
        frameID: UInt32,
        hostTimestampUs: UInt64,
        flags: FrameAckFlags,
        decodeQueueDepth: Int
    ) {
        let depth = UInt8(min(255, max(0, decodeQueueDepth)))
        guard let ack = hot.ackAccumulator.markProcessed(
            frameID: frameID,
            hostTimestampUs: hostTimestampUs,
            flags: flags,
            decodeQueueDepth: depth
        ) else {
            return
        }
        let session = hot.lock.withLock { hot.e2eeSession }
        guard let session, let encrypted = try? session.encryptMedia(ack.encodeInner()) else { return }
        transport.sendUDP(OuterPacket(type: .encryptedMedia, payload: encrypted))
    }

    nonisolated private func requestKeyframeThrottled(now: TimeInterval) {
        if hot.keyframeScheduler.requestNow(now: now) {
            Task { @MainActor [weak self] in
                self?.requestKeyframeNow()
            }
        }
    }

    private func startTelemetryTimers() {
        pingTimer?.invalidate()
        sendControlMessage(.ping(clientTimestampNs: DispatchTime.now().uptimeNanoseconds))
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

        hudRefreshTimer?.invalidate()
        hudRefreshTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.metrics.checkPendingStall()
                self?.refreshHUDSnapshot()
            }
        }

        // Periodically re-send the latest cumulative UDP ACK every 0.1s, poll stalled partial frames,
        // and retry lost/throttled keyframe requests every 0.25s while awaiting a keyframe.
        ackRetransmitTimer?.cancel()
        let retransmit = DispatchSource.makeTimerSource(queue: ackRetransmitQueue)
        retransmit.schedule(deadline: .now() + 0.1, repeating: 0.1)
        retransmit.setEventHandler { [weak self] in
            self?.retransmitLatestUDPFrameAckIfNeeded()
            self?.pollStalledReassemblyFrames()
            self?.pollKeyframeRequestRetry()
        }
        retransmit.resume()
        ackRetransmitTimer = retransmit
    }

    nonisolated private func pollStalledReassemblyFrames() {
        let verified = hot.lock.withLock { hot.udpPathVerified }
        guard verified else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let res = hot.lock.withLock { hot.reassembler.pollStalledFrames(now: now) }
        if let maxDropped = res.allAbandonedFrameIDs.max() {
            sendCumulativeUDPFrameAck(
                frameID: maxDropped,
                hostTimestampUs: 0,
                flags: [.abandoned],
                decodeQueueDepth: videoDecoder.pendingQueueDepth
            )
        }
        if res.shouldRequestKeyframe {
            requestKeyframeThrottled(now: now)
        }
    }

    nonisolated private func pollKeyframeRequestRetry() {
        let verified = hot.lock.withLock { hot.udpPathVerified }
        guard verified else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let (awaitingReasm, receivingKey) = hot.lock.withLock {
            (hot.reassembler.isAwaitingKeyframe, hot.reassembler.isReceivingKeyframe(now: now))
        }
        let awaitingAny = awaitingReasm || videoDecoder.isAwaitingKeyframe
        if hot.keyframeScheduler.pollRetry(isAwaitingKeyframe: awaitingAny, isReceivingKeyframe: receivingKey, now: now) {
            Task { @MainActor [weak self] in
                self?.requestKeyframeNow()
            }
        }
    }

    nonisolated private func retransmitLatestUDPFrameAckIfNeeded() {
        let (session, verified) = hot.lock.withLock { (hot.e2eeSession, hot.udpPathVerified) }
        guard verified, let session else { return }
        let depth = UInt8(min(255, max(0, videoDecoder.pendingQueueDepth)))
        guard let ack = hot.ackAccumulator.latestAckForRetransmit(decodeQueueDepth: depth) else { return }
        guard let encrypted = try? session.encryptMedia(ack.encodeInner()) else { return }
        transport.sendUDP(OuterPacket(type: .encryptedMedia, payload: encrypted))
    }

    private func publishTelemetryAndABR() {
        let now = Date()
        let elapsed = max(0.1, now.timeIntervalSince(lastStatsDate))
        lastStatsDate = now

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let (frames, bytes, lossStats, fecCount) = hot.lock.withLock { () -> (Int, Int, (lossRate: Double, sampleCount: Int), Int) in
            let f = hot.framesPresentedWindow
            let b = hot.bytesReceivedWindow
            hot.framesPresentedWindow = 0
            hot.bytesReceivedWindow = 0
            return (f, b, hot.reassembler.recentLossStats(now: nowUptime), hot.reassembler.totalFECRecoveries)
        }
        let presentedID = hot.ackAccumulator.latestProcessedFrameID

        latestFPS = Double(frames) / elapsed
        latestBitrateMbps = (Double(bytes) * 8.0) / (elapsed * 1_000_000.0)
        refreshHUDSnapshot()

        sendControlMessage(.abrFeedback(
            rttMs: hud.rttMs,
            lossRate: lossStats.lossRate,
            receivedFPS: latestFPS,
            decodeMs: hud.decodeMs,
            fecRecovered: fecCount,
            lastPresentedFrameID: presentedID,
            lossSampleCount1s: lossStats.sampleCount
        ))
    }

    private func refreshHUDSnapshot() {
        let (hostInFlight, w, h) = hot.lock.withLock {
            (hot.hostReportedInFlightFrames, hot.latestWidth, hot.latestHeight)
        }
        let inFlight = max(hostInFlight, hot.ackAccumulator.localPendingCount)
        hud = metrics.snapshot(
            pathKind: activePathKind,
            inFlightFrames: inFlight,
            fps: latestFPS,
            bitrateMbps: latestBitrateMbps,
            codec: activeConfig.codec,
            width: w,
            height: h
        )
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
        pathMonitor.start(queue: pathQueue)
    }

    private func setupClipboardObservers() {
        let o1 = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.syncClipboardIfChanged() }
        }
        let o2 = NotificationCenter.default.addObserver(
            forName: UIPasteboard.changedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.syncClipboardIfChanged() }
        }
        let o3 = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.releaseAllRemoteInputs() }
        }
        let o4 = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.releaseAllRemoteInputs() }
        }
        notificationObservers = [o1, o2, o3, o4]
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

    private func sendControlMessage(_ msg: ControlMessage) {
        guard let inner = try? msg.encodeInner() else { return }
        sendEncryptedControl(inner)
    }

    private func sendEncryptedControl(_ inner: Data) {
        let session = hot.lock.withLock { hot.e2eeSession }
        guard let session, let encrypted = try? session.encryptControl(inner) else { return }
        transport.sendTCP(OuterPacket(type: .encryptedControl, payload: encrypted))
    }

    private func sendEncryptedUDP(_ inner: Data) {
        let session = hot.lock.withLock { hot.e2eeSession }
        guard let session, let encrypted = try? session.encryptMedia(inner) else { return }
        transport.sendUDP(OuterPacket(type: .encryptedMedia, payload: encrypted))
    }
}

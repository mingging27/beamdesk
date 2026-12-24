import Foundation
import Combine
import SwiftUI
import AppKit
import Network
import CoreImage
import CoreImage.CIFilterBuiltins
import BeamCore
import BeamHostKit

public struct ActivityLogEntry: Identifiable, Equatable {
    public let id = UUID()
    public let timestamp: Date
    public let level: BeamLogLevel
    public let message: String
}

@MainActor
public final class HostViewModel: ObservableObject {
    // Server & Session State
    @Published public var isServerRunning: Bool = false
    @Published public var connectedClientName: String? = nil
    @Published public var connectedClientID: String? = nil
    @Published public var connectedPathKind: TransportPathKind? = nil
    @Published public var telemetry: StreamTelemetry = StreamTelemetry()

    // Rolling Telemetry History
    @Published public var rttHistory: [Double] = []
    @Published public var fpsHistory: [Double] = []
    @Published public var bitrateHistory: [Double] = []

    // Permissions & Hardware
    @Published public var permissions = PermissionManager()
    @Published public var displays: [DisplayInfo] = []
    @Published public var networkAddresses: [NetworkAddressInfo] = []
    @Published public private(set) var cachedTailscaleIP: String? = nil
    @Published public private(set) var cachedPreferredLANIP: String = "127.0.0.1"
    @Published public var currentWiFiSignature: WiFiNetworkSignature? = nil
    @Published public var homeWiFiAutoDisabledNotice: String? = nil

    // Persisted Configuration (NO PIN, NO keys in UserDefaults!)
    @Published public var hostName: String
    @Published public var hostID: String
    @Published public var listenPort: UInt16 { didSet { UserDefaults.standard.set(Int(listenPort), forKey: Keys.listenPort) } }
    @Published public var streamConfig: StreamConfig {
        didSet {
            if let data = try? JSONEncoder().encode(streamConfig) {
                UserDefaults.standard.set(data, forKey: Keys.streamConfig)
            }
            if !isApplyingServerConfig {
                server?.updateStreamConfig(streamConfig)
            }
        }
    }

    // Home Wi-Fi Access Policy (auto-turns OFF when Mac moves to a different Wi-Fi!)
    @Published public private(set) var homeWiFiGuard: HomeWiFiGuard

    public var allowHomeWiFi: Bool {
        get { homeWiFiGuard.allowHomeWiFi }
        set { setAllowHomeWiFi(newValue) }
    }

    @Published public var preventSleepWhileRunning: Bool {
        didSet {
            UserDefaults.standard.set(preventSleepWhileRunning, forKey: Keys.preventSleep)
            updatePowerAssertion()
        }
    }

    // Idle Auto-Disconnect (configurable / toggleable, default 30 minutes)
    @Published public var idleDisconnectEnabled: Bool {
        didSet {
            UserDefaults.standard.set(idleDisconnectEnabled, forKey: Keys.idleDisconnectEnabled)
            server?.updateIdleDisconnectPolicy(enabled: idleDisconnectEnabled, timeoutMinutes: idleDisconnectMinutes)
        }
    }
    @Published public var idleDisconnectMinutes: Int {
        didSet {
            let clamped = max(1, min(240, idleDisconnectMinutes))
            if clamped != idleDisconnectMinutes {
                idleDisconnectMinutes = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: Keys.idleDisconnectMinutes)
            server?.updateIdleDisconnectPolicy(enabled: idleDisconnectEnabled, timeoutMinutes: clamped)
        }
    }

    // Single Registered Device (Keychain-backed) & Temporary 2-Min Single-Use QR Pairing
    @Published public private(set) var registeredDevice: RegisteredDevice? = nil
    @Published public private(set) var activePairing: PairingSessionManager.ActivePairing? = nil
    @Published public private(set) var pairingRemainingSeconds: Int = 0
    @Published public private(set) var qrCodeImage: NSImage? = nil
    @Published public private(set) var pairingNotice: String? = nil
    @Published public var pendingApproval: PendingPairingRequest? = nil

    // Activity Logs
    @Published public var logs: [ActivityLogEntry] = []
    @Published public var lastErrorBanner: String? = nil

    private var server: HostServer?
    private let clipboardMonitor: ClipboardMonitor
    private let powerAssertion = PowerAssertionManager()
    private let ciContext = CIContext()
    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "com.beamdesk.host.pathmonitor", qos: .utility)
    private var addressCheckTimer: Timer?
    private var bridgeDelegate: HostDelegateBridge?
    private var pairingCountdownTimer: Timer?
    private var approvalTimeoutTask: Task<Void, Never>?
    private var isApplyingServerConfig: Bool = false
    private var permissionsCancellable: AnyCancellable?
    private var networkRefreshGeneration: UInt64 = 0

    private enum Keys {
        static let hostID = "beamdesk.host.id"
        static let listenPort = "beamdesk.host.port"
        static let streamConfig = "beamdesk.host.streamConfig.v2"
        static let allowHomeWiFi = "beamdesk.host.allowHomeWiFi"
        static let homeWiFiSignature = "beamdesk.host.homeWiFiSignature"
        static let preventSleep = "beamdesk.host.preventSleep"
        static let idleDisconnectEnabled = "beamdesk.host.idleDisconnectEnabled"
        static let idleDisconnectMinutes = "beamdesk.host.idleDisconnectMinutes"
    }

    public init() {
        let ud = UserDefaults.standard
        // Remove any legacy UserDefaults credentials so keys exist only in Keychain.
        LegacyCredentialCleaner.purgeMacLegacyDefaults(ud)

        let resolvedHostID = ud.string(forKey: Keys.hostID) ?? {
            let id = UUID().uuidString
            ud.set(id, forKey: Keys.hostID)
            return id
        }()
        let resolvedHostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        let resolvedPort = UInt16(ud.object(forKey: Keys.listenPort) as? Int ?? Int(BeamWire.defaultDirectPort))
        let resolvedConfig: StreamConfig = {
            if let data = ud.data(forKey: Keys.streamConfig),
               var cfg = try? JSONDecoder().decode(StreamConfig.self, from: data) {
                cfg.fps = StreamLimits.clampFPS(cfg.fps)
                return cfg
            }
            return StreamConfig.codingDefault()
        }()
        let resolvedAllowHomeWiFi = ud.object(forKey: Keys.allowHomeWiFi) as? Bool ?? true
        let resolvedHomeSig: WiFiNetworkSignature? = {
            if let data = ud.data(forKey: Keys.homeWiFiSignature) {
                return try? JSONDecoder().decode(WiFiNetworkSignature.self, from: data)
            }
            return nil
        }()
        let resolvedPreventSleep = ud.object(forKey: Keys.preventSleep) as? Bool ?? true
        let resolvedIdleEnabled = ud.object(forKey: Keys.idleDisconnectEnabled) as? Bool ?? true
        let resolvedIdleMinutes = max(1, ud.object(forKey: Keys.idleDisconnectMinutes) as? Int ?? IdleDisconnectTracker.defaultTimeoutMinutes)

        // Load single registered iPad strictly from macOS Keychain
        let savedDevice = HostKeychainStore.load()

        self.hostID = resolvedHostID
        self.hostName = resolvedHostName
        self.listenPort = resolvedPort
        self.streamConfig = resolvedConfig
        self.homeWiFiGuard = HomeWiFiGuard(allowHomeWiFi: resolvedAllowHomeWiFi, homeSignature: resolvedHomeSig)
        self.preventSleepWhileRunning = resolvedPreventSleep
        self.idleDisconnectEnabled = resolvedIdleEnabled
        self.idleDisconnectMinutes = resolvedIdleMinutes
        self.registeredDevice = savedDevice
        self.clipboardMonitor = ClipboardMonitor(localOriginID: resolvedHostID)

        let srv = HostServer(hostID: resolvedHostID, hostName: resolvedHostName, registeredDevice: savedDevice)
        let bridge = HostDelegateBridge(viewModel: self)
        srv.delegate = bridge
        srv.updateIdleDisconnectPolicy(enabled: resolvedIdleEnabled, timeoutMinutes: resolvedIdleMinutes)
        self.server = srv
        self.bridgeDelegate = bridge

        permissionsCancellable = permissions.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        permissions.startMonitoring()
        refreshSystemInfo()
        startNetworkMonitor()
        appendLog("BeamDesk Host 준비 완료 (256비트 QR 키 · Keychain · UDP 전용 영상)", level: .info)
    }

    deinit {
        pathMonitor.cancel()
        addressCheckTimer?.invalidate()
        pairingCountdownTimer?.invalidate()
        approvalTimeoutTask?.cancel()
    }

    public func refreshSystemInfo() {
        permissions.refresh()
        Task { @MainActor [weak self] in
            await self?.refreshSystemInfoAsync()
        }
    }

    private func refreshSystemInfoAsync() async {
        networkRefreshGeneration &+= 1
        let gen = networkRefreshGeneration

        // Run getifaddrs(), /sbin/route, and /usr/sbin/arp off the MainActor so the UI never blocks.
        let snapshot = await Task.detached(priority: .utility) { () -> (addresses: [NetworkAddressInfo], tsIP: String?, lanIP: String, wifi: WiFiNetworkSignature?) in
            let addrs = NetworkDiscovery.localAddresses()
            let ts = addrs.first(where: { $0.kind == .tailscale })?.ipAddress
            let lan = addrs.first(where: { $0.kind == .lan })?.ipAddress
                ?? addrs.first(where: { $0.kind == .usb })?.ipAddress
                ?? ts
                ?? "127.0.0.1"
            let wifi = WiFiSignatureReader.currentWiFiSignature(addresses: addrs)
            return (addrs, ts, lan, wifi)
        }.value

        guard gen == networkRefreshGeneration else { return }

        if networkAddresses != snapshot.addresses { networkAddresses = snapshot.addresses }
        if cachedTailscaleIP != snapshot.tsIP { cachedTailscaleIP = snapshot.tsIP }
        if cachedPreferredLANIP != snapshot.lanIP { cachedPreferredLANIP = snapshot.lanIP }
        if currentWiFiSignature != snapshot.wifi { currentWiFiSignature = snapshot.wifi }

        let wasAutoDisabled = homeWiFiGuard.evaluateNetworkChange(currentWiFi: snapshot.wifi)
        persistHomeWiFiState()
        if wasAutoDisabled {
            let notice = "다른 Wi-Fi로 이동이 감지되어 '집 Wi-Fi 접속'을 자동으로 껐습니다. (Tailscale 접속만 허용)"
            homeWiFiAutoDisabledNotice = notice
            appendLog(notice, level: .warn)
            if isServerRunning {
                restartServerWithCurrentPolicy()
            }
        } else if isServerRunning {
            server?.updateBindAddresses(allowedBindAddresses)
            renderPairingQR()
        }

        if let list = try? await ScreenCaptureEngine.availableDisplays() {
            self.displays = list
            if self.streamConfig.displayID == 0, let main = list.first(where: \.isMain) ?? list.first {
                self.streamConfig.displayID = main.id
            }
        }
    }

    public func setAllowHomeWiFi(_ enabled: Bool) {
        let detectedWiFi = currentWiFiSignature
        homeWiFiGuard.setAllowHomeWiFi(enabled, currentWiFi: detectedWiFi)
        if enabled {
            homeWiFiAutoDisabledNotice = nil
        }
        persistHomeWiFiState()
        appendLog(enabled ? "집 Wi-Fi 접속 허용됨" : "집 Wi-Fi 접속 꺼짐 (Tailscale만 허용)", level: .info)
        if isServerRunning {
            restartServerWithCurrentPolicy()
        }
        refreshSystemInfo()
    }

    public func registerCurrentWiFiAsHome() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refreshSystemInfoAsync()
            let detectedWiFi = self.currentWiFiSignature
            self.homeWiFiGuard.registerCurrentAsHome(detectedWiFi)
            self.persistHomeWiFiState()
            if let sig = detectedWiFi {
                self.appendLog("현재 Wi-Fi를 집 Wi-Fi로 등록함: \(sig.displaySummary)", level: .info)
            }
        }
    }

    public var allowedBindAddresses: [(ip: String, pathKind: TransportPathKind)] {
        HostBindPolicy.allowedBindAddresses(from: networkAddresses, allowHomeWiFi: homeWiFiGuard.allowHomeWiFi)
    }

    public func toggleServer() {
        if isServerRunning {
            stopServer()
        } else {
            startServer()
        }
    }

    public func startServer() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.startServerAndWait()
            } catch {
                self.lastErrorBanner = error.localizedDescription
                self.appendLog("서버 시작 실패: \(error.localizedDescription)", level: .error)
            }
        }
    }

    private func startServerAndWait() async throws {
        lastErrorBanner = nil
        await refreshSystemInfoAsync()
        guard let server else {
            throw NSError(domain: "BeamHost.ViewModel", code: -1, userInfo: [NSLocalizedDescriptionKey: "호스트 서버가 초기화되지 않았습니다."])
        }
        let binds = allowedBindAddresses
        do {
            try await server.start(
                port: self.listenPort,
                config: self.streamConfig,
                bindAddresses: binds
            )
            self.isServerRunning = true
            self.updatePowerAssertion()
            let weakSelf = self
            self.clipboardMonitor.start { [weak weakSelf] text in
                guard let s = weakSelf, s.streamConfig.clipboardSyncEnabled else { return }
                s.server?.sendLocalClipboard(text)
            }
        } catch {
            self.isServerRunning = false
            self.clipboardMonitor.stop()
            self.powerAssertion.disable()
            throw error
        }
    }

    public func stopServer() {
        guard let server else { return }
        cancelQRPairing()
        if let pending = pendingApproval {
            approvalTimeoutTask?.cancel()
            approvalTimeoutTask = nil
            pendingApproval = nil
            pending.resolve(approved: false)
        }
        clipboardMonitor.stop()
        powerAssertion.disable()
        Task { [weak self] in
            guard let self else { return }
            await server.stop(sayingGoodbye: "맥에서 BeamDesk 접속 허용을 껐습니다.")
            self.isServerRunning = false
            self.connectedClientName = nil
            self.connectedClientID = nil
            self.connectedPathKind = nil
        }
    }

    /// Awaited by `NSApplicationDelegate.applicationShouldTerminate` (.terminateLater) so held keys/buttons
    /// are released and the server finishes stopping (up to 2s) before the app exits.
    public func shutdownForTermination(maxWaitSeconds: TimeInterval = GracefulShutdownCoordinator.defaultTimeoutSeconds) async {
        cancelQRPairing(silent: true)
        if let pending = pendingApproval {
            approvalTimeoutTask?.cancel()
            approvalTimeoutTask = nil
            pendingApproval = nil
            pending.resolve(approved: false)
        }
        clipboardMonitor.stop()
        powerAssertion.disable()
        guard let server else { return }
        server.releaseAllInputsImmediately()
        _ = await GracefulShutdownCoordinator.run(timeoutSeconds: maxWaitSeconds) {
            await server.stop(sayingGoodbye: "맥에서 BeamDesk를 종료했습니다.")
        }
        self.isServerRunning = false
        self.connectedClientName = nil
        self.connectedClientID = nil
        self.connectedPathKind = nil
    }

    private func restartServerWithCurrentPolicy() {
        guard isServerRunning else { return }
        if let notice = HostPairingLifecycle.invalidatePairingOnServerRestart(
            hadActivePairing: activePairing != nil,
            cancelPairing: { [weak self] in self?.cancelQRPairing(silent: true) }
        ) {
            pairingNotice = notice
            appendLog(notice, level: .warn)
        }
        startServer()
    }

    public func disconnectClient() {
        server?.disconnectActiveClient()
    }

    // MARK: - Temporary 2-Min Single-Use 256-Bit QR Pairing & Revocation

    public func startQRPairing() {
        guard let server else { return }
        pairingNotice = nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await HostPairingLifecycle.startPairing(
                isServerRunning: { self.isServerRunning },
                startServer: { try await self.startServerAndWait() },
                beginPairing: { server.beginPairing() }
            )
            switch result {
            case let .failed(reason):
                self.cancelQRPairing(silent: true)
                self.pairingNotice = "페어링을 시작할 수 없습니다: \(reason)"
                self.lastErrorBanner = reason
                self.appendLog("페어링 시작 실패 (서버 미시작): \(reason)", level: .error)

            case let .started(session):
                self.pairingNotice = nil
                self.activePairing = session
                self.pairingRemainingSeconds = Int(ceil(session.remainingSeconds(at: Date())))
                self.renderPairingQR()
                self.appendLog("1회용 256비트 페어링 QR 생성됨 (유효 시간 2분)", level: .info)

                self.pairingCountdownTimer?.invalidate()
                self.pairingCountdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.tickPairingCountdown()
                    }
                }
            }
        }
    }

    /// Draws the code with the addresses the Mac has now; the one-time key inside stays the same.
    private func renderPairingQR() {
        guard let activePairing else { return }
        let payload = PairingPayload(
            hostName: hostName,
            hostID: hostID,
            directHost: homeWiFiGuard.allowHomeWiFi ? cachedPreferredLANIP : "",
            tailscaleHost: cachedTailscaleIP,
            port: listenPort,
            pairingKey: activePairing.keyBase64URL,
            expiresAtUnix: Int64(activePairing.expiresAt.timeIntervalSince1970)
        )
        // NEVER log QR URI or key contents!
        qrCodeImage = renderQRCode(from: payload.toURI())
    }

    public func cancelQRPairing(silent: Bool = false) {
        pairingCountdownTimer?.invalidate()
        pairingCountdownTimer = nil
        server?.cancelPairing()
        let wasActive = (activePairing != nil)
        activePairing = nil
        pairingRemainingSeconds = 0
        qrCodeImage = nil
        if wasActive && !silent {
            appendLog("페어링 QR이 무효화되었습니다.", level: .info)
        }
    }

    private func tickPairingCountdown() {
        guard let cur = activePairing else {
            cancelQRPairing()
            return
        }
        let rem = Int(ceil(cur.remainingSeconds(at: Date())))
        if rem <= 0 {
            pairingCountdownTimer?.invalidate()
            pairingCountdownTimer = nil
            server?.cancelPairing()
            activePairing = nil
            pairingRemainingSeconds = 0
            qrCodeImage = nil
            appendLog("페어링 QR 유효 시간(2분)이 만료되어 자동 숨김 처리되었습니다.", level: .info)
        } else {
            pairingRemainingSeconds = rem
        }
    }

    public func revokeRegisteredDevice() {
        HostKeychainStore.delete()
        registeredDevice = nil
        server?.revokeRegisteredDevice()
        appendLog("등록된 iPad 기기 및 키가 폐기되었습니다.", level: .warn)
    }

    public func applyQualityPreset(_ preset: QualityPreset) {
        streamConfig = preset.apply(to: streamConfig)
        appendLog("화질 프로필 적용: \(preset.displayName)", level: .info)
    }

    public func resolvePendingApproval(approved: Bool) {
        approvalTimeoutTask?.cancel()
        approvalTimeoutTask = nil
        guard let pending = pendingApproval else { return }
        pendingApproval = nil
        pending.resolve(approved: approved)
    }

    private func renderQRCode(from uri: String?) -> NSImage? {
        guard let uri, let data = uri.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: 240, height: 240))
    }

    public func copyToClipboard(_ value: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
    }

    public func clearLogs() {
        logs.removeAll()
    }

    // MARK: - Network Monitor

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshSystemInfo()
            }
        }
        pathMonitor.start(queue: pathQueue)
        addressCheckTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkAddresses() }
        }
    }

    /// Tailscale can come and go without a network notification, the system can close a listener by itself, and the
    /// Mac may just have woken up. Reading the addresses is cheap; the full refresh only follows when it is needed.
    private func checkAddresses() {
        guard isServerRunning else { return }
        // Right after joining a Wi-Fi the router's MAC address is not known yet, so it may still not be the home one.
        let mayNotBeHome = allowHomeWiFi && homeWiFiGuard.homeSignature?.gatewayMAC != nil
            && currentWiFiSignature != nil && currentWiFiSignature?.gatewayMAC == nil
        if NetworkDiscovery.localAddresses() != networkAddresses || mayNotBeHome {
            refreshSystemInfo()
        } else {
            server?.updateBindAddresses(allowedBindAddresses)
        }
    }

    // MARK: - Internal Delegate Handlers

    fileprivate func appendLog(_ message: String, level: BeamLogLevel) {
        logs.insert(ActivityLogEntry(timestamp: Date(), level: level, message: message), at: 0)
        if logs.count > 300 {
            logs.removeLast(logs.count - 300)
        }
    }

    fileprivate func handleClientConnected(deviceID: String, deviceName: String, pathKind: TransportPathKind) {
        connectedClientID = deviceID
        connectedClientName = deviceName
        connectedPathKind = pathKind
        rttHistory.removeAll()
        fpsHistory.removeAll()
        bitrateHistory.removeAll()
    }

    fileprivate func handleClientDisconnected(reason: String) {
        connectedClientID = nil
        connectedClientName = nil
        connectedPathKind = nil
        telemetry = StreamTelemetry()
        appendLog("클라이언트 연결 종료: \(reason)", level: .info)
    }

    fileprivate func handleTelemetry(_ t: StreamTelemetry) {
        telemetry = t
        connectedPathKind = t.pathKind
        appendMetric(&rttHistory, value: t.rttMs)
        appendMetric(&fpsHistory, value: t.fps)
        appendMetric(&bitrateHistory, value: t.bitrateMbps)
    }

    fileprivate func handleRemoteClipboard(_ text: String, originID: String) {
        clipboardMonitor.applyRemoteText(text, originID: originID)
    }

    fileprivate func applyServerUpdatedConfig(_ config: StreamConfig) {
        guard streamConfig != config else { return }
        isApplyingServerConfig = true
        defer { isApplyingServerConfig = false }
        streamConfig = config
    }

    fileprivate func handleRegisteredDeviceUpdated(_ device: RegisteredDevice?) {
        self.registeredDevice = device
        if let device {
            let result = HostKeychainStore.save(device)
            if let statusCode = result.errorCode {
                // Record error code ONLY; never log key contents.
                let message = KeychainUpsertPolicy.userFacingSaveError(statusCode: statusCode)
                self.lastErrorBanner = message
                self.appendLog("등록 기기 키 저장 실패 (OSStatus=\(statusCode))", level: .error)
            }
        } else {
            HostKeychainStore.delete()
        }
    }

    fileprivate func handlePairingSessionConsumed() {
        pairingCountdownTimer?.invalidate()
        pairingCountdownTimer = nil
        activePairing = nil
        pairingRemainingSeconds = 0
        qrCodeImage = nil
    }

    fileprivate func requestApproval(connectionID: ObjectIdentifier, deviceID: String, deviceName: String, remoteAddress: String) async -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        if let existing = pendingApproval {
            approvalTimeoutTask?.cancel()
            approvalTimeoutTask = nil
            pendingApproval = nil
            existing.resolve(approved: false)
        }
        return await withCheckedContinuation { continuation in
            let req = PendingPairingRequest(
                connectionID: connectionID,
                clientDeviceID: deviceID,
                clientDeviceName: deviceName,
                remoteAddress: remoteAddress,
                continuation: continuation
            )
            self.pendingApproval = req
            let reqID = req.id
            let timeoutSec = PreAuthConnectionGuard.defaultApprovalTimeoutSeconds
            self.approvalTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSec * 1_000_000_000))
                guard let self, let cur = self.pendingApproval, cur.id == reqID else { return }
                self.pendingApproval = nil
                self.approvalTimeoutTask = nil
                self.appendLog("페어링 승인 대기 시간(\(Int(timeoutSec))초)이 초과되어 요청을 취소했습니다.", level: .warn)
                cur.resolve(approved: false)
            }
        }
    }

    fileprivate func cancelPendingApproval(for connectionID: ObjectIdentifier, reason: String) {
        guard let cur = pendingApproval, cur.connectionID == connectionID else { return }
        approvalTimeoutTask?.cancel()
        approvalTimeoutTask = nil
        pendingApproval = nil
        appendLog(reason, level: .warn)
        cur.resolve(approved: false)
    }

    fileprivate func handleVersionMismatch(_ message: String) {
        lastErrorBanner = message
    }

    private func appendMetric(_ arr: inout [Double], value: Double) {
        arr.append(value)
        if arr.count > 40 { arr.removeFirst(arr.count - 40) }
    }

    private func persistHomeWiFiState() {
        let ud = UserDefaults.standard
        ud.set(homeWiFiGuard.allowHomeWiFi, forKey: Keys.allowHomeWiFi)
        if let sig = homeWiFiGuard.homeSignature, let data = try? JSONEncoder().encode(sig) {
            ud.set(data, forKey: Keys.homeWiFiSignature)
        }
    }

    private func updatePowerAssertion() {
        if isServerRunning && preventSleepWhileRunning {
            powerAssertion.enable()
        } else {
            powerAssertion.disable()
        }
    }
}

private final class HostDelegateBridge: HostServerDelegate, @unchecked Sendable {
    private weak var viewModel: HostViewModel?

    init(viewModel: HostViewModel) {
        self.viewModel = viewModel
    }

    func hostServerDidLog(_ message: String, level: BeamLogLevel) {
        Task { @MainActor [weak self] in
            self?.viewModel?.appendLog(message, level: level)
        }
    }

    func hostServerClientConnected(deviceID: String, deviceName: String, pathKind: TransportPathKind) {
        Task { @MainActor [weak self] in
            self?.viewModel?.handleClientConnected(deviceID: deviceID, deviceName: deviceName, pathKind: pathKind)
        }
    }

    func hostServerClientDisconnected(reason: String) {
        Task { @MainActor [weak self] in
            self?.viewModel?.handleClientDisconnected(reason: reason)
        }
    }

    func hostServerTelemetryUpdated(_ telemetry: StreamTelemetry) {
        Task { @MainActor [weak self] in
            self?.viewModel?.handleTelemetry(telemetry)
        }
    }

    func hostServerDidUpdateConfig(_ config: StreamConfig) {
        Task { @MainActor [weak self] in
            self?.viewModel?.applyServerUpdatedConfig(config)
        }
    }

    func hostServerDidReceiveRemoteClipboard(_ text: String, originID: String) {
        Task { @MainActor [weak self] in
            self?.viewModel?.handleRemoteClipboard(text, originID: originID)
        }
    }

    func hostServerRegisteredDeviceUpdated(_ device: RegisteredDevice?) {
        Task { @MainActor [weak self] in
            self?.viewModel?.handleRegisteredDeviceUpdated(device)
        }
    }

    func hostServerPairingSessionConsumed() {
        Task { @MainActor [weak self] in
            self?.viewModel?.handlePairingSessionConsumed()
        }
    }

    func hostServerRequestManualApproval(connectionID: ObjectIdentifier, deviceID: String, deviceName: String, remoteAddress: String) async -> Bool {
        await MainActor.run { [weak self] in
            self?.viewModel
        }?.requestApproval(connectionID: connectionID, deviceID: deviceID, deviceName: deviceName, remoteAddress: remoteAddress) ?? false
    }

    func hostServerCancelPendingApproval(for connectionID: ObjectIdentifier, reason: String) {
        Task { @MainActor [weak self] in
            self?.viewModel?.cancelPendingApproval(for: connectionID, reason: reason)
        }
    }

    func hostServerDidEncounterVersionMismatch(_ message: String) {
        Task { @MainActor [weak self] in
            self?.viewModel?.handleVersionMismatch(message)
        }
    }
}

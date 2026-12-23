import Foundation
import SwiftUI
import AppKit
import Network
import CoreImage
import CoreImage.CIFilterBuiltins
import BeamCore

public struct ActivityLogEntry: Identifiable, Equatable {
    public let id = UUID()
    public let timestamp: Date
    public let level: String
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
    @Published public var currentWiFiSignature: WiFiNetworkSignature? = nil
    @Published public var homeWiFiAutoDisabledNotice: String? = nil

    // Persisted Configuration
    @Published public var hostName: String
    @Published public var hostID: String
    @Published public var pairingPIN: String { didSet { persistAndSyncSecurity() } }
    @Published public var listenPort: UInt16 { didSet { UserDefaults.standard.set(Int(listenPort), forKey: Keys.listenPort) } }
    @Published public var streamConfig: StreamConfig {
        didSet {
            if let data = try? JSONEncoder().encode(streamConfig) {
                UserDefaults.standard.set(data, forKey: Keys.streamConfig)
            }
            server?.updateStreamConfig(streamConfig)
        }
    }

    // Home Wi-Fi Access Policy (auto-turns OFF when Mac moves to a different Wi-Fi!)
    @Published public private(set) var homeWiFiGuard: HomeWiFiGuard

    public var allowHomeWiFi: Bool {
        get { homeWiFiGuard.allowHomeWiFi }
        set { setAllowHomeWiFi(newValue) }
    }

    /// Locked ON until Step 5 security overhaul completes.
    public let requireManualApproval: Bool = true

    @Published public var preventSleepWhileRunning: Bool {
        didSet {
            UserDefaults.standard.set(preventSleepWhileRunning, forKey: Keys.preventSleep)
            updatePowerAssertion()
        }
    }
    @Published public var trustedDevices: [TrustedDevice] { didSet { persistAndSyncSecurity() } }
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
    private var bridgeDelegate: HostDelegateBridge?

    private enum Keys {
        static let hostID = "beamdesk.host.id"
        static let pin = "beamdesk.host.pin"
        static let listenPort = "beamdesk.host.port"
        static let streamConfig = "beamdesk.host.streamConfig.v2"
        static let allowHomeWiFi = "beamdesk.host.allowHomeWiFi"
        static let homeWiFiSignature = "beamdesk.host.homeWiFiSignature"
        static let preventSleep = "beamdesk.host.preventSleep"
        static let trustedDevices = "beamdesk.host.trustedDevices"
    }

    public init() {
        let ud = UserDefaults.standard
        let resolvedHostID = ud.string(forKey: Keys.hostID) ?? {
            let id = UUID().uuidString
            ud.set(id, forKey: Keys.hostID)
            return id
        }()
        let resolvedHostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        let resolvedPIN = ud.string(forKey: Keys.pin) ?? {
            let p = PairingPayload.generateSixDigitPIN()
            ud.set(p, forKey: Keys.pin)
            return p
        }()
        let resolvedPort = UInt16(ud.object(forKey: Keys.listenPort) as? Int ?? Int(BeamWire.defaultDirectPort))
        let resolvedConfig: StreamConfig = {
            if let data = ud.data(forKey: Keys.streamConfig),
               var cfg = try? JSONDecoder().decode(StreamConfig.self, from: data) {
                cfg.fps = max(15, min(60, cfg.fps))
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
        let resolvedTrusted: [TrustedDevice] = {
            if let data = ud.data(forKey: Keys.trustedDevices),
               let list = try? JSONDecoder().decode([TrustedDevice].self, from: data) {
                return list
            }
            return []
        }()

        self.hostID = resolvedHostID
        self.hostName = resolvedHostName
        self.pairingPIN = resolvedPIN
        self.listenPort = resolvedPort
        self.streamConfig = resolvedConfig
        self.homeWiFiGuard = HomeWiFiGuard(allowHomeWiFi: resolvedAllowHomeWiFi, homeSignature: resolvedHomeSig)
        self.preventSleepWhileRunning = resolvedPreventSleep
        self.trustedDevices = resolvedTrusted
        self.clipboardMonitor = ClipboardMonitor(localOriginID: resolvedHostID)

        let srv = HostServer(hostID: resolvedHostID, hostName: resolvedHostName, pairingPIN: resolvedPIN)
        let bridge = HostDelegateBridge(viewModel: self)
        srv.delegate = bridge
        srv.updateSecuritySettings(pairingPIN: resolvedPIN, trustedDevices: resolvedTrusted)
        self.server = srv
        self.bridgeDelegate = bridge

        permissions.startMonitoring()
        refreshSystemInfo()
        startNetworkMonitor()
        appendLog("BeamDesk Host 준비 완료 (코딩 기본 · UDP 전용 영상 · 최대 60fps)", level: "INFO")
    }

    deinit {
        pathMonitor.cancel()
    }

    public func refreshSystemInfo() {
        let addresses = NetworkDiscovery.localAddresses()
        networkAddresses = addresses
        let detectedWiFi = WiFiSignatureReader.currentWiFiSignature(addresses: addresses)
        currentWiFiSignature = detectedWiFi

        let wasAutoDisabled = homeWiFiGuard.evaluateNetworkChange(currentWiFi: detectedWiFi)
        persistHomeWiFiState()
        if wasAutoDisabled {
            let notice = "다른 Wi-Fi로 이동이 감지되어 '집 Wi-Fi 접속'을 자동으로 껐습니다. (Tailscale 접속만 허용)"
            homeWiFiAutoDisabledNotice = notice
            appendLog(notice, level: "WARN")
            if isServerRunning {
                restartServerWithCurrentPolicy()
            }
        }

        permissions.refresh()
        Task { [weak self] in
            guard let self else { return }
            if let list = try? await ScreenCaptureEngine.availableDisplays() {
                self.displays = list
                if self.streamConfig.displayID == 0, let main = list.first(where: \.isMain) ?? list.first {
                    self.streamConfig.displayID = main.id
                }
            }
        }
    }

    public func setAllowHomeWiFi(_ enabled: Bool) {
        let detectedWiFi = WiFiSignatureReader.currentWiFiSignature(addresses: networkAddresses)
        currentWiFiSignature = detectedWiFi
        homeWiFiGuard.setAllowHomeWiFi(enabled, currentWiFi: detectedWiFi)
        if enabled {
            homeWiFiAutoDisabledNotice = nil
        }
        persistHomeWiFiState()
        appendLog(enabled ? "집 Wi-Fi 접속 허용됨" : "집 Wi-Fi 접속 꺼짐 (Tailscale만 허용)", level: "INFO")
        if isServerRunning {
            restartServerWithCurrentPolicy()
        }
    }

    public func registerCurrentWiFiAsHome() {
        let detectedWiFi = WiFiSignatureReader.currentWiFiSignature(addresses: networkAddresses)
        currentWiFiSignature = detectedWiFi
        homeWiFiGuard.registerCurrentAsHome(detectedWiFi)
        persistHomeWiFiState()
        if let sig = detectedWiFi {
            appendLog("현재 Wi-Fi를 집 Wi-Fi로 등록함: \(sig.displaySummary)", level: "INFO")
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
        lastErrorBanner = nil
        refreshSystemInfo()
        guard let server else { return }
        let binds = allowedBindAddresses

        Task { [weak self] in
            guard let self else { return }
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
                self.lastErrorBanner = error.localizedDescription
                self.appendLog("서버 시작 실패: \(error.localizedDescription)", level: "ERROR")
            }
        }
    }

    public func stopServer() {
        guard let server else { return }
        clipboardMonitor.stop()
        powerAssertion.disable()
        Task { [weak self] in
            guard let self else { return }
            await server.stop()
            self.isServerRunning = false
            self.connectedClientName = nil
            self.connectedClientID = nil
            self.connectedPathKind = nil
        }
    }

    private func restartServerWithCurrentPolicy() {
        guard isServerRunning else { return }
        startServer()
    }

    public func disconnectClient() {
        server?.disconnectActiveClient()
    }

    public func rotatePIN() {
        pairingPIN = PairingPayload.generateSixDigitPIN()
        appendLog("새 6자리 페어링 PIN 발급됨", level: "INFO")
    }

    public func applyQualityPreset(_ preset: QualityPreset) {
        streamConfig = preset.apply(to: streamConfig)
        appendLog("화질 프로필 적용: \(preset.displayName)", level: "INFO")
    }

    public func revokeTrustedDevice(_ device: TrustedDevice) {
        trustedDevices.removeAll { $0.id == device.id }
        appendLog("기기 신뢰 해제됨: \(device.name)", level: "WARN")
        if connectedClientID == device.id {
            server?.disconnectActiveClient(reason: "호스트에서 기기 신뢰를 해제했습니다.")
        }
    }

    public func resolvePendingApproval(approved: Bool) {
        guard let pending = pendingApproval else { return }
        pendingApproval = nil
        pending.resolve(approved: approved)
    }

    public var currentPairingPayload: PairingPayload {
        PairingPayload(
            hostName: hostName,
            hostID: hostID,
            directHost: homeWiFiGuard.allowHomeWiFi ? NetworkDiscovery.preferredLANIP() : "",
            tailscaleHost: NetworkDiscovery.tailscaleIP(),
            port: listenPort,
            pin: pairingPIN
        )
    }

    public var qrCodeImage: NSImage? {
        guard let uri = currentPairingPayload.toURI(),
              let data = uri.data(using: .utf8) else { return nil }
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
    }

    // MARK: - Internal Delegate Handlers

    fileprivate func appendLog(_ message: String, level: String) {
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
        appendLog("클라이언트 연결 종료: \(reason)", level: "INFO")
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

    fileprivate func handleTrustDevice(_ device: TrustedDevice) {
        if let idx = trustedDevices.firstIndex(where: { $0.id == device.id }) {
            trustedDevices[idx] = device
        } else {
            trustedDevices.insert(device, at: 0)
        }
    }

    fileprivate func requestApproval(deviceID: String, deviceName: String, remoteAddress: String) async -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        return await withCheckedContinuation { continuation in
            let req = PendingPairingRequest(
                clientDeviceID: deviceID,
                clientDeviceName: deviceName,
                remoteAddress: remoteAddress,
                continuation: continuation
            )
            self.pendingApproval = req
        }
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

    private func persistAndSyncSecurity() {
        let ud = UserDefaults.standard
        ud.set(pairingPIN, forKey: Keys.pin)
        if let data = try? JSONEncoder().encode(trustedDevices) {
            ud.set(data, forKey: Keys.trustedDevices)
        }
        server?.updateSecuritySettings(pairingPIN: pairingPIN, trustedDevices: trustedDevices)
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

    func hostServerDidLog(_ message: String, level: String) {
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
            guard let vm = self?.viewModel else { return }
            if vm.streamConfig != config {
                vm.streamConfig = config
            }
        }
    }

    func hostServerDidReceiveRemoteClipboard(_ text: String, originID: String) {
        Task { @MainActor [weak self] in
            self?.viewModel?.handleRemoteClipboard(text, originID: originID)
        }
    }

    func hostServerTrustDevice(_ device: TrustedDevice) {
        Task { @MainActor [weak self] in
            self?.viewModel?.handleTrustDevice(device)
        }
    }

    func hostServerRequestManualApproval(deviceID: String, deviceName: String, remoteAddress: String) async -> Bool {
        await MainActor.run { [weak self] in
            self?.viewModel
        }?.requestApproval(deviceID: deviceID, deviceName: deviceName, remoteAddress: remoteAddress) ?? false
    }
}

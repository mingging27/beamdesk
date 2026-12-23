import Foundation
import SwiftUI
import AppKit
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
    @Published public var connectedTransport: String = ""
    @Published public var relayState: RelayHostBridge.State = .disconnected
    @Published public var telemetry: StreamTelemetry = StreamTelemetry()

    // Rolling Telemetry History for Sparkline Charts
    @Published public var rttHistory: [Double] = []
    @Published public var fpsHistory: [Double] = []
    @Published public var bitrateHistory: [Double] = []

    // Permissions & Hardware
    @Published public var permissions = PermissionManager()
    @Published public var displays: [DisplayInfo] = []
    @Published public var networkAddresses: [NetworkAddressInfo] = []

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

    // Relay / Internet Access
    @Published public var relayEnabled: Bool { didSet { UserDefaults.standard.set(relayEnabled, forKey: Keys.relayEnabled) } }
    @Published public var relayHost: String { didSet { UserDefaults.standard.set(relayHost, forKey: Keys.relayHost) } }
    @Published public var relayPort: UInt16 { didSet { UserDefaults.standard.set(Int(relayPort), forKey: Keys.relayPort) } }
    @Published public var roomCode: String { didSet { UserDefaults.standard.set(roomCode, forKey: Keys.roomCode) } }

    // Security & Power
    @Published public var requireManualApproval: Bool { didSet { persistAndSyncSecurity() } }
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
    private var bridgeDelegate: HostDelegateBridge?

    private enum Keys {
        static let hostID = "beamdesk.host.id"
        static let pin = "beamdesk.host.pin"
        static let listenPort = "beamdesk.host.port"
        static let streamConfig = "beamdesk.host.streamConfig"
        static let relayEnabled = "beamdesk.host.relayEnabled"
        static let relayHost = "beamdesk.host.relayHost"
        static let relayPort = "beamdesk.host.relayPort"
        static let roomCode = "beamdesk.host.roomCode"
        static let requireManualApproval = "beamdesk.host.manualApproval"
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
               let cfg = try? JSONDecoder().decode(StreamConfig.self, from: data) {
                return cfg
            }
            return StreamConfig()
        }()
        let resolvedRelayEnabled = ud.bool(forKey: Keys.relayEnabled)
        let resolvedRelayHost = ud.string(forKey: Keys.relayHost) ?? ""
        let resolvedRelayPort = UInt16(ud.object(forKey: Keys.relayPort) as? Int ?? Int(BeamWire.defaultRelayPort))
        let resolvedRoomCode = ud.string(forKey: Keys.roomCode) ?? {
            let code = PairingPayload.generateRoomCode()
            ud.set(code, forKey: Keys.roomCode)
            return code
        }()
        let resolvedManualApproval = ud.object(forKey: Keys.requireManualApproval) as? Bool ?? true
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
        self.relayEnabled = resolvedRelayEnabled
        self.relayHost = resolvedRelayHost
        self.relayPort = resolvedRelayPort
        self.roomCode = resolvedRoomCode
        self.requireManualApproval = resolvedManualApproval
        self.preventSleepWhileRunning = resolvedPreventSleep
        self.trustedDevices = resolvedTrusted
        self.clipboardMonitor = ClipboardMonitor(localOriginID: resolvedHostID)

        let srv = HostServer(hostID: resolvedHostID, hostName: resolvedHostName, pairingPIN: resolvedPIN)
        let bridge = HostDelegateBridge(viewModel: self)
        srv.delegate = bridge
        srv.updateSecuritySettings(
            pairingPIN: resolvedPIN,
            requireManualApproval: resolvedManualApproval,
            trustedDevices: resolvedTrusted
        )
        self.server = srv
        self.bridgeDelegate = bridge

        permissions.startMonitoring()
        refreshSystemInfo()
        appendLog("BeamDesk Host 준비 완료 (Apple Silicon VideoToolbox 하드웨어 가속)", level: "INFO")
    }

    public func refreshSystemInfo() {
        networkAddresses = NetworkDiscovery.localAddresses()
        permissions.refresh()
        Task {
            if let list = try? await ScreenCaptureEngine.availableDisplays() {
                self.displays = list
                if self.streamConfig.displayID == 0, let main = list.first(where: \.isMain) ?? list.first {
                    self.streamConfig.displayID = main.id
                }
            }
        }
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

        Task {
            do {
                try await server.start(
                    port: listenPort,
                    config: streamConfig,
                    relayEnabled: relayEnabled,
                    relayHost: relayHost,
                    relayPort: relayPort,
                    roomCode: roomCode
                )
                self.isServerRunning = true
                self.updatePowerAssertion()
                self.clipboardMonitor.start { [weak self] text in
                    guard let self, self.streamConfig.clipboardSyncEnabled else { return }
                    self.server?.sendLocalClipboard(text)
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
        Task {
            await server.stop()
            self.isServerRunning = false
            self.connectedClientName = nil
            self.connectedClientID = nil
            self.connectedTransport = ""
            self.relayState = .disconnected
        }
    }

    public func disconnectClient() {
        server?.disconnectActiveClient()
    }

    public func rotatePIN() {
        pairingPIN = PairingPayload.generateSixDigitPIN()
        appendLog("새 6자리 페어링 PIN 발급됨", level: "INFO")
    }

    public func regenerateRoomCode() {
        roomCode = PairingPayload.generateRoomCode()
        appendLog("새 인터넷 릴레이 방 코드 발급됨: \(roomCode)", level: "INFO")
        if isServerRunning && relayEnabled {
            startServer()
        }
    }

    public func applyQualityPreset(_ preset: QualityPreset) {
        streamConfig = preset.apply(to: streamConfig)
        appendLog("화질 프리셋 적용: \(preset.displayName)", level: "INFO")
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
            directHost: NetworkDiscovery.preferredLANIP(),
            tailscaleHost: NetworkDiscovery.tailscaleIP(),
            port: listenPort,
            relayHost: relayEnabled && !relayHost.isEmpty ? relayHost : nil,
            relayPort: relayEnabled && !relayHost.isEmpty ? relayPort : nil,
            roomCode: relayEnabled && !roomCode.isEmpty ? roomCode : nil,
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

    // MARK: - Internal Delegate Handlers

    fileprivate func appendLog(_ message: String, level: String) {
        logs.insert(ActivityLogEntry(timestamp: Date(), level: level, message: message), at: 0)
        if logs.count > 300 {
            logs.removeLast(logs.count - 300)
        }
    }

    fileprivate func handleClientConnected(deviceID: String, deviceName: String, transport: String) {
        connectedClientID = deviceID
        connectedClientName = deviceName
        connectedTransport = transport
        rttHistory.removeAll()
        fpsHistory.removeAll()
        bitrateHistory.removeAll()
    }

    fileprivate func handleClientDisconnected(reason: String) {
        connectedClientID = nil
        connectedClientName = nil
        connectedTransport = ""
        telemetry = StreamTelemetry()
        appendLog("클라이언트 연결 종료: \(reason)", level: "INFO")
    }

    fileprivate func handleTelemetry(_ t: StreamTelemetry) {
        telemetry = t
        connectedTransport = t.transportMode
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

    private func persistAndSyncSecurity() {
        let ud = UserDefaults.standard
        ud.set(pairingPIN, forKey: Keys.pin)
        ud.set(requireManualApproval, forKey: Keys.requireManualApproval)
        if let data = try? JSONEncoder().encode(trustedDevices) {
            ud.set(data, forKey: Keys.trustedDevices)
        }
        server?.updateSecuritySettings(
            pairingPIN: pairingPIN,
            requireManualApproval: requireManualApproval,
            trustedDevices: trustedDevices
        )
    }

    private func updatePowerAssertion() {
        if isServerRunning && preventSleepWhileRunning {
            powerAssertion.enable()
        } else {
            powerAssertion.disable()
        }
    }
}

/// Bridges background `HostServerDelegate` callbacks cleanly to `@MainActor` `HostViewModel`.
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

    func hostServerClientConnected(deviceID: String, deviceName: String, transport: String) {
        Task { @MainActor [weak self] in
            self?.viewModel?.handleClientConnected(deviceID: deviceID, deviceName: deviceName, transport: transport)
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

    func hostServerRelayStateChanged(_ state: RelayHostBridge.State) {
        Task { @MainActor [weak self] in
            self?.viewModel?.relayState = state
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

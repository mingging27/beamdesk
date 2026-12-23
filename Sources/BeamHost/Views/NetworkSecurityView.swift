import SwiftUI
import BeamCore

public struct NetworkSecurityView: View {
    @ObservedObject var viewModel: HostViewModel

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("네트워크 · 외부 접속 · 보안")
                    .font(.title2.weight(.bold))

                // Security Architecture Summary
                HStack(spacing: 10) {
                    securityBadge(icon: "key.fill", title: "X25519 전방향 비밀성", color: .green)
                    securityBadge(icon: "lock.shield.fill", title: "AES-256-GCM E2EE", color: .blue)
                    securityBadge(icon: "exclamationmark.shield.fill", title: "5회 실패 자동 잠금", color: .orange)
                    securityBadge(icon: "eye.slash.fill", title: "Zero-Knowledge 릴레이", color: .purple)
                }

                // Detected Network Interfaces (LAN / Tailscale / WireGuard)
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("감지된 네트워크 인터페이스 (Tailscale/VPN 자동 감지)", systemImage: "network")
                            .font(.headline)
                        Spacer()
                        Button("새로고침") { viewModel.refreshSystemInfo() }
                            .controlSize(.small)
                    }

                    if viewModel.networkAddresses.isEmpty {
                        Text("활성화된 네트워크 인터페이스를 찾을 수 없습니다.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(viewModel.networkAddresses) { addr in
                            HStack {
                                Image(systemName: addr.kind == .tailscale ? "shield.checkered" : "wifi")
                                    .foregroundStyle(addr.kind == .tailscale ? .green : .blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(addr.kind.rawValue)
                                        .font(.subheadline.weight(.semibold))
                                    Text("\(addr.interfaceName) · \(addr.ipAddress):\(viewModel.listenPort)")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("주소 복사") {
                                    viewModel.copyToClipboard(addr.ipAddress)
                                }
                                .controlSize(.small)
                            }
                            .padding(10)
                            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }

                    if NetworkDiscovery.tailscaleIP() == nil {
                        Text("팁: 맥북과 iPad에 무료 Tailscale을 켜두면 공유기 포트포워딩 없이도 외부 LTE/5G에서 직접 초저지연(P2P) 연결됩니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(16)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))

                Form {
                    Section("직접 연결 & 자체 인터넷 릴레이 (BeamRelay)") {
                        HStack {
                            Text("호스트 직접 포트 (TCP + UDP)")
                            Spacer()
                            TextField("47920", value: $viewModel.listenPort, format: .number.grouping(.never))
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 90)
                        }

                        Toggle("BeamRelay 인터넷 중계 / UDP 홀펀칭 사용 (공유기 포트포워딩 불필요)", isOn: $viewModel.relayEnabled)

                        if viewModel.relayEnabled {
                            TextField("릴레이 서버 주소 (예: relay.yourdomain.com 또는 VPS IP)", text: $viewModel.relayHost)
                            HStack {
                                Text("릴레이 포트")
                                Spacer()
                                TextField("47921", value: $viewModel.relayPort, format: .number.grouping(.never))
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 90)
                            }
                            HStack {
                                Text("방 코드 (Room Code)")
                                Spacer()
                                Text(viewModel.roomCode)
                                    .font(.callout.monospaced().weight(.bold))
                                Button("재발급") { viewModel.regenerateRoomCode() }
                                    .controlSize(.small)
                            }
                            HStack {
                                Text("릴레이 상태")
                                Spacer()
                                Text(relayStateLabel)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(relayStateColor)
                            }
                        }
                    }

                    Section("접근 제어 & 전원 관리") {
                        Toggle("새 iPad 최초 페어링 시 맥북 화면에서 수동 승인 요청", isOn: $viewModel.requireManualApproval)
                        Toggle("호스트 실행 중 맥북 화면/시스템 잠자기 방지 (외부 상시 접속)", isOn: $viewModel.preventSleepWhileRunning)
                    }

                    Section("신뢰된 iPad 기기 (\(viewModel.trustedDevices.count)대)") {
                        if viewModel.trustedDevices.isEmpty {
                            Text("아직 페어링된 iPad가 없습니다. 최초 PIN 인증 후 자동으로 신뢰 목록에 등록되어 다음부터 1탭 재연결이 가능합니다.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(viewModel.trustedDevices) { dev in
                                HStack {
                                    Image(systemName: "ipad.landscape")
                                        .foregroundStyle(.blue)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(dev.name).font(.subheadline.weight(.semibold))
                                        Text("최근 연결: \(dev.lastConnectedAt.formatted(date: .abbreviated, time: .shortened)) · ID \(dev.id.prefix(8))…")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("신뢰 해제", role: .destructive) {
                                        viewModel.revokeTrustedDevice(dev)
                                    }
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            }
            .padding(22)
        }
    }

    private func securityBadge(icon: String, title: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .foregroundStyle(color)
            Text(title)
                .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
    }

    private var relayStateLabel: String {
        switch viewModel.relayState {
        case .disconnected: return "연결 안 됨"
        case .connecting: return "릴레이 연결 중..."
        case let .registered(code): return "연결됨 (방 \(code))"
        case let .error(msg): return "오류: \(msg)"
        }
    }

    private var relayStateColor: Color {
        switch viewModel.relayState {
        case .registered: return .green
        case .connecting: return .blue
        case .error: return .red
        case .disconnected: return .secondary
        }
    }
}

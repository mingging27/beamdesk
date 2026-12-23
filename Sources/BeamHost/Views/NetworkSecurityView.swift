import SwiftUI
import BeamCore

public struct NetworkSecurityView: View {
    @ObservedObject var viewModel: HostViewModel

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("네트워크 · 수신 주소 · 보안")
                    .font(.title2.weight(.bold))

                HStack(spacing: 10) {
                    securityBadge(icon: "key.fill", title: "X25519 전방향 비밀성", color: .green)
                    securityBadge(icon: "lock.shield.fill", title: "AES-256-GCM E2EE", color: .blue)
                    securityBadge(icon: "network.badge.shield.half.filled", title: "로컬 수신 주소 검증", color: .indigo)
                    securityBadge(icon: "checkmark.shield.fill", title: "UDP 전용 영상 전송", color: .teal)
                }

                // Active Bind Addresses
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("허용된 호스트 수신 주소 (Tailscale + 선택적 집 Wi-Fi)", systemImage: "network")
                            .font(.headline)
                        Spacer()
                        Button("새로고침") { viewModel.refreshSystemInfo() }
                            .controlSize(.small)
                    }

                    let binds = viewModel.allowedBindAddresses
                    if binds.isEmpty {
                        Text("현재 수신 가능한 주소가 없습니다. Tailscale을 켜거나 집 Wi-Fi 접속을 허용하세요.")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                    } else {
                        ForEach(binds, id: \.ip) { entry in
                            HStack {
                                Image(systemName: entry.pathKind == .tailscale ? "shield.checkered" : "wifi")
                                    .foregroundStyle(entry.pathKind == .tailscale ? .green : .blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.pathKind.rawValue)
                                        .font(.subheadline.weight(.semibold))
                                    Text("\(entry.ip):\(viewModel.listenPort)")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("주소 복사") {
                                    viewModel.copyToClipboard(entry.ip)
                                }
                                .controlSize(.small)
                            }
                            .padding(10)
                            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .padding(16)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))

                Form {
                    Section("수신 인터페이스 정책") {
                        HStack {
                            Text("호스트 포트 (TCP 제어 + UDP 영상)")
                            Spacer()
                            TextField("47920", value: $viewModel.listenPort, format: .number.grouping(.never))
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 90)
                        }

                        Toggle(
                            "집 Wi-Fi 접속 허용 (다른 Wi-Fi로 이동 시 자동 꺼짐)",
                            isOn: Binding(
                                get: { viewModel.allowHomeWiFi },
                                set: { viewModel.setAllowHomeWiFi($0) }
                            )
                        )

                        HStack {
                            Text("등록된 집 Wi-Fi")
                            Spacer()
                            Text(viewModel.homeWiFiGuard.homeSignature?.displaySummary ?? "미등록")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            Button("현재 Wi-Fi를 집으로 저장") {
                                viewModel.registerCurrentWiFiAsHome()
                            }
                            .controlSize(.small)
                        }

                        if let cur = viewModel.currentWiFiSignature {
                            HStack {
                                Text("현재 연결된 Wi-Fi")
                                Spacer()
                                Text(cur.displaySummary)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Section("접근 제어 & 전원 관리") {
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle("새 기기 최초 접속 시 맥북에서 수동 승인 요청 (필수)", isOn: .constant(true))
                                .disabled(true)
                            Text("5단계 보안 개편이 완료될 때까지 새 기기 승인 팝업은 끌 수 없습니다.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Toggle("호스트 실행 중 맥북 잠자기 방지", isOn: $viewModel.preventSleepWhileRunning)
                    }

                    Section("신뢰된 iPad 기기 (\(viewModel.trustedDevices.count)대)") {
                        if viewModel.trustedDevices.isEmpty {
                            Text("아직 페어링된 iPad가 없습니다.")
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
}

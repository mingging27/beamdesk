import SwiftUI
import BeamCore

struct NetworkSecurityView: View {
    @ObservedObject var viewModel: HostViewModel

    var body: some View {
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
                            .disabled(viewModel.currentWiFiSignature == nil)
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

                    Section("접근 제어 · 무입력 종료 · 전원 관리") {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("256비트 1회용 QR 키 + 맥북 승인 필수", systemImage: "checkmark.shield.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.green)
                            Text("인증 전 연결은 4KB · 5초로 제한되며, 기존 활성 연결을 끊거나 영상 주소를 바꿀 수 없습니다.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Toggle("일정 시간 입력이 없으면 연결 자동 종료", isOn: $viewModel.idleDisconnectEnabled)
                        if viewModel.idleDisconnectEnabled {
                            Picker("무입력 자동 종료 시간", selection: $viewModel.idleDisconnectMinutes) {
                                Text("10분").tag(10)
                                Text("15분").tag(15)
                                Text("30분 (기본)").tag(30)
                                Text("60분").tag(60)
                                Text("120분").tag(120)
                            }
                        }

                        Toggle("호스트 실행 중 맥북 잠자기 방지", isOn: $viewModel.preventSleepWhileRunning)
                    }

                    Section("등록된 iPad (최대 1대 · macOS Keychain 저장)") {
                        if let dev = viewModel.registeredDevice {
                            HStack {
                                Image(systemName: "ipad.landscape")
                                    .foregroundStyle(.blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(dev.name).font(.subheadline.weight(.semibold))
                                    Text("최근 연결: \(dev.lastConnectedAt.formatted(date: .abbreviated, time: .shortened)) · 지문 \(PairingPayload.shortFingerprint(for: dev.id))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("등록 해제", role: .destructive) {
                                    viewModel.revokeRegisteredDevice()
                                }
                                .controlSize(.small)
                            }
                        } else {
                            HStack {
                                Text("등록된 iPad가 없습니다. 대시보드에서 [페어링] 버튼을 눌러 QR로 등록하세요.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("페어링 시작") {
                                    viewModel.startQRPairing()
                                }
                                .controlSize(.small)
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

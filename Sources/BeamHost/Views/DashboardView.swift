import SwiftUI
import BeamCore

struct DashboardView: View {
    @ObservedObject var viewModel: HostViewModel
    @State private var copiedTag: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                heroHeader

                if let wifiNotice = viewModel.homeWiFiAutoDisabledNotice {
                    HStack {
                        Image(systemName: "wifi.exclamationmark")
                            .foregroundStyle(.orange)
                        Text(wifiNotice)
                            .font(.subheadline)
                        Spacer()
                        Button("닫기") { viewModel.homeWiFiAutoDisabledNotice = nil }
                            .buttonStyle(.borderless)
                    }
                    .padding(12)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                }

                if let err = viewModel.lastErrorBanner {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(err)
                            .font(.subheadline)
                        Spacer()
                        Button("닫기") { viewModel.lastErrorBanner = nil }
                            .buttonStyle(.borderless)
                    }
                    .padding(12)
                    .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                }

                if !viewModel.permissions.allGranted {
                    permissionsCard
                }

                HStack(alignment: .top, spacing: 18) {
                    pairingQRCard
                        .frame(maxWidth: .infinity)
                    liveSessionCard
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(22)
        }
    }

    private var heroHeader: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(viewModel.hostName)
                        .font(.title2.weight(.bold))
                    Label("UDP 전용 · E2EE", systemImage: "lock.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.15), in: Capsule())
                        .foregroundStyle(.green)
                }
                Text(viewModel.isServerRunning
                     ? "ScreenCaptureKit + VideoToolbox \(viewModel.streamConfig.codec.rawValue) (최대 \(viewModel.streamConfig.fps)fps · 코딩 기본)"
                     : "호스트를 시작하면 집 Wi-Fi 또는 Tailscale로 iPad에서 원격 접속할 수 있습니다.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                viewModel.refreshSystemInfo()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("네트워크 및 디스플레이 새로고침")
            .controlSize(.large)

            Button {
                viewModel.toggleServer()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: viewModel.isServerRunning ? "stop.fill" : "play.fill")
                    Text(viewModel.isServerRunning ? "호스트 중지" : "호스트 시작")
                        .fontWeight(.semibold)
                }
                .padding(.horizontal, 8)
            }
            .buttonStyle(.borderedProminent)
            .tint(viewModel.isServerRunning ? .red : .blue)
            .controlSize(.large)
        }
        .padding(18)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var permissionsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(.orange)
                Text("macOS 필수 권한 설정")
                    .font(.headline)
                Spacer()
                Button("권한 다시 확인") {
                    viewModel.permissions.refresh()
                }
                .controlSize(.small)
            }

            HStack(spacing: 14) {
                permissionRow(
                    title: "화면 기록 (Screen Recording)",
                    subtitle: "화면 캡처에 필수",
                    granted: viewModel.permissions.hasScreenRecording
                ) {
                    viewModel.permissions.requestScreenRecording()
                }

                permissionRow(
                    title: "손쉬운 사용 (Accessibility)",
                    subtitle: "iPad 터치·트랙패드·키보드 입력 주입에 필수",
                    granted: viewModel.permissions.hasAccessibility
                ) {
                    viewModel.permissions.requestAccessibility()
                }
            }
        }
        .padding(16)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }

    private func permissionRow(title: String, subtitle: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.title3)
                .foregroundStyle(granted ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !granted {
                Button("설정 열기", action: action)
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }

    private var pairingQRCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("iPad 페어링 (256비트 1회용 QR)", systemImage: "qrcode")
                    .font(.headline)
                Spacer()
                if viewModel.activePairing != nil {
                    Button("페어링 취소", role: .destructive) {
                        viewModel.cancelQRPairing()
                    }
                    .controlSize(.small)
                } else {
                    Button {
                        viewModel.startQRPairing()
                    } label: {
                        Label("페어링", systemImage: "qrcode.viewfinder")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }

            if let notice = viewModel.pairingNotice {
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }

            if let qr = viewModel.qrCodeImage, viewModel.activePairing != nil {
                HStack(alignment: .center, spacing: 16) {
                    Image(nsImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 156, height: 156)
                        .padding(10)
                        .background(.white, in: RoundedRectangle(cornerRadius: 12))
                        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)

                    VStack(alignment: .leading, spacing: 8) {
                        Label("남은 시간 \(formatCountdown(viewModel.pairingRemainingSeconds))", systemImage: "timer")
                            .font(.subheadline.monospacedDigit().weight(.bold))
                            .foregroundStyle(viewModel.pairingRemainingSeconds <= 20 ? .red : .blue)
                        Text("256비트 무작위 키가 포함된 1회용 QR입니다. iPad로 스캔한 뒤 맥북에서 승인하면 페어링이 완료되며 QR은 즉시 무효가 됩니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("새 iPad를 등록하면 기존 등록 기기의 키는 자동으로 폐기됩니다.")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    if let dev = viewModel.registeredDevice {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.title2)
                                .foregroundStyle(.green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("등록된 iPad: \(dev.name)")
                                    .font(.subheadline.weight(.semibold))
                                Text("지문 \(PairingPayload.shortFingerprint(for: dev.id)) · 최근 연결 \(dev.lastConnectedAt.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("등록 해제", role: .destructive) {
                                viewModel.revokeRegisteredDevice()
                            }
                            .controlSize(.small)
                        }
                        .padding(10)
                        .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    } else {
                        Text("등록된 iPad가 없습니다. 오른쪽 상단의 [페어링] 버튼을 눌러 2분간 유효한 1회용 QR을 생성하세요.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Divider()

                    if let tsIP = viewModel.cachedTailscaleIP {
                        addressLine(label: "Tailscale 주소 (외부 핫스팟)", value: "\(tsIP):\(viewModel.listenPort)", tag: "ts", badgeColor: .green)
                    } else {
                        Text("Tailscale 꺼짐 — 밖에서는 접속할 수 없습니다. 맥에서 Tailscale을 켜 주세요.")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    if viewModel.acceptsHomeWiFi {
                        addressLine(label: "집 Wi-Fi 직접 주소", value: "\(viewModel.cachedPreferredLANIP):\(viewModel.listenPort)", tag: "lan", badgeColor: .blue)
                    } else {
                        Text(viewModel.allowHomeWiFi
                             ? "공유기를 확인하지 못해 집 Wi-Fi로는 받지 않습니다. 집이 맞으면 [네트워크 · 보안]에서 [현재 Wi-Fi를 집으로 저장]을 눌러 주세요."
                             : "집 Wi-Fi 접속 꺼짐 — Tailscale로만 수신합니다.")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
        .padding(18)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func formatCountdown(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        return String(format: "%d:%02d", clamped / 60, clamped % 60)
    }

    private func addressLine(label: String, value: String, tag: String, badgeColor: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Circle().fill(badgeColor).frame(width: 6, height: 6)
                Text(label).font(.caption2).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                Text(value)
                    .font(.caption.monospaced().weight(.medium))
                    .lineLimit(1)
                Button {
                    copyValue(value, tag: tag)
                } label: {
                    Image(systemName: copiedTag == tag ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
            }
        }
    }

    private var liveSessionCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("실시간 연결 및 텔레메트리", systemImage: "waveform.path.ecg")
                    .font(.headline)
                Spacer()
                if viewModel.connectedClientName != nil {
                    Button("연결 끊기", role: .destructive) {
                        viewModel.disconnectClient()
                    }
                    .controlSize(.small)
                }
            }

            if let clientName = viewModel.connectedClientName {
                HStack(spacing: 12) {
                    Image(systemName: "ipad.landscape")
                        .font(.title)
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(clientName)
                            .font(.headline)
                        Text("\(viewModel.telemetry.pathKind.rawValue) · \(viewModel.telemetry.width)×\(viewModel.telemetry.height) · \(viewModel.telemetry.codec.rawValue)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(10)
                .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    metricTile(title: "왕복 지연(RTT)", value: String(format: "%.1f ms", viewModel.telemetry.rttMs), color: viewModel.telemetry.rttMs < 40 ? .green : .orange)
                    metricTile(title: "프레임률", value: String(format: "%.0f fps", viewModel.telemetry.fps), color: .blue)
                    metricTile(title: "비트레이트", value: String(format: "%.1f Mbps", viewModel.telemetry.bitrateMbps), color: .indigo)
                    metricTile(title: "인코딩 지연", value: String(format: "%.1f ms", viewModel.telemetry.encodeMs), color: .teal)
                    metricTile(title: "전송 중 프레임", value: "\(viewModel.telemetry.inFlightFrames)장", color: .purple)
                    metricTile(title: "패킷 손실률", value: String(format: "%.2f%%", viewModel.telemetry.packetLossPercent), color: viewModel.telemetry.packetLossPercent < 1.0 ? .green : .red)
                }

                HStack(spacing: 12) {
                    SparklineBox(title: "RTT (ms)", values: viewModel.rttHistory, color: .green)
                    SparklineBox(title: "Bitrate (Mbps)", values: viewModel.bitrateHistory, color: .blue)
                }
            } else {
                VStack(spacing: 10) {
                    Spacer(minLength: 16)
                    Image(systemName: viewModel.isServerRunning ? "antenna.radiowaves.left.and.right" : "moon.zzz")
                        .font(.system(size: 36))
                        .foregroundStyle(viewModel.isServerRunning ? .blue : .secondary)
                    Text(viewModel.isServerRunning ? "iPad 접속을 기다리는 중..." : "호스트가 중지되어 있습니다")
                        .font(.headline)
                    Text(viewModel.isServerRunning
                         ? "집 Wi-Fi 또는 Tailscale로 iPad에서 접속하면 UDP 경로 확인 후 스트리밍이 시작됩니다."
                         : "오른쪽 상단의 [호스트 시작] 버튼을 눌러 서버를 활성화하세요.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Spacer(minLength: 16)
                }
                .frame(maxWidth: .infinity, minHeight: 200)
            }
        }
        .padding(18)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func metricTile(title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.callout, design: .monospaced).weight(.bold))
                .foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    private func copyValue(_ value: String, tag: String) {
        viewModel.copyToClipboard(value)
        copiedTag = tag
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedTag == tag { copiedTag = nil }
        }
    }
}

private struct SparklineBox: View {
    let title: String
    let values: [Double]
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            GeometryReader { geo in
                let maxVal = max(values.max() ?? 1.0, 1.0)
                Path { path in
                    guard values.count > 1 else { return }
                    let stepX = geo.size.width / CGFloat(values.count - 1)
                    for (idx, v) in values.enumerated() {
                        let x = CGFloat(idx) * stepX
                        let y = geo.size.height - CGFloat(v / maxVal) * (geo.size.height - 4) - 2
                        if idx == 0 {
                            path.move(to: CGPoint(x: x, y: y))
                        } else {
                            path.addLine(to: CGPoint(x: x, y: y))
                        }
                    }
                }
                .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
            .frame(height: 36)
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }
}

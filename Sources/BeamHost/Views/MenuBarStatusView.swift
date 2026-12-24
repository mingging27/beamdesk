import SwiftUI
import AppKit

struct MenuBarStatusView: View {
    @ObservedObject var viewModel: HostViewModel
    let openMainWindow: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Circle()
                    .fill(viewModel.connectedClientName != nil ? .green : (viewModel.isServerRunning ? .blue : .gray))
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text("BeamDesk Host")
                        .font(.headline)
                    Text(viewModel.connectedClientName ?? (viewModel.isServerRunning ? "연결 대기 중" : "중지됨"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if viewModel.isServerRunning, viewModel.cachedTailscaleIP == nil {
                Label("Tailscale 꺼짐 — 밖에서는 접속 불가", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if viewModel.connectedClientName != nil {
                HStack(spacing: 12) {
                    Label(String(format: "%.0f ms", viewModel.telemetry.rttMs), systemImage: "bolt.fill")
                    Label(String(format: "%.0f fps", viewModel.telemetry.fps), systemImage: "film")
                    Label(String(format: "%.1fM", viewModel.telemetry.bitrateMbps), systemImage: "arrow.up.circle")
                }
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)

                Button("현재 연결 끊기", role: .destructive) {
                    viewModel.disconnectClient()
                }
                .buttonStyle(.bordered)
            }

            Divider()

            Toggle(
                "집 Wi-Fi 접속 허용",
                isOn: Binding(
                    get: { viewModel.allowHomeWiFi },
                    set: { viewModel.setAllowHomeWiFi($0) }
                )
            )
            .font(.caption)

            Button {
                viewModel.toggleServer()
            } label: {
                Label(viewModel.isServerRunning ? "호스트 중지" : "호스트 시작", systemImage: viewModel.isServerRunning ? "stop.circle" : "play.circle")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.borderedProminent)
            .tint(viewModel.isServerRunning ? .red : .blue)

            Button {
                openMainWindow()
            } label: {
                Label("메인 창 열기", systemImage: "macwindow")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)

            Divider()

            Button("BeamDesk 종료", role: .destructive) {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.plain)
            .font(.callout)
        }
        .padding(14)
        .frame(width: 260)
    }
}

import SwiftUI
import BeamCore
import BeamHostKit

enum HostSidebarSection: String, CaseIterable, Identifiable {
    case dashboard = "대시보드"
    case performance = "화질 · 성능"
    case network = "네트워크 · 보안"
    case logs = "활동 로그"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .dashboard: return "display"
        case .performance: return "gauge.with.dots.needle.67percent"
        case .network: return "lock.shield"
        case .logs: return "terminal"
        }
    }
}

struct MainHostView: View {
    @ObservedObject var viewModel: HostViewModel
    @State private var selection: HostSidebarSection = .dashboard

    init(viewModel: HostViewModel) {
        self.viewModel = viewModel
    }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                // Brand Header
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(LinearGradient(colors: [.blue, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 34, height: 34)
                        Image(systemName: "bolt.horizontal.fill")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text("BeamDesk")
                            .font(.headline.weight(.bold))
                        Text("Ultra-Low Latency Host")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 14)

                List(HostSidebarSection.allCases, selection: $selection) { section in
                    Label(section.rawValue, systemImage: section.icon)
                        .tag(section)
                }
                .listStyle(.sidebar)

                Divider()

                // Sidebar Live Status Footer
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 9, height: 9)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(statusTitle)
                            .font(.caption.weight(.semibold))
                        Text(viewModel.connectedClientName ?? (viewModel.isServerRunning ? "iPad 연결 대기 중" : "중지됨"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .padding(12)
                .background(.ultraThinMaterial)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 250)
        } detail: {
            Group {
                switch selection {
                case .dashboard:
                    DashboardView(viewModel: viewModel)
                case .performance:
                    StreamSettingsView(viewModel: viewModel)
                case .network:
                    NetworkSecurityView(viewModel: viewModel)
                case .logs:
                    ActivityLogView(viewModel: viewModel)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 860, minHeight: 580)
        .sheet(item: $viewModel.pendingApproval) { req in
            PairingApprovalSheet(request: req.details) { approved in
                viewModel.resolvePendingApproval(approved: approved)
            }
        }
    }

    private var statusColor: Color {
        if viewModel.connectedClientName != nil { return .green }
        if viewModel.isServerRunning { return .blue }
        return .gray
    }

    private var statusTitle: String {
        if viewModel.connectedClientName != nil { return "스트리밍 중" }
        if viewModel.isServerRunning { return "호스트 실행 중" }
        return "대기 상태"
    }
}

private struct PairingApprovalSheet: View {
    let request: PendingPairingRequest.Details
    let onDecision: (Bool) -> Void

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "ipad.landscape")
                .font(.system(size: 44))
                .foregroundStyle(.blue)

            Text("\(request.deviceName)에서 이 맥을 쓰게 할까요?")
                .font(.title2.weight(.bold))
                .multilineTextAlignment(.center)

            Text(request.number)
                .font(.system(size: 40, weight: .semibold, design: .monospaced))
                .padding(.vertical, 8)
                .padding(.horizontal, 24)
                .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))

            VStack(spacing: 6) {
                Text("iPad 화면에 같은 숫자가 보일 때만 승인하세요. 숫자가 다르거나 없으면, QR 코드를 본 다른 기기일 수 있습니다.")
                Text("승인하면 전에 등록한 iPad는 쓸 수 없게 됩니다.")
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 12) {
                Button("거절", role: .cancel) {
                    onDecision(false)
                }
                .keyboardShortcut(.cancelAction)
                .controlSize(.large)

                // Not with the Return key, because this window can appear while somebody is typing.
                Button("승인") {
                    onDecision(true)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        }
        .padding(28)
        .frame(width: 400)
    }
}

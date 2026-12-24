import SwiftUI
import BeamCore
import BeamHostKit

public enum HostSidebarSection: String, CaseIterable, Identifiable {
    case dashboard = "대시보드"
    case performance = "화질 · 성능"
    case network = "네트워크 · 보안"
    case logs = "활동 로그"

    public var id: String { rawValue }

    public var icon: String {
        switch self {
        case .dashboard: return "display"
        case .performance: return "gauge.with.dots.needle.67percent"
        case .network: return "lock.shield"
        case .logs: return "terminal"
        }
    }
}

public struct MainHostView: View {
    @ObservedObject var viewModel: HostViewModel
    @State private var selection: HostSidebarSection = .dashboard

    public init(viewModel: HostViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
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
            PairingApprovalSheet(request: req) { approved in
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
    let request: PendingPairingRequest
    let onDecision: (Bool) -> Void

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "ipad.landscape")
                .font(.system(size: 44))
                .foregroundStyle(.blue)

            Text("새 iPad 연결 승인 요청")
                .font(.title2.weight(.bold))

            VStack(spacing: 6) {
                Text(request.clientDeviceName)
                    .font(.headline)
                Text("256비트 QR 키 인증이 확인되었습니다. 승인하면 이 iPad를 유일한 등록 기기로 저장하고 기존 등록 키는 폐기합니다.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Text("기기 지문: \(PairingPayload.shortFingerprint(for: request.clientDeviceID))")
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal)

            HStack(spacing: 12) {
                Button("거절", role: .cancel) {
                    onDecision(false)
                }
                .keyboardShortcut(.cancelAction)
                .controlSize(.large)

                Button("신뢰 및 연결 허용") {
                    onDecision(true)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        }
        .padding(28)
        .frame(width: 400)
    }
}

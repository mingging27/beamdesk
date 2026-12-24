import SwiftUI
import BeamCore
import BeamHostKit

struct ActivityLogView: View {
    @ObservedObject var viewModel: HostViewModel
    @State private var searchText: String = ""

    private var filteredLogs: [ActivityLog.Entry] {
        guard !searchText.isEmpty else { return viewModel.log.entries }
        return viewModel.log.entries.filter {
            $0.message.localizedCaseInsensitiveContains(searchText) ||
            $0.level.rawValue.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("실시간 활동 및 보안 로그")
                    .font(.title2.weight(.bold))
                Spacer()
                TextField("로그 검색...", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                Button("전체 복사") {
                    let dump = filteredLogs.map {
                        "[\($0.firstAt.formatted(date: .omitted, time: .standard))] [\($0.level.rawValue)] \(text(of: $0))"
                    }.joined(separator: "\n")
                    viewModel.copyToClipboard(dump)
                }
                Button("비우기", role: .destructive) {
                    viewModel.clearLogs()
                }
            }
            .padding(18)

            Divider()

            List(filteredLogs) { entry in
                HStack(alignment: .top, spacing: 10) {
                    Text(entry.firstAt.formatted(date: .omitted, time: .standard))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .frame(width: 68, alignment: .leading)
                    Text(entry.level.rawValue)
                        .font(.caption2.monospaced().weight(.bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(levelColor(entry.level).opacity(0.16), in: Capsule())
                        .foregroundStyle(levelColor(entry.level))
                        .frame(width: 66)
                    Text(text(of: entry))
                        .font(.callout)
                        .textSelection(.enabled)
                }
                .padding(.vertical, 2)
            }
            .listStyle(.inset)
        }
    }

    private func text(of entry: ActivityLog.Entry) -> String {
        guard entry.count > 1 else { return entry.message }
        return "\(entry.message) (\(entry.count)번, 마지막 \(entry.latestAt.formatted(date: .omitted, time: .standard)))"
    }

    private func levelColor(_ level: BeamLogLevel) -> Color {
        switch level {
        case .success: return .green
        case .warn: return .orange
        case .error: return .red
        case .info: return .blue
        }
    }
}

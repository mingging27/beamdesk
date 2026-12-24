import SwiftUI
import BeamCore

private final class NonObservedSessionBox {
    @MainActor let session = ClientSession()
}

public struct HomeView: View {
    @ObservedObject var store: ClientSettingsStore
    // Plain reference wrapper so HomeView NEVER subscribes to ClientSession.objectWillChange!
    @State private var sessionBox = NonObservedSessionBox()

    @State private var activeHost: SavedHost? = nil
    @State private var pendingOneTimePairingKey: Data? = nil
    @State private var editingHost: SavedHost? = nil
    @State private var showAddHost: Bool = false
    @State private var showQRQuickAdd: Bool = false
    @State private var showSettings: Bool = false

    private let gridColumns = [
        GridItem(.adaptive(minimum: 300, maximum: 420), spacing: 18)
    ]

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    heroBanner

                    if store.hosts.isEmpty {
                        emptyStateCard
                    } else {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("등록된 MacBook (\(store.hosts.count))")
                                .font(.title3.weight(.bold))
                            LazyVGrid(columns: gridColumns, spacing: 18) {
                                ForEach(store.hosts) { host in
                                    hostCard(host)
                                }
                            }
                        }
                    }
                }
                .padding(24)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("BeamDesk")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showQRQuickAdd = true
                    } label: {
                        Label("QR 스캔", systemImage: "qrcode.viewfinder")
                    }

                    Button {
                        showAddHost = true
                    } label: {
                        Label("맥북 추가", systemImage: "plus")
                    }

                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                }
            }
            .sheet(isPresented: $showAddHost) {
                AddHostSheet(store: store)
            }
            .sheet(item: $editingHost) { host in
                AddHostSheet(store: store, editingHost: host)
            }
            .sheet(isPresented: $showQRQuickAdd) {
                QRScannerView { payload in
                    let result = store.upsertFromPairingPayload(payload)
                    pendingOneTimePairingKey = result.oneTimePairingKey
                    activeHost = result.host
                }
            }
            .sheet(isPresented: $showSettings) {
                ClientSettingsView(store: store)
            }
            .fullScreenCover(item: $activeHost) { host in
                RemoteSessionView(host: host, store: store, session: sessionBox.session, oneTimePairingKey: pendingOneTimePairingKey) {
                    pendingOneTimePairingKey = nil
                    activeHost = nil
                }
            }
        }
    }

    private var heroBanner: some View {
        HStack(spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(LinearGradient(colors: [.blue, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 58, height: 58)
                Image(systemName: "bolt.horizontal.fill")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("개인용 저지연 원격 데스크톱")
                    .font(.title3.weight(.bold))
                Text("VideoToolbox HEVC · 60Hz Metal GPU · UDP 전용 영상 · 집 Wi-Fi / Tailscale")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                showQRQuickAdd = true
            } label: {
                Label("QR로 바로 연결", systemImage: "qrcode.viewfinder")
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(20)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var emptyStateCard: some View {
        VStack(spacing: 16) {
            Image(systemName: "laptopcomputer.and.ipad")
                .font(.system(size: 56))
                .foregroundStyle(.blue)
            Text("연결할 MacBook을 추가해 주세요")
                .font(.title3.weight(.bold))
            Text("맥북에서 BeamDesk Host 앱을 실행한 뒤, 화면의 QR 코드를 스캔하면 집 Wi-Fi 및 Tailscale 주소가 등록됩니다.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            HStack(spacing: 12) {
                Button {
                    showQRQuickAdd = true
                } label: {
                    Label("QR 코드 스캔", systemImage: "qrcode.viewfinder")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button {
                    showAddHost = true
                } label: {
                    Label("직접 입력", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func hostCard(_ host: SavedHost) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "laptopcomputer")
                    .font(.title2)
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text(host.name)
                        .font(.headline)
                    Text(host.summaryAddress)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if store.hasRegisteredKey(for: host.id) {
                    Label("등록됨", systemImage: "checkmark.seal.fill")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.green.opacity(0.15), in: Capsule())
                        .foregroundStyle(.green)
                }
            }

            HStack {
                Label(host.connectionMode.displayName, systemImage: "lock.shield.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                if let last = host.lastConnectedAt {
                    Text("최근: \(last.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            Button {
                pendingOneTimePairingKey = nil
                activeHost = host
            } label: {
                Label("원격 접속", systemImage: "play.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(18)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contextMenu {
            Button {
                editingHost = host
            } label: {
                Label("설정 편집", systemImage: "pencil")
            }
            Button(role: .destructive) {
                store.deleteHost(host)
            } label: {
                Label("삭제", systemImage: "trash")
            }
        }
    }
}

import SwiftUI
import BeamCore

public struct AddHostSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: ClientSettingsStore

    private let editingHost: SavedHost?

    @State private var name: String = ""
    @State private var hostID: String = ""
    @State private var directHost: String = ""
    @State private var tailscaleHost: String = ""
    @State private var portText: String = "\(BeamWire.defaultDirectPort)"
    @State private var connectionMode: ConnectionMode = .auto

    public init(store: ClientSettingsStore, editingHost: SavedHost? = nil) {
        self.store = store
        self.editingHost = editingHost
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "lock.shield.fill")
                            .foregroundStyle(.green)
                        Text("보안을 위해 6자리 PIN은 제거되었습니다. 최초 등록은 홈 화면의 [QR 스캔]으로 맥북의 1회용 256비트 QR을 스캔해 진행하세요.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("맥북 기본 정보") {
                    TextField("이름 (예: 내 MacBook Air)", text: $name)
                    Picker("연결 방식", selection: $connectionMode) {
                        ForEach(ConnectionMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                }

                Section("연결 주소 (집 Wi-Fi / Tailscale)") {
                    TextField("집 Wi-Fi IP (예: 192.168.0.10)", text: $directHost)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("Tailscale IP (예: 100.x.y.z · 외부 핫스팟)", text: $tailscaleHost)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("포트 (기본 47920)", text: $portText)
                        .keyboardType(.numberPad)
                }
            }
            .navigationTitle(editingHost == nil ? "맥북 주소 추가" : "맥북 설정 편집")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("저장") { saveHost() }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty ||
                                  (directHost.isEmpty && tailscaleHost.isEmpty))
                }
            }
            .onAppear(perform: populateInitialValues)
        }
    }

    private func populateInitialValues() {
        guard let h = editingHost else { return }
        name = h.name
        hostID = h.hostID
        directHost = h.directHost
        tailscaleHost = h.tailscaleHost
        portText = "\(h.port)"
        connectionMode = h.connectionMode
    }

    private func saveHost() {
        let host = SavedHost(
            id: editingHost?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespaces),
            hostID: hostID,
            directHost: directHost.trimmingCharacters(in: .whitespaces),
            tailscaleHost: tailscaleHost.trimmingCharacters(in: .whitespaces),
            port: UInt16(portText) ?? BeamWire.defaultDirectPort,
            connectionMode: connectionMode,
            lastConnectedAt: editingHost?.lastConnectedAt
        )
        store.upsertHost(host)
        dismiss()
    }
}

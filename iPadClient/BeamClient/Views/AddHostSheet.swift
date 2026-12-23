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
    @State private var pin: String = ""
    @State private var connectionMode: ConnectionMode = .auto
    @State private var showQRScanner: Bool = false

    public init(store: ClientSettingsStore, editingHost: SavedHost? = nil) {
        self.store = store
        self.editingHost = editingHost
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        showQRScanner = true
                    } label: {
                        HStack {
                            Image(systemName: "qrcode.viewfinder")
                                .font(.title2)
                                .foregroundStyle(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("맥북 QR 코드로 페어링")
                                    .font(.headline)
                                Text("집 Wi-Fi · Tailscale 주소와 페어링 정보를 자동 입력합니다")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }

                Section("맥북 기본 정보") {
                    TextField("이름 (예: 내 MacBook Air)", text: $name)
                    SecureField("6자리 페어링 PIN", text: $pin)
                        .keyboardType(.numberPad)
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
            .navigationTitle(editingHost == nil ? "맥북 추가" : "맥북 설정 편집")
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
            .sheet(isPresented: $showQRScanner) {
                QRScannerView { payload in
                    name = payload.hostName
                    hostID = payload.hostID
                    directHost = payload.directHost
                    tailscaleHost = payload.tailscaleHost ?? ""
                    portText = "\(payload.port)"
                    pin = payload.pin
                    connectionMode = .auto
                }
            }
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
        pin = KeychainStore.load(account: KeychainStore.pinKey(for: h.id)) ?? ""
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
        store.upsertHost(host, pin: pin.trimmingCharacters(in: .whitespaces))
        dismiss()
    }
}

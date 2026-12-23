import SwiftUI

public struct ClientSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: ClientSettingsStore

    public var body: some View {
        NavigationStack {
            Form {
                Section("입력 및 조작") {
                    Picker("기본 제어 모드", selection: $store.defaultInputMode) {
                        ForEach(InputControlMode.allCases) { mode in
                            Label(mode.displayName, systemImage: mode.iconName).tag(mode)
                        }
                    }
                    Toggle("자연스러운 스크롤 방향 (macOS 기본)", isOn: $store.naturalScrolling)
                    VStack(alignment: .leading) {
                        HStack {
                            Text("가상 트랙패드 감도")
                            Spacer()
                            Text(String(format: "%.1fx", store.trackpadSensitivity))
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $store.trackpadSensitivity, in: 0.6...3.0, step: 0.1)
                    }
                    Toggle("터치/우클릭 햅틱 피드백", isOn: $store.hapticsEnabled)
                }

                Section("디스플레이 & 동기화") {
                    Toggle("iPad ProMotion 120Hz 저지연 렌더링", isOn: $store.preferProMotion120Hz)
                    Toggle("양방향 클립보드 자동 동기화", isOn: $store.autoClipboardSync)
                    Toggle("Wi-Fi ↔ 5G/LTE 전환 시 자동 재연결", isOn: $store.autoReconnect)
                }

                Section("보안 정보") {
                    HStack {
                        Text("기기 고유 ID")
                        Spacer()
                        Text(store.clientDeviceID.prefix(12) + "…")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("암호화 프로토콜")
                        Spacer()
                        Text("X25519 + AES-256-GCM E2EE")
                            .font(.caption.monospaced())
                            .foregroundStyle(.green)
                    }
                }
            }
            .navigationTitle("BeamDesk 설정")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("완료") { dismiss() }
                }
            }
        }
    }
}

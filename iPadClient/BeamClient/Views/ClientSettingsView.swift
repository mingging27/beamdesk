import SwiftUI
import BeamCore

struct ClientSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: ClientSettingsStore

    var body: some View {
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
                    Toggle("두 손가락을 벌려 화면 확대", isOn: $store.pinchZoomEnabled)
                    Toggle("터치/우클릭 햅틱 피드백", isOn: $store.hapticsEnabled)
                }

                Section("측정 HUD & 동기화") {
                    Toggle("화면 상단 측정 HUD 표시", isOn: $store.showMeasurementHUD)
                    Toggle("맥북 → iPad 클립보드 자동 수신 (iPad → 맥북은 버튼으로만 전송)", isOn: $store.autoClipboardSync)
                }

                Section("보안 정보") {
                    HStack {
                        Text("이 iPad의 지문 (맥의 '등록된 iPad'와 같아야 함)")
                        Spacer()
                        Text(PairingPayload.shortFingerprint(for: store.clientDeviceID))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("암호화 / 키 보관")
                        Spacer()
                        Text("256비트 키 · Touch ID Keychain · AES-256-GCM")
                            .font(.caption.monospaced())
                            .foregroundStyle(.green)
                    }
                    HStack {
                        Text("설치된 빌드")
                        Spacer()
                        Text(BeamBuildInfo.displaySummary)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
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

import SwiftUI
import BeamCore

public struct StreamSettingsView: View {
    @ObservedObject var viewModel: HostViewModel

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("화질 · 저지연 성능 설정")
                    .font(.title2.weight(.bold))

                // Quick Presets
                VStack(alignment: .leading, spacing: 10) {
                    Text("빠른 프리셋")
                        .font(.headline)
                    HStack(spacing: 10) {
                        ForEach(QualityPreset.allCases) { preset in
                            Button {
                                viewModel.applyQualityPreset(preset)
                            } label: {
                                Text(preset.displayName)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                        }
                    }
                }
                .padding(16)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))

                // Video Pipeline Settings
                Form {
                    Section("디스플레이 & 비디오 인코더 (Apple Silicon 하드웨어)") {
                        Picker("전송할 디스플레이", selection: $viewModel.streamConfig.displayID) {
                            ForEach(viewModel.displays) { d in
                                Text("\(d.name) (\(d.width)×\(d.height))\(d.isMain ? " · 메인" : "")")
                                    .tag(d.id)
                            }
                        }

                        Picker("비디오 코덱", selection: $viewModel.streamConfig.codec) {
                            ForEach(VideoCodec.allCases) { codec in
                                Text(codec.displayName).tag(codec)
                            }
                        }

                        Picker("해상도 스케일", selection: $viewModel.streamConfig.resolutionPreset) {
                            ForEach(ResolutionPreset.allCases) { res in
                                Text(res.displayName).tag(res)
                            }
                        }

                        Picker("목표 프레임률 (FPS)", selection: $viewModel.streamConfig.fps) {
                            Text("30 fps (배터리/데이터 절약)").tag(30)
                            Text("60 fps (표준 초저지연)").tag(60)
                            Text("120 fps (iPad ProMotion)").tag(120)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("최대 비트레이트")
                                Spacer()
                                Text("\(viewModel.streamConfig.targetBitrateKbps / 1000) Mbps")
                                    .font(.callout.monospaced().weight(.semibold))
                                    .foregroundStyle(.blue)
                            }
                            Slider(
                                value: Binding(
                                    get: { Double(viewModel.streamConfig.targetBitrateKbps) },
                                    set: { viewModel.streamConfig.targetBitrateKbps = Int($0) }
                                ),
                                in: 2_000...40_000,
                                step: 1_000
                            )
                            Text("외부 LTE/5G 환경에서는 6~12 Mbps + HEVC + 자동 조절(ABR) 조합이 가장 매끄럽습니다.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Section("외부망 안정성 & 동기화") {
                        Toggle("자동 비트레이트 조절 (ABR · 카페/LTE/5G 혼잡 대응)", isOn: $viewModel.streamConfig.adaptiveBitrate)
                        Toggle("0ms XOR-FEC 패킷 즉시 복구 (UDP 손실 시 끊김 방지)", isOn: $viewModel.streamConfig.fecEnabled)
                        Toggle("맥북 시스템 사운드 실시간 전송 (48kHz AAC-LC)", isOn: $viewModel.streamConfig.audioEnabled)
                        Toggle("양방향 클립보드 실시간 동기화 (⌘C ↔ ⌘V)", isOn: $viewModel.streamConfig.clipboardSyncEnabled)
                        Toggle("호스트 화면에 마우스 커서 포함", isOn: $viewModel.streamConfig.showCursor)
                    }
                }
                .formStyle(.grouped)
            }
            .padding(22)
        }
    }
}

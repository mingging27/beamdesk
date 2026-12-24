import SwiftUI
import BeamCore

public struct StreamSettingsView: View {
    @ObservedObject var viewModel: HostViewModel

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("화질 · 코딩 기본 설정")
                    .font(.title2.weight(.bold))

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("코딩 기본 프로필")
                            .font(.headline)
                        Text("iPad 화면 맞춤(긴 변 최대 2360 · 맥 비율 유지 · 비확대) · 최대 60fps · 상한 12Mbps · 오디오 꺼짐")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("코딩 기본값 적용") {
                        viewModel.applyQualityPreset(.coding)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(16)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))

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

                        Picker("해상도", selection: $viewModel.streamConfig.resolutionPreset) {
                            ForEach(ResolutionPreset.allCases) { res in
                                Text(res.displayName).tag(res)
                            }
                        }

                        Picker("최대 프레임률 (FPS)", selection: $viewModel.streamConfig.fps) {
                            Text("30 fps").tag(30)
                            Text("60 fps (iPad Air 4 기본)").tag(60)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("비트레이트 상한")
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
                                in: 2_000...25_000,
                                step: 1_000
                            )
                            Text("집 Wi-Fi 코딩 기본 상한은 12 Mbps입니다.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Section {
                        Picker("화질", selection: $viewModel.streamConfig.remoteQuality) {
                            ForEach(RemoteQuality.allCases) { quality in
                                Text(quality.displayName).tag(quality)
                            }
                        }
                    } header: {
                        Text("밖에서 접속할 때 (Tailscale)")
                    } footer: {
                        Text("처음 10초는 15fps로 시작해 연결이 안정되면 올립니다. 글자 선명도(해상도)는 집과 같습니다.")
                    }

                    Section("전송 · 오디오 · 동기화") {
                        Toggle("자동 비트레이트 조절 (ABR)", isOn: $viewModel.streamConfig.adaptiveBitrate)
                        Toggle("0ms XOR-FEC 패킷 복구", isOn: $viewModel.streamConfig.fecEnabled)
                        Toggle("맥북 시스템 사운드 전송 (코딩 기본 꺼짐)", isOn: $viewModel.streamConfig.audioEnabled)
                        Toggle("양방향 클립보드 동기화", isOn: $viewModel.streamConfig.clipboardSyncEnabled)
                        Toggle("호스트 화면에 마우스 커서 포함", isOn: $viewModel.streamConfig.showCursor)
                    }

                    Section("앱 버전 정보") {
                        LabeledContent("설치된 빌드") {
                            Text(BeamBuildInfo.displaySummary)
                                .font(.callout.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .formStyle(.grouped)
            }
            .padding(22)
        }
    }
}

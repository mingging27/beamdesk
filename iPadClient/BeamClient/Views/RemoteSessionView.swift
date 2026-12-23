import SwiftUI
import BeamCore

/// Edge-to-edge native 120Hz Metal remote desktop viewport with collapsible floating HUD,
/// virtual modifier/function key bar, live telemetry & quality presets, and display switcher.
public struct RemoteSessionView: View {
    let host: SavedHost
    @ObservedObject var store: ClientSettingsStore
    @ObservedObject var session: ClientSession
    let onExit: () -> Void

    @State private var inputMode: InputControlMode = .directTouch
    @State private var activeModifiers: BeamModifiers = []
    @State private var showSoftKeyboard: Bool = false
    @State private var showModifierBar: Bool = false
    @State private var isHUDExpanded: Bool = true
    @State private var showStatsSheet: Bool = false
    @State private var zoomLevel: CGFloat = 1.0

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // 1. Hardware-decoded Zero-Copy Metal Video Surface (120Hz ProMotion)
            MetalVideoRepresentable(
                renderer: session.metalRenderer,
                prefer120Hz: store.preferProMotion120Hz
            )
            .ignoresSafeArea()

            // 2. Multi-modal Touch / Trackpad / Magic Keyboard / IME Input Overlay
            RemoteInputView(
                session: session,
                inputMode: inputMode,
                naturalScrolling: store.naturalScrolling,
                trackpadSensitivity: store.trackpadSensitivity,
                hapticsEnabled: store.hapticsEnabled,
                activeModifiers: $activeModifiers,
                showSoftKeyboard: $showSoftKeyboard,
                zoomLevel: $zoomLevel
            )
            .ignoresSafeArea()

            // 3. Floating Collapsible HUD + Clipboard Toast + Virtual Key Bar
            VStack {
                topFloatingHUD
                    .padding(.top, 10)
                    .padding(.horizontal, 16)

                if let notice = session.clipboardNotice {
                    Label(notice, systemImage: "doc.on.clipboard.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                Spacer()

                if showModifierBar && session.state == .connected {
                    virtualModifierBar
                        .padding(.horizontal, 12)
                        .padding(.bottom, 10)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.85), value: isHUDExpanded)
            .animation(.spring(response: 0.25, dampingFraction: 0.85), value: showModifierBar)

            // 4. Connection / Reconnection / Error State Overlay
            if session.state != .connected {
                connectionOverlay
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            inputMode = store.defaultInputMode
            session.connect(host: host, settings: store)
            store.markConnected(host.id)
        }
        .onDisappear {
            session.disconnect(userInitiated: true)
        }
        .sheet(isPresented: $showStatsSheet) {
            SessionTelemetrySheet(session: session)
                .presentationDetents([.medium, .large])
        }
    }

    // MARK: - Top Collapsible Dynamic HUD

    private var topFloatingHUD: some View {
        HStack(spacing: 8) {
            if isHUDExpanded {
                // Exit session
                hudButton(icon: "xmark.circle.fill", tint: .red) {
                    session.disconnect(userInitiated: true)
                    onExit()
                }

                Divider().frame(height: 18)

                // Touch vs Trackpad toggle
                hudPillButton(
                    icon: inputMode.iconName,
                    label: inputMode.displayName,
                    isActive: inputMode == .trackpad
                ) {
                    inputMode = (inputMode == .directTouch) ? .trackpad : .directTouch
                }

                // Soft Keyboard (Korean/English IME)
                hudButton(icon: "keyboard", tint: showSoftKeyboard ? .blue : .primary) {
                    showSoftKeyboard.toggle()
                }

                // Virtual Modifier & Function Bar
                hudButton(icon: "command", tint: showModifierBar ? .blue : .primary) {
                    showModifierBar.toggle()
                }

                // Audio Mute/Unmute
                hudButton(icon: session.isAudioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", tint: session.isAudioMuted ? .orange : .primary) {
                    session.isAudioMuted.toggle()
                }

                // Instant Clipboard Push
                hudButton(icon: "doc.on.clipboard") {
                    session.pushLocalClipboardNow()
                }

                // Display Switcher (when Mac has > 1 display)
                if session.displays.count > 1 {
                    Menu {
                        ForEach(session.displays) { d in
                            Button {
                                session.selectDisplay(d.id)
                            } label: {
                                Label(
                                    "\(d.name) (\(d.width)×\(d.height))",
                                    systemImage: d.id == session.activeConfig.displayID ? "checkmark" : "display"
                                )
                            }
                        }
                    } label: {
                        Image(systemName: "display.2")
                            .font(.system(size: 16, weight: .semibold))
                            .frame(width: 32, height: 32)
                    }
                }

                // Zoom Reset (shown automatically when pinched > 1.05x)
                if zoomLevel > 1.05 {
                    hudPillButton(icon: "arrow.down.right.and.arrow.up.left", label: String(format: "%.1fx", zoomLevel), isActive: true) {
                        session.transformState.resetZoom()
                        session.metalRenderer?.requestRedraw()
                        zoomLevel = 1.0
                    }
                }

                Divider().frame(height: 18)
            }

            // Live Latency / FPS / E2EE Pill (taps open Quality & Telemetry Drawer)
            Button {
                showStatsSheet = true
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(latencyColor)
                        .frame(width: 7, height: 7)
                    Text(String(format: "%.0fms · %.0ffps", session.telemetry.rttMs, session.telemetry.fps))
                        .font(.caption.monospaced().weight(.semibold))
                    Image(systemName: "lock.fill")
                        .font(.caption2)
                        .foregroundStyle(.green)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            }
            .buttonStyle(.plain)

            // Collapse / Expand Chevron
            hudButton(icon: isHUDExpanded ? "chevron.up" : "chevron.down") {
                isHUDExpanded.toggle()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
    }

    private func hudButton(icon: String, tint: Color = .primary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 32, height: 32)
        }
        .buttonStyle(.plain)
    }

    private func hudPillButton(icon: String, label: String, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.caption.weight(.semibold))
                Text(label).font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(isActive ? Color.blue.opacity(0.25) : Color.primary.opacity(0.08), in: Capsule())
            .foregroundStyle(isActive ? .blue : .primary)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Virtual Modifier & Function Key Bar

    private var virtualModifierBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                keyTapButton("Esc", code: KeyCodeMap.macKeyEscape)
                keyTapButton("Tab", code: KeyCodeMap.macKeyTab)

                Divider().frame(height: 22)

                modifierToggle("⌘ Cmd", flag: .command)
                modifierToggle("⌥ Opt", flag: .option)
                modifierToggle("⌃ Ctrl", flag: .control)
                modifierToggle("⇧ Shift", flag: .shift)

                Divider().frame(height: 22)

                shortcutButton("한/영") { session.sendInput(.systemShortcut(.switchInputSource)) }
                shortcutButton("⌘C") { sendCombo(KeyCodeMap.macKeyC, mods: .command) }
                shortcutButton("⌘V") { sendCombo(KeyCodeMap.macKeyV, mods: .command) }
                shortcutButton("⌘Z") { sendCombo(KeyCodeMap.macKeyZ, mods: .command) }
                shortcutButton("Spotlight") { session.sendInput(.systemShortcut(.spotlight)) }
                shortcutButton("Mission") { session.sendInput(.systemShortcut(.missionControl)) }

                Divider().frame(height: 22)

                keyTapButton("←", code: KeyCodeMap.macKeyLeftArrow)
                keyTapButton("↑", code: KeyCodeMap.macKeyUpArrow)
                keyTapButton("↓", code: KeyCodeMap.macKeyDownArrow)
                keyTapButton("→", code: KeyCodeMap.macKeyRightArrow)
                keyTapButton("Del", code: KeyCodeMap.macKeyForwardDelete)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
    }

    private func modifierToggle(_ title: String, flag: BeamModifiers) -> some View {
        let isOn = activeModifiers.contains(flag)
        return Button {
            if isOn {
                activeModifiers.remove(flag)
            } else {
                activeModifiers.insert(flag)
            }
        } label: {
            Text(title)
                .font(.caption.weight(.bold))
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(isOn ? Color.blue : Color.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                .foregroundStyle(isOn ? .white : .primary)
        }
        .buttonStyle(.plain)
    }

    private func keyTapButton(_ title: String, code: UInt16) -> some View {
        Button {
            let mods = activeModifiers
            session.sendInput(.keyDown(macKeyCode: code, modifiers: mods.rawValue))
            session.sendInput(.keyUp(macKeyCode: code, modifiers: mods.rawValue))
            activeModifiers = []
        } label: {
            Text(title)
                .font(.caption.monospaced().weight(.semibold))
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    private func shortcutButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(Color.indigo.opacity(0.22), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    private func sendCombo(_ code: UInt16, mods: BeamModifiers) {
        session.sendInput(.keyDown(macKeyCode: code, modifiers: mods.rawValue))
        session.sendInput(.keyUp(macKeyCode: code, modifiers: mods.rawValue))
    }

    // MARK: - Connection Overlay

    private var connectionOverlay: some View {
        ZStack {
            Color.black.opacity(0.75).ignoresSafeArea()
            VStack(spacing: 18) {
                switch session.state {
                case let .connecting(msg):
                    ProgressView().scaleEffect(1.4).tint(.white)
                    Text(msg).font(.headline).foregroundStyle(.white)
                case .authenticating:
                    ProgressView().scaleEffect(1.4).tint(.green)
                    Text("X25519 + AES-256-GCM 종단간 암호화 인증 중...").font(.headline).foregroundStyle(.white)
                    Text("신규 기기인 경우 맥북 화면에서 승인을 눌러주세요").font(.caption).foregroundStyle(.white.opacity(0.75))
                case let .reconnecting(attempt):
                    ProgressView().scaleEffect(1.4).tint(.orange)
                    Text("네트워크 전환 감지 · 자동 재연결 중 (\(attempt)/5)").font(.headline).foregroundStyle(.white)
                case let .failed(reason):
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 44))
                        .foregroundStyle(.orange)
                    Text("연결할 수 없습니다").font(.title3.weight(.bold)).foregroundStyle(.white)
                    Text(reason)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                    HStack(spacing: 14) {
                        Button("홈으로") { onExit() }
                            .buttonStyle(.bordered)
                            .tint(.white)
                        Button("다시 연결") {
                            session.connect(host: host, settings: store)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                default:
                    EmptyView()
                }
            }
            .padding(28)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    private var latencyColor: Color {
        if session.telemetry.rttMs <= 30 { return .green }
        if session.telemetry.rttMs <= 70 { return .yellow }
        return .orange
    }
}

private struct SessionTelemetrySheet: View {
    @ObservedObject var session: ClientSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("실시간 성능 텔레메트리") {
                    row("전송 경로", session.telemetry.transportMode)
                    row("비디오 코덱", session.telemetry.codec.rawValue)
                    row("왕복 지연시간 (RTT)", String(format: "%.1f ms", session.telemetry.rttMs))
                    row("실제 수신 프레임률", String(format: "%.1f fps", session.telemetry.fps))
                    row("iPad 하드웨어 디코드", String(format: "%.2f ms", session.telemetry.decodeMs))
                    row("실시간 비트레이트", String(format: "%.2f Mbps", session.telemetry.bitrateMbps))
                    row("패킷 손실률 / FEC 복구", String(format: "%.2f%% · %d회 복구", session.telemetry.packetLossPercent, session.telemetry.fecRecovered))
                }

                Section("화질 · 지연 프리셋 즉시 전환") {
                    ForEach(QualityPreset.allCases) { preset in
                        Button {
                            session.applyQualityPreset(preset)
                        } label: {
                            HStack {
                                Text(preset.displayName)
                                Spacer()
                                Image(systemName: "bolt.fill").foregroundStyle(.blue)
                            }
                        }
                    }
                }

                Section("복구 도구") {
                    Button("화면 즉시 새로고침 (IDR 키프레임 요청)") {
                        session.requestKeyframeNow()
                        dismiss()
                    }
                }
            }
            .navigationTitle("연결 상태 · 화질 제어")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("닫기") { dismiss() }
                }
            }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value).font(.callout.monospaced().weight(.semibold)).foregroundStyle(.secondary)
        }
    }
}

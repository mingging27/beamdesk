import SwiftUI
import BeamCore

/// Edge-to-edge native 60Hz Metal remote desktop viewport with latency measurement HUD,
/// collapsible floating toolbar, virtual modifier/function key bar, and display switcher.
public struct RemoteSessionView: View {
    let host: SavedHost
    @ObservedObject var store: ClientSettingsStore
    @ObservedObject var session: ClientSession
    var oneTimePairingKey: Data? = nil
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

            // 1. Hardware-decoded Zero-Copy Metal Video Surface (60Hz)
            MetalVideoRepresentable(renderer: session.metalRenderer)
                .ignoresSafeArea()

            // 2. Multi-modal Touch / Trackpad / Magic Keyboard / IME Input Overlay
            RemoteInputView(
                session: session,
                inputMode: inputMode,
                naturalScrolling: store.naturalScrolling,
                trackpadSensitivity: store.trackpadSensitivity,
                pinchZoomEnabled: store.pinchZoomEnabled,
                hapticsEnabled: store.hapticsEnabled,
                isKeyboardLent: session.isPromptOpen,
                activeModifiers: $activeModifiers,
                showSoftKeyboard: $showSoftKeyboard,
                zoomLevel: $zoomLevel
            )
            .ignoresSafeArea()

            // 3. Top Toolbar + Latency Measurement HUD + Virtual Modifier Bar
            VStack(spacing: 8) {
                topFloatingToolbar
                    .padding(.top, 10)
                    .padding(.horizontal, 16)

                if store.showMeasurementHUD && session.state.isConnected {
                    HStack {
                        MeasurementHUDOverlayView(hudState: session.hudState)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .allowsHitTesting(false)
                }

                if let reconnectingText {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(reconnectingText)
                            .font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(.ultraThinMaterial, in: Capsule())
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                if let notice = session.hostNotice {
                    Label(notice, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                if let alertMsg = session.securityAlertBanner {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.yellow)
                        Text(alertMsg)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                        Button {
                            session.securityAlertBanner = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.white.opacity(0.75))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.red.opacity(0.85), in: Capsule())
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                if let notice = session.briefNotice {
                    Label(notice, systemImage: "info.circle.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                Spacer()

                if session.isPromptOpen {
                    PromptComposerView(composer: session.promptComposer) { session.isPromptOpen = false }
                        .padding(.horizontal, 12)
                        .padding(.bottom, 10)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if showModifierBar && session.state.isConnected {
                    virtualModifierBar
                        .padding(.horizontal, 12)
                        .padding(.bottom, 10)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.85), value: isHUDExpanded)
            .animation(.spring(response: 0.25, dampingFraction: 0.85), value: showModifierBar)
            .animation(.spring(response: 0.25, dampingFraction: 0.85), value: session.isPromptOpen)

            // 4. Metal Renderer Initialization Error Overlay (never leave a silent black screen)
            if let metalErr = session.metalRendererError {
                metalErrorOverlay(reason: metalErr)
            }

            // 5. First connection and errors. While reconnecting the last picture stays visible instead.
            switch session.state {
            case .idle, .connecting, .failed: connectionOverlay
            case .connected, .reconnecting, .waitingForNetwork, .paused: EmptyView()
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            inputMode = store.defaultInputMode
            session.setHUDVisible(store.showMeasurementHUD || showStatsSheet)
            session.connect(host: host, settings: store, oneTimePairingKey: oneTimePairingKey)
        }
        .onDisappear {
            session.setHUDVisible(false)
            session.disconnect()
        }
        .onChange(of: session.state.isConnected) { _, isConnected in
            if isConnected { store.markConnected(host.id) }
        }
        .onChange(of: store.showMeasurementHUD) { _, _ in
            session.setHUDVisible(store.showMeasurementHUD || showStatsSheet)
        }
        .onChange(of: showStatsSheet) { _, _ in
            session.setHUDVisible(store.showMeasurementHUD || showStatsSheet)
        }
        .sheet(isPresented: $showStatsSheet) {
            SessionTelemetrySheet(session: session, hudState: session.hudState, store: store)
                .presentationDetents([.medium, .large])
        }
    }

    // MARK: - Top Collapsible Toolbar

    private var topFloatingToolbar: some View {
        HStack(spacing: 8) {
            if isHUDExpanded {
                hudButton(icon: "xmark.circle.fill", tint: .red) {
                    session.disconnect()
                    onExit()
                }

                Divider().frame(height: 18)

                hudPillButton(
                    icon: inputMode.iconName,
                    label: inputMode.displayName,
                    isActive: inputMode == .trackpad
                ) {
                    inputMode = (inputMode == .directTouch) ? .trackpad : .directTouch
                }

                hudButton(icon: "keyboard", tint: showSoftKeyboard ? .blue : .primary) {
                    session.isPromptOpen = false
                    showSoftKeyboard.toggle()
                }

                hudButton(icon: "square.and.pencil", tint: session.isPromptOpen ? .blue : .primary) {
                    showSoftKeyboard = false
                    session.isPromptOpen.toggle()
                }

                hudButton(icon: "command", tint: showModifierBar ? .blue : .primary) {
                    showModifierBar.toggle()
                }

                hudButton(icon: "chart.bar.xaxis", tint: store.showMeasurementHUD ? .green : .primary) {
                    store.showMeasurementHUD.toggle()
                }

                hudButton(icon: session.isAudioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", tint: session.isAudioMuted ? .orange : .primary) {
                    session.isAudioMuted.toggle()
                }

                hudButton(icon: "doc.on.clipboard") {
                    session.pushLocalClipboardNow()
                }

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

                if zoomLevel > 1.05 {
                    hudPillButton(icon: "arrow.down.right.and.arrow.up.left", label: String(format: "%.1fx", zoomLevel), isActive: true) {
                        session.transformState.resetZoom()
                        session.metalRenderer?.requestRedraw()
                        zoomLevel = 1.0
                    }
                }

                Divider().frame(height: 18)
            }

            Button {
                showStatsSheet = true
            } label: {
                ToolbarLatencyBadgeView(hudState: session.hudState)
            }
            .buttonStyle(.plain)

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

    // MARK: - Virtual Modifier & Coding Shortcut Bar (Driven by CodingShortcutCatalog)

    private var virtualModifierBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(CodingShortcutCatalog.virtualBarLeading) { spec in
                    catalogShortcutButton(spec)
                }

                Divider().frame(height: 22)

                modifierToggle("⌘", flag: .command)
                modifierToggle("⌥", flag: .option)
                modifierToggle("⌃", flag: .control)
                modifierToggle("⇧", flag: .shift)

                Divider().frame(height: 22)

                ForEach(CodingShortcutCatalog.virtualBarCoding) { spec in
                    catalogShortcutButton(spec)
                }

                Divider().frame(height: 22)

                ForEach(CodingShortcutCatalog.virtualBarNavigationAndEdit) { spec in
                    catalogShortcutButton(spec)
                }

                Divider().frame(height: 22)

                keyTapButton("Enter", code: KeyCodeMap.macKeyReturn)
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

    private func catalogShortcutButton(_ spec: CodingShortcutSpec) -> some View {
        shortcutButton(spec.label) {
            if let sysAction = spec.systemShortcutFallback {
                session.sendInput(.systemShortcut(sysAction))
            } else if spec.modifiers.isEmpty {
                let mods = activeModifiers
                session.sendInput(.keyDown(macKeyCode: spec.macKeyCode, modifiers: mods.rawValue))
                session.sendInput(.keyUp(macKeyCode: spec.macKeyCode, modifiers: mods.rawValue))
                activeModifiers = []
            } else {
                sendCombo(spec.macKeyCode, mods: spec.modifiers)
            }
        }
    }

    private func modifierToggle(_ title: String, flag: BeamModifiers) -> some View {
        let isOn = activeModifiers.contains(flag)
        return Button {
            if isOn { activeModifiers.remove(flag) } else { activeModifiers.insert(flag) }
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

    // MARK: - Metal Renderer Error Overlay

    private func metalErrorOverlay(reason: String) -> some View {
        ZStack {
            Color.black.opacity(0.88).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.red)
                Text("화면 렌더러(Metal) 초기화 실패")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                Text(reason)
                    .font(.subheadline.monospaced())
                    .foregroundStyle(.white.opacity(0.9))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
                Button("홈으로") {
                    session.disconnect()
                    onExit()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(28)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    // MARK: - Connection Status

    /// Shown in a small label over the last picture.
    private var reconnectingText: String? {
        switch session.state {
        case .reconnecting(.homeWiFi): return "다시 연결하는 중 (집 Wi-Fi)"
        case .reconnecting(.tailscale): return "다시 연결하는 중 (Tailscale)"
        case .waitingForNetwork: return "네트워크를 기다리는 중"
        case .idle, .connecting, .connected, .paused, .failed: return nil
        }
    }

    private var connectionOverlay: some View {
        ZStack {
            Color.black.opacity(0.75).ignoresSafeArea()
            VStack(spacing: 18) {
                switch session.state {
                case let .failed(reason):
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 44))
                        .foregroundStyle(.orange)
                    Text("연결할 수 없습니다").font(.title3.weight(.bold)).foregroundStyle(.white)
                    Text(reason)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: 420)
                    HStack(spacing: 14) {
                        Button("홈으로") { onExit() }
                            .buttonStyle(.bordered)
                            .tint(.white)
                        Button("다시 연결") { session.reconnect() }
                            .buttonStyle(.borderedProminent)
                    }
                case let .connecting(path, step):
                    ProgressView().scaleEffect(1.4).tint(.white)
                    Text(connectingText(path, step)).font(.headline).foregroundStyle(.white)
                    Button("취소") {
                        session.disconnect()
                        onExit()
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                default:
                    ProgressView().scaleEffect(1.4).tint(.white)
                    Text("Touch ID로 잠금을 풀어 주세요").font(.headline).foregroundStyle(.white)
                }
            }
            .padding(28)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    private func connectingText(_ path: TransportPathKind, _ step: ClientLinkMachine.Step) -> String {
        let name = path == .homeWiFi ? "집 Wi-Fi" : "Tailscale"
        switch step {
        case .reaching: return "\(name)로 맥을 찾는 중"
        case .authenticating: return "암호화된 연결을 만드는 중"
        case .waitingForApproval: return "맥 화면에서 [승인]을 눌러 주세요"
        case .checkingUDP: return "영상 통로를 확인하는 중"
        }
    }
}

private struct MeasurementHUDOverlayView: View {
    @ObservedObject var hudState: ClientHUDState

    var body: some View {
        let m = hudState.snapshot
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text(m.pathKind.rawValue)
                    .fontWeight(.bold)
                    .foregroundStyle(m.pathKind == .tailscale ? .mint : .cyan)
                Text(String(format: "RTT %.0fms", m.rttMs))
                Text(String(format: "%.0ffps · %.1fMbps", m.fps, m.bitrateMbps))
                if m.width > 0 {
                    Text("\(m.width)×\(m.height) \(m.codec.rawValue)")
                        .foregroundStyle(.white.opacity(0.75))
                }
            }

            HStack(spacing: 10) {
                let p50Text = m.clickToDisplayP50Ms.map { String(format: "%.0fms", $0) } ?? "-"
                let p95Text = m.clickToDisplayP95Ms.map { String(format: "%.0fms", $0) } ?? "-"
                Text("클릭→표시 p50 \(p50Text) / p95 \(p95Text) (\(m.clickSampleCount))")
                    .fontWeight(.semibold)
                    .foregroundStyle(.yellow)
                Text("무변화제외 \(m.noChangeExcludedCount)회")
                    .foregroundStyle(.white.opacity(0.75))
            }

            if m.pendingCapturedClickCount > 0 {
                Text(String(format: "미표시 클릭 대기: %.0fms (%d건)", m.pendingCapturedClickWaitMs, m.pendingCapturedClickCount))
                    .fontWeight(.bold)
                    .foregroundStyle(m.pendingCapturedClickWaitMs >= 300 ? .red : .orange)
            } else {
                Text("미표시 클릭 대기: 0ms")
                    .foregroundStyle(.white.opacity(0.65))
            }

            HStack(spacing: 8) {
                Text(String(format: "입력 %.1f", m.inputDeliveryMs))
                Text(String(format: "인코드 %.1f", m.encodeMs))
                Text(String(format: "전송 %.1f(조립 %.1f)", m.estimatedTransportMs, m.reassemblyMs))
                Text(String(format: "디코드 %.1f", m.decodeMs))
                Text(String(format: "표시대기 %.1fms", m.presentWaitMs))
            }
            .foregroundStyle(.white.opacity(0.88))

            HStack(spacing: 10) {
                Text("전송중 \(m.inFlightFrames)장")
                Text("멈춤(≥0.3s) \(m.stallCount)회")
                    .foregroundStyle(m.stallCount > 0 ? .orange : .white.opacity(0.85))
                Text(String(format: "데이터 %.2f MB", m.sessionDataMB))
                Text(BeamBuildInfo.compactBadge)
                    .foregroundStyle(.white.opacity(0.65))
            }
            .foregroundStyle(.white.opacity(0.85))
        }
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.white.opacity(0.15), lineWidth: 1)
        )
    }
}

private struct ToolbarLatencyBadgeView: View {
    @ObservedObject var hudState: ClientHUDState

    var body: some View {
        let m = hudState.snapshot
        HStack(spacing: 6) {
            Circle()
                .fill(m.rttMs <= 30 ? Color.green : (m.rttMs <= 70 ? Color.yellow : Color.orange))
                .frame(width: 7, height: 7)
            Text(String(format: "%.0fms · %.0ffps", m.rttMs, m.fps))
                .font(.caption.monospaced().weight(.semibold))
            Image(systemName: "lock.fill")
                .font(.caption2)
                .foregroundStyle(.green)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }
}

private struct SessionTelemetrySheet: View {
    @ObservedObject var session: ClientSession
    @ObservedObject var hudState: ClientHUDState
    @ObservedObject var store: ClientSettingsStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let m = hudState.snapshot
        NavigationStack {
            List {
                Section("클릭 → 화면 표시 지연 (측정 HUD)") {
                    row("중앙값 (p50)", m.clickToDisplayP50Ms.map { String(format: "%.1f ms", $0) } ?? "샘플 없음")
                    row("95퍼센타일 (p95)", m.clickToDisplayP95Ms.map { String(format: "%.1f ms", $0) } ?? "샘플 없음")
                    row("측정된 클릭 수 / 무변화 제외", "\(m.clickSampleCount)회 / \(m.noChangeExcludedCount)회")
                    row("캡처됨 · 미표시 클릭 대기", String(format: "%.0f ms (%d건)", m.pendingCapturedClickWaitMs, m.pendingCapturedClickCount))
                }

                Section("구간별 지연 & 전송 상태") {
                    row("현재 경로", m.pathKind.rawValue)
                    row("RTT", String(format: "%.1f ms", m.rttMs))
                    row("입력이 맥에 닿기까지(추정)", String(format: "%.1f ms", m.inputDeliveryMs))
                    row("인코딩", String(format: "%.2f ms", m.encodeMs))
                    row("전송(추정) / 조립", String(format: "%.1f ms / %.1f ms", m.estimatedTransportMs, m.reassemblyMs))
                    row("디코딩", String(format: "%.2f ms", m.decodeMs))
                    row("표시 대기", String(format: "%.2f ms", m.presentWaitMs))
                    row("전송 중인 프레임 수", "\(m.inFlightFrames)장")
                    row("0.3초 이상 멈춤 횟수", "\(m.stallCount)회")
                    row("이번 접속 데이터 사용량", String(format: "%.2f MB", m.sessionDataMB))
                    row("해상도 / 코덱 / FPS", "\(m.width)×\(m.height) · \(m.codec.rawValue) · \(String(format: "%.1f", m.fps)) fps")
                    row("앱 빌드 버전", BeamBuildInfo.displaySummary)
                }

                Section("화질 · 제어") {
                    Toggle("화면 상단 측정 HUD 표시", isOn: $store.showMeasurementHUD)
                    Button("코딩 기본 프로필 적용 (맞춤 · 60fps · 12Mbps · 무음)") {
                        session.applyQualityPreset(.coding)
                    }
                    Picker("밖에서 쓸 화질 (Tailscale)", selection: Binding(
                        get: { session.activeConfig.remoteQuality },
                        set: { quality in
                            var config = session.activeConfig
                            config.remoteQuality = quality
                            session.updateStreamConfig(config)
                        }
                    )) {
                        ForEach(RemoteQuality.allCases) { quality in
                            Text(quality.displayName).tag(quality)
                        }
                    }
                    Button("측정 통계 초기화") {
                        session.resetMeasurements()
                    }
                    Button("화면 새로고침 (키프레임 요청)") {
                        session.requestKeyframeNow()
                        dismiss()
                    }
                }
            }
            .navigationTitle("측정 HUD · 화질 제어")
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

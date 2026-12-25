# BeamDesk 아키텍처 가이드

모듈 계층: `BeamCore` (플랫폼 독립 로직) → `BeamMedia` (VideoToolbox 인코더·디코더, 수신 파이프라인) → `BeamHostKit` (캡처·서버·입력) → `BeamHost` (macOS 앱) / `BeamSelfCheck` (자체 점검). iPad 앱(`BeamClient`)은 `BeamCore`와 `BeamMedia`를 공유합니다.

---

## 1. 화면 한 장이 맥에서 iPad까지 가는 순서

```
[Mac] ScreenCaptureKit ──▶ VideoEncoder(HEVC) ──▶ HostStreamPipeline(분할·FEC·순서열) ──▶ E2EE + UDP
                                                                                              │
[iPad] Metal 60Hz 렌더 ◀── VideoDecoder(HEVC) ◀── ClientStreamReceiver(복호·재조립) ◀─────────┘
             │                                                │
             └── 누적 UDP 회신(FrameAckPacket) ───────────────┘
                        └──▶ LinkEstimator ──▶ InFlightFrameController & CodingQualityController
```

| 단계 | 역할 | 주요 파일 |
|---|---|---|
| 1. 화면 캡처·진입 제어 | NV12 프레임 캡처, 전송 한도 초과 시 인코딩 전 `pendingSlot` 1장 덮어쓰기, 정지 선명화·드롭 재시도 예약 | [ScreenCaptureEngine.swift](Sources/BeamHostKit/Capture/ScreenCaptureEngine.swift), [StaticScreenSharpener.swift](Sources/BeamCore/Transport/Sending/StaticScreenSharpener.swift), [DroppedFrameRetryController.swift](Sources/BeamCore/Transport/Sending/DroppedFrameRetryController.swift) |
| 2. 하드웨어 인코딩 | 직렬 `encodeQueue`에서 HEVC 인코딩(옵션 C: `Speed=true`, `delay=1`, `DataRateLimits`), 출력 순서 번호 부여 | [VideoEncoder.swift](Sources/BeamMedia/VideoEncoder.swift), [EncoderOutputSequencer.swift](Sources/BeamCore/Transport/Sending/EncoderOutputSequencer.swift) |
| 3. 분할·FEC·순서 보장 송신 | MTU 조각 분할 + XOR-FEC 패리티 생성, 키프레임 페이싱 및 앞 프레임 완료 전 다음 프레임 차단, 최근에 보낸 조각을 보관했다가 요청받으면 다시 보냄 | [HostStreamPipeline.swift](Sources/BeamHostKit/Network/HostStreamPipeline.swift), [FrameChunker.swift](Sources/BeamCore/Transport/Sending/FrameChunker.swift), [OrderedVideoSendQueue.swift](Sources/BeamCore/Transport/Sending/OrderedVideoSendQueue.swift), [SentFrameStore.swift](Sources/BeamCore/Transport/Sending/SentFrameStore.swift) |
| 4. 암호화·UDP 전송 | AES-256-GCM 암호화(리플레이 방지 창 2048), 검증된 UDP 피어로만 전송 | [E2EECrypto.swift](Sources/BeamCore/Crypto/E2EECrypto.swift), [DirectHostTransport.swift](Sources/BeamHostKit/Network/DirectHostTransport.swift) |
| 5. UDP 수신·재조립 | 복호화, 순서대로 재조립, 빠진 조각 복구(아래 "빠진 조각을 되찾는 순서") | [DirectClientTransport.swift](iPadClient/BeamClient/Network/DirectClientTransport.swift), [ClientStreamReceiver.swift](Sources/BeamMedia/ClientStreamReceiver.swift), [FrameReassembler.swift](Sources/BeamCore/Transport/Receiving/FrameReassembler.swift) |
| 6. 디코딩·Metal 렌더링 | 도착한 프레임은 모두 순서대로 `VideoToolbox`로 디코딩하고, 화면에는 가장 새것만 Metal로 출력(GPU 완료 시까지 텍스처 유지) | [DecodeQueueGate.swift](Sources/BeamCore/Transport/Receiving/DecodeQueueGate.swift), [VideoDecoder.swift](Sources/BeamMedia/VideoDecoder.swift), [CoalescingDrawGate.swift](Sources/BeamCore/Transport/Receiving/CoalescingDrawGate.swift), [MetalVideoView.swift](iPadClient/BeamClient/Media/MetalVideoView.swift) |
| 7. 누적 회신·흐름/화질 피드백 | iPad가 처리 완료 최신 프레임 번호를 프레임마다+0.1초 주기로 UDP 회신 → 맥 `LinkEstimator` 갱신 → 전송 한도·화질 조절 | [ClientAckAccumulator.swift](Sources/BeamCore/Transport/Receiving/ClientAckAccumulator.swift), [LinkEstimator.swift](Sources/BeamCore/Transport/LinkEstimator.swift), [InFlightFrameController.swift](Sources/BeamCore/Transport/Sending/InFlightFrameController.swift), [CodingQualityController.swift](Sources/BeamCore/Transport/Sending/CodingQualityController.swift) |

### 빠진 조각을 되찾는 순서

P-프레임은 바로 앞 프레임을 참조하므로, 한 장이 빠지면 그 뒤로는 디코딩할 수 없다. 그래서 뒤 프레임은 잠시 기다리게 하고, 빠른 방법부터 차례로 쓴다.

1. **패리티** — 묶음마다 조각 하나까지는 바로 복구한다. 조각이 몇 개뿐인 작은 프레임(타자 칠 때)은 한꺼번에 나가서 한꺼번에 사라지기 쉬우므로, 패리티만 18ms 늦게 보낸다.
2. **재요청** — iPad가 `RepairRequest`로 빠진 조각을 짚어 주면 맥이 `SentFrameStore`에서 꺼내 다시 보낸다. 왕복 한 번(핫스팟에서 0.05~0.12초)이면 끝나고 화질도 그대로다. 마지막 프레임이 빠진 것은 `LatestFrameNoticePacket`을 받고 안다.
3. **키프레임** — 두 번 물어도 안 오면 새로 받는다. 0.4초쯤 걸리고 잠깐 흐려진다.

핫스팟이 잠시 멈춰 아무것도 안 오는 동안은 늦는 것이지 빠진 것이 아니므로 시간을 세지 않는다(`FrameReassembler.clock`).

---

## 2. 연결이 만들어지고 이어지는 방식

```
NetworkWatcher ─▶ ClientLinkMachine ─▶ ClientConnection ─▶ DirectClientTransport ══ TCP·UDP ══ DirectHostTransport ─▶ HostServer
 (iPad 네트워크)     (판단만 함)          (판단을 실행)          (소켓)                              (소켓)          (세션·캡처)
```

- **판단과 실행을 나눴다.** `ClientLinkMachine`은 소켓도 시계도 없는 값 타입이라, 이벤트를 넣고 나온 동작만 보면 되는 테스트로 모든 재연결 상황을 확인한다. 제한 시간은 모두 `ClientLinkMachine.Limits`에 있다.
- **연결마다 번호(`ClientLinkID`)가 있다.** 옛 연결에서 늦게 온 이벤트는 번호가 달라 버려진다.
- **경로 순서**는 `ConnectRoutePlanner`가 정한다. 같은 대역의 Wi-Fi면 집 주소 먼저, 핫스팟처럼 데이터 요금이 드는 망이면 Tailscale 먼저.
- **끊김 감지**는 0.1초마다 오가는 UDP 신호(`LinkPing`/`LinkPong`)로 한다. 핫스팟에서 실측한 0.3~1.4초 멈춤은 끊김으로 보지 않는다. 입력이 있는 동안과 그 뒤 1.5초는 0.025초마다 보내서 폰의 무선이 잠들지 않게 한다.
- **맥으로 가는 길이 밀리면 iPad가 덜 보낸다.** 신호가 약한 폰은 iPad가 보내는 것의 3분의 1쯤만 통과시키고 나머지를 한 줄로 세워 둔다. 핫스팟에서 클릭 하나가 핑과 이동 뒤에서 14초를 기다린 적이 있다. `UplinkBacklog`가 핑의 답을 보고 줄이 생긴 것을 알아채면 핑과 이동, 되풀이하는 회신 사이를 최대 0.5초까지 벌리고(그동안의 이동은 `HeldMovement`가 하나로 합친다), 클릭과 키를 UDP로 겹쳐 보내는 것은 여러 개씩 한 패킷에 모은다. 새 프레임의 회신은 늘 바로 보내므로 화면이 오는 쪽은 그대로다. 줄이 없을 때는 아무것도 바뀌지 않는다.
- **맥은 `ClientPresence`로 iPad를 본다.** 3초 동안 조용하면 눌린 버튼을 놓고 전송을 쉬고, 60초면 세션을 끝낸다.
- **밖(Tailscale)에서는 `RemoteQuality`가 상한을 정한다.** `LinkSettling`이 안정됐다고 볼 때까지는 15fps·3Mbps이고, 그 안에서 `CodingQualityController`가 조절한다.

---

## 3. 이걸 고치려면 이 파일

| 고치고 싶은 문제 / 기능 | 먼저 볼 파일 |
|---|---|
| 화질이 너무 빨리 떨어지거나 회복이 느림 | [CodingQualityController.swift](Sources/BeamCore/Transport/Sending/CodingQualityController.swift) |
| 영상 지연 누적, 전송 중 프레임·바이트 한도, RTT/멈춤 판정 | [InFlightFrameController.swift](Sources/BeamCore/Transport/Sending/InFlightFrameController.swift), [LinkEstimator.swift](Sources/BeamCore/Transport/LinkEstimator.swift) |
| 키프레임 전송 중 앞지르기, 조각 분할·페이싱 | [OrderedVideoSendQueue.swift](Sources/BeamCore/Transport/Sending/OrderedVideoSendQueue.swift), [HostStreamPipeline.swift](Sources/BeamHostKit/Network/HostStreamPipeline.swift), [PacketPacer.swift](Sources/BeamCore/Transport/Sending/PacketPacer.swift) |
| 패킷 손실 복구, 정지 화면 누락, 키프레임 재요청 | [FrameReassembler.swift](Sources/BeamCore/Transport/Receiving/FrameReassembler.swift), [RepairRequest.swift](Sources/BeamCore/Transport/Packets/RepairRequest.swift), [SentFrameStore.swift](Sources/BeamCore/Transport/Sending/SentFrameStore.swift), [LatestFrameAnnouncer.swift](Sources/BeamCore/Transport/Sending/LatestFrameAnnouncer.swift), [KeyframeRequestScheduler.swift](Sources/BeamCore/Transport/Receiving/KeyframeRequestScheduler.swift) |
| 정지 화면 선명화, 커서 깜빡임 판정, 드롭 프레임 재인코딩 | [StaticScreenSharpener.swift](Sources/BeamCore/Transport/Sending/StaticScreenSharpener.swift), [DroppedFrameRetryController.swift](Sources/BeamCore/Transport/Sending/DroppedFrameRetryController.swift), [ScreenCaptureEngine.swift](Sources/BeamHostKit/Capture/ScreenCaptureEngine.swift) |
| 인코더 속도·화질·비트레이트 상한, 디코더 오류 복구 | [VideoEncoder.swift](Sources/BeamMedia/VideoEncoder.swift), [VideoDecoder.swift](Sources/BeamMedia/VideoDecoder.swift), [ClientStreamReceiver.swift](Sources/BeamMedia/ClientStreamReceiver.swift) |
| FPS·비트레이트·해상도·타임아웃 공통 상수 | [StreamLimits.swift](Sources/BeamCore/Protocol/StreamLimits.swift) |
| 터치 탭·드래그·핀치 줌, 외장 마우스, 외장 키보드 단축키, 화면 키보드 한글 | [RemoteInputView.swift](iPadClient/BeamClient/Input/RemoteInputView.swift), [RemoteFingers.swift](iPadClient/BeamClient/Input/RemoteFingers.swift), [RemoteMouse.swift](iPadClient/BeamClient/Input/RemoteMouse.swift), [RemoteHardwareKeyboard.swift](iPadClient/BeamClient/Input/RemoteHardwareKeyboard.swift), [RemoteSoftKeyboard.swift](iPadClient/BeamClient/Input/RemoteSoftKeyboard.swift), [MultiClickResolver.swift](Sources/BeamCore/Input/MultiClickResolver.swift), [DragStartAnchor.swift](Sources/BeamCore/Input/DragStartAnchor.swift), [MouseButtons.swift](Sources/BeamCore/Input/MouseButtons.swift), [KeyboardShortcutDeduplicator.swift](Sources/BeamCore/Input/KeyboardShortcutDeduplicator.swift), [LoneKeyTap.swift](Sources/BeamCore/Input/LoneKeyTap.swift), [SoftKeyboardIMEProcessor.swift](Sources/BeamCore/Input/SoftKeyboardIMEProcessor.swift), [CodingShortcutCatalog.swift](Sources/BeamCore/Input/CodingShortcutCatalog.swift) |
| 클릭·키가 늦거나 빠지거나 두 번 들어감 | [InputSender.swift](Sources/BeamCore/Input/InputSender.swift), [UplinkBacklog.swift](Sources/BeamCore/Transport/Sending/UplinkBacklog.swift), [HeldMovement.swift](Sources/BeamCore/Input/HeldMovement.swift), [NumberedInputs.swift](Sources/BeamCore/Input/NumberedInputs.swift), [ClientConnection.swift](Sources/BeamCore/Transport/Connecting/ClientConnection.swift) |
| 맥 마우스·키보드 주입, 키 반복, 눌린 키 해제 | [InputInjector.swift](Sources/BeamHostKit/Input/InputInjector.swift), [ClosedWindowFilter.swift](Sources/BeamHostKit/Input/ClosedWindowFilter.swift), [SystemWindows.swift](Sources/BeamHostKit/Input/SystemWindows.swift), [PressedInputTracker.swift](Sources/BeamCore/Input/PressedInputTracker.swift), [MacKeyRepeatController.swift](Sources/BeamCore/Input/MacKeyRepeatController.swift), [SystemHotKey.swift](Sources/BeamCore/Input/SystemHotKey.swift), [TypedTextChunks.swift](Sources/BeamCore/Input/TypedTextChunks.swift), [KeyCodeMap.swift](Sources/BeamCore/Protocol/KeyCodeMap.swift) |
| QR 페어링, 상호 인증, 잠금·사전 제한, Touch ID, 클립보드 규칙 | [PairingSessionManager.swift](Sources/BeamCore/Crypto/PairingSessionManager.swift), [NoiseHandshake.swift](Sources/BeamCore/Crypto/NoiseHandshake.swift), [HostAuthCoordinator.swift](Sources/BeamCore/Crypto/HostAuthCoordinator.swift), [ClientSecureSession.swift](Sources/BeamCore/Crypto/ClientSecureSession.swift), [LoginRefusal.swift](Sources/BeamCore/Crypto/LoginRefusal.swift), [ConnectionGuards.swift](Sources/BeamCore/Crypto/ConnectionGuards.swift), [UnlockAndIdlePolicy.swift](Sources/BeamCore/Crypto/UnlockAndIdlePolicy.swift), [ClipboardPrivacy.swift](Sources/BeamCore/Crypto/ClipboardPrivacy.swift) |
| 재연결이 늦거나 너무 자주 일어남, 경로 순서, 제한 시간 | [ClientLinkMachine.swift](Sources/BeamCore/Transport/Connecting/ClientLinkMachine.swift), [ConnectRoutePlanner.swift](Sources/BeamCore/Transport/Connecting/ConnectRoutePlanner.swift), [ClientConnection.swift](Sources/BeamCore/Transport/Connecting/ClientConnection.swift) |
| 맥 쪽 세션·캡처 시작과 중지, 맥 주소 변경, 제어 메시지 | [HostServer.swift](Sources/BeamHostKit/Network/HostServer.swift), [HostControlHandler.swift](Sources/BeamHostKit/Network/HostControlHandler.swift), [DirectHostTransport.swift](Sources/BeamHostKit/Network/DirectHostTransport.swift), [ClientPresence.swift](Sources/BeamCore/Transport/Connecting/ClientPresence.swift) |
| 밖(Tailscale)에서의 화질과 처음 10초 | [RemoteQuality.swift](Sources/BeamCore/Protocol/RemoteQuality.swift), [LinkSettling.swift](Sources/BeamCore/Transport/Connecting/LinkSettling.swift) |
| 그림이 그려지지 않거나 늦게 뜸, 터치 위치가 어긋남 | [MetalVideoView.swift](iPadClient/BeamClient/Media/MetalVideoView.swift), [CoalescingDrawGate.swift](Sources/BeamCore/Transport/Receiving/CoalescingDrawGate.swift), [ViewportTransformState.swift](iPadClient/BeamClient/Media/ViewportTransformState.swift) |
| 스크롤 방향·속도·관성 | [RemoteFingers.swift](iPadClient/BeamClient/Input/RemoteFingers.swift), [RemoteMouse.swift](iPadClient/BeamClient/Input/RemoteMouse.swift), [RemoteInputView.swift](iPadClient/BeamClient/Input/RemoteInputView.swift), [Scrolling.swift](Sources/BeamCore/Input/Scrolling.swift), [InputInjector.swift](Sources/BeamHostKit/Input/InputInjector.swift) |
| 프롬프트 입력창, 글이 안 들어가거나 Enter가 빠짐 | [PromptComposerView.swift](iPadClient/BeamClient/Views/PromptComposerView.swift), [PromptComposer.swift](iPadClient/BeamClient/Models/PromptComposer.swift), [PromptDraft.swift](Sources/BeamCore/Input/PromptDraft.swift), [TextPaster.swift](Sources/BeamHostKit/Input/TextPaster.swift) |
| 맥 클립보드 동기화와 접근 | [ClipboardMonitor.swift](Sources/BeamHostKit/Input/ClipboardMonitor.swift), [PasteboardAccess.swift](Sources/BeamHostKit/Input/PasteboardAccess.swift) |
| 패킷 형식, 프로토콜 버전 불일치 | [WireProtocol.swift](Sources/BeamCore/Protocol/WireProtocol.swift), [ControlMessage.swift](Sources/BeamCore/Protocol/ControlMessage.swift), [InputEvent.swift](Sources/BeamCore/Protocol/InputEvent.swift), [StreamConfig.swift](Sources/BeamCore/Protocol/StreamConfig.swift) |
| 실제 접속이 느릴 때 원인 찾기 | `.build/connection-log`의 기록(왕복 시간, 단계별 지연, 잃은 조각, Tailscale 직접/중계): [ConnectionReport.swift](Sources/BeamCore/Metrics/ConnectionReport.swift), [ConnectionLog.swift](Sources/BeamHostKit/Diagnostics/ConnectionLog.swift), [TailscaleRoute.swift](Sources/BeamHostKit/Diagnostics/TailscaleRoute.swift) |
| 집 Wi-Fi를 알아보는 방법, 맥이 받을 주소 | [HostBindPolicy.swift](Sources/BeamCore/Transport/HostBindPolicy.swift), [WiFiSignatureReader.swift](Sources/BeamHostKit/Network/WiFiSignatureReader.swift), [NetworkDiscovery.swift](Sources/BeamCore/Transport/NetworkDiscovery.swift) |
| 저장된 맥 목록, 설정, 기기 키 보관 | [SavedHost.swift](iPadClient/BeamClient/Models/SavedHost.swift), [ClientSettingsStore.swift](iPadClient/BeamClient/Models/ClientSettingsStore.swift), [KeychainStore.swift](iPadClient/BeamClient/Models/KeychainStore.swift), [HostKeychainStore.swift](Sources/BeamHostKit/State/HostKeychainStore.swift) |
| 맥의 활동 로그(누가 언제 접속했는지) | [ActivityLog.swift](Sources/BeamHostKit/Diagnostics/ActivityLog.swift), [ActivityLogView.swift](Sources/BeamHost/Views/ActivityLogView.swift) |
| 맥 앱의 창과 메뉴 막대, 권한 안내 | [HostViewModel.swift](Sources/BeamHost/State/HostViewModel.swift), [DashboardView.swift](Sources/BeamHost/Views/DashboardView.swift), [MenuBarStatusView.swift](Sources/BeamHost/Views/MenuBarStatusView.swift), [PermissionManager.swift](Sources/BeamHostKit/Input/PermissionManager.swift) |
| 지연 측정 HUD 및 종단간 자체 점검 | [LatencyMetrics.swift](Sources/BeamCore/Metrics/LatencyMetrics.swift), [InputCaptureTracker.swift](Sources/BeamCore/Metrics/InputCaptureTracker.swift), [ClientSession.swift](iPadClient/BeamClient/Network/ClientSession.swift), [LocalUDPSelfCheck.swift](Sources/BeamSelfCheck/LocalUDPSelfCheck.swift), [PipelineUDPCheck.swift](Sources/BeamSelfCheck/PipelineUDPCheck.swift) |

---

## 4. 꼭 지켜야 하는 7가지 규칙과 이유

1. **이미 압축한 프레임은 버리지 않는다**
   - P-프레임은 직전 인코딩 결과를 참조하므로, 인코딩이 끝난 프레임을 송신 전에 버리면 iPad의 참조 체인이 깨져 화면 깨짐과 불필요한 키프레임 재요청이 연쇄 발생한다.
   - 전송 한도를 넘으면 인코딩 *전* 단계에서 `pendingSlot`에 최신 원본 1장만 덮어쓰고, 회신이 돌아오면 그 1장을 인코딩해 보낸다.

2. **영상 프레임의 전송 순서를 바꾸지 않는다**
   - iPad는 뒤 프레임의 조각이 오면 앞 프레임은 다 나갔다고 보고, 아직 없는 조각을 빠진 것으로 여겨 다시 달라고 한다. 순서가 섞이면 멀쩡한 조각까지 다시 보내게 된다.
   - 모든 영상 조각은 `OrderedVideoSendQueue` 단일 대기열을 통과해 앞 프레임의 마지막 조각이 나간 뒤에만 다음 프레임을 보낸다. 키프레임 송신 중 새 화면은 대기 칸에 덮어쓴다(최신 프레임 알림과 작은 프레임의 늦은 패리티는 예외).

3. **VideoToolbox 함수는 잠금(lock)을 잡고 부르지 않는다**
   - `VTSessionSetProperty`, `VTCompressionSessionEncodeFrame`, `VTCompressionSessionInvalidate`를 락 내부에서 호출하면, 내부 인코딩 완료 콜백이 같은 락을 기다리며 교착(deadlock)될 수 있다.
   - 세션 생성·속성 변경·인코딩·종료는 전용 직렬 큐(`encodeQueue`)에서만 실행하고, 콜백은 `encodeQueue`를 절대 기다리지 않는다.

4. **클릭·키·드래그에는 번호를 매겨 TCP와 UDP로 함께 보낸다**
   - TCP만 쓰면 패킷 하나를 잃을 때마다 뒤의 키까지 0.3초 넘게 밀리고, UDP만 쓰면 잃어버린 키가 생긴다. 맥(`InputOrder`)은 먼저 온 쪽을 쓰고, 번호 순서대로 한 번씩만 넣는다.
   - 맥으로 가는 길이 밀린 동안에는(`UplinkBacklog`) UDP로 겹쳐 보내는 것을 여러 개씩 한 패킷에 모은다. 하나하나 겹쳐 보내면, 신호가 아주 약할 때 빠르게 연달아 누른 클릭이 5~8초씩 밀린다. 가끔 누르는 클릭은 그때도 바로 두 길로 간다.
   - 드래그 중에는 이동에도 번호를 매긴다(`InputRoutePolicy`). 순서가 뒤집히면 드래그 시작점이 밀리거나 선택 도중 뗌이 먼저 처리된다. 시작 좌표는 손가락이 처음 닿은 지점(`DragStartAnchor`)을 쓴다.
   - 맥은 같은 버튼의 누름과 뗌 사이를 적어도 0.02초 띄운다(`InputInjector`). 길이 막혔다 풀리거나 손가락으로 탭하면 둘이 한꺼번에 도착하는데, 화면을 그릴 때마다 버튼이 눌려 있는지 보는 게임은 그런 클릭을 못 본다.
   - 맥은 방금 누른 창이 닫힌 직후 같은 자리로 온 클릭을 버린다(`ClosedWindowFilter`). iPad에는 그 창이 잠깐 더 보여서 한 번 더 누르기 쉬운데, 그 클릭은 창 뒤에 있던 것을 누르게 된다. 버리는 시간은 iPad에 닫힌 화면이 보이고 사람이 알아챌 때까지(왕복 시간 + 0.3초)뿐이고, 창이 그대로 있으면 아무리 빨리 눌러도 전부 넣는다.
   - TCP로만 가는 것(클립보드, 프롬프트) 다음에 오는 입력은 앞지르지 않게 한다(`InputSender.holdBehindTCP`). 안 그러면 ⌘V가 옛 클립보드를 붙여 넣는다.

5. **상호 인증이 끝나기 전에는 아무 상태도 바꾸지 않는다** ([SECURITY.md](SECURITY.md))
   - 미인증 접속이 지금 접속(`HostAuthCoordinator`의 `active`), 영상을 보내는 UDP 주소, 등록 기기 키를 건드리면, 같은 네트워크의 다른 기기가 기존 화면을 끊거나 세션을 가로챌 수 있다.
   - 인증 전 수신은 4KB·5초로 제한하고 기기 이름 등 평문 정보를 노출하지 않으며, 양쪽이 키를 가졌다는 확인(`NoiseHandshake`)과(페어링 시) 맥 승인까지 끝난 뒤에만 활성 세션과 키를 교체한다.
   - 로그인한 뒤의 제어 메시지에는 번호가 없고 양쪽이 센다. 그래서 암호화한 순서대로, 그 세션의 연결로만 보내야 한다(`SerializedControlSender`, `ClientSecureSessionController.sendControl`). 하나라도 빠지거나 바뀌면 그 뒤를 읽을 수 없으므로 받는 쪽이 연결을 닫는다.

6. **세션 전환은 한 줄로, 화면 캡처는 `refreshCapture()`로만 켜고 끈다**
   - 옛 연결을 정리하는 코드가 새 연결의 캡처를 뒤늦게 꺼 버리면, 재연결은 됐는데 화면이 멈춘 채 남는다(실제로 있던 문제).
   - 세션을 시작하고 끝내는 일은 모두 `sessionLock` 안에서 하고, 캡처는 직접 `start`/`stop`을 부르지 않고 `refreshCapture()`가 지금 상태에 맞춘다.

7. **화면이 멈춰 있는 동안 인코더에 주는 선명화 한도를 바꾸지 않는다**
   - 하드웨어 인코더는 한도가 직전 프레임과 다르면 1~12KB짜리 빈 프레임만 만들고 글자를 선명하게 하지 않는다. 대역폭 추정값이 흔들릴 때마다 한도를 새로 계산하던 때에는 파일을 전환한 뒤 글자가 흐린 채로 남았다.
   - `StaticScreenSharpener`가 첫 장에서 정한 한도를 화면이 다시 바뀔 때까지 쓴다. 숫자를 바꾸기 전에는 `BeamSelfCheck --sharpness`에 인자를 넣어 실제 인코더로 먼저 재 본다.

---

## 5. 맥이나 iPad 없이 테스트하는 방법

`Tests/BeamCoreTests/LoopbackRig.swift`는 실제 iPad 연결 코드와 실제 맥 서버를 메모리 안 네트워크로 잇는다. 지연, 멈춤, 끊김, 주소 변경을 마음대로 만들 수 있고, 화면 캡처·입력·클립보드는 가짜(`HostDoubles.swift`)라서 권한이 필요 없다. 연결이나 입력 문제를 고칠 때는 여기에 실패하는 테스트를 먼저 만든다.

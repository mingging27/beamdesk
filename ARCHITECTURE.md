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
| 3. 분할·FEC·순서 보장 송신 | MTU 조각 분할 + XOR-FEC 패리티 생성, 키프레임 페이싱 및 앞 프레임 완료 전 다음 프레임 차단 | [HostStreamPipeline.swift](Sources/BeamHostKit/Network/HostStreamPipeline.swift), [FrameChunker.swift](Sources/BeamCore/Transport/Sending/FrameChunker.swift), [OrderedVideoSendQueue.swift](Sources/BeamCore/Transport/Sending/OrderedVideoSendQueue.swift) |
| 4. 암호화·UDP 전송 | AES-256-GCM 암호화(리플레이 방지 창 2048), 검증된 UDP 피어로만 전송 | [E2EECrypto.swift](Sources/BeamCore/Crypto/E2EECrypto.swift), [DirectHostTransport.swift](Sources/BeamHostKit/Network/DirectHostTransport.swift) |
| 5. UDP 수신·재조립 | 복호화, 조각 재조립·XOR-FEC 복구, 참조 손실 시 키프레임 대기, 최신 프레임 알림 비교 및 재요청 | [DirectClientTransport.swift](iPadClient/BeamClient/Network/DirectClientTransport.swift), [ClientStreamReceiver.swift](Sources/BeamMedia/ClientStreamReceiver.swift), [FrameReassembler.swift](Sources/BeamCore/Transport/Receiving/FrameReassembler.swift) |
| 6. 디코딩·Metal 렌더링 | 디코딩 대기열 상한(>3장 비움) 관리, `VideoToolbox` 디코딩, 최대 1개 대기 최신 프레임 Metal 출력(GPU 완료 시까지 텍스처 유지) | [DecodeQueueGate.swift](Sources/BeamCore/Transport/Receiving/DecodeQueueGate.swift), [VideoDecoder.swift](Sources/BeamMedia/VideoDecoder.swift), [CoalescingDrawGate.swift](Sources/BeamCore/Transport/Receiving/CoalescingDrawGate.swift), [MetalVideoView.swift](iPadClient/BeamClient/Media/MetalVideoView.swift) |
| 7. 누적 회신·흐름/화질 피드백 | iPad가 처리 완료 최신 프레임 번호를 프레임마다+0.1초 주기로 UDP 회신 → 맥 `LinkEstimator` 갱신 → 전송 한도·화질 조절 | [ClientAckAccumulator.swift](Sources/BeamCore/Transport/Receiving/ClientAckAccumulator.swift), [LinkEstimator.swift](Sources/BeamCore/Transport/LinkEstimator.swift), [InFlightFrameController.swift](Sources/BeamCore/Transport/Sending/InFlightFrameController.swift), [CodingQualityController.swift](Sources/BeamCore/Transport/Sending/CodingQualityController.swift) |

---

## 2. 이걸 고치려면 이 파일

| 고치고 싶은 문제 / 기능 | 먼저 볼 파일 |
|---|---|
| 화질이 너무 빨리 떨어지거나 회복이 느림 | [CodingQualityController.swift](Sources/BeamCore/Transport/Sending/CodingQualityController.swift) |
| 영상 지연 누적, 전송 중 프레임·바이트 한도, RTT/멈춤 판정 | [InFlightFrameController.swift](Sources/BeamCore/Transport/Sending/InFlightFrameController.swift), [LinkEstimator.swift](Sources/BeamCore/Transport/LinkEstimator.swift) |
| 키프레임 전송 중 앞지르기, 조각 분할·페이싱 | [OrderedVideoSendQueue.swift](Sources/BeamCore/Transport/Sending/OrderedVideoSendQueue.swift), [HostStreamPipeline.swift](Sources/BeamHostKit/Network/HostStreamPipeline.swift), [PacketPacer.swift](Sources/BeamCore/Transport/Sending/PacketPacer.swift) |
| 패킷 손실 복구, 정지 화면 누락, 키프레임 재요청 | [FrameReassembler.swift](Sources/BeamCore/Transport/Receiving/FrameReassembler.swift), [LatestFrameAnnouncer.swift](Sources/BeamCore/Transport/Sending/LatestFrameAnnouncer.swift), [KeyframeRequestScheduler.swift](Sources/BeamCore/Transport/Receiving/KeyframeRequestScheduler.swift) |
| 정지 화면 선명화, 커서 깜빡임 판정, 드롭 프레임 재인코딩 | [StaticScreenSharpener.swift](Sources/BeamCore/Transport/Sending/StaticScreenSharpener.swift), [DroppedFrameRetryController.swift](Sources/BeamCore/Transport/Sending/DroppedFrameRetryController.swift), [ScreenCaptureEngine.swift](Sources/BeamHostKit/Capture/ScreenCaptureEngine.swift) |
| 인코더 속도·화질·비트레이트 상한, 디코더 오류 복구 | [VideoEncoder.swift](Sources/BeamMedia/VideoEncoder.swift), [VideoDecoder.swift](Sources/BeamMedia/VideoDecoder.swift), [ClientStreamReceiver.swift](Sources/BeamMedia/ClientStreamReceiver.swift) |
| FPS·비트레이트·해상도·타임아웃 공통 상수 | [StreamLimits.swift](Sources/BeamCore/Protocol/StreamLimits.swift) |
| 터치 탭·드래그·핀치 줌, 외장 키보드 단축키, 화면 키보드 한글 | [RemoteInputView.swift](iPadClient/BeamClient/Input/RemoteInputView.swift), [RemoteHardwareKeyboard.swift](iPadClient/BeamClient/Input/RemoteHardwareKeyboard.swift), [RemoteSoftKeyboard.swift](iPadClient/BeamClient/Input/RemoteSoftKeyboard.swift), [InputInteractionLogic.swift](Sources/BeamCore/Input/InputInteractionLogic.swift) |
| 맥 마우스·키보드 주입, 키 반복, 눌린 키 해제 | [InputInjector.swift](Sources/BeamHostKit/Input/InputInjector.swift), [KeyCodeMap.swift](Sources/BeamCore/Protocol/KeyCodeMap.swift) |
| QR 페어링, 상호 인증, 잠금·사전 제한, Touch ID, 클립보드 규칙 | [PairingSessionManager.swift](Sources/BeamCore/Crypto/PairingSessionManager.swift), [HostAuthCoordinator.swift](Sources/BeamCore/Crypto/HostAuthCoordinator.swift), [ClientSecureSession.swift](Sources/BeamCore/Crypto/ClientSecureSession.swift), [ConnectionGuards.swift](Sources/BeamCore/Crypto/ConnectionGuards.swift), [UnlockAndIdlePolicy.swift](Sources/BeamCore/Crypto/UnlockAndIdlePolicy.swift), [ClipboardPrivacy.swift](Sources/BeamCore/Crypto/ClipboardPrivacy.swift) |
| 연결·재연결·제어 메시지·프로토콜 버전 불일치 | [HostServer.swift](Sources/BeamHostKit/Network/HostServer.swift), [HostControlHandler.swift](Sources/BeamHostKit/Network/HostControlHandler.swift), [ClientConnection.swift](iPadClient/BeamClient/Network/ClientConnection.swift), [WireProtocol.swift](Sources/BeamCore/Protocol/WireProtocol.swift) |
| 지연 측정 HUD 및 종단간 자체 점검 | [LatencyMetrics.swift](Sources/BeamCore/Metrics/LatencyMetrics.swift), [ClientSession.swift](iPadClient/BeamClient/Network/ClientSession.swift), [LocalUDPSelfCheck.swift](Sources/BeamSelfCheck/LocalUDPSelfCheck.swift) |

---

## 3. 꼭 지켜야 하는 5가지 규칙과 이유

1. **이미 압축한 프레임은 버리지 않는다**
   - P-프레임은 직전 인코딩 결과를 참조하므로, 인코딩이 끝난 프레임을 송신 전에 버리면 iPad의 참조 체인이 깨져 화면 깨짐과 불필요한 키프레임 재요청이 연쇄 발생한다.
   - 전송 한도를 넘으면 인코딩 *전* 단계에서 `pendingSlot`에 최신 원본 1장만 덮어쓰고, 회신이 돌아오면 그 1장을 인코딩해 보낸다.

2. **영상 프레임의 전송 순서를 바꾸지 않는다**
   - 큰 키프레임 조각을 페이싱으로 나눠 보내는 도중 다음 P-프레임이 먼저 나가면, iPad가 P-프레임을 먼저 완성하면서 수신 중이던 키프레임을 폐기해 화면이 멈춘다.
   - 모든 영상 조각은 `OrderedVideoSendQueue` 단일 대기열을 통과해 앞 프레임의 마지막 조각이 나간 뒤에만 다음 프레임을 보낸다. 키프레임 송신 중 새 화면은 대기 칸에 덮어쓴다(회신·최신 프레임 알림은 예외).

3. **VideoToolbox 함수는 잠금(lock)을 잡고 부르지 않는다**
   - `VTSessionSetProperty`, `VTCompressionSessionEncodeFrame`, `VTCompressionSessionInvalidate`를 락 내부에서 호출하면, 내부 인코딩 완료 콜백이 같은 락을 기다리며 교착(deadlock)될 수 있다.
   - 세션 생성·속성 변경·인코딩·종료는 전용 직렬 큐(`encodeQueue`)에서만 실행하고, 콜백은 `encodeQueue`를 절대 기다리지 않는다.

4. **드래그 중 누름·이동·뗌은 모두 TCP로 보낸다**
   - 누름/뗌을 TCP로, 이동을 UDP로 섞어 보내면 네트워크 순서 역전으로 드래그 시작점이 밀리거나 선택 도중 뗌이 먼저 처리된다.
   - `InputRoutePolicy`를 통해 드래그 구간에서는 이동 이벤트도 순서가 보장되는 TCP 제어 채널로 보내고, 시작 좌표는 손가락이 처음 닿은 지점(`DragStartAnchor`)을 쓴다.

5. **상호 인증이 끝나기 전에는 아무 상태도 바꾸지 않는다**
   - 미인증 접속이 `activeTCPConnID`, 영상 전송 UDP 주소, `E2EESession`, 등록 기기 키를 건드리면, 같은 네트워크의 다른 기기가 기존 화면을 끊거나 세션을 가로챌 수 있다.
   - 인증 전 수신은 4KB·5초로 제한하고 기기 이름 등 평문 정보를 노출하지 않으며, 양측 HMAC 검증과(페어링 시) 맥 승인까지 끝난 뒤에만 활성 세션과 키를 교체한다.

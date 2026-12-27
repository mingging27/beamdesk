# BeamDesk 실기 테스트 계획 (TESTPLAN)

> **원칙**
> - 실기(MacBook Air + iPad Air 4세대)로 직접 실행하지 않은 항목은 모두 **`미확인`** 으로 유지한다.
> - v1.0(1~7단계)은 아래 **"한 번에 하는 실기 테스트"** 로 확인한다. 그 뒤의 표는 이상한 점이 있을 때 찾아보는 세부 항목이다.
> - 스타듀밸리 입력 확인(`BeamInputProbe`)은 **8단계(v2.0) 시작 직전**에 별도로 수행한다.

---

## 한 번에 하는 실기 테스트 (약 20분)

**준비.** `./Scripts/check_all.sh --full` 통과 → 맥 앱 빌드·실행 → Xcode에서 iPad 앱 설치 → QR 페어링 ([설치와 사용 안내](docs/setup-guide.md) 1, 2번).
도구 막대의 막대그래프 버튼으로 HUD(화면 왼쪽 위 숫자)를 켜 두고, 표시된 곳에서 스크린샷만 찍으면 된다. 이상한 점은 번호와 함께 한 줄씩 적는다.

### A. 집 Wi-Fi (8분)

| | 해 볼 것 | 이렇게 되면 합격 |
|---|---|---|
| A1 | VS Code에서 탭·파일을 20번쯤 눌러 봄 → **스크린샷** | 누르자마자 바뀜. HUD `클릭→표시` p95가 200ms 이하 |
| A2 | 에디터 위, 터미널 위에서 각각 두 손가락으로 스크롤하고 튕겨 봄 | 손가락 아래에 있는 창이 그대로 따라오고, 튕기면 이어서 흐르다 멈춤. 흐르는 중에 터치하면 멈추기만 하고 클릭되지 않음 |
| A3 | 빠르게 스크롤하다 멈춤 | 0.5초 안에 작은 글자와 한글 주석이 선명해짐 |
| A4 | 손가락으로 끌어 코드 선택. 트랙패드 모드로 바꿔 톡 친 뒤 바로 끌기 | 처음 닿은 글자부터 정확히 선택됨 |
| A5 | 화면 키보드로 `안녕하세요 한글 주석` 입력, 중간에 다른 줄을 눌러 이어서 입력 | 자모가 풀리거나 마지막 글자가 빠지지 않음 |
| A6 | 맥에서 아무 글이나 복사해 둠 → 연필 버튼으로 프롬프트 입력창 → 세 줄 이상 한글 → **[넣기]** → 다른 글로 **[넣고 Enter]** → 3초 뒤 맥에서 `⌘V` | 줄바꿈까지 그대로 들어가고, Enter는 끝에 한 번만 눌림. `⌘V`에는 원래 복사해 둔 글이 나옴 |
| A7 | iPad 홈으로 나갔다가 10초 뒤 돌아옴 | 1~2초 안에 살아 있는 화면이 나옴 |
| A8 | 10분쯤 계속 쓴 뒤 A1을 한 번 더 → **스크린샷** | 처음보다 느려지지 않음 |

### B. 폰 핫스팟 + Tailscale (8분, 집에서 iPad만 핫스팟에 붙여도 됨)

| | 해 볼 것 | 이렇게 되면 합격 |
|---|---|---|
| B1 | 접속한 채로 iPad Wi-Fi를 집 → 핫스팟으로 바꿈 | "다시 연결하는 중"이 잠깐 뜨고, iPad가 핫스팟에 붙은 뒤 3초 안에 화면이 살아남. HUD에 Tailscale 표시 |
| B2 | 10초 기다린 뒤 VS Code에서 20번쯤 눌러 봄 → **스크린샷** | `클릭→표시` p50 150ms, p95 250ms 이하. 처음 10초는 15fps이고 그 뒤 올라감 |
| B3 | 확대하지 않고 코드와 한글 주석 읽기 | 읽을 수 있고, 스크롤을 멈추면 0.5초 안에 선명해짐 |
| B4 | AI 에이전트 출력을 5분 흘려 두고 가끔 클릭·스크롤 | 클릭 반응이 점점 느려지지 않음 |
| B5 | 프롬프트 입력창으로 긴 글을 [넣고 Enter] | A6과 같음. 연결이 잠깐 끊겨도 쓴 글이 사라지지 않음 |
| B6 | iPad Wi-Fi를 다시 집으로 바꿈 | 3초 안에 다시 연결되고 HUD가 집 Wi-Fi로 바뀜 |

### C. 보안 (3분)

| | 해 볼 것 | 이렇게 되면 합격 |
|---|---|---|
| C1 | 맥 암호 앱에서 비밀번호 복사 | iPad 클립보드로 오지 않음 |
| C2 | 맥 메뉴 막대의 BeamDesk에서 [현재 연결 끊기] | iPad에 이유가 뜨고, 저절로 다시 접속하지 않음 |
| C3 | iPad 앱을 완전히 끄고 다시 열어 접속 | Touch ID를 물어봄 |

---

## 기준값 측정 (1단계 `BeamDesk-fix` vs RustDesk)

| ID | 항목 | 상태 | 방법 | 합격 기준 | 실패 시 의심할 단계 |
|---|---|---|---|---|---|
| B-1 | RustDesk vs 1단계 기준 지연 비교 | **미확인** | 같은 집 Wi-Fi에서 Mac과 iPad Air 4를 나란히 두고, VS Code에서 커서 이동·탭 전환·스크롤 클릭을 240fps 슬로모션으로 촬영(10회 이상). 손가락이 화면에 닿는 프레임부터 iPad 화면 변화 프레임까지 측정 | 기준값 기록 완료(수치 비교용). 1단계 측정 전에는 "지연 해결" 판정 금지 | 1단계 (`BeamDesk-fix`) |
| B-2 | HUD 측정값과 240fps 영상 측정값 일치 | **미확인** | 1단계(또는 v1.0) 앱에서 동일 동작을 240fps 슬로모션으로 촬영하며 화면 상단 HUD의 `클릭→표시` 값과 영상 실측값 비교 | HUD 측정값이 240fps 영상 실측값과 일관된 범위(±30ms 이내, 2단계 이후 손가락 닿는 시각 기준) | 1단계(`LatencyMetrics.swift`), 2단계(`RemoteFingers.swift`, `TouchTimestampResolver.swift`) |

### 지금까지 실기에서 잰 값 (`클릭→표시`)

| 날짜 | 버전 | 네트워크 | p50 | p95 | 횟수 | 비고 |
|---|---|---|---|---|---|---|
| 2026-12-24 | `050d81b` | 집 Wi-Fi | 173ms | 440ms | 129 | 표시 시각을 실제보다 늦게 재던 버전이라 조금 크게 나온 값 |
| 2026-12-24 | `050d81b` | 폰 핫스팟 + Tailscale | 147ms | 380ms | 200 | 위와 같음 |
| 2026-12-24 | `c1c7361` | 집 Wi-Fi | 92ms | 약 204ms | 322 | `.build/connection-log`에서 계산. 5초마다의 값을 합친 것이라 p95는 어림값 |

---

## 1단계: 단순화와 측정

| ID | 항목 | 상태 | 방법 | 합격 기준 | 실패 시 의심할 단계 |
|---|---|---|---|---|---|
| S1-1 | Apple Development 서명 및 권한 유지 | **확인됨** (2026-12-24, `install.sh`로 새로 빌드한 `c1c7361`이 권한을 다시 묻지 않고 화면·입력 동작) | 맥 앱을 실행해 화면 기록·손쉬운 사용 권한 부여 → 코드 수정 후 재빌드·재서명 → 앱 재실행 | 재빌드 후 macOS 시스템 설정에서 화면 기록·손쉬운 사용 권한이 초기화되지 않고 유지됨 | 1단계 (`Scripts/build_mac_app.sh`) |
| S1-2 | UDP 전용 스트리밍 및 UDP 차단 시 원인 표시 | **미확인** | ① 정상 집 Wi-Fi에서 접속해 UDP 확인 후 스트리밍 시작 확인 ② 호스트 UDP 포트(47920)를 임시 차단하거나 도달 불가 상태에서 접속 시도 | ① UDP 확인 완료 후에만 화면 표시 ② TCP 영상 폴백 없이 iPad 화면에 UDP 경로 실패 원인이 표시됨 | 1단계 (`TransportLayer.swift` `HostStreamGate`, `HostServer.swift`, `ClientConnection.swift`) |
| S1-3 | 집 Wi-Fi 접속 허용 토글 및 타 Wi-Fi 이동 시 자동 꺼짐 | **미확인** | ① 맥 호스트에서 "집 Wi-Fi 접속"을 끄고 Wi-Fi 사설 IP로 접속 시도 → 거절 확인 ② 집 Wi-Fi 켠 상태에서 맥을 폰 핫스팟 등 다른 공유기로 전환 | ① 집 Wi-Fi IP 접속 거절(Tailscale만 허용) ② 다른 Wi-Fi(라우터/게이트웨이 변경) 감지 시 "집 Wi-Fi 접속" 토글이 자동으로 꺼짐 | 1단계 (`HostBindPolicy.swift`, `WiFiSignatureReader.swift`, `DirectHostTransport.swift`) |
| S1-4 | 코딩 기본 화질 (iPad Air 4 맞춤 · 60fps · 12Mbps · 무음) | **미확인** | 기본 "코딩" 설정으로 연결해 HUD의 해상도·FPS·비트레이트 확인 및 VS Code 14px 코드·한글 주석 가독성 확인 | 맥 화면 비율 유지, 긴 변 ≤ 2360px(확대 없음), 최대 60fps, 상한 12Mbps, 오디오 꺼짐 | 1단계 (`StreamConfig.swift` `CodingResolutionCalculator`, `StreamLimits.swift`, `ScreenCaptureEngine.swift`) |
| S1-5 | 측정 HUD 항목 및 무변화 제외 규칙 | **미확인** | ① 화면이 변하는 클릭 10회 + 빈 바탕화면 등 화면이 변하지 않는 클릭 5회 수행 ② 네트워크 지연 시 미표시 클릭 대기 표시 확인 | ① 변하지 않은 클릭만 1.5초 후 `무변화제외`로 집계 ② 캡처됐으나 늦게 표시되는 클릭은 제외되지 않고 `미표시 클릭 대기`에 실시간 표시 | 1단계 (`LatencyMetrics.swift`), 2단계(TCP/UDP 순서 역전 보정) |
| S1-6 | iPad Metal 런타임 셰이더 컴파일 및 60Hz 렌더링 | **미확인** | iPad Air 4 실기에서 `BeamClient` 실행 후 연결해 화면 출력 확인 | `Shaders.metal` 런타임 컴파일 성공, 색 왜곡/깜빡임 없이 60Hz 정상 렌더링 | 1단계 (`MetalVideoView.swift`, `Shaders.metal`), 2단계 (`MetalRendererError`) |

---

## 2단계: 영상이 쌓이지 않게 하기 (핵심)

| ID | 항목 | 상태 | 방법 | 합격 기준 | 실패 시 의심할 단계 |
|---|---|---|---|---|---|
| S2-1 | 집 Wi-Fi 10분 연속 사용 시 지연 비누적 | **미확인** | 집 Wi-Fi에서 10분간 VS Code 스크롤·타이핑·터미널 연속 출력을 유지하며 HUD의 `클릭→표시 p95` 및 `전송중 프레임 수` 관찰 | 10분 동안 `클릭→표시 p95 ≤ 200ms`, 시간이 지나도 지연이 누적되지 않고 `전송중 프레임 수`가 한도(`ceil(RTT/프레임간격)+2`) 이내 유지 | 2단계 (`InFlightFrameController.swift`, `LinkEstimator.swift`, `ScreenCaptureEngine.swift`, `HostStreamPipeline.swift`) |
| S2-2 | 연결 해제 후 재접속 시 전송 멈춤 없음 | **미확인** | 1분 이상 스트리밍(수천 프레임 전송) → iPad에서 연결 해제 → 즉시 재접속을 3회 반복 | 재접속 직후 `전송중 프레임 수`가 0에서 시작하며, 전송이 멈추지 않고 즉시 화면 갱신 | 2단계 (`VideoEncoder.swift`, `InFlightFrameController.swift`, `ClientAckAccumulator.swift`, `ClientStreamReceiver.swift`) |
| S2-3 | 빠른 움직임 후 화면 정지 시 마지막 장면 전송 | **미확인** | VS Code에서 빠르게 스크롤하거나 창을 드래그하다가 손을 떼어 화면을 완전히 멈춤 (10회 반복) | 맥 화면과 iPad 화면의 마지막 정지 장면이 완전히 일치하며, 대기 칸에 덮어씌워진 최종 프레임이 누락되지 않음 | 2단계 (`ScreenCaptureEngine.swift` `pendingSlot` & `drainPendingSlotIfReady`) |
| S2-4 | 일시적 UDP 회신 끊김 후 저빈도 키프레임 회복 | **미확인** | 스트리밍 중 iPad Wi-Fi를 3~5초간 일시 차단/약신호 구간 통과 후 복구(또는 네트워크 전환 전 간이 패킷 끊김 상황) | 회신 끊김 동안 프레임이 무한 누적되지 않고 저빈도 키프레임으로 회복을 탐지, 경로 복구 시 정상 스트리밍 재개 | 2단계 (`InFlightFrameController.swift` `shouldSendRecoveryKeyframe`, `ScreenCaptureEngine.swift` `sendRecoveryKeyframe`) |
| S2-5 | 멈췄다 몰려온 프레임 처리 · 디코딩 오류 복구 및 최신 프레임 그리기 | **미확인** | 고변화 화면(터미널 연속 출력·빠른 스크롤)에서 iPad 화면이 밀리지 않고 최신 상태를 유지하는지 확인, 간헐적 손실 시 화면 깨짐이 키프레임 요청으로 복구되는지 확인 | 화면 밀림·오래된 프레임 순차 재생 현상 없음, 디코딩 오류 발생 시 키프레임 요청으로 화면 복구 | 2단계 (`VideoDecoder.swift`, `DecodeQueueGate.swift`, `ClientStreamReceiver.swift`, `CoalescingDrawGate.swift`, `MetalVideoView.swift`) |
| S2-6 | 손가락 터치 시각(`UITouch.timestamp`) 기준 측정 확인 | **미확인** | 2단계 앱(아직 더블탭 대기 제거 전)에서 싱글탭 10회 수행 후 HUD `클릭→표시`와 240fps 슬로모션 비교 | 싱글탭에 더블탭 판정 대기(~250~350ms)가 포함된 실제 체감 지연이 HUD에 그대로 반영됨 (4단계에서 더블탭 대기 제거 후 감소 확인 예정) | 2단계 (`RemoteFingers.swift`, `RemoteMouse.swift`, `TouchTimestampResolver.swift`) |
| S2-7 | TCP 캡처 결과가 UDP 화면보다 늦게 와도 미표시 대기 잔류 없음 | **미확인** | 연속 클릭(1초에 3~5회 빠르게 클릭)을 20회 이상 수행한 뒤 손을 떼고 HUD의 `미표시 클릭 대기` 확인 | 마지막 화면 표시 직후 `미표시 클릭 대기`가 `0ms (0건)`으로 깨끗이 복귀 | 2단계 (`LatencyMetrics.swift` `presentedHistory` & `resolvedInputIDs`) |
| S2-8 | Metal 렌더러 초기화 실패 시 원인 표시 | **미확인** | 정상 기기에서는 발생하지 않아야 하며, 테스트 빌드에서 셰이더 로드 실패를 유도하거나 시뮬레이터/미지원 환경 확인 | 검은 화면으로 멈추지 않고 `화면 렌더러(Metal) 초기화 실패` 오버레이와 구체적 오류 원인 표시 | 2단계 (`MetalVideoView.swift` `MetalRendererError`, `RemoteSessionView.swift`) |
| S2.1-1 | 접속 중 설정 변경 시 화면 끊김 없음 | **미확인** | 집 Wi-Fi에서 10초 이상 스트리밍(600프레임 이상) → iPad 화질/설정 메뉴에서 FPS 또는 해상도 변경 | 설정 변경 직후 새 프레임이 버려지지 않고 즉시 표시되며, 이전 설정 프레임의 늦은 회신이 새 전송을 막지 않음 | 2.1단계 (`VideoEncoder.swift`, `MonotonicFrameSequence.swift`, `HostStreamPipeline.swift`) |
| S2.1-2 | 5초 이상 정지 후 조작 재개 시 오판 없음 | **미확인** | 화면을 5초 이상 완전히 정지시킨 뒤 빠르게 스크롤 시작 | 첫 회신이 수백 ms 늦어도 불필요한 회신 끊김 경고/키프레임 폭주 없이 정상 전송 | 2.1단계 (`InFlightFrameController.swift` `shouldSendRecoveryKeyframe`) |
| S2.1-3 | 0.1초 누적 회신 재전송 및 바이트 한도 안정성 | **미확인** | 대역폭 제한/약신호 환경에서 연속 스크롤·정지 반복 | 전송 중 바이트가 과도하게 쌓이지 않으며, 마지막 회신 유실 시에도 1초를 기다리지 않고 즉시 회복 | 2.1단계 (`InFlightFrameController.swift`, `LinkEstimator.swift`, `ClientStreamReceiver.swift` 0.1초 ACK 재전송) |

---

## 3단계: 손실 복구와 화질 조절

| ID | 항목 | 상태 | 방법 | 합격 기준 | 실패 시 의심할 단계 |
|---|---|---|---|---|---|
| S3-1 | 마지막 프레임 손실 후 정지 화면 1초 내 복구 | **미확인** | 약신호/간헐적 손실 구간에서 VS Code 텍스트 입력·스크롤 직후 화면을 멈추고 맥과 iPad 화면 비교 | 마지막 변화가 누락된 채 멈춰 있지 않고 1초 안에 최신 화면과 일치(빠진 조각을 다시 받고, 안 되면 키프레임) | 3단계 (`LatestFrameAnnouncer.swift`, `FrameReassembler.swift`, `SentFrameStore.swift`, `ScreenCaptureEngine.swift` `requestKeyframe`) |
| S3-2 | 느린 망(5Mbps 이하)에서 큰 키프레임(150KB~300KB) 완성 | **미확인** | 핫스팟/저대역폭 상태에서 고밀도 VS Code 화면으로 전환하거나 수동 키프레임 요청 실행 | 조립 0.12초 제한이나 64패킷 재전송 창에 막혀 화면이 멈추지 않고 키프레임이 안정적으로 완성·표시됨 | 3단계 (`FrameReassembler.swift` 마지막 조각 무응답 기준, `E2EECrypto.swift` `ReplayWindow` 2048, `VideoShardPacket.swift`, `PacketPacer.swift`) |
| S3-3 | 참조 손실·디코딩 오류 후 깨진 화면(초록/모자이크) 방지 | **미확인** | 패킷 손실이 발생하는 이동/핫스팟 환경에서 화면 전환 반복 | 참조 프레임을 잃거나 디코딩 오류가 나면 복구될 때까지 깨진 P-프레임을 그리지 않고 직전 정상 화면을 유지한 뒤 깔끔하게 복구 | 3단계 (`FrameReassembler.swift` `needsKeyframe`, `DecodeQueueGate.swift`, `ClientStreamReceiver.swift`, `VideoDecoder.swift`) |
| S3-4 | 코딩 화질 조절 순서(FPS→비트레이트→해상도) 및 1920 하한 | **미확인** | 대역폭이 좁아지는 핫스팟/원거리 Wi-Fi에서 장시간 VS Code 작업 중 HUD의 FPS·비트레이트·해상도 변화 관찰 | 혼잡 시 FPS(최저 15)가 먼저 낮아지고, 그다음 비트레이트, 마지막으로 해상도가 내려가되 긴 변이 1920px 아래로 내려가지 않음(14px 코드·한글 주석 가독성 유지) | 3단계 (`CodingQualityController.swift`, `StreamLimits.swift`, `HostStreamPipeline.swift`, `ScreenCaptureEngine.swift`) |
| S3-5 | 정지 화면 0.5초 내 선명화 및 새 입력 우선 처리 | **미확인** | 핫스팟/저비트레이트에서 VS Code를 빠르게 스크롤하다가 멈춤 → 0.5초 내 글자 선명도 확인. 멈춘 직후(0.2~0.3초 사이) 바로 클릭·타이핑 입력 시 반응 지연 확인 | 멈춤 후 0.5초 안에 작은 14px 글자·한글 주석이 선명해지며, 선명화 도중 새 입력이 들어와도 클릭/타이핑 반응이 밀리지 않음 | 3단계 (`StaticScreenSharpener.swift`, `VideoEncoder.swift` `rateBudget: .sharpening`, `ScreenCaptureEngine.swift` `emitSharpeningPass`) |
| S3-6 | 멈춤 뒤 몰림(핫스팟 초기 구간) 비혼잡 판정 및 회복 | **미확인** | 폰 핫스팟 + Tailscale 초기 10초(0.3~1.4초 멈춤 후 몰림 발생 구간)를 지나 30초 이상 유지하며 HUD 화질 변화 관찰 | 초기 멈춤-몰림 구간 때문에 최저 화질로 추락하거나 재연결되지 않고, 멈춤 해제 직후 최신 화면이 빠르게 표시되며 안정화 후 30초 내 화질 회복 | 3단계 (`LinkEstimator.swift`, `InFlightFrameController.swift`, `CodingQualityController.swift`) |
| S3.1-1 | 키프레임 전송 중 순서 보장 및 10초 연속 스크롤 멈춤 없음 | **미확인** | 집 Wi-Fi에서 고밀도 VS Code 화면을 10초 이상 연속 스크롤하면서 수동 키프레임 요청을 2~3회 실행 | P-프레임이 키프레임을 앞질러 화면이 멈추는 현상 없이 0.3초 이상 멈춤 0회 유지 | 3.1단계 (`OrderedVideoSendQueue.swift`, `HostStreamPipeline.swift`, `ScreenCaptureEngine.swift`) |
| S3.1-2 | 30초 타이핑(저전송량) 중 화질 저하 없음 | **미확인** | 집 Wi-Fi/핫스팟에서 30초간 천천히 코딩 타이핑(화면 변화 작음)을 하며 HUD의 FPS·비트레이트·해상도 확인 | 저전송량 타이핑을 혼잡으로 오판해 화질이 내려가지 않고 설정값(60fps/12Mbps/2360px) 유지 | 3.1단계 (`CodingQualityController.swift`, `LinkEstimator.swift`) |
| S3.1-3 | 화질 저하 후 설정/해상도 재시작 시 현재 조절값 유지 | **미확인** | 화질이 낮아진 상태에서 디스플레이/해상도 전환 또는 연속 설정 변경 수행 | 재시작 시 원래 기본값으로 튀어 오르지 않고 현재 조절기의 FPS/비트레이트가 유지되며, 사용자가 설정을 바꾸면 인코더와 조절기가 일치 | 3.1단계 (`CodingQualityController.swift`, `PipelineRestartCoalescer.swift`, `HostServer.swift`) |
| S3.1-4 | 키 뗌 등 무변화 입력 뒤 선명화 재개 및 커서 깜빡임 무시 | **미확인** | 저비트레이트에서 스크롤 정지 후 0.25초 시점에 화면 변화 없는 키 뗌 발생 → 선명화 완료 확인. 선명화 완료 후 깜빡이는 텍스트 커서만 있는 상태에서 10초 관찰 | 무변화 입력 뒤 0.2초 유예 후 선명화가 완료되어 흐린 화면이 남지 않으며, 커서 깜빡임만으로 불필요한 선명화가 반복되지 않음 | 3.1단계 (`StaticScreenSharpener.swift`, `ScreenCaptureEngine.swift`) |

---

## 4단계: 조작감

| ID | 항목 | 상태 | 방법 | 합격 기준 | 실패 시 의심할 단계 |
|---|---|---|---|---|---|
| S4-1 | 즉시 싱글탭 클릭 및 통합 더블/트리플클릭 | **미확인** | 직접 터치·가상 트랙패드·외장 마우스/트랙패드 각각에서 싱글탭, 빠른 더블탭(단어 선택), 빠른 트리플탭(줄 선택) 수행 및 HUD `클릭→표시` 확인 | 첫 탭이 더블탭 대기(~300ms) 없이 즉시 클릭으로 전달되고, 0.32초 이내 근거리 재탭 시 `clickCount 2/3`으로 단어/줄 선택 정상 동작 | 4단계 (`MultiClickResolver.swift`, `RemoteFingers.swift`, `RemoteMouse.swift`) |
| S4-2 | 로컬 핀치 줌 & 2손가락 화면 이동 즉시 반응 | **미확인** | iPad 설정에서 "두 손가락을 벌려 화면 확대"를 켠 뒤, VS Code 화면을 두 손가락으로 확대(1x~4x)·이동·축소 반복 (네트워크 지연 중에도 확인) | 네트워크 왕복을 기다리지 않고 iPad GPU에서 즉시 부드럽게 확대/이동되며, 확대 상태에서도 클릭·드래그 좌표가 정확히 매핑됨 | 4단계 (`RemoteFingers.swift`, `MetalVideoView.swift`) |
| S4-3 | 드래그 시작점 정확성 및 순서 보장 | **미확인** | VS Code 코드 줄의 특정 글자 위에서 손가락/트랙패드로 드래그해 텍스트 선택 10회 반복 | 드래그 시작점이 손가락이 처음 닿은 글자에서 밀리지 않으며, 누름·이동·뗌 순서가 꼬이지 않고 정확히 선택됨 | 4단계 (`DragStartAnchor.swift`, `InputSender.swift`, `ClientConnection.swift`, `RemoteFingers.swift`) |
| S4-4 | 연결 끊김·백그라운드 전환 시 눌린 버튼/키 해제 | **미확인** | ① 드래그 중 또는 키를 누른 상태에서 iPad 홈 화면으로 나가기(백그라운드) ② 키를 누른 채 강제 연결 해제 | 맥에서 마우스 버튼이나 키가 눌린 채 남지 않고 즉시 해제되며, 키 반복도 즉시 멈춤 | 4단계 (`PressedInputTracker.swift`, `MacKeyRepeatController.swift`, `InputInjector.swift`, `HostServer.swift`, `ClientSession.swift`) |
| S4-5 | iPad 화면 키보드 한글 입력 자모 분리 방지 | **미확인** | iPad 화면 키보드(두벌식)로 VS Code/터미널에 `"안녕하세요 한글 주석 테스트"` 및 Enter·Backspace 입력 | 자모 분리(`ㅇㅏㄴㄴㅕㅇ`)나 마지막 글자 누락 없이 정상 조합되어 입력되고 Enter 전 마지막 음절도 누락 없음 | 4단계 (`SoftKeyboardIMEProcessor.swift`, `RemoteSoftKeyboard.swift`) |
| S4-6 | 외장 키보드 키 반복 및 0.3초 무신호 자동 정지 | **미확인** | 외장 키보드에서 방향키(←/→/↑/↓), Backspace, 일반 글자를 2초간 누르고 있다가 뗌. 입력 중 의도적으로 연결/포커스 전환(`pressesCancelled`) 유도 | macOS와 유사하게 0.4초 후 부드럽게 반복되며, 키를 떼거나 취소/끊김 시 0.3초 이내 반복이 즉시 멈추고 키가 풀림 | 4단계 (`MacKeyRepeatController.swift`, `InputInjector.swift`, `RemoteHardwareKeyboard.swift`) |
| S4-7 | 코딩 단축키 전달 및 특수키 바 버튼 동작 | **미확인** | 외장 키보드로 `⌘P, ⌘⇧P, ⌘S, ⌘W, ⌘F, ⌘⇧F, ⌘/, ⌘D, ⌘B, ⌘Z, ⌘⇧Z, ⌃\`, ⌥방향키, ⌘방향키, Esc, Tab, ⇧Tab` 실행 및 특수키 바 버튼(`한/영`, `Spotlight` 포함) 동작 확인 | iPadOS 우선권 허용 단축키가 맥 VS Code에 전달되며, iPadOS가 가로채는 `⌃Space`·`Spotlight`(⌘Space)·`⌘W`(멀티윈도우 상황 등)는 특수키 바 버튼으로 확실히 실행됨 | 4단계 (`CodingShortcutCatalog.swift`, `RemoteHardwareKeyboard.swift`, `RemoteSessionView.swift`) |
| S4-8 | 외장 키보드 한/영 전환 | **① 확인됨** (2026-12-24, K380, 집 Wi-Fi), 나머지 미확인 | VS Code에서 ① Caps Lock ② 한/영 키(K380은 오른쪽 ⌘) ③ 오른쪽 ⌘ 톡 치기로 각각 다섯 번씩 바꾸며, 누르자마자 `한글`과 `abc`를 번갈아 빠르게 입력. 이어서 오른쪽 `⌘C`, `⌘V` | 누를 때마다 정확히 한 번 바뀌고 바꾼 직후 첫 글자부터 맞는 언어로 들어감. 대문자로 고정되지 않음. 오른쪽 ⌘를 단축키로 쓸 때는 바뀌지 않음 | `RemoteHardwareKeyboard.swift`, `KeyCodeMap.swift`, `LoneKeyTap.swift`, `SystemHotKey.swift`, `InputInjector.swift` |
| S4-9 | 외장 마우스 | **미확인** (버튼 판정은 자동 테스트 통과) | VS Code에서 ① 버튼을 누른 채 떼지 않고 커서가 옮겨지는지 보기 ② 누른 채 끌어 글자 선택, 두 번 클릭한 채 끌어 단어 선택 ③ 오른쪽 클릭, 가운데 버튼으로 탭 닫기 ④ `⌘`를 누른 채 클릭(정의로 이동)한 뒤 `⌘`를 떼고 클릭 ⑤ 0.5초 넘게 누르고 있기 ⑥ Finder에서 폴더 두 번 클릭 | 떼기 전에 눌리는 순간 바로 반응함. 끌기는 누른 글자부터 선택됨. `⌘`를 뗀 뒤의 클릭은 보통 클릭임. 오래 눌러도 오른쪽 클릭이 되지 않음. 폴더가 열림 | `RemoteMouse.swift`, `MouseButtons.swift`, `InputInjector.swift` |
| S4-10 | 게임이 클릭을 놓치지 않음 | **미확인** (간격은 자동 테스트 통과) | 스듀에서 도구 휘두르기와 낚시를 마우스로, 손가락 탭으로 각각 열 번 | 누른 횟수만큼 모두 들어감 | `InputInjector.swift` |
| S4-11 | 닫힌 창 뒤에 있는 것이 눌리지 않음 | **미확인** (규칙은 자동 테스트 통과) | 바탕화면의 파일 위에 Finder 창을 띄우고, 빨간 닫기 버튼이 파일 위에 오게 한 뒤 닫기 버튼을 빠르게 두 번 누름. 이어서 창이 닫히지 않는 곳(VS Code, 스듀)에서 빠르게 연달아 누름 | 창만 닫히고 파일은 선택되지 않음. 창이 그대로 있는 곳에서는 누른 횟수만큼 모두 들어감 | `ClosedWindowFilter.swift`, `SystemWindows.swift` |
| S4.1-1 | 연속 60fps 저지연 인코딩 및 동적 해상도/비트레이트 전환 무교착 | **미확인** | 60fps 스크롤 중 iPad 설정에서 해상도/FPS/비트레이트를 수차례 연속 변경하고 연결 해제·재접속 반복 | 인코더 교착·화면 멈춤 없이 매 전환 후 1초 이내 새 화면 표시, 정지 시 HUD `전송중` 0장 복귀, 인코딩 시간 p50 ≤ 17ms | 4.1단계 (`VideoEncoder.swift`, `ScreenCaptureEngine.swift`, `PipelineRestartCoalescer.swift`) |
| S4.1-2 | 한글 입력 도중 클릭/방향키/단축키 전환 시 Backspace 미전송 | **미확인** | iPad 화면 키보드로 `"하"` 입력 직후 조합을 끝내지 않고 다른 줄을 클릭한 뒤 `"ㄴ"` 입력 (방향키·단축키 전환도 동일 확인) | 클릭 전 `"하"`가 정상 확정되고, 클릭 후 `"ㄴ"` 입력 시 엉뚱한 위치에 Backspace가 전송되지 않음 | 4.1단계 (`SoftKeyboardIMEProcessor.swift`, `RemoteSoftKeyboard.swift`, `RemoteInputView.swift`) |
| S4.1-3 | 외장 키보드 단축키 중복 미전송 및 Caps Lock 무영향 | **미확인** | 외장 키보드에서 Caps Lock 켠 상태/끈 상태 모두에서 `⌘P`, `⌘S`, `⌘Z`를 짧게 누르기 및 길게 누르기 | `pressesBegan`과 `UIKeyCommand` 중복 전송 없이 1회만 실행되며, 누르고 있는 동안 단축키가 중복 발동하지 않음 | 4.1단계 (`KeyboardShortcutDeduplicator.swift`, `RemoteHardwareKeyboard.swift`) |
| S4.1-4 | 커서 깜빡임 중 정지 화면 선명화 1회 완료 | **미확인** | VS Code에 텍스트 커서가 깜빡이는 상태에서 스크롤을 멈추고 1분간 HUD 비트레이트/데이터량 관찰 | 스크롤 정지 후 0.5초 내 1회만 선명화되고, 이후 커서 깜빡임 때문에 선명화가 반복 재실행되지 않음 | 4.1단계 (`StaticScreenSharpener.swift`, `ScreenCaptureEngine.swift`) |

---

## 5단계: 개인용 보안 및 정리

| ID | 항목 | 상태 | 방법 | 합격 기준 | 실패 시 의심할 단계 |
|---|---|---|---|---|---|
| S5-1 | 256비트 1회용 2분 QR 페어링 · 맥 승인 · 등록 해제 | **미확인** | ① 맥 대시보드에서 [페어링] 버튼 클릭 → 2분 카운트다운 QR 표시 확인 ② iPad로 스캔 → 맥 승인 창과 iPad에 같은 숫자 6자리가 보이는지, Enter 키로는 승인되지 않는지 확인 → [승인] → QR 즉시 숨김 및 Keychain 저장 확인 ③ [등록 해제] 클릭 후 iPad 재접속 시도 | ① 2분 초과·재사용 QR 모두 거절 ② 승인 후 256비트 영구 키가 양쪽 Keychain에 저장되고 기존 등록 기기 키는 폐기됨 ③ 등록 해제된 iPad 재접속 즉시 거절 | 5단계 (`PairingSessionManager.swift`, `HostAuthCoordinator.swift`, `HostKeychainStore.swift`, `KeychainStore.swift`) |
| S5-2 | iPad Touch ID / 암호 보호 및 10분 경과 재확인 | **미확인** | ① iPad 앱 완전 종료 후 재실행해 맥북 접속 ② 연결 중 Wi-Fi를 잠깐 껐다 켜 자동 재연결 유도 ③ 앱을 백그라운드에 10분 이상 둔 뒤 복귀해 접속 | ① 최초 실행 시 Touch ID/암호 확인 요구 ② 짧은 끊김 뒤 자동 재연결에는 묻지 않음 ③ 10분 이상 이탈 후 복귀 시 Touch ID/암호 재확인 요구 | 5단계 (`UnlockAndIdlePolicy.swift` `BiometricUnlockPolicy`, `ClientSecureSession.swift`, `KeychainStore.swift`, `ClientConnection.swift`) |
| S5-3 | 클립보드 프라이버시 (iPad 수동 전송 · 맥 비밀번호 관리자 제외) | **미확인** | ① iPad에서 문장을 복사만 하고 버튼을 누르지 않음 → 맥 클립보드 미변경 확인 → 상단 클립보드 버튼 클릭 시에만 맥에 반영 확인 ② 맥 1Password/Apple 암호 앱에서 비밀번호 복사 → iPad 클립보드 미전송 확인 | ① iPad → 맥은 버튼 클릭 시에만 전송 ② 맥의 Concealed/Transient 항목은 iPad로 전송되지 않음 | 5단계 (`ClipboardPrivacy.swift`, `ClipboardMonitor.swift`, `ClientClipboardSync.swift`) |
| S5-4 | 메뉴 막대 접속 표시 · 즉시 끊기 · 30분 무입력 자동 종료 | **미확인** | ① 접속 중 맥 메뉴 막대 "접속 중" 표시 및 클릭 후 [현재 연결 끊기] 동작 확인 ② 설정에서 무입력 종료 시간을 10분 등으로 설정해 무입력 시 자동 종료 및 끄기 동작 확인 | ① 메뉴 막대에 접속 상태가 즉시 표시되고 1클릭으로 종료됨 ② 설정 시간 동안 입력이 없으면 자동 연결 종료 | 5단계 (`BeamHostApp.swift`, `MenuBarStatusView.swift`, `UnlockAndIdlePolicy.swift` `IdleDisconnectTracker`, `HostServer.swift`) |
| S5-5 | 다른 Wi-Fi 가짜 호스트 인증 실패 시 저장 키 유지 | **미확인** | 타 Wi-Fi(동일 사설 IP 대역)에서 집 Wi-Fi 먼저 시도 실패 또는 오응답 유도 후 Tailscale로 전환해 진짜 맥 접속 확인 | 인증 실패 시 저장된 Keychain 키가 삭제되지 않고 다음 경로(Tailscale)로 넘어가 진짜 맥에 정상 접속됨 | 5단계 (`ClientSecureSession.swift`, `ClientConnection.swift`) |
| S5-6 | macOS 잠금 화면 원격 해제 불가 확인 (기능 미구현 사유) | **불가 확인됨 (기능 제외)** | macOS 14+ 사용자 공간 `ScreenCaptureKit`은 잠금 화면(`loginwindow`) 캡처 불가, `CGEvent`는 잠금 화면 암호창의 `EnableSecureEventInput`에 의해 차단됨 | 요구사항(8.13)에 따라 "접속 종료 5분 뒤 맥 화면 잠금" 기능은 구현하지 않음(원격 재접속 불가 위험 방지) | 5단계 설계 결정 |
| S5-7 | 맥 앱 종료 시 입력 해제 및 서버 정리 완료 확인 (S5) | **미확인** | iPad 연결 상태에서 마우스/키를 누른 채 ① 메뉴 막대 [BeamDesk 종료], ② `⌘Q`, ③ 로그아웃을 각각 수행 | 눌린 키·버튼이 맥에 남지 않고 서버 정리(최대 2초)를 마친 뒤 정상 종료됨 | 5.3단계 (`BeamHostApp.swift`, `HostViewModel.swift`, `MenuBarStatusView.swift`, `ConnectionGuards.swift`) |
| S5-8 | Keychain 업데이트 우선 저장 및 재페어링 유지 확인 (S6) | **미확인** | 기존 등록 상태에서 iPad를 다시 QR 페어링 → 맥·iPad 양쪽 앱을 완전 종료 후 재실행해 자동 등록 상태 확인 | `SecItemUpdate`로 기존 항목이 덮어씌워지며 앱 재실행 후에도 등록이 풀리지 않음 (실패 시 OSStatus 오류 코드 배너 표시, 키 내용 미노출) | 5.3단계 (`HostKeychainStore.swift`, `KeychainStore.swift`, `KeychainUpsertPolicy.swift`) |
| S5-9 | 권한 허용 시 대시보드 권한 배너 즉시 갱신 확인 | **미확인** | 손쉬운 사용 또는 화면 기록 권한이 꺼진 상태에서 맥 대시보드를 연 채 시스템 설정에서 권한 허용 | 앱 재시작 없이 2초 이내 권한 안내 배너가 자동으로 갱신·사라짐 | 5.3단계 (`HostViewModel.swift`, `PermissionManager.swift`) |
| S5-10 | Metal GPU 텍스처 수명 유지 (깜빡임/깨짐 없음) | **미확인** | iPad Air 4에서 60fps 연속 스크롤·고빈도 화면 전환을 5분 이상 유지하며 화면 깨짐·줄무늬·크래시 여부 확인 | `addCompletedHandler`로 GPU 완료 시까지 텍스처·버퍼가 유지되어 아티팩트·크래시 0건 | 5.3단계 (`MetalVideoView.swift`) |
| S5-11 | iPad HUD 분리 갱신 및 HUD 꺼짐 시 타이머 정지 확인 | **미확인** | ① 상단 HUD를 끈 상태와 켠 상태에서 1분간 동작 비교 ② HomeView 복귀 시 등록됨 배지 정상 표시 확인 | HUD를 켜면 HUD만 갱신되고 끄면 10Hz HUD 타이머가 멈춤, HomeView가 Keychain을 반복 조회하지 않으며 등록/삭제 시 배지가 정상 반영됨 | 5.3단계 (`ClientSession.swift` `ClientHUDState`, `RemoteSessionView.swift`, `HomeView.swift`, `ClientSettingsStore.swift`) |
| S5-12 | 빌드 버전(커밋/날짜) 표시 및 프로토콜 버전 불일치 안내 (B8) | **미확인** | ① 맥 설정·iPad 설정·HUD에서 `git 커밋 7자리`와 빌드 날짜가 일치하는지 확인 ② 구버전 앱과 접속 시도 시 안내 문구 확인 | ① 양쪽 설정·HUD에 실제 빌드 커밋과 날짜가 표시됨 ② 버전 불일치 시 조용히 무시되지 않고 양쪽에 `"맥과 iPad 앱 버전이 다릅니다. 둘 다 새로 설치하세요"` 표시 | 5.4단계 (`BeamBuildInfo.swift`, `WireProtocol.swift`, `DirectHostTransport.swift`, `DirectClientTransport.swift`, `StreamSettingsView.swift`, `ClientSettingsView.swift`, `RemoteSessionView.swift`) |
| S5-13 | 앱 전환 화면과 잠긴 화면에 맥 화면이 안 보임 | **미확인** | ① 접속한 채 앱 전환 화면(아래에서 쓸어 올려 멈춤)으로 나갔다가 다른 앱을 연 뒤 앱 전환 화면을 다시 봄 ② BeamDesk로 바로 돌아옴 ③ 10분 넘게 나가 있다가 돌아와 Touch ID를 취소 | ① BeamDesk 카드가 검은 바탕에 `BeamDesk`라고만 보임 ② 마지막 맥 화면이 바로 다시 보이고 계속 움직임 ③ 맥 화면이 비치지 않음 | `BeamClientApp.swift`(`AppSwitcherCover`), `RemoteSessionView.swift` |

---

## 6단계: 핫스팟과 재연결

| ID | 항목 | 상태 | 방법 | 합격 기준 | 실패 시 의심할 파일 |
|---|---|---|---|---|---|
| S6-0 | 3Mbps에서 정지 화면 선명화 한 장의 크기 | **맥에서 실측: 크기 기준은 못 지킴** (아래 설명). 선명도는 실기 확인 필요 | `swift run -c release BeamSelfCheck --sharpness`, 핫스팟 접속 직후(3Mbps 구간) 다른 파일로 전환 | 두 번째 선명화부터 한 장이 약 49KB(0.1초 분량의 1.3배)를 넘지 않고, 멈춘 뒤 0.5초 안에 14px 글자가 선명함 | `StaticScreenSharpener.swift`, `VideoEncoder.swift` |
| S6-1 | 네트워크가 바뀌면 3초 안에 재연결 | **미확인** (가짜 네트워크 테스트 통과) | 접속 중 집 Wi-Fi ↔ 핫스팟 전환, 비행기 모드 5초 | 마지막 화면을 유지한 채 다시 연결되고, 새 화면이 계속 움직임(멈춘 채 남지 않음) | `ClientLinkMachine.swift`, `ConnectRoutePlanner.swift`, `HostServer.swift` |
| S6-2 | 짧은 멈춤을 끊김으로 착각하지 않음 | **미확인** (가짜 네트워크 테스트 통과) | 핫스팟 접속 직후 10초 동안 HUD와 화면 관찰 | 0.3~1.4초 멈춰도 "다시 연결하는 중"이 뜨지 않음 | `ClientLinkMachine.swift`(`Limits`) |
| S6-3 | 백그라운드에서 전송이 멈추고 바로 돌아옴 | **미확인** (가짜 네트워크 테스트 통과) | 앱을 나갔다가 10초, 2분 뒤에 각각 돌아옴 | 나가 있는 동안 맥 HUD 전송량이 0에 가깝고, 돌아오면 2초 안에 새 화면 | `ClientPresence.swift`, `ClientConnection.swift` |
| S6-4 | 맥 주소가 바뀌거나 Tailscale을 나중에 켜도 접속됨 | **미확인** (가짜 네트워크 테스트 통과) | 맥 앱을 켠 뒤에 Tailscale을 켬. 맥을 잠자기했다 깨움 | 앱을 다시 켜지 않아도 5~10초 안에 접속됨 | `DirectHostTransport.swift`, `HostViewModel.swift`(`checkAddresses`) |
| S6-5 | 밖에서 화질이 15fps·3Mbps로 시작해 올라감 | **미확인** (자동 테스트 통과) | 핫스팟으로 접속해 1분 동안 HUD 관찰, 화질 선택(절약/표준/높음) 바꿔 보기 | 약 10초 뒤 표준 30fps·8Mbps까지 올라가고, 해상도는 집과 같음 | `RemoteQuality.swift`, `LinkSettling.swift`, `CodingQualityController.swift` |
| S6-6 | 화면 캡처가 죽으면 스스로 다시 켜짐 | **미확인** (가짜 캡처 테스트 통과) | 접속 중 맥 화면을 잠갔다 풀거나 디스플레이를 끔 | 몇 초 안에 화면이 돌아오고, 못 돌아오면 iPad에 이유가 표시됨 | `HostServer.swift`(`retryCapture`), `ScreenCaptureEngine.swift` |
| S6-7 | 손가락 위치 기준 스크롤과 관성 | **미확인** (계산은 자동 테스트 통과) | A2와 같음. 자연스러운 스크롤을 끄고도 확인 | 손가락 아래의 창이 움직이고, 느리게 움직여도 멈칫하지 않음 | `RemoteFingers.swift`, `RemoteMouse.swift`, `InputInjector.swift`, `Scrolling.swift` |
| S6-8 | 신호가 약한 핫스팟에서도 클릭이 몇 초씩 밀리지 않음 | **미확인** (가짜 네트워크 테스트 통과) | 핫스팟으로 접속해 마우스를 계속 움직이며 클릭, 타자. 나중에 `.build/connection-log`에서 `roundTrip`이 1초를 넘은 구간을 찾음 | 왕복이 커진 구간에서도 `inputDelivery` 중앙값이 1초 아래. 이동은 잠시 띄엄띄엄해도 됨 | `UplinkBacklog.swift`, `InputSender.swift` |

**S6-0 실측 (2026-12-24, MacBook Air, 코드로 가득 찬 화면에서 다른 파일로 전환).** dB는 글자 부분이 원본과 비슷한 정도로, 클수록 선명하다.

| 연결 | 전환 직후 | 고치기 전 (선명화 3장 뒤) | 지금 (선명화 뒤) | 지금 한 장의 크기 (보내는 시간) |
|---|---|---|---|---|
| 3Mbps 15fps | 28.9dB | 29.2dB | 33.6dB | 49 → 62 → 8KB (최대 0.17초) |
| 8Mbps 30fps | 29.2dB | 33.0dB | 35.7dB | 79 → 75 → 33KB (최대 0.08초) |
| 12Mbps 60fps | 27.6dB | 31.3dB | 34.8dB | 12 → 63 → 74 → 53KB (최대 0.05초) |

3Mbps에서 한 장을 49KB로 묶으면 인코더가 선명화를 거의 하지 않아 글자가 흐린 채로 남는다. 그래서 접속 직후 10초 동안만 해당하는 이 구간에서는 크기를 양보했다. 입력이 있으면 0.2초 동안 선명화를 미루는 규칙은 그대로다.

---

## 7단계: 프롬프트 입력창

| ID | 항목 | 상태 | 방법 | 합격 기준 | 실패 시 의심할 파일 |
|---|---|---|---|---|---|
| S7-1 | 여러 줄 한글이 그대로, 한 번에 들어감 | **미확인** (가짜 클립보드·앱 테스트 통과) | VS Code 편집기, 통합 터미널의 AI 에이전트, 브라우저 입력칸에 각각 [넣기] | 줄바꿈·따옴표·이모지까지 같고, 중간에 전송되지 않음 | `TextPaster.swift`, `PromptComposerView.swift` |
| S7-2 | [넣고 Enter]는 끝에 한 번만 | **미확인** (위와 같음) | 위 세 곳에 [넣고 Enter] | 다 들어간 뒤 Enter 한 번. 안 눌리는 앱이 있으면 앱 이름을 적음 | `TextPaster.swift`(⌘V 뒤 기다리는 시간) |
| S7-3 | 맥 클립보드 복원 | **미확인** (위와 같음) | 맥에서 이미지나 서식 있는 글을 복사해 두고 넣기 → 3초 뒤 붙여넣기 | 원래 것이 그대로 나옴. 그 사이 새로 복사한 것이 있으면 그것이 나옴 | `TextPaster.swift`, `PasteboardAccess.swift` |
| S7-4 | 실패해도 쓴 글이 남음 | **미확인** (자동 테스트 통과) | iPad를 비행기 모드로 바꾼 직후 [넣기], 앱을 끄고 다시 열기 | 이유가 표시되고 글이 남아 있음. 10초 안에 다시 연결되면 이어서 들어감(두 번 들어가지 않음) | `PromptDraft.swift`, `PromptComposer.swift` |
| S7-5 | 입력창이 열려 있을 때 키보드와 터치 | **미확인** | 창을 연 채 맥 화면을 눌러 커서를 옮기고 이어서 입력, `⌘Return`으로 보내고 `Esc`로 닫기 | 글자는 입력창에만 들어가고 터치는 맥으로 감. 창을 닫으면 외장 키보드가 다시 맥에 입력됨 | `RemoteInputView.swift`(`isKeyboardLent`) |

---

## 8단계 시작 직전 보류 항목

| ID | 항목 | 상태 | 방법 | 합격 기준 | 실패 시 의심할 단계 |
|---|---|---|---|---|---|
| P8-1 | 스타듀밸리 CGEvent 입력 수용 확인 (`BeamInputProbe`) | **미확인 (8단계 시작 직전 수행)** | 스타듀밸리를 **창 모드**와 **전체 화면** 각각에서 실행한 뒤 맥 터미널에서 `BeamInputProbe` 실행(손쉬운 사용 권한 부여 필요). W/A/S/D 1초 유지 및 마우스 클릭 반영 확인 후 `BeamInputProbe` 삭제 및 권한 해제 | 창 모드·전체 화면 모두에서 캐릭터가 1초간 끊김 없이 이동하고 클릭이 정상 반영됨. 실패 시 8단계 입력 방식 재설계 | 1단계 (`BeamInputProbe`) / 8단계 사전 조건 |

# BeamDesk — Apple Silicon ↔ iPad 초저지연 네이티브 원격 데스크톱

기존 RustDesk 등 크로스플랫폼 원격 앱에서 발생하는 **소프트웨어 인코딩 지연 · CPU 색변환 병목 · 크로스플랫폼 프레임워크 렌더링 지연 · 해외 공용 릴레이 경유 지연**을 제거하기 위해, macOS와 iPadOS의 하드웨어 미디어 엔진과 Metal GPU로 직접 구축한 네이티브 원격 데스크톱 시스템입니다.

---

## 핵심 아키텍처 (왜 렉이 없는가?)

| 구간 | 기존 범용 앱 (예: RustDesk) | BeamDesk (Apple 네이티브) |
|---|---|---|
| **Mac 화면 캡처** | CPU 복사 + BGRA→I420 색변환 | `ScreenCaptureKit` Zero-Copy GPU NV12 직접 캡처 |
| **Mac 인코딩** | VP8/VP9/AV1 소프트웨어 인코딩 중심 | Apple Silicon `VideoToolbox` **HEVC(H.265)** 하드웨어 인코더 (`RealTime`, `0 B-Frame`, `MaxFrameDelayCount=1`, `EnableLowLatencyRateControl`) |
| **전송 / 패킷 손실** | TCP 버퍼블로트 / 해외 공용 릴레이 | **UDP E2EE + 0ms XOR-FEC** (단일 패킷 손실 시 재전송 대기 없이 0ms 즉시 복구) + **ABR 자동 화질 조절** + UDP 차단 카페 Wi-Fi 시 **자동 TCP 폴백** |
| **iPad 디코딩/렌더링** | Flutter 캔버스 복사 및 컴포지터 지연 | `VideoToolbox` 하드웨어 디코더 → `IOSurface` Zero-Copy → **120Hz ProMotion Metal 셰이더(`Shaders.metal`)** 이벤트 드리븐 즉시 출력 |
| **오디오 동기화** | 버퍼 누적 시 소리 밀림 | 48kHz 스테레오 `AudioToolbox` **AAC-LC** (5ms IO 버퍼 + 85ms 드리프트 가드) |
| **보안** | 자체 프로토콜/공용 릴레이 | **X25519(PFS) + HKDF-SHA256 + AES-256-GCM 종단간 암호화(E2EE)**, 64-패킷 리플레이 방지, 5회 실패 점진적 잠금(1분→5분→15분), 256-bit Keychain 신뢰 기기 토큰 |

---

## 프로젝트 구성

```
BeamDesk/
├── Package.swift                  # BeamCore / BeamHost / BeamRelay / BeamVerify
├── Sources/
│   ├── BeamCore/                  # macOS·iPadOS 공용 프로토콜, E2EE, XOR-FEC, ABR, 키맵
│   ├── BeamHost/                  # macOS 네이티브 SwiftUI GUI 호스트 앱 (+ 메뉴바)
│   ├── BeamRelay/                 # Zero-Knowledge 인터넷 중계 & UDP 홀펀칭 서버 (Swift)
│   └── BeamVerify/                # 암호화·FEC·ABR·프로토콜 자동 검증 슈트
├── iPadClient/
│   ├── BeamClient.xcodeproj       # Xcode에서 바로 열어 iPad에 설치하는 네이티브 앱
│   └── BeamClient/                # SwiftUI + 120Hz Metal + VideoToolbox + AudioToolbox + 다중 입력
├── RelayDocker/relay.mjs          # 리눅스 VPS/Docker용 무의존성 릴레이 서버
├── Dockerfile.relay               # 1줄 Docker 배포용 파일
├── Scripts/
│   ├── build_mac_app.sh           # dist/BeamDesk Host.app 릴리즈 빌드 & 패키징 스크립트
│   └── run_relay.sh               # 로컬/서버 BeamRelay 실행 스크립트
└── dist/
    └── BeamDesk Host.app          # 바로 실행 가능한 macOS GUI 호스트 앱 번들
```

---

## 1단계: MacBook 호스트 실행 (GUI 앱)

1. Finder에서 `BeamDesk/dist/BeamDesk Host.app`을 더블클릭하거나 터미널에서 실행합니다:
   ```bash
   open "~/.gemini/antigravity/scratch/BeamDesk/dist/BeamDesk Host.app"
   ```
   *(필요 시 `Applications` 폴더로 복사해 두셔도 됩니다. 다시 빌드하려면 `./Scripts/build_mac_app.sh`를 실행하세요.)*
2. 앱 상단 주황색 배너의 **[설정 열기]** 버튼을 눌러 2가지 macOS 권한을 허용합니다:
   - **화면 기록 (Screen Recording)** — 화면 및 맥북 사운드 전송에 필수
   - **손쉬운 사용 (Accessibility)** — iPad 터치·트랙패드·키보드 원격 제어에 필수
   *(권한 허용 후 앱을 한 번 재실행하면 즉시 반영됩니다.)*
3. 우측 상단의 **[호스트 시작]** 버튼을 누르면 대시보드에 **QR 코드**와 **6자리 PIN**이 활성화됩니다.

---

## 2단계: iPad 네이티브 앱 설치 (Xcode · 무료 Apple ID 가능)

1. App Store에서 **Xcode**를 설치한 뒤 `iPadClient/BeamClient.xcodeproj`를 엽니다.
2. 좌측 프로젝트 트리에서 **BeamClient** 선택 → **Signing & Capabilities** 탭:
   - `Team`에 본인 Apple ID(무료 계정 가능) 선택
   - `Bundle Identifier`를 고유 값으로 변경 (예: `com.yourname.beamdesk`)
3. USB-C 케이블로 iPad를 연결하고 상단 기기 목록에서 본인 iPad를 선택한 뒤 **Run (`⌘R`)**을 누릅니다.
4. 최초 실행 시 iPad **설정 → 일반 → VPN 및 기기 관리**에서 본인 개발자 앱을 **신뢰**로 승인합니다.
5. iPad 앱에서 **[QR로 바로 연결]**을 눌러 맥북 화면의 QR 코드를 스캔하면 페어링이 완료됩니다.
   - 최초 1회 연결 시 맥북 화면에 승인 팝업이 뜨며, 승인 후에는 **256-bit 신뢰 기기 토큰**이 iPad Keychain에 저장되어 다음부터 PIN 재입력 없이 1탭으로 재연결됩니다.

---

## 3단계: 외부(카페 · LTE/5G) 인터넷 접속 설정 (2가지 중 선택)

### 방법 A (추천 · 가장 낮은 지연 & 포트 개방 0): 무료 Tailscale 연동
1. 맥북과 iPad에 각각 무료 **Tailscale** 앱을 설치하고 같은 계정으로 로그인합니다.
2. 맥북 `BeamDesk Host`의 **[새로고침]**을 누르면 Tailscale IP(`100.x.y.z`)가 자동 감지되어 QR 코드에 포함됩니다.
3. 공유기 포트포워딩 없이도 한국 통신사 LTE/5G ↔ 집 맥북 간 **P2P 직결 + 이중 암호화**로 초저지연 스트리밍됩니다.

### 방법 B: 자체 `BeamRelay` 인터넷 중계 + UDP 홀펀칭 서버
Tailscale을 쓰지 않고 독립적으로 운영하고 싶을 때 Oracle Cloud Free Tier / Fly.io 등 서울 리전 VPS에 1줄로 띄울 수 있습니다:

```bash
# Docker (Linux VPS)
docker build -f Dockerfile.relay -t beamrelay .
docker run -d --restart=always -p 47921:47921/tcp -p 47921:47921/udp beamrelay

# 또는 macOS에서 직접 실행
./Scripts/run_relay.sh 47921
```
- `BeamDesk Host` → **네트워크 · 보안** 탭에서 **BeamRelay 사용**을 켜고 VPS 주소를 입력하면 방 코드가 자동 생성되어 QR에 반영됩니다.
- 중계 서버를 거쳐도 모든 영상·소리·키보드·클립보드는 단말 간 **AES-256-GCM E2EE**로 암호화되어 서버는 내용을 전혀 볼 수 없으며, NAT가 허용하면 자동으로 **P2P UDP 홀펀칭**으로 승격됩니다.

---

## iPad 조작 가이드 (터치 · 트랙패드 · 매직 키보드)

### 직접 터치 모드
- **한 손가락 탭 / 더블 탭**: 좌클릭 / 더블클릭
- **한 손가락 길게 누르기** 또는 **두 손가락 탭**: 우클릭 (햅틱 피드백)
- **한 손가락 드래그**: 클릭 & 드래그 (창 이동 / 텍스트 선택)
- **두 손가락 드래그**: macOS 정밀 픽셀 스크롤 (확대 상태에서는 화면 팬 이동)
- **두 손가락 핀치**: Metal GPU 1x~4x 화면 확대/축소
- **세 손가락 스와이프 (좌/우/위)**: macOS 데스크톱 Space 전환 / Mission Control

### 가상 트랙패드 모드
- 상단 HUD에서 **[트랙패드]**로 전환하면 화면 전체가 맥북 대형 트랙패드로 동작합니다 (가속 커브 적용, 손가락이 커서를 가리지 않음).

### 외장 매직 키보드 & 마우스
- 별도 설정 없이 포인터 호버, 좌/우클릭, 드래그, 트랙패드 2손가락 스크롤, `⌘/⌥/⌃/⇧` 단축키, 화살표, `Esc`, `F1~F12`, **한/영 전환**을 네이티브로 지원합니다.
- 상단 HUD의 **`⌘` 아이콘**을 누르면 하단에 가상 특수키 바(`Esc`, `Tab`, `⌘`, `⌥`, `⌃`, `⇧`, `한/영`, `⌘C`, `⌘V`, `Spotlight`, `Mission`, 방향키)가 표시됩니다.

---

## 자동 검증 실행 방법

```bash
cd ~/.gemini/antigravity/scratch/BeamDesk
swift run BeamVerify
```

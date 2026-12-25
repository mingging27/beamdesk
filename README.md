# BeamDesk

iPad Air 4세대(60Hz, Wi-Fi 전용)에서 Apple Silicon MacBook Air를 초저지연으로 원격 조작하기 위한 개인용 네이티브 앱입니다.

VS Code 코딩과 터미널 기반 AI 에이전트 작업에서 클릭·타이핑 반응 지연이 쌓이지 않고, 작은 글자와 한글 주석을 선명하게 읽는 것을 최우선 목표로 합니다.

---

## 주요 특징

- **네이티브 미디어 파이프라인**: macOS `ScreenCaptureKit`(NV12) → Apple Silicon `VideoToolbox` HEVC 하드웨어 인코딩 → **UDP 전용** 영상 전송(XOR-FEC) → iPad `VideoToolbox` 하드웨어 디코딩 → Metal(`Shaders.metal`) 60Hz 즉시 렌더링
- **지연 비누적 흐름 제어**: 프레임별 누적 UDP 회신(ACK), `LinkEstimator` 기반 전송 중 프레임·바이트 한도, 한도 초과 시 인코딩 전 최신 1장 대기 칸 덮어쓰기, 순서 보장 전송 대기열(`OrderedVideoSendQueue`)
- **코딩 중심 화질 제어**: iPad Air 4 해상도 맞춤(긴 변 최대 2360px, 비율 유지·확대 없음, 60fps, 12Mbps, 기본 무음), 혼잡 시 `FPS(최저 15) → 비트레이트 → 해상도(긴 변 최저 1920)` 순으로 하향, 정지 화면 점진 선명화
- **개인용 상호 인증 보안**: 표준 [Noise](https://noiseprotocol.org) 프로토콜(`NNpsk0`, X25519·AES-256-GCM·SHA-256) 종단간 암호화, 256비트 1회용 2분 QR 페어링 + 맥 승인 팝업(등록 기기 1대), 양쪽 Keychain 저장, iPad Touch ID/암호 잠금(10분 경과 시 재확인), 집 Wi-Fi 직접 연결(타 Wi-Fi 이동 시 자동 해제) 및 Tailscale(`100.x.y.z`) 지원. 자세한 내용은 [SECURITY.md](SECURITY.md)
- **밖에서 쓰기**: 집 Wi-Fi ↔ 핫스팟 전환 뒤 3초 안에 자동 재연결(그동안 마지막 화면 유지), 0.1초 신호로 끊김을 바로 알아챔, Tailscale에서는 15fps·3Mbps로 시작해 안정되면 30fps·8Mbps까지 올림(맥과 iPad에서 선택)
- **프롬프트 입력창**: 여러 줄을 iPad에서 다 쓴 뒤 맥의 커서 위치에 한 번에 붙여넣음. 맥이 넣었다고 답해야 쓴 글이 사라지고, 맥 클립보드는 원래대로 되돌림
- **코딩 조작감**: 더블탭 대기 없는 즉시 싱글탭, 손가락 아래 창이 1:1로 따라오는 관성 스크롤, 로컬 GPU 핀치 줌·2손가락 이동(설정에서 켰을 때), 클릭·키·드래그 순서 보장, 화면 키보드 한글 조합 보호, 외장 키보드 맥 측 키 반복(0.3초 무신호 자동 정지), 코딩 단축키 및 특수키 바(`Spotlight` 포함), 수동 클립보드 전송 및 맥 비밀번호 관리자 항목 자동 제외

---

## 저장소 구조

```
BeamDesk-app/
├── Package.swift                 # BeamCore / BeamMedia / BeamHostKit / BeamHost / BeamSelfCheck / BeamInputProbe
├── Sources/
│   ├── BeamCore/                 # 공용 프로토콜, E2EE·인증, 연결·재연결, 흐름·화질 제어, 재조립, 입력 규칙, 지연 측정
│   ├── BeamMedia/                # VideoToolbox 인코더(macOS)·디코더, 공용 수신 파이프라인(ClientStreamReceiver)
│   ├── BeamHostKit/              # ScreenCaptureKit 캡처, 호스트 서버·송신 파이프라인, 입력 주입, Keychain
│   ├── BeamHost/                 # macOS GUI 앱 진입점, 메뉴 막대, HostViewModel, SwiftUI 화면
│   ├── BeamSelfCheck/            # 화면 기록 권한 없이 맥 안에서 도는 60초 종단간 자체 점검 도구
│   └── BeamInputProbe/           # (8단계 사전 검증용) CGEvent 입력 수용 확인 도구
├── iPadClient/
│   ├── BeamClient.xcodeproj      # iPad 네이티브 앱 Xcode 프로젝트 (BeamCore + BeamMedia 링크)
│   └── BeamClient/               # SwiftUI, Metal 렌더링, 터치·키보드 입력, 소켓, 클립보드, 프롬프트 입력창
├── Tests/BeamCoreTests/          # 단위·통합·가짜 링크 시뮬레이션 자동 테스트
├── Scripts/build_mac_app.sh      # dist/BeamDesk Host.app 릴리즈 빌드·서명 스크립트
├── Scripts/install.sh            # 맥 앱과 iPad 앱을 새로 빌드해서 설치 (업데이트할 때)
├── Scripts/check_all.sh          # 테스트 + 맥 빌드 + iPad 빌드 (+ 자체 점검) 한 번에 확인
├── ARCHITECTURE.md               # 프레임 흐름, 파일 지도, 핵심 불변 규칙
├── SECURITY.md                   # 누구를 어떻게 막는지, 못 막는 것, iPad를 잃어버렸을 때
└── TESTPLAN.md                   # 실기 검증 체크리스트
```

---

## 업데이트할 때

처음 설치한 뒤에는 한 줄이면 됩니다. iPad는 케이블로 연결하거나 같은 Wi-Fi에 두고 잠금을 풀어 두세요.

```bash
cd ~/.gemini/antigravity/scratch/BeamDesk-app && ./Scripts/install.sh
```

두 앱을 빌드해서 맥 앱은 응용 프로그램 폴더에 넣고 다시 켜며, iPad에는 새 앱을 설치합니다. 평소에는 맥의 앱 검색에서 **BeamDesk Host**를 찾아 켜면 됩니다. `./Scripts/install.sh ipad`는 iPad 앱만 다시 설치합니다. 설치할 때마다 무료 계정의 7일이 새로 채워지고, 언제까지 열리는지 끝에 나옵니다.

iPad용으로 빌드한 앱은 맥에서 열 수 없는데도 맥의 앱 검색에 나와서, 스크립트가 설치한 뒤에 지웁니다. Xcode에서 직접 `⌘R`로 설치하면 다시 나올 수 있습니다.

이렇게 설치하면 맥 앱이 접속 상태를 5초마다 숫자로 `.build/connection-log`에 적습니다(지연, 왕복 시간, 잃어버린 조각 수, Tailscale 직접/중계 여부). 입력 내용, 화면, 주소는 적지 않습니다. 끄려면 `defaults delete com.beamdesk.machost connectionLogFolder`를 실행하고 맥 앱을 다시 켭니다.

---

## 1. 맥 호스트 앱 빌드 및 실행

### 사전 조건
- macOS 14 이상 (Apple Silicon)
- Xcode 설치 및 유효한 **Apple Development** 코드 서명 인증서 (`security find-identity -v -p codesigning`에서 확인)
  - 고정된 Apple Development 인증서로 서명해야 재빌드 후에도 macOS 화면 기록·손쉬운 사용 권한이 초기화되지 않습니다.

### 빌드 및 실행
```bash
cd ~/.gemini/antigravity/scratch/BeamDesk-app
./Scripts/install.sh mac
```
- 빌드해서 `/Applications/BeamDesk Host.app`에 넣고 켭니다. 같은 앱이 `dist` 폴더에도 남지만, 두 개를 함께 켜지 않도록 응용 프로그램 폴더의 것만 씁니다.
- 빌드 시 현재 Git 커밋 앞 7자리와 빌드 날짜가 앱 `Info.plist`에 자동 주입되어 맥 설정 화면과 iPad 설정·HUD에 표시됩니다.
- 개발 중 서명 없이 번들만 확인할 때는 `./Scripts/build_mac_app.sh --skip-sign`을 사용할 수 있습니다(`dist` 폴더에만 만들어집니다).
- 실행 후 상단 배너의 **[설정 열기]**에서 아래 두 권한을 허용합니다:
  1. **화면 기록 (Screen Recording)** — 화면 캡처에 필수
  2. **손쉬운 사용 (Accessibility)** — 마우스·키보드 원격 입력에 필수
- **[호스트 시작]**으로 서버를 켠 뒤 **[페어링]**을 누르면 2분간 유효한 1회용 QR 코드가 표시됩니다.

### 네트워크 설정
- 호스트는 **집 Wi-Fi 주소**와 **Tailscale 주소(`100.x.y.z`)**에서만 접속을 받습니다.
- **네트워크 · 보안** 탭에서 집 Wi-Fi 접속 허용을 켜고 끌 수 있으며, 맥이 다른 공유기(Wi-Fi)로 이동하면 집 Wi-Fi 접속이 자동으로 꺼집니다.
- 외부 접속을 위해 맥과 iPad 모두 같은 계정의 Tailscale에 로그인해 두면 Tailscale IP가 자동으로 QR과 접속 경로에 포함됩니다.

---

## 2. iPad 앱 설치 및 페어링

1. Xcode에서 `iPadClient/BeamClient.xcodeproj`를 엽니다.
2. **BeamClient** 타깃 → **Signing & Capabilities**에서 본인의 `Team`과 고유 `Bundle Identifier`를 설정합니다.
   - `iPadClient/Local.xcconfig` 파일에 `DEVELOPMENT_TEAM = 팀 ID`를 적어 두면 고르지 않아도 됩니다. git에는 올라가지 않습니다.
3. USB-C로 iPad를 연결하고 상단 기기 목록에서 iPad를 선택한 뒤 **Run (`⌘R`)**으로 설치합니다. 그다음부터는 iPad 홈 화면의 아이콘으로 켭니다.
   - 빌드 스크립트 단계에서 Git 커밋 해시와 빌드 날짜가 자동으로 기록됩니다.
4. 처음 설치할 때만 필요한 것:
   - iPad **설정 → 개인정보 보호 및 보안 → 개발자 모드**를 켜고 재시동합니다(Xcode에 한 번 연결해야 메뉴가 나타납니다).
   - 앱이 "신뢰할 수 없는 개발자"라며 열리지 않으면 iPad **설정 → 일반 → VPN 및 기기 관리**에서 신뢰합니다.
   - 앱이 로컬 네트워크와 카메라 사용을 물으면 허용합니다.
   - 무료 Apple 계정으로 설치한 앱은 7일이 지나면 열리지 않습니다. 밖에 나가기 전에 `./Scripts/install.sh ipad`로 다시 설치해 두세요. 페어링은 유지됩니다.
5. iPad 앱에서 **[QR 스캔]**를 눌러 맥의 QR 코드를 스캔합니다. 맥과 iPad에 **같은 숫자 6자리**가 보이면 맥에서 **[승인]**을 누릅니다. 숫자가 다르거나 iPad에 안 보이면 다른 기기이니 거절합니다.
   - 승인 후 256비트 키가 양쪽 Keychain에 저장됩니다(등록 기기 1대; 새로 페어링하면 기존 키 폐기).
   - 이후 재실행하거나 10분 이상 백그라운드를 떠났다 돌아올 때는 Touch ID/암호로 키를 꺼내 접속합니다.

---

## 3. 조작 방법

| iPad에서 | 맥에서 |
|---|---|
| 한 손가락 톡 / 빠르게 두 번·세 번 | 클릭 / 단어·줄 선택 |
| 한 손가락으로 끌기 | 끌기(글자 선택). 트랙패드 모드에서는 커서 이동, 톡 친 뒤 바로 끌면 끌기 |
| 두 손가락 톡, 길게 누르기 | 오른쪽 클릭 |
| 두 손가락으로 밀기 | 손가락 아래에 있는 창 스크롤 |
| 두 손가락 벌리기 | 기본은 꺼짐. iPad 설정에서 켜면 iPad 화면만 확대하고(맥은 그대로), 밀면 보는 위치 이동 |
| 세 손가락 좌우 / 위 | 데스크탑 전환 / Mission Control |

외장 마우스와 트랙패드는 맥에 꽂은 것처럼 움직입니다. 버튼은 떼기를 기다리지 않고 누르는 순간 맥에 전달되고, 오른쪽·가운데 버튼과 휠도 됩니다.

외장 키보드의 한/영 전환은 **Caps Lock**, **한/영 키**, 오른쪽 **⌘를 혼자 톡 누르기** 중 아무것이나 됩니다. iPad의 입력 언어는 바뀌지 않고, 맥의 '이전 입력 소스 선택' 단축키가 대신 눌립니다. 그래서 맥에 한글과 영어 입력 소스가 둘 다 있고 그 단축키가 켜져 있어야 합니다. Caps Lock으로 대문자를 고정하는 기능은 쓸 수 없습니다.

위쪽 도구 막대: 종료, 터치/트랙패드 전환, 화면 키보드, **프롬프트 입력창(연필)**, 특수키 바(⌘), 측정 HUD(막대그래프, 기본은 꺼짐), 소리, iPad 클립보드 보내기, 통계·화질.

프롬프트 입력창이 열려 있는 동안 키보드는 그 창에만 쓰고, 화면 터치는 그대로 맥으로 갑니다. 그래서 창을 연 채로 맥의 입력칸을 눌러 커서를 옮길 수 있습니다. 외장 키보드에서는 `⌘Return`이 [넣고 Enter], `Esc`가 닫기입니다.

---

## 4. 자동 테스트 및 자체 점검

### 한 번에 확인하기
```bash
cd ~/.gemini/antigravity/scratch/BeamDesk-app
./Scripts/check_all.sh          # 테스트 + 맥 빌드 + iPad 빌드
./Scripts/check_all.sh --full   # 위에 더해 자체 점검까지 (약 10분)
```
- 결과 요약은 `.build/check/summary.txt`, 항목별 전체 출력은 같은 폴더의 `test.log`, `mac.log`, `ipad.log`, `selfcheck.log`에 남습니다.
- 테스트만 따로 돌리려면 `swift test`를 씁니다.

### 맥 단독 종단간 자체 점검 (`BeamSelfCheck`)
화면 기록 권한 없이 합성된 2360px 코드 스크롤 화면으로 실제 `VideoEncoder` → `HostStreamPipeline` → 로컬 UDP → `ClientStreamReceiver` → `VideoDecoder` 전 구간을 검증합니다.

```bash
cd ~/.gemini/antigravity/scratch/BeamDesk-app
swift run -c release BeamSelfCheck --duration 60
```
검사 항목(총 5개):
1. 무주기 키프레임 검증(인코더가 임의 키프레임을 넣지 않는지 확인)
2. 정지 화면 선명화 예산 적용 검증
3. 60fps 중 200회 비트레이트·FPS 변경 + 20회 해상도 재시작 무교착 및 정지 후 전송 중 프레임 0 확인
4. 열화 회선(RTT 80ms, 손실 1%, 8Mbps) 60초 스트리밍 (0.5초 이상 멈춤 0회)
5. 정상 회선(2360×1534, 60fps) 60초 스트리밍 (표시 FPS, 최대 멈춤, 종단 지연 p50/p95, 인코딩 p50 ≤ 17ms)

느린 회선에서 화면이 멈춘 뒤 글자가 얼마나 선명해지는지 보려면 `--sharpness`를 붙입니다(약 20초, 합격 판정 없이 숫자만 출력).

---

## 5. 자주 나는 오류와 해결 방법

| 증상 / 메시지 | 원인 | 해결 방법 |
|---|---|---|
| **UDP 경로 확인 실패** / 화면이 뜨지 않음 | BeamDesk는 지연 방지를 위해 TCP 영상 폴백을 쓰지 않고 UDP(47920)만 사용합니다. 맥 방화벽, 공유기 AP 격리, 또는 Tailscale 비활성화가 원인일 수 있습니다. | 맥 시스템 설정 → 방화벽에서 `BeamDesk Host` 허용 여부와 양쪽 Tailscale 연결 상태를 확인한 뒤 재접속합니다. |
| **권한 허용 후에도 캡처·입력이 안 됨** | ad-hoc 서명으로 빌드했거나 이전 서명과 달라져 macOS TCC 권한이 분리된 경우입니다. | `./Scripts/build_mac_app.sh`로 고정 Apple Development 인증서 서명을 확인하고, 권한 목록에서 기존 항목을 껐다 켠 뒤 앱을 재실행합니다. |
| **맥에서 BeamDesk가 실행 중이 아닙니다** | 맥에는 닿았지만 앱이 꺼져 있거나 [호스트 시작]을 누르지 않은 상태입니다. | 맥에서 BeamDesk를 켜고 [호스트 시작]을 누릅니다. 밖에 나가기 전에 켜 두었는지 확인합니다. |
| **응답이 없습니다** (iPad의 '연결할 수 없습니다' 창) | iPad가 보낸 신호에 아무 답도 오지 않았습니다. 맥이 잠들었거나, 맥 방화벽이 막거나, 그 주소로 가는 길이 없는 상태입니다. | 두 주소가 모두 그러면 맥 **시스템 설정 → 네트워크 → 방화벽 → 옵션**에서 `BeamDesk Host`가 '들어오는 연결 허용'인지 봅니다. 밖에서 Tailscale이 그러면 **맥과 iPad 둘 다** Tailscale이 켜져 있는지 봅니다. 맥 앱의 대시보드에도 꺼져 있다고 표시됩니다. |
| **맥 화면을 가져오지 못하고 있습니다** | 화면 기록 권한이 꺼졌거나, 맥이 잠금 화면에 있어 macOS가 캡처를 막는 상태입니다. | 맥에서 권한을 다시 켜거나 잠금을 풉니다. 앱이 몇 초마다 스스로 다시 시도하므로 iPad는 그대로 두면 됩니다. |
| **프롬프트를 넣었는데 Enter가 안 눌림** | 맥 앱이 붙여넣기를 0.4초 안에 끝내지 못했습니다. | 글은 들어가 있으니 특수키 바의 Enter를 누릅니다. 자주 그러면 `TextPaster.swift`의 기다리는 시간을 늘립니다. |
| **한/영이 안 바뀜**, 또는 "맥의 한영 전환 단축키가 꺼져 있습니다" | 맥에서 단축키를 껐거나, 맥에 한글·영어 중 하나만 있습니다. | 맥 **시스템 설정 → 키보드 → 키보드 단축키 → 입력 소스**에서 '이전 입력 소스 선택'을 켭니다. 다른 키로 바꿔 두었어도 앱이 그 키를 찾아서 누릅니다. |
| **핫스팟에서 느림** | Tailscale이 맥에 바로 닿지 못하고 중계 서버를 거치면 왕복이 길어집니다. | `.build/connection-log`의 마지막 줄에서 `tailscaleRoute`를 봅니다. `direct`가 아니라 `relay …`이면 집 공유기에서 UPnP를 켜면 직접 연결될 때가 많습니다. |
| **iPad가 "붙여넣기를 허용하겠습니까?"를 매번 물음** | iPadOS가 다른 앱에서 복사한 내용을 읽을 때 묻는 것입니다. | iPad **설정 → 앱 → BeamDesk → 다른 앱에서 붙여넣기**를 **허용**으로 바꿉니다. |
| **집 Wi-Fi 주소로 접속이 거절됨** | 맥이 다른 Wi-Fi(공유기/게이트웨이 변경)로 이동해 "집 Wi-Fi 접속"이 자동으로 꺼졌거나, 사용자가 꺼 두었거나, 맥이 공유기를 확인하지 못한 상태입니다. 어느 쪽인지 맥 앱의 대시보드에 나옵니다. | 집 Wi-Fi로 돌아온 뒤 맥의 **네트워크 · 보안** 탭에서 집 Wi-Fi 접속을 다시 켭니다. 공유기를 확인하지 못했으면 같은 탭의 **[현재 Wi-Fi를 집으로 저장]**을 누릅니다. 그동안 Tailscale로는 접속됩니다. |
| **맥과 iPad 앱 버전이 다릅니다. 둘 다 새로 설치하세요** | 양쪽 앱의 프로토콜 버전이 다릅니다. | 양쪽 설정 화면(또는 iPad HUD)의 커밋 해시와 프로토콜 버전(`v8`)을 확인하고, 같은 커밋에서 맥과 iPad 앱을 모두 다시 빌드·설치합니다. |
| **QR 스캔 실패 / "네트워크가 바뀌었습니다"** | QR은 생성 후 2분이 지나거나 1회 사용되면 만료되며, 네트워크 변경으로 서버가 재시작되면 보안상 폐기됩니다. | 맥에서 **[페어링]**을 다시 눌러 새 QR 코드를 생성합니다. |
| **Touch ID / 암호 확인이 다시 뜸** | 앱을 새로 열었거나 10분 이상 백그라운드에 머물다 복귀한 정상 보안 동작입니다. | Touch ID 또는 iPad 암호로 인증한 뒤 다시 접속합니다. |

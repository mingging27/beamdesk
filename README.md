<div align="center">

<img src="https://capsule-render.vercel.app/api?type=waving&color=0:0B1D3A,100:2F6FED&height=190&section=header&text=BeamDesk&fontSize=46&fontAlignY=36&fontColor=ffffff&desc=%EC%BD%94%EB%94%A9%20%EC%9A%A9%EB%8F%84%EC%97%90%20%EB%A7%9E%EC%B6%B0%20%EB%94%9C%EB%A0%88%EC%9D%B4%EB%A5%BC%20%EC%A4%84%EC%9D%B8%20iPad%20%E2%86%92%20Mac%20%EC%9B%90%EA%B2%A9%20%EC%A0%91%EC%86%8D%20%EC%95%B1&descSize=17&descAlignY=58" width="100%"/>

**밀린 화면은 버리고 최신 화면만 전송**

<br/>

<img src="https://img.shields.io/badge/Swift-F05138?style=flat-square&logo=swift&logoColor=white"/>
<img src="https://img.shields.io/badge/SwiftUI-0D96F6?style=flat-square&logo=swift&logoColor=white"/>
<img src="https://img.shields.io/badge/ScreenCaptureKit-1F2937?style=flat-square&logo=apple&logoColor=white"/>
<img src="https://img.shields.io/badge/VideoToolbox%20HEVC-374151?style=flat-square&logo=apple&logoColor=white"/>
<img src="https://img.shields.io/badge/Metal-6B7280?style=flat-square&logo=apple&logoColor=white"/>
<img src="https://img.shields.io/badge/UDP%20%C2%B7%20TCP-4285F4?style=flat-square"/>
<img src="https://img.shields.io/badge/Noise%20Protocol-0B7A75?style=flat-square"/>
<img src="https://img.shields.io/badge/Tailscale-242424?style=flat-square&logo=tailscale&logoColor=white"/>

</div>

<br/>

## 📌 프로젝트 개요

| 항목 | 내용 |
| :-- | :-- |
| **기간** | 2026.12 (개인 프로젝트) |
| **환경** | MacBook Air (Apple Silicon) · iPad Air 4 (Wi-Fi 모델) · 휴대폰 핫스팟 + Tailscale |
| **용도** | 밖에서 iPad로 맥에 접속해 VS Code로 코딩 |
| **목표** | 클릭의 95%가 집 Wi-Fi 0.2초, 핫스팟 0.25초 이내에 반영 |
| **만든 방식** | 문제 정의, 기능 결정, 실기 테스트는 직접 · 코드 작성은 AI (Gemini, Claude) |

<br/>

## 💡 만든 이유

RustDesk로 접속하면 맥은 바로 반응하지만 **iPad 화면은 체감상 5초 이상 늦게** 바뀌었다. 코딩용이므로 고화질일 필요도, 자연스럽게 이어질 필요도 없었기 때문에, 화질보다 **실시간성**을 우선하여 화면이 밀리지 않는 앱을 새로 만들었다.

<br/>

## 🧠 핵심 아이디어

- **압축 전에 버린다.** 전송이 밀리면 압축을 멈추고 최신 화면 한 장만 유지한다.
- **영상은 UDP로 보낸다.** 잃은 조각만 복구하거나 재요청한다.
- **클릭과 키는 TCP와 UDP로 함께 보낸다.** 먼저 도착한 쪽만 실행한다.
- **회선이 막히면 덜 보낸다.** 늦어진 만큼 ACK와 마우스 이동 간격을 늘린다.

<br/>

## 🔁 동작 구조

```mermaid
flowchart LR
    subgraph MAC["💻 맥"]
        direction TB
        CAP["화면 캡처<br/>ScreenCaptureKit"] --> SLOT["최신 한 장만 대기"] --> ENC["압축<br/>VideoToolbox HEVC"]
        RUN["입력 실행<br/>CGEvent"]
    end
    subgraph PAD["📱 iPad"]
        direction TB
        REC["조각 맞추기<br/>FEC · 재요청"] --> DEC["압축 풀기<br/>VideoToolbox"] --> DRAW["표시<br/>Metal"]
        INP["터치 · 마우스 · 키보드"]
    end
    MAC -- "영상 (UDP)" --> PAD
    PAD -. "받은 번호 회신 (ACK)" .-> MAC
    PAD -- "클릭 · 키 (TCP + UDP)" --> MAC
    PAD -- "이동 · 스크롤 (UDP)" --> MAC
```

모든 통신은 종단간 암호화한다. 파일별 역할은 [ARCHITECTURE.md](ARCHITECTURE.md)에 정리했다.

<br/>

## 🛠️ 기반 기술

| 분야 | 사용 기술 | 쓰임 |
| :-- | :-- | :-- |
| **언어 · 화면** | Swift, SwiftUI | 맥·iPad 네이티브 앱 |
| **화면 캡처** | ScreenCaptureKit | iPad에 보이는 크기로 맥 화면 캡처 |
| **영상 압축** | VideoToolbox (HEVC 하드웨어 코덱) | 맥에서 압축, iPad에서 해제 |
| **화면 표시** | Metal | 받은 화면을 쌓지 않고 즉시 표시 |
| **전송** | Network.framework (UDP, TCP) | 영상·마우스 이동은 UDP, 클릭·키는 TCP + UDP |
| **손실 복구** | XOR-FEC, NACK | 잃은 조각 복구 및 재요청 |
| **로그인 · 암호화** | Noise Protocol (X25519, AES-256-GCM, SHA-256), CryptoKit | 상호 인증, 종단간 암호화 |
| **키 보관** | Keychain, Touch ID | 본인 확인 후 접속 |
| **원격 입력** | CGEvent, UIKit | iPad의 터치·마우스·키보드를 맥에서 실행 |
| **밖에서 접속** | Tailscale | 공유기 포트 개방 없이 연결 |

<br/>

## ✨ 주요 기능

| 기능 | 설명 |
| :-- | :-- |
| 🖱️ **클릭에 즉시 반응** | 누르는 순간 전송, 두 번 탭 대기 없음 |
| ⌨️ **한글 입력 및 단축키** | Caps Lock으로 맥 한/영 전환, 코딩 단축키 버튼 |
| 📝 **프롬프트 입력창** | iPad에서 쓴 긴 글을 맥에 한 번에 붙여넣기 |
| 🔎 **글자 선명화** | 화면이 멈추면 더 선명하게 재전송 |
| 🔄 **자동 재연결** | 집 Wi-Fi와 핫스팟 전환 시 자동 연결 |
| 📊 **지연 기록** | 입력, 압축, 전송, 표시 구간별 시간 기록 |

<br/>

## 📏 측정 결과

클릭 후, 결과가 iPad 화면에 보일 때까지 걸린 시간

| 환경 | 클릭 수 | 50% | 95% |
| :-- | --: | --: | --: |
| 집 Wi-Fi (12/24) | 745번 | **0.10초** 이내 | 0.21초 이내 |
| 핫스팟 (12/25 오전) | 1,231번 | **0.18초** 이내 | 0.36초 이내 |
| 핫스팟 (12/25 오후, 느린 구간 포함) | 909번 | **0.18초** 이내 | 0.81초 이내 |

<br/>

## 🧯 문제 해결

| 문제 | 원인 | 해결 | 결과 |
| :-- | :-- | :-- | :-- |
| **핫스팟에서 클릭 시, 최대 13.7초 지연** | iPad → 맥 방향에서 정체, ACK와 마우스 이동 신호의 누적으로 추정 | 지연 시간만큼 전송 간격 확대, 클릭·키는 제외 | 핫스팟 114분간 입력 909번 모두 0.5초 이내 도착 |
| **새 화질 조절 적용 시, 글자 뭉개짐** | 시뮬레이션 수치는 개선, 집 Wi-Fi 실사용에서는 코드 가독성 저하 | 변경 29개 중 전송량·화질 조절 8개만 제거 | 글자 선명도 회복, 버그 수정은 유지 |
| **한/영 전환 시, 이전 언어로 복귀** | 단축키의 두 키를 동시에 떼면 macOS 26이 입력 소스를 되돌림 | 두 키를 0.02초 간격으로 떼기 | Caps Lock 한/영 전환 정상 동작 |
| **특정 패킷 수신 시, iPad 앱 종료** | 프레임 번호 최댓값에서 오버플로, 퍼징으로 발견 | 오버플로 방지, 테스트 추가 | 같은 입력에도 정상 동작 |

같은 조건의 가상 회선에서는 클릭 반영 시간(95%)이 14.4초에서 0.5초로 줄었다.

<br/>

## 🔐 보안

같은 네트워크의 공격자, QR을 찍어 간 사람, iPad를 주운 사람을 가정하고 공격 12가지에 대비했다.

| 영역 | 적용한 것 |
| :-- | :-- |
| **로그인** | 표준 Noise 프로토콜, 256비트 키 |
| **페어링** | 2분짜리 1회용 QR, 맥에서 승인, 두 화면의 숫자 6자리 비교 |
| **암호화** | AES-256-GCM, 방향·통로별 키 분리, 재전송 공격 차단 |
| **접속 범위** | 등록한 집 Wi-Fi와 Tailscale만 허용 |
| **로그인 전 제한** | 4KB, 5초, 주소당 연결 4개 |
| **검증** | 퍼징, 중간자·재전송 공격 테스트 |

막지 못하는 것과 분실 시 대처는 [SECURITY.md](SECURITY.md)에 정리했다.

<br/>

## ✅ 테스트

- **자동 테스트 405개**: 전송, 입력, 로그인, 재연결을 확인하고, 가상 회선에서 지연을 측정한다.
- **자체 점검**: `BeamSelfCheck`로 맥 한 대에서 압축, 전송, 해제를 60초 동안 실행한다.
- **실기 테스트**: 확인한 항목과 남은 항목을 [TESTPLAN.md](TESTPLAN.md)에 기록한다.

<br/>

## 📁 폴더 구조

```
beamdesk/
├── Sources/
│   ├── BeamCore/          # 공용: 전송, 암호화, 입력, 지연 측정
│   ├── BeamMedia/         # 공용: HEVC 압축과 해제, 영상 수신
│   ├── BeamHostKit/       # 맥: 화면 캡처, 서버, 입력 실행
│   ├── BeamHost/          # 맥 앱 화면
│   ├── BeamSelfCheck/     # 자체 점검
│   └── BeamInputProbe/    # 입력 확인 도구
├── iPadClient/            # iPad 앱 (Xcode 프로젝트)
├── Tests/BeamCoreTests/   # 자동 테스트
├── Scripts/               # 빌드, 설치, 전체 확인
└── docs/                  # 설치와 사용 안내, 오류 해결
```

<br/>

## ▶️ 실행 방법

Apple Silicon 맥(macOS 14 이상), iPad(iPadOS 17 이상), Xcode, Apple 계정이 필요하다.

```bash
./Scripts/install.sh       # 맥 앱과 iPad 앱 빌드, 설치
./Scripts/check_all.sh     # 자동 테스트 + 맥 빌드 + iPad 빌드
```

처음 설치와 조작 방법은 [설치와 사용 안내](docs/setup-guide.md), 오류 해결은 [자주 나는 오류](docs/troubleshooting.md)에 정리했다.

<br/>

## 🗓️ 개발 과정

| 단계 | 내용 |
| :-- | :-- |
| 1~3단계 전송 | UDP 전송, ACK와 전송 한도, 손실 복구, 글자 선명화 |
| 4단계 입력 | 즉시 클릭, 한글 입력, 키 반복, 코딩 단축키 |
| 5단계 보안 | QR 페어링, 종단간 암호화, Keychain, Touch ID |
| 6단계 밖에서 쓰기 | 집 Wi-Fi와 핫스팟 자동 전환, Tailscale |
| 7단계 프롬프트 입력창 | 여러 줄 글 한 번에 붙여넣기 |
| 실기 테스트 후 | 한/영 전환, 화질 조절 원복, 표준 Noise 전환, 퍼징, 클릭 지연 해결 |

<br/>

## 🧭 한계와 개선할 점

- **회선이 느려지면 화면이 밀린다.** 핫스팟에서는 하위 5% 클릭의 반영 시간이 0.8초를 초과하였으므로, 글자가 깨지지 않도록 유지하면서 전송량을 회선 대역폭 안에서 최대로 끌어올려야 한다.
- **맥 잠금 화면은 원격으로 풀 수 없다.** macOS가 일반 앱의 잠금 화면 캡처와 입력을 차단하므로, 맥 앱을 통신용 데몬과 로그인 화면용 에이전트로 분리하는 구조를 검토해야 한다.
- **iPad 앱을 7일마다 재설치해야 한다.** 무료 Apple 계정의 서명 유효 기간이 7일이므로, 유효 기간이 1년인 유료 개발자 계정으로 전환해야 한다.
- **iPad는 한 대만 등록할 수 있다.** 새로 페어링하면 기존 등록이 삭제되므로, 기기별로 키를 보관하고 개별 해제할 수 있도록 확장해야 한다.

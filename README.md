<div align="center">

<img src="https://capsule-render.vercel.app/api?type=waving&color=0:0B1D3A,100:2F6FED&height=190&section=header&text=BeamDesk&fontSize=46&fontAlignY=36&fontColor=ffffff&desc=%EC%BD%94%EB%94%A9%20%EC%9A%A9%EB%8F%84%EC%97%90%20%EB%A7%9E%EC%B6%B0%20%EB%94%9C%EB%A0%88%EC%9D%B4%EB%A5%BC%20%EC%A4%84%EC%9D%B8%20iPad%20%E2%86%92%20Mac%20%EC%9B%90%EA%B2%A9%20%EC%A0%91%EC%86%8D%20%EC%95%B1&descSize=17&descAlignY=58" width="100%"/>

**지연된 프레임은 폐기하고 최신 프레임만 전송**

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
| **용도** | 외부에서 iPad로 맥에 원격 접속하여 VS Code로 개발 |
| **목표** | 클릭 반영 시간(95%) 집 Wi-Fi 0.2초, 핫스팟 0.25초 이내 |
| **개발 방식** | 문제 정의, 기능 결정, 실기 테스트는 직접 수행 · 코드 작성은 AI(Gemini, Claude) 활용 |

<br/>

## 💡 개발 배경

RustDesk로 접속하면 맥은 즉시 반응하지만 **iPad 화면은 체감상 5초 이상 늦게** 갱신되었다. 코딩용이므로 고화질일 필요도, 자연스럽게 이어질 필요도 없었기 때문에, 화질보다 **실시간성**을 우선하여 화면이 지연되지 않는 앱을 새로 개발하였다.

<br/>

## 🧠 핵심 아이디어

- **인코딩 전에 프레임을 폐기한다.** 전송이 지연되면 인코딩을 중단하고 최신 프레임 한 장만 유지한다.
- **영상은 UDP로 전송한다.** 손실된 패킷만 복구하거나 재요청한다.
- **클릭·키 입력은 TCP와 UDP로 이중 전송한다.** 먼저 도착한 입력만 실행한다.
- **회선이 혼잡하면 전송량을 줄인다.** 지연 시간만큼 ACK와 마우스 이동 신호의 전송 간격을 확대한다.

<br/>

## 🔁 동작 구조

```mermaid
flowchart LR
    subgraph MAC["💻 맥"]
        direction TB
        CAP["화면 캡처<br/>ScreenCaptureKit"] --> SLOT["최신 프레임 대기"] --> ENC["인코딩<br/>VideoToolbox HEVC"]
        RUN["입력 실행<br/>CGEvent"]
    end
    subgraph PAD["📱 iPad"]
        direction TB
        REC["패킷 재조립<br/>FEC · NACK"] --> DEC["디코딩<br/>VideoToolbox"] --> DRAW["렌더링<br/>Metal"]
        INP["터치 · 마우스 · 키보드"]
    end
    MAC -- "영상 (UDP)" --> PAD
    PAD -. "수신 확인 (ACK)" .-> MAC
    PAD -- "클릭 · 키 (TCP + UDP)" --> MAC
    PAD -- "이동 · 스크롤 (UDP)" --> MAC
```

모든 통신에 종단간 암호화를 적용하였다. 파일별 역할은 [ARCHITECTURE.md](ARCHITECTURE.md)에 기술하였다.

<br/>

## 🛠️ 기반 기술

| 분야 | 사용 기술 | 역할 |
| :-- | :-- | :-- |
| **언어 · UI** | Swift, SwiftUI | 맥·iPad 네이티브 앱 구현 |
| **화면 캡처** | ScreenCaptureKit | iPad 표시 크기에 맞춘 맥 화면 캡처 |
| **영상 압축** | VideoToolbox (HEVC) | 하드웨어 인코딩 및 디코딩 |
| **렌더링** | Metal | 수신 프레임을 버퍼링 없이 즉시 렌더링 |
| **전송** | Network.framework (UDP, TCP) | 영상·마우스 이동은 UDP, 클릭·키 입력은 TCP + UDP |
| **손실 복구** | XOR-FEC, NACK | 손실 패킷 복구 및 재요청 |
| **인증 · 암호화** | Noise Protocol (X25519, AES-256-GCM, SHA-256), CryptoKit | 상호 인증, 종단간 암호화 |
| **키 관리** | Keychain, Touch ID | 본인 인증 후 키 사용 |
| **원격 입력** | CGEvent, UIKit | iPad의 터치·마우스·키보드 입력을 맥에서 실행 |
| **외부 접속** | Tailscale | 포트 포워딩 없는 원격 연결 |

<br/>

## ✨ 주요 기능

| 기능 | 설명 |
| :-- | :-- |
| 🖱️ **클릭에 즉시 반응** | 버튼을 누르는 즉시 전송, 더블 탭 판정 대기 제거 |
| ⌨️ **한글 입력 및 단축키** | Caps Lock으로 맥 한/영 전환, 코딩용 단축키 버튼 제공 |
| 📝 **프롬프트 입력창** | iPad에서 작성한 장문을 맥에 일괄 입력 |
| 🔎 **글자 선명화** | 정지 화면을 고화질로 재전송 |
| 🔄 **자동 재연결** | 집 Wi-Fi·핫스팟 전환 시 자동 재접속 |
| 📊 **지연 기록** | 입력, 인코딩, 전송, 렌더링 구간별 소요 시간 기록 |

<br/>

## 📏 측정 결과

클릭 후, 결과가 iPad 화면에 표시될 때까지 소요된 시간

| 환경 | 클릭 수 | 50% | 95% |
| :-- | --: | --: | --: |
| 집 Wi-Fi (12/24) | 745회 | **0.10초** 이내 | 0.21초 이내 |
| 핫스팟 (12/25 오전) | 1,231회 | **0.18초** 이내 | 0.36초 이내 |
| 핫스팟 (12/25 오후, 속도 저하 구간 포함) | 909회 | **0.18초** 이내 | 0.81초 이내 |

<br/>

## 🧯 문제 해결

| 문제 | 원인 | 해결 | 결과 |
| :-- | :-- | :-- | :-- |
| **핫스팟에서 클릭 시, 최대 13.7초 지연** | iPad → 맥 방향에서 정체, ACK와 마우스 이동 신호의 누적으로 추정 | 지연 시간만큼 전송 간격 확대, 클릭·키는 제외 | 핫스팟 (114분간, 입력 909회) 모두 0.5초 이내 도착 |
| **새 화질 조절 적용 후, 글자 선명도 저하** | 시뮬레이션 지표는 개선, 실사용 환경(집 Wi-Fi)에서는 코드 가독성 저하 | 변경 사항 29건 중 전송량·화질 조절 관련 8건 원복 | 글자 선명도 회복, 버그 수정 유지 |
| **한/영 전환 시, 이전 언어로 복귀** | 단축키 조합을 동시에 해제하면 macOS 26이 입력 소스를 원복 | 키 해제 시점을 0.02초 간격으로 분리 | Caps Lock 한/영 전환 정상 동작 |
| **특정 패킷 수신 시, iPad 앱 비정상 종료** | 프레임 번호 최댓값에서 정수 오버플로 발생 (퍼징으로 발견) | 오버플로 방지, 회귀 테스트 추가 | 동일 패킷 수신 시 정상 동작 |

동일 조건의 가상 회선에서 클릭 반영 시간(95%)이 14.4초에서 0.5초로 단축되었다.

<br/>

## 🔐 보안

동일 네트워크의 공격자, QR 코드 탈취자, iPad 습득자를 위협 주체로 가정하고 12가지 공격 시나리오에 대응하였다.

| 영역 | 적용 내용 |
| :-- | :-- |
| **인증** | 표준 Noise 프로토콜, 256비트 키 |
| **페어링** | 유효 시간 2분의 일회용 QR, 맥에서 승인, 양쪽 화면의 6자리 숫자 대조 |
| **암호화** | AES-256-GCM, 방향·채널별 키 분리, 재전송 공격 방지 |
| **접속 범위** | 등록된 집 Wi-Fi와 Tailscale로 제한 |
| **인증 전 제한** | 수신 4KB, 대기 5초, IP당 연결 4개 |
| **검증** | 퍼징, 중간자 공격 및 재전송 공격 테스트 |

한계와 분실 시 대응 절차는 [SECURITY.md](SECURITY.md)에 기술하였다.

<br/>

## ✅ 테스트

- **자동 테스트 405건**: 전송, 입력, 인증, 재연결을 검증하고, 가상 회선에서 지연 시간을 측정한다.
- **자체 점검**: `BeamSelfCheck`로 맥 한 대에서 인코딩, 전송, 디코딩 과정을 60초간 검증한다.
- **실기 테스트**: 완료 항목과 미완료 항목을 [TESTPLAN.md](TESTPLAN.md)에 기록한다.

<br/>

## 📁 폴더 구조

```
beamdesk/
├── Sources/
│   ├── BeamCore/          # 공용: 전송, 암호화, 입력, 지연 측정
│   ├── BeamMedia/         # 공용: HEVC 인코딩·디코딩, 영상 수신
│   ├── BeamHostKit/       # 맥: 화면 캡처, 서버, 입력 실행
│   ├── BeamHost/          # 맥 앱 UI
│   ├── BeamSelfCheck/     # 자체 점검
│   └── BeamInputProbe/    # 입력 검증 도구
├── iPadClient/            # iPad 앱 (Xcode 프로젝트)
├── Tests/BeamCoreTests/   # 자동 테스트
├── Scripts/               # 빌드, 설치, 통합 검증
└── docs/                  # 설치 및 사용 안내, 오류 해결
```

<br/>

## ▶️ 실행 방법

Apple Silicon 맥(macOS 14 이상), iPad(iPadOS 17 이상), Xcode, Apple 계정이 필요하다.

```bash
./Scripts/install.sh       # 맥·iPad 앱 빌드 및 설치
./Scripts/check_all.sh     # 자동 테스트, 맥·iPad 빌드 검증
```

초기 설치 및 조작 방법은 [설치 및 사용 안내](docs/setup-guide.md), 오류 해결 방법은 [자주 발생하는 오류](docs/troubleshooting.md)에 기술하였다.

<br/>

## 🗓️ 개발 과정

| 단계 | 내용 |
| :-- | :-- |
| 1~3단계 전송 | UDP 전송, ACK 기반 전송 제어, 손실 복구, 글자 선명화 |
| 4단계 입력 | 즉시 클릭, 한글 입력, 키 반복, 코딩용 단축키 |
| 5단계 보안 | QR 페어링, 종단간 암호화, Keychain, Touch ID |
| 6단계 외부 접속 | 집 Wi-Fi·핫스팟 자동 전환, Tailscale 연동 |
| 7단계 장문 일괄 입력 | 프롬프트 입력용 장문 입력 기능 추가 |
| 실기 테스트 이후 | 한/영 전환 개선, 화질 조절 원복, 표준 Noise 프로토콜 전환, 퍼징, 클릭 지연 해결 |

<br/>

## 🧭 한계 및 개선 방향

- **회선 속도가 저하되면 화면이 지연된다.** 핫스팟에서는 하위 5% 클릭의 반영 시간이 0.8초를 초과하였으므로, 글자가 깨지지 않도록 유지하면서 전송량을 회선 대역폭 안에서 최대로 끌어올려야 한다.
- **맥 잠금 화면을 원격으로 해제할 수 없다.** macOS가 일반 앱의 잠금 화면 캡처와 입력을 차단하므로, 맥 앱을 통신용 데몬과 로그인 화면용 에이전트로 분리하는 구조를 검토해야 한다.
- **iPad 앱을 7일마다 재설치해야 한다.** 무료 Apple 계정의 서명 유효 기간이 7일이므로, 유효 기간이 1년인 유료 개발자 계정으로 전환해야 한다.
- **iPad를 한 대만 등록할 수 있다.** 신규 페어링 시 기존 등록이 삭제되므로, 기기별로 키를 관리하고 개별 해제할 수 있도록 확장해야 한다.

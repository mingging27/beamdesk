<div align="center">

<img src="https://capsule-render.vercel.app/api?type=waving&color=0:0B1D3A,100:2F6FED&height=190&section=header&text=BeamDesk&fontSize=46&fontAlignY=36&fontColor=ffffff&desc=%EC%BD%94%EB%94%A9%20%EC%9A%A9%EB%8F%84%EC%97%90%20%EB%A7%9E%EC%B6%B0%20%EB%94%9C%EB%A0%88%EC%9D%B4%EB%A5%BC%20%EC%A4%84%EC%9D%B8%20iPad%20%E2%86%92%20Mac%20%EC%9B%90%EA%B2%A9%20%EC%A0%91%EC%86%8D%20%EC%95%B1&descSize=17&descAlignY=58" width="100%"/>

**밀린 화면은 버리고 최신 화면만 보내서, 밖에서도 iPad로 맥을 바로 다룰 수 있게 만든 개인 프로젝트**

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
| **환경** | MacBook Air (Apple Silicon) · iPad Air 4 (Wi-Fi 모델) · 밖에서는 휴대폰 핫스팟과 Tailscale |
| **용도** | 밖에서 iPad로 내 맥에 접속해 VS Code로 코딩하기. 맥 한 대와 iPad 한 대, iPad → 맥 방향만 |
| **목표** | 클릭 100번 중 95번은 집 Wi-Fi에서 0.2초, 핫스팟에서 0.25초 안에 결과가 보이기 |
| **만든 방식** | 문제 정의와 범위, 실기 테스트, 기능을 넣고 뺄지는 직접 정하고, 코드는 AI(Gemini, Claude)로 작성했어요. |

<br/>

## 💡 만든 이유

RustDesk로 iPad에서 맥에 접속했더니, 클릭하면 **맥은 바로 반응하는데 iPad 화면은 5초 넘게 늦게** 바뀌어서 쓰기 어려웠어요. 화질이나 기능보다 **화면이 밀리지 않는 것**이 먼저라고 보고, 제가 쓰는 맥과 iPad, 코딩이라는 용도에만 맞춘 앱을 새로 만들었어요.

<br/>

## 🧠 핵심 아이디어: 밀린 화면은 쌓지 않는다

- **압축하기 전에 버려요.** 압축한 화면에는 앞 화면과 달라진 부분만 들어 있어서, 중간 것을 버리면 뒤의 화면이 깨져요. 그래서 iPad가 어디까지 받았는지 번호로 알려 주고(ACK), 아직 도착하지 않은 화면이 한도를 넘으면 맥은 압축을 멈추고 **가장 최신 화면 한 장만** 들고 기다려요.
- **영상은 UDP로 보내요.** 한 조각을 잃어도 뒤의 조각이 기다리지 않아요. 잃은 조각은 함께 보낸 복구 조각(XOR-FEC)으로 되살리거나, 그 조각만 다시 받아요.
- **클릭과 키는 TCP와 UDP 두 길로 보내요.** 번호를 붙여서 먼저 도착한 쪽을 한 번만 실행해요. 한쪽이 막혀도 클릭은 기다리지 않아요.
- **길이 밀리면 스스로 덜 보내요.** 맥까지 가는 시간을 계속 재서, 늦어진 만큼 확인 신호와 마우스 이동을 뜸하게 보내요.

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

오가는 내용은 모두 종단간 암호화해요. 파일별 역할과 지켜야 하는 규칙은 [ARCHITECTURE.md](ARCHITECTURE.md)에 정리했어요.

<br/>

## 🛠️ 기반 기술

| 분야 | 사용 기술 | 쓰임 |
| :-- | :-- | :-- |
| **언어 · 화면** | Swift, SwiftUI | 맥 앱과 iPad 앱을 모두 네이티브로 작성 |
| **화면 캡처** | ScreenCaptureKit | 맥 화면을 iPad에 보이는 크기로 캡처 |
| **영상 압축** | VideoToolbox (HEVC 하드웨어 코덱) | 맥에서 압축하고 iPad에서 풀기 |
| **화면 표시** | Metal | 받은 화면을 쌓아 두지 않고 바로 그리기 |
| **전송** | Network.framework (UDP, TCP) | 영상과 마우스 이동은 UDP, 클릭과 키는 TCP와 UDP 함께 |
| **손실 복구** | XOR-FEC, 조각 단위 재요청(NACK) | 패킷을 잃어도 화면이 멈추지 않게 |
| **로그인 · 암호화** | Noise Protocol (X25519, AES-256-GCM, SHA-256), CryptoKit | 맥과 iPad가 서로를 확인하고 모든 내용을 암호화 |
| **키 보관** | Keychain, Touch ID | 등록한 iPad를 주워도 접속하지 못하게 |
| **원격 입력** | CGEvent, UIKit | iPad의 터치·마우스·키보드를 맥에서 실행 |
| **밖에서 접속** | Tailscale | 공유기 포트를 열지 않고 맥에 연결 |

외부 라이브러리 없이 애플 프레임워크만 썼어요.

<br/>

## ✨ 주요 기능

| 기능 | 설명 |
| :-- | :-- |
| 🖱️ **바로 반응하는 클릭** | 외장 마우스 버튼을 누르는 순간 맥에 보내고, 손가락 탭도 두 번 탭을 기다리지 않고 바로 보내요. |
| ⌨️ **한글 입력과 단축키** | Caps Lock으로 맥의 한/영을 바꾸고, 코딩에 자주 쓰는 단축키를 버튼으로 눌러요. |
| 📝 **프롬프트 입력창** | AI 에이전트에게 보낼 긴 글을 iPad에서 다 쓴 뒤, 맥의 커서 위치에 한 번에 붙여 넣어요. |
| 🔎 **글자 선명화** | 화면이 멈추면 더 선명하게 다시 보내서 작은 글자도 읽을 수 있어요. |
| 🔄 **자동 재연결** | 집 Wi-Fi와 핫스팟을 오가면 알아서 다시 연결하고, 그동안 마지막 화면을 보여 줘요. |
| 📊 **지연 기록** | 입력 전달, 압축, 전송, 표시에 걸린 시간을 나눠 적어서 어디서 늦는지 숫자로 볼 수 있어요. |

<br/>

## 📏 측정 결과

클릭한 뒤 결과가 iPad 화면에 보일 때까지 걸린 시간이에요. 실제로 쓰면서 앱이 남긴 기록에서 계산했어요.

| 환경 | 클릭 수 | 절반은 이 안에 | 95%는 이 안에 |
| :-- | --: | --: | --: |
| 집 Wi-Fi (12/24) | 745번 | **0.10초** | 0.21초 |
| 핫스팟 (12/25 오전) | 1,231번 | **0.17초** | 0.35초 |
| 핫스팟 (12/25 오후, 회선이 느려진 구간 포함) | 909번 | **0.17초** | 0.80초 |

- 5초마다 요약한 기록을 합친 값이라 95% 값은 어림값이에요.
- RustDesk의 5초는 쓰면서 느낀 값이고, 두 앱을 같은 조건에서 나란히 재지는 않았어요.

<br/>

## 🧯 문제를 찾고 고친 과정

| 문제 | 찾은 원인 | 해결 | 결과 |
| :-- | :-- | :-- | :-- |
| **핫스팟에서 클릭이 최대 13.7초 늦게 도착** | 기록을 방향별로 나눠 보니 iPad → 맥 길만 밀렸고, 앱이 보내는 확인 신호와 마우스 이동이 줄을 세운 것으로 보였어요. | 늦어진 만큼 보내는 간격을 벌리고, 클릭과 키는 늦추지 않게 했어요. | 고친 뒤 핫스팟에서 114분 쓰는 동안 입력 909번이 모두 0.5초 안에 도착했어요. |
| **새 화질 조절을 넣자 글자가 뭉개짐** | 시뮬레이션 수치는 좋아졌지만, 집 Wi-Fi에서 실제로 코드를 읽기 어려웠어요. | 변경 29개 중 화면 전송량과 화질 조절에 관한 8개만 뺐어요. | 글자가 다시 선명해졌고, 함께 넣은 버그 수정은 지켰어요. |
| **한/영이 바뀌었다가 되돌아감** | macOS 26은 단축키의 두 키를 동시에 떼면 방금 바꾼 입력 소스를 되돌려요. | 사람이 누르듯 두 키를 떼는 시점을 0.02초 벌렸어요. | Caps Lock으로 한/영 전환이 돼요. |
| **특정 패킷에 iPad 앱이 꺼짐** | 프레임 번호가 가장 큰 값이면 다음 번호를 계산하다 넘쳤어요. 퍼징 테스트가 찾았어요. | 넘치지 않게 고치고 테스트로 남겼어요. | 같은 입력에 꺼지지 않아요. |

핫스팟 신호는 매번 달라서, 첫 번째 문제는 같은 조건을 흉내 낸 가상 회선에서도 비교했어요. 클릭이 화면에 반영되는 시간(95% 기준)이 14.4초에서 0.5초로 줄었어요.

<br/>

## 🔐 보안

원격 접속 앱은 뚫리면 맥 전체가 넘어가요. 그래서 같은 네트워크에 있는 사람, QR을 몰래 찍은 사람, iPad를 주운 사람을 공격자로 두고 공격 12가지를 어떻게 막는지 정리했어요.

| 영역 | 적용한 것 | 이유 |
| :-- | :-- | :-- |
| **로그인** | 표준 Noise 프로토콜과 256비트 키 | 직접 만든 절차 대신 이미 분석된 표준을 쓰기 |
| **페어링** | 2분짜리 1회용 QR, 맥에서 승인, 두 화면의 숫자 6자리 비교 | QR을 찍어 간 다른 기기를 알아보기 |
| **암호화** | 방향과 통로마다 다른 키로 AES-256-GCM, 받은 번호 기억 | 엿보기와 녹음한 패킷 다시 보내기를 막기 |
| **접속 범위** | 등록한 집 Wi-Fi와 Tailscale에서만 접속 허용 | 카페 같은 다른 Wi-Fi에서는 문을 열지 않기 |
| **로그인 전 제한** | 4KB, 5초, 한 주소에 연결 4개까지 | 모르는 상대가 맥의 연결을 다 쓰지 못하게 |
| **검증** | 망가뜨린 패킷을 넣는 퍼징, 중간자·재전송 공격 테스트 | 이상한 입력에도 앱이 꺼지지 않는지 확인 |

막지 못하는 것과 iPad를 잃어버렸을 때 할 일까지 [SECURITY.md](SECURITY.md)에 적어 두었어요.

<br/>

## ✅ 테스트

- **자동 테스트 405개**: 전송, 입력, 로그인, 재연결을 확인하고, 손실·지연·좁은 회선을 흉내 낸 가상 회선에서 클릭과 타자가 얼마나 늦는지 재요.
- **자체 점검**: `BeamSelfCheck`가 맥 한 대 안에서 압축부터 전송, 해제까지 60초 동안 실제로 돌려 봐요.
- **실기 테스트**: 직접 확인한 것과 아직 확인하지 못한 것을 [TESTPLAN.md](TESTPLAN.md)에 나눠 적어요.

<br/>

## 📁 폴더 구조

```
beamdesk/
├── Sources/
│   ├── BeamCore/          # 맥과 iPad가 함께 쓰는 코드: 전송, 암호화, 입력 규칙, 지연 측정
│   ├── BeamMedia/         # HEVC 압축과 해제, 수신 파이프라인
│   ├── BeamHostKit/       # 맥: 화면 캡처, 서버, 입력 실행
│   ├── BeamHost/          # 맥 앱 화면
│   ├── BeamSelfCheck/     # 맥 한 대로 도는 자체 점검
│   └── BeamInputProbe/    # 입력 실행 확인 도구
├── iPadClient/            # iPad 앱 (Xcode 프로젝트)
├── Tests/BeamCoreTests/   # 자동 테스트
├── Scripts/               # 빌드, 설치, 한 번에 확인하기
└── docs/                  # 설치와 사용 안내, 자주 나는 오류
```

<br/>

## ▶️ 실행 방법

macOS 14 이상인 Apple Silicon 맥, iPadOS 17 이상인 iPad, Xcode와 Apple 계정이 필요해요.

```bash
./Scripts/install.sh       # 맥 앱과 iPad 앱을 빌드해서 설치 (iPad를 연결하고 잠금 해제)
./Scripts/check_all.sh     # 자동 테스트 + 맥 빌드 + iPad 빌드
```

처음 설치할 때 필요한 서명과 권한, 페어링, 조작 방법은 [설치와 사용 안내](docs/setup-guide.md)에, 막혔을 때 볼 것은 [자주 나는 오류](docs/troubleshooting.md)에 정리했어요.

<br/>

## 🗓️ 개발 과정

| 단계 | 내용 |
| :-- | :-- |
| 1~3단계 전송 | UDP 전용 전송, 회신(ACK)과 전송 중 한도, 손실 복구, 멈춘 화면 선명화 |
| 4단계 입력 | 기다리지 않는 클릭, 한글 입력, 키 반복, 코딩 단축키 |
| 5단계 보안 | QR 페어링, 종단간 암호화, Keychain, Touch ID |
| 6단계 밖에서 쓰기 | 집 Wi-Fi와 핫스팟 자동 전환, Tailscale |
| 7단계 프롬프트 입력창 | 여러 줄 글을 맥에 한 번에 붙여 넣기 |
| 실기 테스트 뒤 | 한/영 전환, 화질 조절 되돌리기, 표준 Noise 전환과 퍼징, 클릭 밀림 해결 |

커밋 기록에서 단계별 변화를 볼 수 있어요.

<br/>

## 🧭 한계와 다음에 개선할 점

- **회선이 느려지면 화면이 밀려요.** 12월 25일 오후 핫스팟에서는 느린 5%가 0.8초를 넘었어요. 글자를 읽을 수 있게 지키면서 회선이 나를 수 있는 만큼만 보내는 것이 다음 과제예요.
- **맥 잠금 화면은 원격으로 풀 수 없어요.** macOS가 잠금 화면의 캡처와 입력을 막아요.
- **iPad 앱을 7일마다 다시 설치해야 해요.** 무료 Apple 계정으로 설치하기 때문이에요.
- **한 대씩만 연결해요.** 새 iPad를 페어링하면 전에 등록한 iPad는 지워져요.

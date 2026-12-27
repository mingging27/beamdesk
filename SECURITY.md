# BeamDesk 보안

## 1. 위협 주체

- **동일 네트워크의 공격자**: 집 Wi-Fi 방문자, 카페·핫스팟 이용자, Tailscale 계정 침입자. 패킷의 도청, 변조, 폐기, 재전송이 가능하다고 가정한다.
- **QR 코드 탈취자**
- **iPad 습득자**

맥이나 iPad에서 이미 실행 중인 악성 프로그램은 대응 범위에서 제외한다.

---

## 2. 인증

[Noise 프로토콜](https://noiseprotocol.org)의 `Noise_NNpsk0_25519_AESGCM_SHA256`을 적용하고, 공개된 테스트 벡터와 바이트 단위로 일치하는지 검증한다.

```
iPad → 맥   psk, e        키 보유 증명, 기기 정보의 해시 (80바이트)
맥 → iPad   e, ee         키 보유 증명 (48바이트)
iPad → 맥   기기 정보     기기 이름, ID, 무작위 값 (이후 모두 암호화)
맥 → iPad   맥 정보       맥 이름, 화면 목록
```

- `psk`는 256비트 무작위 키이다. 최초 접속에는 QR 코드의 일회용 키(유효 시간 2분)를, 이후에는 등록 키를 사용한다.
- `e`는 접속마다 새로 생성하는 X25519 키이다. 등록 키가 유출되어도 이전 통신은 복호화할 수 없다.
- 맥은 등록 키 또는 표시 중인 QR 키로 생성한 첫 메시지만 수락한다.

**페어링 확인용 6자리 숫자**

인증 과정의 전체 메시지로 계산한 숫자를 양쪽 화면에 표시한다. QR 코드 탈취자가 중간에서 통신을 중계하면 두 숫자가 달라진다.

- iPad는 기기 정보의 해시를 먼저 전송하고, 맥의 응답을 받은 후 원본을 전송한다(커밋먼트). 공격자가 두 숫자를 일치시키는 키를 고를 수 없다.
- QR 코드 하나당 인증 시도를 10회로 제한한다. 숫자가 우연히 일치할 확률은 10만분의 1이다.

인증 이후에는 방향과 채널마다 다른 키를 사용하여 AES-256-GCM으로 암호화한다. TCP는 메시지 순번을, UDP는 패킷 번호를 검증한다.

---

## 3. 공격별 대응

| 공격 | 대응 | 코드 | 테스트 (`Tests/BeamCoreTests`) |
|---|---|---|---|
| 화면·입력 도청, 기기 이름 수집 | 인증 이후 전체 통신과 기기 이름 암호화 | `NoiseHandshake`, `E2EECrypto` | `NoiseHandshakeTests`, `testNothingThatCanBeSeenOnTheWayNamesTheDevices` |
| 맥·iPad 사칭, 중간자 공격 | 키가 없으면 양쪽 모두 인증 불가 | `NoiseHandshake`, `HostAuthCoordinator`, `ClientSecureSession` | `testSwappedKeysAreNoticedByBothSides`, `testEveryBitOfTheLoginCounts`, `testNothingIsSentToAFakeMacAndTheRealOneStillWorks` |
| 재전송 공격 | 접속마다 새 키 생성, 최근 UDP 패킷 번호 2048개 기록 | `HostAuthCoordinator`, `ReplayWindow` | `testReplayingPreviousAuthMessagesIsRejected` |
| 제어 메시지 선택적 제거 | 메시지 순번으로 탐지 후 재연결 | `E2EESession.decryptControl` | `testAControlMessageThatWasTakenOutIsNoticedByEitherSide` |
| iPad 패킷을 가로채 영상 수신 주소 변경 | TCP로 인증한 주소의 UDP만 허용 | `HostAuthCoordinator.decryptActiveUDP` | `testTheVideoStaysWithTheIPadWhoeverSendsItsPackets` |
| iPad 화면에 허위 안내문 표시 | 인증 전 거절 사유는 번호로만 전송, 문구는 iPad에서 결정 | `LoginRefusal` | `testTheIPadNeverShowsWordsThatSomebodyElseWrote` |
| 대량 연결을 통한 서비스 거부(DoS) | 인증 전 4KB, 5초, IP당 4개, 전체 16개로 제한, UDP는 32개로 제한 | `ConnectionGuards`, `UDPConnectionReaper` | `testStrangersCannotUseUpTheMacsSockets`, `testDatagramsFromManyPortsCannotUseUpTheMacsSockets` |
| 비정상 패킷을 통한 앱 강제 종료 | 모든 패킷 해석 코드에 퍼징 적용 | `WireProtocol`, `Packets/` | `GarbageTests` |
| 반복 접속을 통한 로그 유실 | 반복 기록은 횟수로 집계, 접속 시도 주소 기록 | `ActivityLog` | `testKnockingAgainAndAgainDoesNotPushAnythingOut` |
| QR 코드 탈취 후 선접속 또는 중간자 공격 | 유효 시간 2분의 일회용 QR, 6자리 숫자 대조 후 맥에서 승인 | `PairingSessionManager`, `E2EESession.pairingNumber` | `testExpiredOver2MinQRAndAlreadyUsedSingleUseQRAreRejected`, `testWhilePairingTheMacAndTheIPadShowTheSameNumber`, `testNobodyInTheMiddleCanMakeTheNumbersMatch`, `testAQRCodeIsOnlyGoodForAFewLogins` |
| 습득한 iPad로 접속 | Touch ID 또는 암호로 키 보호, 10분 이상 이탈 시 재인증, 앱 전환 화면에서 맥 화면 차단 | `KeychainStore`, `BiometricUnlockPolicy`, `AppSwitcherCover` | `testAfterTenMinutesAwayTheConnectionIsClosedUntilTouchID` |
| 외부 Wi-Fi에서 맥에 접속 | Tailscale 터널과 공유기를 확인한 집 Wi-Fi만 허용 | `NetworkDiscovery`, `HostBindPolicy` | `testAWiFiCannotPassForTailscaleByHandingOutItsAddresses`, `testOnlyAKnownRouterMakesAWiFiTheHomeOne`, `testTheMacFindsTheRouterOfItsWiFi` |

비밀번호 관리자가 복사한 내용은 iPad로 전송하지 않고, 맥에서 받은 클립보드는 다른 기기와 공유하지 않는다. 입력 내용, 클립보드, 키, QR 내용은 로그에 기록하지 않으며, 작성 중인 프롬프트는 iPad 앱 내부에만 저장한다.

---

## 4. 한계

- **접속 중 방치된 iPad**: 잠금이 해제되어 있으면 습득자가 맥을 조작할 수 있다. 30분간 입력이 없으면 연결을 종료한다.
- **암호를 설정하지 않은 iPad**: 습득자가 본인 인증 없이 접속할 수 있다.
- **맥 주변의 사람**: 원격 사용 중에도 맥 화면이 그대로 표시된다.
- **연결 방해**: 패킷 폐기나 거절 응답 위조로 접속이 중단되거나 지연될 수 있다.
- **트래픽 분석**: 패킷의 크기와 전송 시각으로 사용 시간과 타자 간격을 추정할 수 있다.

---

## 5. iPad 분실 시 대응

1. 맥의 BeamDesk → **네트워크 · 보안** → **[등록 해제]**: 접속 종료 및 등록 키 무효화
2. 맥을 직접 조작할 수 없는 경우 [Tailscale 관리 화면](https://login.tailscale.com/admin/machines)에서 해당 iPad 삭제: 외부 접속 차단
3. iCloud의 **나의 찾기**에서 분실 모드 활성화

---

## 6. 검증 방법

```bash
swift test --filter "AttackSurfaceTests|PersonalSecurityTests|NoiseHandshakeTests|GarbageTests"
```

집 Wi-Fi로 접속한 상태에서 맥의 패킷을 수집하여 Wireshark로 확인한다.

```bash
sudo tcpdump -i en0 -w beamdesk.pcap port 47920
```

TCP에는 80바이트와 48바이트의 인증 메시지(길이와 헤더 8바이트 별도) 및 이후의 암호문만, UDP에는 `42 4D 08 11`로 시작하는 암호문만 나타나야 한다. 수집한 파일은 저장소에 업로드하지 않는다.

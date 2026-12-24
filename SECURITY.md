# BeamDesk 보안

BeamDesk는 맥의 화면을 밖으로 보내고, 밖에서 온 입력을 맥에 그대로 넣습니다. 그래서 다른 사람이 들어오면 피해가 큽니다. 이 문서는 누구를 어떻게 막는지, 무엇은 못 막는지, 그것을 어디서 확인하는지 적어 둔 것입니다. 보안과 관련된 코드를 바꾸면 여기도 함께 고칩니다.

---

## 1. 막으려는 사람

- **같은 네트워크에 있는 사람**: 집 Wi-Fi 손님, 카페, 핫스팟, Tailscale 계정에 들어온 사람. 패킷을 모두 보고, 바꾸고, 버리고, 다시 보낼 수 있다고 봅니다.
- **QR 코드를 몰래 찍은 사람**
- **iPad를 주운 사람**

이미 맥이나 iPad 안에서 돌고 있는 악성 프로그램은 막지 못합니다. 그런 프로그램은 BeamDesk를 거치지 않고도 화면을 볼 수 있습니다.

---

## 2. 로그인

[Noise 프로토콜](https://noiseprotocol.org)의 `Noise_NNpsk0_25519_AESGCM_SHA256`을 그대로 씁니다. WireGuard(그래서 Tailscale도)가 쓰는 것과 같은 틀입니다. 직접 만든 절차가 아니라서 이미 분석된 결과를 믿을 수 있고, 공개된 시험 값과 한 바이트까지 같은지 테스트로 확인합니다.

```
iPad → 맥   psk, e        키를 가졌다는 증명과, 뒤에 할 자기소개의 해시 (80바이트). 듣는 사람은 아무것도 알 수 없음
맥 → iPad   e, ee         맥도 같은 키를 가졌다는 증명 (48바이트)
iPad → 맥   자기소개      기기 이름, ID, 무작위 값. 여기부터 전부 암호화
맥 → iPad   맥 이름, 화면 목록 …
```

- `psk`는 256비트 무작위 키입니다. 처음에는 QR 코드에 든 1회용 키(2분)를, 그다음부터는 맥이 암호화해서 건네준 등록 키를 씁니다.
- `e`는 접속할 때마다 새로 만드는 X25519 키입니다. 나중에 등록 키가 새어 나가도 전에 녹화한 패킷은 풀 수 없습니다.
- 맥은 등록 키나 화면에 떠 있는 QR의 키로 만든 첫 메시지에만 답합니다. 나머지는 "모르는 키"라는 번호만 받고 끊깁니다.

**페어링할 때의 숫자 6자리.** QR을 찍어 간 사람은 키를 가진 셈이라, iPad와 맥 사이에 앉아 양쪽에 따로 로그인하고 내용을 넘겨줄 수도 있습니다. 그래서 두 화면에 그 로그인에서 오간 모든 것으로 계산한 숫자를 보여 줍니다. 로그인이 두 개면 숫자도 다릅니다. 남은 길은 숫자가 같아질 때까지 키를 바꿔 보는 것인데, 이것도 막습니다.

- iPad는 첫 메시지에 자기소개의 해시만 넣고, 맥의 답을 받은 뒤에야 내용을 보냅니다(커밋먼트). 맥인 척하는 쪽은 숫자가 무엇이 될지 모르는 채로 키를 정해야 하고, iPad인 척하는 쪽은 한번 정한 것을 바꿀 수 없습니다.
- QR 하나로는 로그인을 열 번까지만 시작할 수 있습니다. 그래서 우연히 맞을 확률은 10만 번에 한 번입니다.

로그인한 뒤에는 방향과 통로마다 다른 키로 AES-256-GCM 암호화를 합니다. TCP(제어, 클릭, 키)는 양쪽이 메시지를 세고, UDP(영상, 입력)는 패킷마다 번호를 붙입니다.

---

## 3. 공격마다 어떻게 막는지

테스트 이름은 `Tests/BeamCoreTests`에 있는 것입니다.

| 하려는 일 | 막는 방법 | 코드 | 확인하는 테스트 |
|---|---|---|---|
| 화면이나 입력 엿보기, 기기 이름 알아내기 | 로그인 뒤의 모든 내용과 이름을 암호화 | `NoiseHandshake`, `E2EECrypto` | `NoiseHandshakeTests`, `testNothingThatCanBeSeenOnTheWayNamesTheDevices` |
| 맥이나 iPad인 척하기, 중간에 끼기 | 키가 없으면 어느 쪽 로그인도 끝나지 않음 | `NoiseHandshake`, `HostAuthCoordinator`, `ClientSecureSession` | `testSwappedKeysAreNoticedByBothSides`, `testEveryBitOfTheLoginCounts`, `testNothingIsSentToAFakeMacAndTheRealOneStillWorks` |
| 녹음한 패킷 다시 보내기 | 로그인마다 새 키, UDP는 받은 번호를 기억(최근 2048개) | `HostAuthCoordinator`, `ReplayWindow` | `testReplayingPreviousAuthMessagesIsRejected` |
| 마음에 안 드는 제어 메시지만 빼기 | 양쪽이 세고 있어서 다음 메시지에서 드러남. 연결을 닫고 새로 만듦 | `E2EESession.decryptControl` | `testAControlMessageThatWasTakenOutIsNoticedByEitherSide` |
| iPad의 패킷을 가로채 영상을 자기에게 돌리기 | TCP로 로그인한 주소에서 온 UDP만 받음 | `HostAuthCoordinator.decryptActiveUDP` | `testTheVideoStaysWithTheIPadWhoeverSendsItsPackets` |
| iPad 화면에 가짜 안내문 띄우기 | 로그인 전에 오는 거절은 번호뿐이고, 글은 iPad가 고름 | `LoginRefusal` | `testTheIPadNeverShowsWordsThatSomebodyElseWrote` |
| 연결을 잔뜩 열어 맥을 막기 | 로그인 전에는 4KB, 5초, 한 주소에 4개, 모두 16개까지. UDP는 32개까지 | `ConnectionGuards`, `UDPConnectionReaper` | `testStrangersCannotUseUpTheMacsSockets`, `testDatagramsFromManyPortsCannotUseUpTheMacsSockets` |
| 이상한 패킷으로 앱 죽이기 | 모든 해석 코드를 망가진 패킷으로 시험 | `WireProtocol`, `Packets/` | `GarbageTests` |
| 계속 접속해서 기록 밀어내기 | 되풀이되는 줄은 횟수만 늘림. 누가 시도했는지 주소를 남김 | `ActivityLog` | `testKnockingAgainAndAgainDoesNotPushAnythingOut` |
| QR 코드를 찍어 먼저 접속하기, 또는 중간에 끼기 | 2분, 1회용, 맥에서 승인. 두 화면의 숫자 6자리가 같을 때만 승인 | `PairingSessionManager`, `E2EESession.pairingNumber` | `testExpiredOver2MinQRAndAlreadyUsedSingleUseQRAreRejected`, `testWhilePairingTheMacAndTheIPadShowTheSameNumber`, `testNobodyInTheMiddleCanMakeTheNumbersMatch`, `testAQRCodeIsOnlyGoodForAFewLogins` |
| 주운 iPad로 접속하기 | 키는 Touch ID나 암호 뒤의 Keychain에 있음. 10분 넘게 나가 있으면 다시 물음. 앱 전환 화면에는 맥 화면이 안 보임 | `KeychainStore`, `BiometricUnlockPolicy`, `AppSwitcherCover` | `testAfterTenMinutesAwayTheConnectionIsClosedUntilTouchID` |
| 밖의 Wi-Fi에서 맥을 찾아 들어오기 | Tailscale 터널과, 공유기까지 확인한 집 Wi-Fi에서만 접속을 받음 | `NetworkDiscovery`, `HostBindPolicy` | `testAWiFiCannotPassForTailscaleByHandingOutItsAddresses`, `testOnlyAKnownRouterMakesAWiFiTheHomeOne`, `testTheMacFindsTheRouterOfItsWiFi` |

비밀번호 관리자가 복사한 것은 iPad로 보내지 않고, 맥에서 온 클립보드는 iPad에만 둡니다. 입력 내용, 클립보드, 키, QR 내용은 로그에 남기지 않습니다. 프롬프트 입력창에 쓰다 만 글만 iPad 앱 안에 저장해 둡니다.

---

## 4. 못 막는 것

- **접속한 채 놓아둔 iPad.** 잠겨 있지 않으면 집어 든 사람이 맥을 쓸 수 있습니다. 30분 동안 입력이 없으면 맥이 끊습니다(네트워크 · 보안 탭에서 줄일 수 있음).
- **암호가 없는 iPad.** Keychain이 물어볼 것이 없어서 iPad를 주운 사람이 바로 접속할 수 있습니다.
- **맥 옆에 있는 사람.** 원격으로 쓰는 동안 맥 화면도 그대로 켜져 있습니다.
- **연결 방해.** 패킷을 버리거나 가짜 거절을 보내면 접속이 끊기거나 늦어집니다. 내용이 새지는 않습니다.
- **언제, 얼마나 쓰는지.** 암호화해도 패킷의 크기와 시각은 보입니다. 타자를 치는 박자 정도는 짐작할 수 있습니다.

---

## 5. iPad를 잃어버렸다면

1. 맥의 BeamDesk → **네트워크 · 보안** → 등록된 iPad 옆의 **[등록 해제]**. 접속 중이면 바로 끊기고, 그 iPad에 든 키는 못 쓰게 됩니다.
2. 맥이 옆에 없으면 [Tailscale 관리 화면](https://login.tailscale.com/admin/machines)에서 그 iPad를 지웁니다. 집 Wi-Fi 밖에서는 맥에 닿을 길이 없어집니다.
3. iCloud의 **나의 찾기**에서 분실 모드를 켭니다.

---

## 6. 직접 확인해 보기

```bash
swift test --filter "AttackSurfaceTests|PersonalSecurityTests|NoiseHandshakeTests|GarbageTests"
```

집 Wi-Fi로 접속하면서 맥에서 패킷을 잡아 Wireshark로 열어 볼 수도 있습니다.

```bash
sudo tcpdump -i en0 -w beamdesk.pcap port 47920
```

TCP에는 80바이트와 48바이트짜리 로그인 메시지(앞에 길이와 머리말 8바이트가 붙음)와 그 뒤의 암호문만, UDP에는 `42 4D 08 11`로 시작하는 암호문만 보여야 합니다. 이름이나 입력한 글이 보이면 버그입니다. 잡은 파일은 저장소에 올리지 않습니다.

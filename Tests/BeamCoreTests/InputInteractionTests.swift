import XCTest
@testable import BeamCore

/// Comprehensive (조작감) tests covering , Required Test #10, and Review ~#5.
final class InputInteractionTests: XCTestCase {

    // MARK: - 1. Immediate First-Tap Click & Unified MultiClickResolver (Touch / Trackpad / Mouse)

    func testMultiClickResolverFiresFirstClickImmediatelyAndChainsDoubleAndTripleClick() {
        let resolver = MultiClickResolver(maxIntervalSeconds: 0.32, maxDistancePoints: 32.0, maxClickCount: 3)

        // First tap -> IMMEDIATE clickCount 1 (no waiting for double-tap failure!)
        XCTAssertEqual(resolver.registerClick(button: 0, x: 200, y: 300, at: 1.00), 1)

        // Second tap within 0.32s and 32pt -> clickCount 2
        XCTAssertEqual(resolver.registerClick(button: 0, x: 208, y: 305, at: 1.18), 2)

        // Third tap within 0.32s and 32pt -> clickCount 3 (line selection in VS Code)
        XCTAssertEqual(resolver.registerClick(button: 0, x: 210, y: 302, at: 1.35), 3)

        // Far tap (> 32pt) -> resets to clickCount 1
        XCTAssertEqual(resolver.registerClick(button: 0, x: 350, y: 302, at: 1.45), 1)

        // Slow tap (> 0.32s) -> resets to clickCount 1
        XCTAssertEqual(resolver.registerClick(button: 0, x: 352, y: 302, at: 1.90), 1)

        // Different button -> resets to clickCount 1
        XCTAssertEqual(resolver.registerClick(button: 1, x: 352, y: 302, at: 2.00), 1)

        // Virtual trackpad relative mode uses the exact same rule
        XCTAssertEqual(resolver.registerClick(button: 0, x: -1, y: -1, isRelativeMode: true, at: 3.00), 1)
        resolver.noteRelativePointerMove(dx: 4, dy: -3)
        XCTAssertEqual(resolver.registerClick(button: 0, x: -1, y: -1, isRelativeMode: true, at: 3.15), 2)
        // Moving trackpad cursor far away resets next tap to single click
        resolver.noteRelativePointerMove(dx: 60, dy: 10)
        XCTAssertEqual(resolver.registerClick(button: 0, x: -1, y: -1, isRelativeMode: true, at: 3.25), 1)
    }

    // MARK: - 2. Drag Start Anchor Uses Initial Touch-Down Point

    func testDragStartAnchorPreservesInitialFingerDownPositionNotPostPanThreshold() {
        let anchor = DragStartAnchor()
        // Finger initially touches character 'f' at (100, 200) at t = 10.000
        anchor.recordTouchDown(x: 100.0, y: 200.0, timestamp: 10.000)

        // UIPanGestureRecognizer only enters .began after ~14pt movement at (114, 202) at t = 10.035
        let start = anchor.consumeOrFallback(currentX: 114.0, currentY: 202.0, fallbackTimestamp: 10.035)
        XCTAssertEqual(start.x, 100.0, accuracy: 0.001, "드래그 시작점은 pan 인식 위치가 아니라 손가락이 처음 닿은 위치여야 합니다.")
        XCTAssertEqual(start.y, 200.0, accuracy: 0.001)
        XCTAssertEqual(start.timestamp, 10.000, accuracy: 0.0001)

        // Once consumed, fallback uses current position safely
        let second = anchor.consumeOrFallback(currentX: 150.0, currentY: 220.0, fallbackTimestamp: 10.100)
        XCTAssertEqual(second.x, 150.0, accuracy: 0.001)
    }

    // MARK: - 3. Drag Ordering Over Same Ordered TCP Path

    func testDragEventsMustNotReorderWhenDownMoveUpUseSameOrderedPath() {
        let link = SimulatedNetworkLink(downlinkMbps: 10.0, uplinkMbps: 10.0, rttSeconds: 0.040)
        // TCP slower than UDP (35ms vs 15ms one-way) — previously caused UDP MOVE to arrive before TCP DOWN!
        link.clientToHostTCP.oneWayLatencySeconds = 0.035
        link.clientToHostUDP.oneWayLatencySeconds = 0.015

        let policy = InputRoutePolicy()
        let events: [(label: String, event: InputEvent, at: TimeInterval)] = [
            ("HOVER", .mouseMove(x: 0.1, y: 0.1, seq: 1), 0.900),
            ("DOWN", .mouseDown(button: 0, x: 0.2, y: 0.2, clickCount: 1), 1.000),
            ("MOVE1", .mouseMove(x: 0.3, y: 0.2, seq: 2), 1.005),
            ("MOVE2", .mouseMove(x: 0.4, y: 0.2, seq: 3), 1.008),
            ("UP", .mouseUp(button: 0, x: 0.4, y: 0.2), 1.010),
            ("AFTER_HOVER", .mouseMove(x: 0.5, y: 0.5, seq: 4), 1.200)
        ]

        var routes: [String: InputRoutePolicy.TransportRoute] = [:]
        for item in events {
            let route = policy.route(for: item.event)
            routes[item.label] = route
            let pkt = OuterPacket(type: route == .orderedTCP ? .encryptedControl : .encryptedMedia, payload: Data(item.label.utf8))
            if route == .orderedTCP {
                link.clientToHostTCP.enqueue(pkt, sizeBytes: 40, at: item.at)
            } else {
                link.clientToHostUDP.enqueue(pkt, sizeBytes: 40, at: item.at)
            }
        }

        XCTAssertEqual(routes["HOVER"], .fastUDP)
        XCTAssertEqual(routes["DOWN"], .orderedTCP)
        XCTAssertEqual(routes["MOVE1"], .orderedTCP, "드래그 중 이동은 누름·뗌과 같은 순서 보장(TCP) 경로로 가야 합니다.")
        XCTAssertEqual(routes["MOVE2"], .orderedTCP)
        XCTAssertEqual(routes["UP"], .orderedTCP)
        XCTAssertEqual(routes["AFTER_HOVER"], .fastUDP, "드래그 종료 후 일반 이동은 다시 저지연 UDP 경로를 써야 합니다.")

        var dragArrivalOrder: [String] = []
        var t = 0.990
        while t <= 1.150 {
            t += 0.002
            for item in link.clientToHostTCP.drainArrivals(upTo: t) {
                dragArrivalOrder.append(String(decoding: item.packet.payload, as: UTF8.self))
            }
            for item in link.clientToHostUDP.drainArrivals(upTo: t) {
                let s = String(decoding: item.packet.payload, as: UTF8.self)
                if s != "HOVER" { dragArrivalOrder.append(s) }
            }
        }
        XCTAssertEqual(dragArrivalOrder, ["DOWN", "MOVE1", "MOVE2", "UP"], "드래그 중 누름·이동·뗌의 순서가 뒤바뀌면 안 됩니다.")
    }

    // MARK: - 4. Disconnect / Background Releases Every Held Button & Key

    func testPressedInputTrackerReleasesAllHeldButtonsAndKeysOnDisconnectOrBackground() throws {
        let tracker = PressedInputTracker()
        tracker.recordMouseDown(button: 0)
        tracker.recordMouseDown(button: 1)
        tracker.recordKeyDown(macKeyCode: KeyCodeMap.macKeyC, modifiers: BeamModifiers.command.rawValue)
        tracker.recordKeyDown(macKeyCode: KeyCodeMap.macKeyLeftArrow, modifiers: 0)
        XCTAssertTrue(tracker.hasHeldInputs)

        // Release right button normally before disconnect
        tracker.recordMouseUp(button: 1)

        // Disconnect or app background -> MUST emit genuine mouseUp(0), keyUp(A), keyUp(LeftArrow)
        let releases = tracker.drainReleaseEvents(cursorX: -1, cursorY: -1)
        XCTAssertFalse(tracker.hasHeldInputs)
        XCTAssertEqual(releases.count, 3)
        XCTAssertTrue(releases.contains(.mouseUp(button: 0, x: -1, y: -1)))
        XCTAssertTrue(releases.contains(.keyUp(macKeyCode: KeyCodeMap.macKeyC, modifiers: BeamModifiers.command.rawValue)))
        XCTAssertTrue(releases.contains(.keyUp(macKeyCode: KeyCodeMap.macKeyLeftArrow, modifiers: 0)))

        // ControlMessage.releaseAllInputs roundtrips over JSON cleanly
        let encoded = try ControlMessage.releaseAllInputs.encodeInner()
        let jsonBody = encoded.subdata(in: 1..<encoded.count)
        let decoded = try ControlMessage.decodeJSON(jsonBody)
        XCTAssertEqual(decoded, .releaseAllInputs)
    }

    // MARK: - 5. Mac-Side Key Repeat, 0.3s Keepalive Cutoff & Disconnect Immediate Stop

    func testKeyHoldKeepAliveBinaryEventExistsAndRoundTrips() {
        let ev = InputEvent.keyHoldKeepAlive(macKeyCode: KeyCodeMap.macKeyLeftArrow, modifiers: BeamModifiers.option.rawValue)
        let encoded = ev.encode()
        XCTAssertEqual(encoded.count, 7)
        XCTAssertEqual(encoded.first, 11)
        XCTAssertEqual(InputEvent.decode(encoded), ev)
        XCTAssertFalse(ev.isMeasurableClickOrKey)
    }

    /// Mac generates macOS-style repeat while 0.1s keepalives arrive, and stops + releases within 0.3s if keepalive stops!
    func testMacKeyRepeatGeneratesRepeatsWhileKeepAliveFlowsAndAutoReleasesAfter0_3sSilence() {
        let repeater = MacKeyRepeatController(
            initialDelaySeconds: 0.40,
            repeatIntervalSeconds: 0.035,
            keepAliveTimeoutSeconds: 0.30
        )

        // User holds Backspace at t = 1.000
        repeater.onKeyDown(macKeyCode: KeyCodeMap.macKeyDelete, modifiers: 0, now: 1.000)

        var repeatCount = 0
        var releasedAt: TimeInterval? = nil

        // Keepalive arrives every 0.10s up to t = 1.600 (total hold 0.6s -> should emit ~5-6 repeats after 0.40s initial delay!)
        var now: TimeInterval = 1.000
        var nextKeepAlive: TimeInterval = 1.100
        while now < 1.650 {
            now += 0.015
            if now >= nextKeepAlive && nextKeepAlive <= 1.605 {
                repeater.onKeepAlive(macKeyCode: KeyCodeMap.macKeyDelete, modifiers: 0, now: now)
                nextKeepAlive += 0.100
            }
            for act in repeater.tick(now: now) {
                switch act {
                case let .repeatKeyDown(code, _):
                    XCTAssertEqual(code, KeyCodeMap.macKeyDelete)
                    repeatCount += 1
                case .releaseKey:
                    XCTFail("유지 신호가 0.1초마다 오는 동안 키가 풀리면 안 됩니다 (t=\(now)).")
                }
            }
        }
        XCTAssertGreaterThanOrEqual(repeatCount, 5, "0.4초 초기 지연 뒤 방향키/지우기/글자 키가 반복되어야 합니다.")

        // Now STOP keepalives (simulating late keyUp or silent packet drop; last keepalive was ~1.605s)!
        // Must stop repeating and release key at ~1.905s (0.30s silence) and emit ZERO repeats afterward!
        var repeatsAfterRelease = 0
        while now < 2.300 {
            now += 0.015
            for act in repeater.tick(now: now) {
                switch act {
                case .repeatKeyDown:
                    if releasedAt != nil { repeatsAfterRelease += 1 }
                case let .releaseKey(code, _):
                    XCTAssertEqual(code, KeyCodeMap.macKeyDelete)
                    releasedAt = now
                }
            }
        }
        let rel = try! XCTUnwrap(releasedAt, "0.3초간 유지 신호가 없으면 맥이 반복을 멈추고 키를 떼야 합니다.")
        XCTAssertLessThanOrEqual(rel - 1.605, 0.35, "0.3초 무신호 후 즉시 키가 해제되어야 합니다.")
        XCTAssertEqual(repeatsAfterRelease, 0, "키 해제 이후에는 반복 입력이 절대 나오면 안 됩니다.")
        XCTAssertFalse(repeater.hasHeldKeys)
    }

    /// Required Test #10: "키를 누른 상태에서 연결이 끊기면 맥에서 반복 입력이 즉시 멈춤"
    func testMacKeyRepeatStopsImmediatelyOnDisconnectWhileKeyIsHeld() {
        let repeater = MacKeyRepeatController(
            initialDelaySeconds: 0.40,
            repeatIntervalSeconds: 0.035,
            keepAliveTimeoutSeconds: 0.30
        )

        // Hold Right Arrow and verify active repeating
        repeater.onKeyDown(macKeyCode: KeyCodeMap.macKeyRightArrow, modifiers: 0, now: 0.0)
        repeater.onKeepAlive(macKeyCode: KeyCodeMap.macKeyRightArrow, modifiers: 0, now: 0.10)
        repeater.onKeepAlive(macKeyCode: KeyCodeMap.macKeyRightArrow, modifiers: 0, now: 0.20)
        repeater.onKeepAlive(macKeyCode: KeyCodeMap.macKeyRightArrow, modifiers: 0, now: 0.30)
        repeater.onKeepAlive(macKeyCode: KeyCodeMap.macKeyRightArrow, modifiers: 0, now: 0.40)

        let firstRepeat = repeater.tick(now: 0.42)
        XCTAssertEqual(firstRepeat, [.repeatKeyDown(macKeyCode: KeyCodeMap.macKeyRightArrow, modifiers: 0)])

        // Sudden DISCONNECT at t = 0.43 while Right Arrow is STILL held!
        let disconnectReleases = repeater.releaseAll()
        XCTAssertEqual(disconnectReleases, [.releaseKey(macKeyCode: KeyCodeMap.macKeyRightArrow, modifiers: 0)])
        XCTAssertFalse(repeater.hasHeldKeys)

        // Immediately and for the next 2 seconds: ZERO further repeat events!
        for step in 1...100 {
            let t = 0.43 + Double(step) * 0.02
            XCTAssertTrue(repeater.tick(now: t).isEmpty, "연결이 끊긴 뒤에는 반복 입력이 즉시 멈춰야 합니다 (t=\(t)).")
        }
    }

    /// Modifier keys themselves never auto-repeat, yet are released cleanly on timeout or disconnect.
    func testModifierKeysDoNotAutoRepeatButReleaseOnDisconnect() {
        let repeater = MacKeyRepeatController()
        let leftCmd: UInt16 = 0x37
        repeater.onKeyDown(macKeyCode: leftCmd, modifiers: BeamModifiers.command.rawValue, now: 0.0)
        repeater.onKeepAlive(macKeyCode: leftCmd, modifiers: BeamModifiers.command.rawValue, now: 0.1)
        repeater.onKeepAlive(macKeyCode: leftCmd, modifiers: BeamModifiers.command.rawValue, now: 0.2)
        repeater.onKeepAlive(macKeyCode: leftCmd, modifiers: BeamModifiers.command.rawValue, now: 0.3)
        repeater.onKeepAlive(macKeyCode: leftCmd, modifiers: BeamModifiers.command.rawValue, now: 0.4)
        XCTAssertTrue(repeater.tick(now: 0.45).isEmpty, "수정자 키(⌘/⇧/⌥/⌃) 자체는 반복 입력을 발생시키면 안 됩니다.")
        XCTAssertEqual(repeater.releaseAll(), [.releaseKey(macKeyCode: leftCmd, modifiers: BeamModifiers.command.rawValue)])
    }

    // MARK: - 6. Soft Keyboard Korean Hangul IME Composition (No Jamo Splitting)

    func testSoftKeyboardIMEHandlesMarkedKoreanCompositionWithoutSplittingJamo() {
        let ime = SoftKeyboardIMEProcessor()
        let s = SoftKeyboardIMEProcessor.sentinel
        var macBuffer = ""

        func apply(_ action: SoftKeyboardIMEProcessor.Action) {
            for _ in 0..<action.backspaceCount where !macBuffer.isEmpty {
                macBuffer.removeLast()
            }
            macBuffer.append(action.textToCommit)
        }

        // Standard iPadOS Korean 2-Set composition for "안녕\n":
        // 1. ㅇ (marked at UTF-16 offset 1)
        let a1 = ime.processUpdate(fullText: "\(s)ㅇ", markedStartUTF16Offset: 1)
        XCTAssertFalse(a1.shouldResetFieldToSentinel, "한글 조합 중(markedTextRange != nil)에는 입력창을 초기화하면 안 됩니다.")
        apply(a1)

        // 2. 아 (marked at offset 1)
        apply(ime.processUpdate(fullText: "\(s)아", markedStartUTF16Offset: 1))
        // 3. 안 (marked at offset 1)
        apply(ime.processUpdate(fullText: "\(s)안", markedStartUTF16Offset: 1))
        XCTAssertEqual(macBuffer, "")

        // 4. User types ㄴ -> "안" commits BEFORE marked "ㄴ" (markedStart = 2)!
        let a4 = ime.processUpdate(fullText: "\(s)안ㄴ", markedStartUTF16Offset: 2)
        XCTAssertEqual(a4.textToCommit, "안", "확정된 앞 음절 '안'은 조합을 깨지 않고 즉시 전송되어야 합니다.")
        XCTAssertFalse(a4.shouldResetFieldToSentinel)
        apply(a4)
        XCTAssertEqual(macBuffer, "안")

        // 5. 안녀 -> 안녕 (markedStart = 2)
        apply(ime.processUpdate(fullText: "\(s)안녀", markedStartUTF16Offset: 2))
        apply(ime.processUpdate(fullText: "\(s)안녕", markedStartUTF16Offset: 2))

        // 6. User presses Return while "녕" is still marked -> commitAndReset commits "녕" BEFORE Return!
        let flush = ime.commitAndReset(fullText: "\(s)안녕")
        XCTAssertEqual(flush.textToCommit, "녕")
        XCTAssertTrue(flush.shouldResetFieldToSentinel)
        apply(flush)
        XCTAssertEqual(macBuffer, "안녕", "완성된 한글 음절이 자모 분리나 누락 없이 그대로 입력되어야 합니다.")
    }

    func testSoftKeyboardIMEDiffHandlesUnmarkedHangulMutationWithoutSplittingJamo() {
        let ime = SoftKeyboardIMEProcessor()
        let s = SoftKeyboardIMEProcessor.sentinel
        var macBuffer = ""

        func apply(_ action: SoftKeyboardIMEProcessor.Action) {
            for _ in 0..<action.backspaceCount where !macBuffer.isEmpty {
                macBuffer.removeLast()
            }
            macBuffer.append(action.textToCommit)
        }

        // Simulate keyboard that updates Hangul directly with markedTextRange == nil ("ㅎ" -> "하" -> "한" -> "한 ")
        let r1 = ime.processUpdate(fullText: "\(s)ㅎ", markedStartUTF16Offset: nil)
        XCTAssertFalse(r1.shouldResetFieldToSentinel, "단독 한글 자모 뒤에서 필드를 초기화하면 다음 모음과 조합이 끊어집니다.")
        apply(r1)
        XCTAssertEqual(macBuffer, "ㅎ")

        let r2 = ime.processUpdate(fullText: "\(s)하", markedStartUTF16Offset: nil)
        XCTAssertFalse(r2.shouldResetFieldToSentinel)
        apply(r2)
        XCTAssertEqual(macBuffer, "하")

        let r3 = ime.processUpdate(fullText: "\(s)한", markedStartUTF16Offset: nil)
        XCTAssertFalse(r3.shouldResetFieldToSentinel)
        apply(r3)
        XCTAssertEqual(macBuffer, "한")

        let r4 = ime.processUpdate(fullText: "\(s)한 ", markedStartUTF16Offset: nil)
        XCTAssertTrue(r4.shouldResetFieldToSentinel, "공백 경계에서만 안전하게 필드를 초기화합니다.")
        apply(r4)
        XCTAssertEqual(macBuffer, "한 ", "markedTextRange가 nil인 키보드에서도 자모가 'ㅎㅏㄴ'으로 분리되지 않아야 합니다.")

        // Backspace deleting sentinel when empty sends exactly 1 Delete key
        let bs = ime.processUpdate(fullText: "", markedStartUTF16Offset: nil)
        XCTAssertEqual(bs.backspaceCount, 1)
        XCTAssertTrue(bs.shouldResetFieldToSentinel)
    }

    // MARK: - 7. Complete Coding Shortcut Catalog & HID Mappings

    func testCodingShortcutCatalogAndHIDMappingsAreComplete() {
        let requiredIDs: Set<String> = [
            "cmd-p", "cmd-shift-p", "cmd-s", "cmd-w", "cmd-f", "cmd-shift-f",
            "cmd-slash", "cmd-d", "cmd-b", "cmd-z", "cmd-shift-z", "ctrl-backtick",
            "opt-left", "opt-right", "opt-up", "opt-down",
            "cmd-left", "cmd-right", "cmd-up", "cmd-down",
            "esc", "tab", "shift-tab", "input-switch"
        ]
        let catalogIDs = Set(CodingShortcutCatalog.all.map(\.id))
        XCTAssertTrue(requiredIDs.isSubset(of: catalogIDs), "명세 7절 코딩 단축키 18종(방향키 포함 24개 항목)이 모두 등록되어야 합니다.")

        // Verify exact HID -> macOS virtual key code mappings
        XCTAssertEqual(KeyCodeMap.macKeyCode(fromHIDUsage: 0x13), KeyCodeMap.macKeyP)
        XCTAssertEqual(KeyCodeMap.macKeyCode(fromHIDUsage: 0x16), KeyCodeMap.macKeyS)
        XCTAssertEqual(KeyCodeMap.macKeyCode(fromHIDUsage: 0x1A), KeyCodeMap.macKeyW)
        XCTAssertEqual(KeyCodeMap.macKeyCode(fromHIDUsage: 0x09), KeyCodeMap.macKeyF)
        XCTAssertEqual(KeyCodeMap.macKeyCode(fromHIDUsage: 0x38), KeyCodeMap.macKeySlash)
        XCTAssertEqual(KeyCodeMap.macKeyCode(fromHIDUsage: 0x07), KeyCodeMap.macKeyD)
        XCTAssertEqual(KeyCodeMap.macKeyCode(fromHIDUsage: 0x05), KeyCodeMap.macKeyB)
        XCTAssertEqual(KeyCodeMap.macKeyCode(fromHIDUsage: 0x1D), KeyCodeMap.macKeyZ)
        XCTAssertEqual(KeyCodeMap.macKeyCode(fromHIDUsage: 0x35), KeyCodeMap.macKeyGrave)
        XCTAssertEqual(KeyCodeMap.macKeyCode(fromHIDUsage: 0x29), KeyCodeMap.macKeyEscape)
        XCTAssertEqual(KeyCodeMap.macKeyCode(fromHIDUsage: 0x2B), KeyCodeMap.macKeyTab)
    }

    /// The Mac does not react to a Caps Lock that comes from an app, so neither key may be sent as a key.
    func testCapsLockAndTheKoreanKeySwitchTheLanguageInsteadOfBeingTyped() {
        for hidUsage in [0x39, 0x90] {
            XCTAssertTrue(KeyCodeMap.switchesInputSource(hidUsage: hidUsage))
            XCTAssertNil(KeyCodeMap.macKeyCode(fromHIDUsage: hidUsage))
        }
        XCTAssertFalse(KeyCodeMap.switchesInputSource(hidUsage: 0x2C), "스페이스바는 글자입니다.")
    }

    /// On a Korean K380 the 한/영 key is the right ⌘ of an iPad.
    func testTheRightCommandKeyAloneIsTheKoreanKey() {
        let command = KeyCodeMap.macKeyRightCommand
        var tap = LoneKeyTap(macKeyCode: command)
        tap.keyDown(command, at: 10)
        XCTAssertTrue(tap.keyUp(command, at: 10.12))
        XCTAssertFalse(tap.keyUp(command, at: 10.13), "한 번 누르면 한 번만 바뀝니다.")
    }

    func testTheRightCommandKeyIsStillAModifier() {
        let command = KeyCodeMap.macKeyRightCommand
        var tap = LoneKeyTap(macKeyCode: command)

        tap.keyDown(command, at: 10)
        tap.keyDown(KeyCodeMap.macKeyS, at: 10.05)
        XCTAssertFalse(tap.keyUp(KeyCodeMap.macKeyS, at: 10.1))
        XCTAssertFalse(tap.keyUp(command, at: 10.15), "⌘S")

        tap.keyDown(command, at: 20)
        tap.somethingElseHappened()
        XCTAssertFalse(tap.keyUp(command, at: 20.1), "⌘를 누르고 클릭")

        tap.keyDown(command, at: 30)
        XCTAssertFalse(tap.keyUp(command, at: 30.6), "누르고 있다가 마음을 바꿈")

        tap.keyDown(KeyCodeMap.macKeyS, at: 40)
        tap.keyDown(command, at: 40.05)
        XCTAssertFalse(tap.keyUp(command, at: 40.1), "다른 키를 누른 채로")
        XCTAssertFalse(tap.keyUp(KeyCodeMap.macKeyS, at: 40.15))
        tap.keyDown(command, at: 50)
        XCTAssertTrue(tap.keyUp(command, at: 50.1))
    }

    // MARK: - Scrolling

    func testScrollEventsCarryTheirPosition() {
        for event: InputEvent in [
            .scroll(dx: 1.5, dy: -22.25, isPrecise: true, x: 0.25, y: 0.75),
            .scroll(dx: 0, dy: 3, isPrecise: false),
            .scrollEnd(vx: 0, vy: -1_800)
        ] {
            XCTAssertEqual(InputEvent.decode(event.encode()), event)
        }
        XCTAssertNil(InputEvent.decode(InputEvent.scroll(dx: 1, dy: 1, isPrecise: true).encode().dropLast()))
    }

    func testStoppingAScrollIsNeverLostWhileTheRestTakesTheFastRoute() {
        let routes = InputRoutePolicy()
        XCTAssertEqual(routes.route(for: .scroll(dx: 0, dy: 1, isPrecise: true)), .fastUDP)
        XCTAssertEqual(routes.route(for: .scrollEnd(vx: 0, vy: 900)), .fastUDP)
        XCTAssertEqual(routes.route(for: .scrollEnd(vx: 0, vy: 0)), .orderedTCP)
    }

    func testAFlickRunsOutLikeOnIPadOS() throws {
        var momentum = try XCTUnwrap(ScrollMomentum(vx: 0, vy: -1_000))
        var distance = 0.0, time = 0.0, previousStep = -Double.infinity
        while let step = momentum.advance(by: 0.008) {
            XCTAssertEqual(step.dx, 0)
            XCTAssertLessThan(step.dy, 0, "방향이 바뀌면 안 됩니다.")
            XCTAssertGreaterThan(step.dy, previousStep, "계속 느려져야 합니다.")
            previousStep = step.dy
            distance += step.dy
            time += 0.008
            XCTAssertLessThan(time, 5)
        }
        XCTAssertEqual(distance, -500, accuracy: 15) // UIScrollView covers about half a second's worth of the speed
        XCTAssertEqual(time, 2.1, accuracy: 0.3)
        XCTAssertEqual(try XCTUnwrap(ScrollMomentum(vx: 0, vy: -1_000)).remainingTime, time, accuracy: 0.05)
    }

    func testTheDistanceOfAFlickDoesNotDependOnTheTimer() throws {
        func total(every interval: TimeInterval) throws -> Double {
            var momentum = try XCTUnwrap(ScrollMomentum(vx: 600, vy: 800))
            var sum = 0.0
            while let step = momentum.advance(by: interval) { sum += step.dx }
            return sum
        }
        XCTAssertEqual(try total(every: 0.008), try total(every: 0.03), accuracy: 6)
    }

    func testLiftingTheFingersSlowlyHasNoMomentum() {
        XCTAssertNil(ScrollMomentum(vx: 20, vy: -30))
        XCTAssertNil(ScrollMomentum(vx: 0, vy: 0))
        XCTAssertNil(ScrollMomentum(vx: .nan, vy: .infinity), "망가진 값으로 끝없이 스크롤하면 안 됩니다.")
    }

    func testSlowScrollingDoesNotLoseFractionsOfAPixel() {
        var remainder = PixelRemainder()
        var total = 0
        for _ in 0..<100 { total += Int(remainder.take(dx: 0, dy: 0.3).dy) }
        XCTAssertEqual(total, 30, accuracy: 1)
        let big = remainder.take(dx: .greatestFiniteMagnitude, dy: .nan)
        XCTAssertLessThanOrEqual(abs(Int(big.dx)), 10_000, "망가진 값이 프로그램을 멈추게 하면 안 됩니다.")
        XCTAssertEqual(big.dy, 0)
    }

    func testLongTextIsCutBetweenCharactersNeverInsideAnEmoji() {
        let text = "한글과 이모지 123👩🏽‍💻👨‍👩‍👧‍👦 가나다라마바사아자차카타파하 🇰🇷🇰🇷🇰🇷🇰🇷🇰🇷 끝"
        let chunks = TypedTextChunks.split(text, maxUTF16Units: 16)
        XCTAssertEqual(chunks.joined(), text)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.utf16.count, 16)
            XCTAssertFalse(chunk.isEmpty)
        }
        XCTAssertEqual(chunks.map(\.count).reduce(0, +), text.count, "이모지 하나가 둘로 갈라지면 안 됩니다.")
        XCTAssertEqual(TypedTextChunks.split("짧은 글", maxUTF16Units: 16), ["짧은 글"])
    }

    func testACharacterLongerThanOneEventIsStillCutBetweenCodePoints() {
        let zalgo = "e" + String(repeating: "\u{0301}", count: 20) + "💡"
        let chunks = TypedTextChunks.split(zalgo, maxUTF16Units: 16)
        XCTAssertEqual(chunks.flatMap { Array($0.unicodeScalars) }, Array(zalgo.unicodeScalars))
        XCTAssertTrue(chunks.allSatisfy { $0.utf16.count <= 16 })
    }
}

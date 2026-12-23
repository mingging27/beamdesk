import XCTest
@testable import BeamCore

/// Comprehensive Step 4.1 tests covering review fixes [A]#2, #3, #4, #5, #8, #9.
final class Step4_1RedTests: XCTestCase {

    // MARK: - [A]#2: Pipeline Generation Isolation Prevents Stale Callback Leaks

    func testStalePipelineCallbackDoesNotLeakPendingEncodeCountAfterReconfigure() {
        let flow = InFlightFrameController(targetFPS: 60, defaultInitialRTTMs: 20)
        let gen0 = flow.currentPipelineGeneration

        // Old pipeline (gen0) begins encoding a frame
        XCTAssertTrue(flow.didBeginEncoding(fromPendingSlot: false, generation: gen0))
        XCTAssertEqual(flow.inFlightCount, 1)

        // Encoder stops & pipeline reconfigures -> bumps generation to gen1 and resets pendingEncodeCount = 0
        let gen1 = flow.onPipelineReconfigured(targetFPS: 60)
        XCTAssertGreaterThan(gen1, gen0)
        XCTAssertEqual(flow.inFlightCount, 0)

        // Stale gen0 capture tries to begin encoding -> REJECTED!
        XCTAssertFalse(flow.didBeginEncoding(fromPendingSlot: false, generation: gen0))
        XCTAssertEqual(flow.inFlightCount, 0)

        // Stale gen0 callback arrives late -> REJECTED without adding ghost unacked frame or mutating pendingEncodeCount!
        XCTAssertFalse(flow.didSubmitFrame(frameID: 10, wireBytes: 5_000, fromPendingEncode: true, generation: gen0, now: 2.0))
        flow.didDropBeforeOutput(generation: gen0)
        XCTAssertEqual(flow.inFlightCount, 0, "이전 세대 파이프라인의 콜백이 새 파이프라인의 전송 중 개수를 오염시키면 안 됩니다.")

        // Current gen1 frame works normally and drains cleanly to 0 on ACK
        XCTAssertTrue(flow.didBeginEncoding(fromPendingSlot: false, generation: gen1))
        XCTAssertEqual(flow.inFlightCount, 1)
        XCTAssertTrue(flow.didSubmitFrame(frameID: 11, wireBytes: 5_000, fromPendingEncode: true, generation: gen1, now: 2.05))
        XCTAssertEqual(flow.inFlightCount, 1)
        let ack = flow.onFrameAck(FrameAckPacket(latestProcessedFrameID: 11), now: 2.08)
        XCTAssertTrue(ack.accepted)
        XCTAssertEqual(flow.inFlightCount, 0)
    }

    // MARK: - [A]#3: PipelineRestartCoalescer Never Clears `isRunning` While Active

    func testPipelineRestartCoalescerDoesNotAllowOverlapAfterDisconnectCancel() {
        let coalescer = PipelineRestartCoalescer()
        XCTAssertTrue(coalescer.requestRestart(), "1번 재시작 시작")
        XCTAssertTrue(coalescer.isCurrentlyRunning)

        // Simulates disconnectClient cancelling pending follow-ups while 1번 is STILL mid-flight!
        coalescer.cancelPending()
        XCTAssertTrue(coalescer.isCurrentlyRunning, "실행 중 표시는 작업이 실제로 끝날 때만 지워야 합니다.")

        // New restart request while 1번 is STILL running -> MUST coalesce (return false), NEVER overlap!
        XCTAssertFalse(
            coalescer.requestRestart(),
            "실행 중인 재시작이 끝나기 전에는 취소/초기화 후에도 새 재시작이 겹쳐 실행되면 안 됩니다."
        )

        // When 1번 finishes, it repeats ONCE for the queued request, then cleanly marks idle
        XCTAssertTrue(coalescer.finishPassAndShouldRepeat())
        XCTAssertFalse(coalescer.finishPassAndShouldRepeat())
        XCTAssertFalse(coalescer.isCurrentlyRunning)
        XCTAssertTrue(coalescer.requestRestart(), "이전 실행이 완전히 끝난 뒤에는 새 재시작이 실행되어야 합니다.")
    }

    // MARK: - [A]#4: Commit & Reset Korean IME Before Click / Drag / Navigation / Shortcut / Virtual Bar

    func testKoreanClickBetweenSyllablesDoesNotSendBackspace() {
        // Test BOTH unmarked ("하" already committed) AND marked ("하" still composing) scenarios!
        let s = SoftKeyboardIMEProcessor.sentinel

        // Scenario A: Unmarked "하" -> click elsewhere -> type "ㄴ"
        do {
            let ime = SoftKeyboardIMEProcessor()
            let a1 = ime.processUpdate(fullText: "\(s)하", markedStartUTF16Offset: nil)
            XCTAssertEqual(a1.textToCommit, "하")
            XCTAssertEqual(a1.backspaceCount, 0)

            // Before click: commitAndReset flushes nothing extra and clears diff buffer + requests sentinel reset
            let beforeClick = ime.commitAndReset(fullText: "\(s)하")
            XCTAssertEqual(beforeClick.backspaceCount, 0)
            XCTAssertEqual(beforeClick.textToCommit, "")
            XCTAssertTrue(beforeClick.shouldResetFieldToSentinel)

            // After click: user types "ㄴ" into reset sentinel field -> ZERO Backspaces!
            let a2 = ime.processUpdate(fullText: "\(s)ㄴ", markedStartUTF16Offset: nil)
            XCTAssertEqual(a2.backspaceCount, 0, "'하' 입력 → 다른 위치 클릭 → 'ㄴ' 입력 시 Backspace를 보내면 안 됩니다.")
            XCTAssertEqual(a2.textToCommit, "ㄴ")
        }

        // Scenario B: Marked "하" (markedStart = 1) -> click elsewhere -> type "ㄴ"
        do {
            let ime = SoftKeyboardIMEProcessor()
            let a1 = ime.processUpdate(fullText: "\(s)하", markedStartUTF16Offset: 1)
            XCTAssertEqual(a1.textToCommit, "")

            // Before click: commitAndReset commits pending "하" FIRST and resets field + processor
            let beforeClick = ime.commitAndReset(fullText: "\(s)하")
            XCTAssertEqual(beforeClick.backspaceCount, 0)
            XCTAssertEqual(beforeClick.textToCommit, "하", "클릭 전에 조합 중이던 '하'를 먼저 확정해 보내야 합니다.")
            XCTAssertTrue(beforeClick.shouldResetFieldToSentinel)

            // After click: user types "ㄴ" -> ZERO Backspaces!
            let a2 = ime.processUpdate(fullText: "\(s)ㄴ", markedStartUTF16Offset: nil)
            XCTAssertEqual(a2.backspaceCount, 0, "조합 중 클릭 후 'ㄴ' 입력 시 Backspace를 보내면 안 됩니다.")
            XCTAssertEqual(a2.textToCommit, "ㄴ")
        }
    }

    // MARK: - [A]#5: Tiny Cursor Blink Never Resets In-Progress Sharpening (60s @ 80ms RTT, 0.5s Blink -> 1 Full Run)

    func testSharpeningCompletesOnceDespiteBlinkingCursorEvery0_5sAt80msRTTFor60Seconds() {
        let sharpener = StaticScreenSharpener(idleTriggerSeconds: 0.20, passIntervalSeconds: 0.10, maxPasses: 3)
        let rtt: TimeInterval = 0.080

        // Real screen motion stops at t = 0.000
        sharpener.onScreenChanged(now: 0.000, dirtyAreaRatio: 0.50)

        var now: TimeInterval = 0.000
        var nextCursorBlink: TimeInterval = 0.250 // Hits RIGHT WHILE sharpening is in progress!
        var inFlightUntil: TimeInterval = -.infinity
        var totalPassesFired = 0
        var pass1Count = 0

        while now < 60.0 {
            now += 0.010
            if now >= nextCursorBlink {
                nextCursorBlink += 0.500
                // Tiny blinking cursor (< 0.5% screen area)
                sharpener.onScreenChanged(now: now, dirtyAreaRatio: 0.0004)
            }
            let inFlight = (now < inFlightUntil) ? 1 : 0
            if let pass = sharpener.nextPassIfDue(now: now, bandwidthBytesPerSec: 1_000_000, inFlightCount: inFlight) {
                totalPassesFired += 1
                if pass.passIndex == 1 { pass1Count += 1 }
                inFlightUntil = now + rtt
            }
        }

        XCTAssertEqual(pass1Count, 1, "60초 동안 커서가 0.5초마다 깜빡여도 전체 선명화는 1회만 실행되어야 합니다 (실측: \(pass1Count)회).")
        XCTAssertEqual(totalPassesFired, 3, "전체 선명화 1회(3패스) 완료 후 더 이상 반복되면 안 됩니다 (실측: \(totalPassesFired)패스).")
    }

    // MARK: - [A]#8: Shortcut Deduplication via Held Keys (Both Orders, Ignore Repeat UIKeyCommand, Ignore Caps Lock)

    func testShortcutDeduplicatorHandlesBothOrdersIgnoresRepeatsAndIgnoresCapsLock() {
        let dedup = KeyboardShortcutDeduplicator()

        // Order 1: pressesBegan FIRST -> UIKeyCommand repeats while held -> pressesEnded
        // Even with Caps Lock enabled on pressesBegan and disabled on UIKeyCommand!
        XCTAssertTrue(dedup.onPressesBegan(macKeyCode: KeyCodeMap.macKeyP, modifiers: [.command, .capsLock]))
        XCTAssertFalse(dedup.onUIKeyCommand(macKeyCode: KeyCodeMap.macKeyP, modifiers: [.command]), "pressesBegan 이후 온 UIKeyCommand는 무시해야 합니다.")
        XCTAssertFalse(dedup.onUIKeyCommand(macKeyCode: KeyCodeMap.macKeyP, modifiers: [.command]), "누르고 있는 동안 반복해서 오는 UIKeyCommand도 무시해야 합니다.")
        XCTAssertFalse(dedup.onUIKeyCommand(macKeyCode: KeyCodeMap.macKeyP, modifiers: [.command, .capsLock]))
        let released1 = dedup.onPressesEndedOrCancelled(macKeyCode: KeyCodeMap.macKeyP, fallbackModifiers: [.command, .capsLock])
        XCTAssertEqual(released1, .command, "Caps Lock 비트는 비교 및 해제 수정자에서 제외되어야 합니다.")
        XCTAssertTrue(dedup.heldKeys.isEmpty)

        // Order 2: UIKeyCommand FIRST -> pressesBegan arrives right after -> repeat UIKeyCommand -> pressesEnded
        XCTAssertTrue(dedup.onUIKeyCommand(macKeyCode: KeyCodeMap.macKeyS, modifiers: [.command]))
        XCTAssertFalse(dedup.onPressesBegan(macKeyCode: KeyCodeMap.macKeyS, modifiers: [.command, .capsLock]), "UIKeyCommand가 먼저 보냈으면 같은 누름의 pressesBegan은 중복 전송하면 안 됩니다.")
        XCTAssertTrue(dedup.finishCommandDispatchTurn().isEmpty, "pressesBegan이 인수했으므로 자동 keyUp을 미리 보내면 안 됩니다.")
        XCTAssertFalse(dedup.onUIKeyCommand(macKeyCode: KeyCodeMap.macKeyS, modifiers: [.command]))
        let released2 = dedup.onPressesEndedOrCancelled(macKeyCode: KeyCodeMap.macKeyS, fallbackModifiers: [.command])
        XCTAssertEqual(released2, .command)

        // Order 3: OS-only UIKeyCommand (pressesBegan & pressesEnded never arrive) -> finishCommandDispatchTurn releases cleanly
        XCTAssertTrue(dedup.onUIKeyCommand(macKeyCode: KeyCodeMap.macKeyW, modifiers: [.command]))
        let autoReleased = dedup.finishCommandDispatchTurn()
        XCTAssertEqual(autoReleased.count, 1)
        XCTAssertEqual(autoReleased.first?.macKeyCode, KeyCodeMap.macKeyW)
        // Next press of Cmd+W works immediately!
        XCTAssertTrue(dedup.onUIKeyCommand(macKeyCode: KeyCodeMap.macKeyW, modifiers: [.command]))
        _ = dedup.finishCommandDispatchTurn()
    }

    // MARK: - [A]#9: Keyframe-Pacing Deferrals Excluded From `deferredCaptureRatio1s`

    func testKeyframePacingDeferralExcludedFromDeferredCaptureRatio1s() {
        let flow = InFlightFrameController(targetFPS: 60, defaultInitialRTTMs: 20)

        // 10 normal captures succeed
        for i in 0..<10 {
            _ = flow.onCaptureArrival(now: 1.0 + Double(i) * 0.016, isSendingKeyframe: false)
        }
        // 10 captures deferred ONLY because a keyframe is currently transmitting
        for i in 0..<10 {
            let dec = flow.onCaptureArrival(now: 1.2 + Double(i) * 0.016, isSendingKeyframe: true)
            XCTAssertEqual(dec, .deferToWaitingSlot)
        }

        let ratio = flow.deferredCaptureRatio1s(now: 1.4)
        XCTAssertEqual(ratio, 0.0, accuracy: 0.001, "키프레임 전송 때문에 밀린 캡처는 deferredCaptureRatio1s에서 제외해야 합니다 (실측: \(ratio)).")
    }

    // MARK: - [A] Check 4 Root Cause: High-RTT (80ms) Clean 8 Mbps Link With Small App-Limited P-Frames Must NOT Self-Strangle

    func testHighRTT8MbpsSmallFramesDoesNotSelfStrangleOrCollapseQuality() {
        let flow = InFlightFrameController(targetFPS: 60, defaultInitialRTTMs: 30)
        let qc = CodingQualityController(initialFPS: 60, initialBitrateKbps: 12_000, maxBitrateKbps: 12_000, nativeLongEdge: 2360)
        let seq = MonotonicFrameSequence()
        let clientAck = ClientAckAccumulator()

        var now: TimeInterval = 0.0
        var nextCap: TimeInterval = 0.0
        var pendingCap = false
        var deferredMax1s: Double = 0

        let downlink = SimulatedPipe<UInt32>(bandwidthMbps: 8.0, oneWayLatencySeconds: 0.040)
        let uplink = SimulatedPipe<FrameAckPacket>(bandwidthMbps: 8.0, oneWayLatencySeconds: 0.040)

        func submitFrame(isKey: Bool, fromPending: Bool, at t: TimeInterval) {
            let fid = seq.next()
            // Initial 90KB keyframe, then realistic variable-size HEVC scrolling P-frames (2KB~18KB, avg ~250KB/s = 2 Mbps << 8 Mbps!)
            let bytes: Int
            if isKey {
                bytes = 90_000
            } else if fid % 8 == 0 {
                bytes = 18_000
            } else {
                bytes = 2_200
            }
            flow.didSubmitFrame(frameID: fid, wireBytes: bytes, fromPendingSlot: fromPending, now: t)
            downlink.enqueue(fid, sizeBytes: bytes, at: t)
        }

        while now < 15.0 {
            now += 0.002
            let interval = 1.0 / Double(max(15, qc.currentFPS))
            while nextCap <= now {
                nextCap += interval
                switch flow.onCaptureArrival(now: now, isSendingKeyframe: false) {
                case .encodeImmediately:
                    pendingCap = false
                    submitFrame(isKey: seq.current == 0, fromPending: false, at: now)
                case .deferToWaitingSlot:
                    pendingCap = true
                }
            }
            for arr in downlink.drainArrivals(upTo: now) {
                if let ack = clientAck.markProcessed(frameID: arr.packet, hostTimestampUs: UInt64(arr.deliverAt * 1_000_000)) {
                    uplink.enqueue(ack, sizeBytes: 48, at: arr.deliverAt + 0.003)
                }
            }
            for arr in uplink.drainArrivals(upTo: now) {
                let res = flow.onFrameAck(arr.packet, now: arr.deliverAt)
                if res.accepted {
                    if let rtt = res.measuredRTTMs, let sentAt = res.ackedFrameSentAt {
                        qc.recordUDPAck(rttMs: rtt, frameSentAt: sentAt, throughputBytesPerSec: res.measuredThroughputBytesPerSec, now: arr.deliverAt)
                    }
                    let defRatio = flow.deferredCaptureRatio1s(now: arr.deliverAt)
                    if arr.deliverAt > 1.5 { deferredMax1s = max(deferredMax1s, defRatio) }
                    let dec = qc.evaluate(
                        now: arr.deliverAt,
                        lossRate1s: 0.0,
                        lossSampleCount1s: 60,
                        deferredCaptureRatio1s: defRatio,
                        throughputBytesPerSec: res.measuredThroughputBytesPerSec,
                        isAckStalled: false
                    )
                    if dec.fpsChanged { flow.updateTargetFPS(dec.targetFPS) }
                    if res.shouldDrainPendingSlot && pendingCap && flow.canEncodeNow(now: arr.deliverAt) {
                        pendingCap = false
                        submitFrame(isKey: false, fromPending: true, at: arr.deliverAt)
                    }
                }
            }
        }
        XCTAssertLessThan(deferredMax1s, 0.10, "80ms RTT · 8Mbps 여유 링크에서 작은 P-프레임 때문에 바이트 한도가 자가 목조름하면 안 됩니다 (maxDefRatio=\(String(format: "%.2f", deferredMax1s))).")
        XCTAssertEqual(qc.currentFPS, 60, "큐잉 지연이 없는 80ms RTT · 8Mbps 링크에서 FPS가 내려가면 안 됩니다 (실측: \(qc.currentFPS)).")
        XCTAssertEqual(qc.currentBitrateKbps, 12_000, "큐잉 지연이 없는 80ms RTT · 8Mbps 링크에서 비트레이트가 내려가면 안 됩니다 (실측: \(qc.currentBitrateKbps)).")
        XCTAssertEqual(qc.currentLongEdge, 2360, "큐잉 지연이 없는 80ms RTT · 8Mbps 링크에서 해상도가 내려가면 안 됩니다 (실측: \(qc.currentLongEdge)).")
        let pacingAt15s = flow.pacingBandwidthBytesPerSec(isCongested: qc.isCurrentlyCongested, fallbackKbps: qc.currentBitrateKbps, now: 15.0)
        XCTAssertGreaterThanOrEqual(pacingAt15s, 1_000_000.0, "15초간 작은 P-프레임만 보낸 뒤에도 비혼잡 상태의 키프레임 분할 전송 속도가 1MB/s 이상 유지되어야 합니다 (실측: \(Int(pacingAt15s)) B/s).")
    }

    func testOrderedVideoSendQueueKeyframeReservationClosesAsyncEnqueueRace() {
        let q = OrderedVideoSendQueue()
        XCTAssertFalse(q.isSendingKeyframe())
        q.reservePendingKeyframe()
        XCTAssertTrue(q.isSendingKeyframe(), "reservePendingKeyframe 직후 mediaSendQueue 비동기 실행 전에도 isSendingKeyframe이 true여야 합니다.")
        let pkt = OuterPacket(type: .encryptedMedia, payload: Data(repeating: 1, count: 64))
        _ = q.enqueueFrame(frameID: 1, isKeyframe: true, packets: [(pkt, 100), (pkt, 100)], bandwidthBytesPerSec: 100_000, now: 1.0)
        q.releasePendingKeyframe()
        XCTAssertTrue(q.isSendingKeyframe(), "enqueueFrame 완료 후에는 마지막 조각 전송 전까지 계속 true여야 합니다.")
        _ = q.popDueShards(upTo: 2.0)
        XCTAssertFalse(q.isSendingKeyframe())
    }
}

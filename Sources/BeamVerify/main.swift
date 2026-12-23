import Foundation
import CryptoKit
import BeamCore

var passed = 0
var failed = 0

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if condition() {
        passed += 1
        print("  [PASS] \(message)")
    } else {
        failed += 1
        print("  [FAIL] \(message)")
    }
}

print("=== BeamDesk-fix Step 1 Verification Suite ===\n")

// 1. Coding default & protocol simplification
do {
    let cfg = StreamConfig()
    check(cfg.fps == 60 && cfg.targetBitrateKbps == 12_000 && !cfg.audioEnabled && cfg.resolutionPreset == .codingFit,
          "Coding default profile (60fps, 12Mbps, audio OFF, codingFit)")
    check(OuterPacketType(rawValue: 0x20) == nil && OuterPacketType(rawValue: 0x23) == nil && BeamWire.protocolVersion >= 3,
          "Relay & hole-punch packet types removed, protocolVersion >= 3")
}

// 2. Coding resolution calculation (iPad Air 4: 2360x1640)
do {
    let m2 = CodingResolutionCalculator.compute(macPixelWidth: 2560, macPixelHeight: 1664)
    let small = CodingResolutionCalculator.compute(macPixelWidth: 1440, macPixelHeight: 900)
    check(m2 == (2360, 1534) && small == (1440, 900),
          "CodingResolutionCalculator fits iPad Air 4 (2360x1534) without upscaling smaller displays")
}

// 3. Host local destination address policy + Home Wi-Fi auto-off guard
do {
    let addrs = [
        NetworkAddressInfo(interfaceName: "utun4", ipAddress: "100.88.12.34", kind: .tailscale),
        NetworkAddressInfo(interfaceName: "en0", ipAddress: "192.168.35.10", kind: .lan),
        NetworkAddressInfo(interfaceName: "bridge0", ipAddress: "10.0.0.1", kind: .usb)
    ]
    let okPolicy = HostBindPolicy.classifyAllowedLocalDestination(localIP: "192.168.35.10", addresses: addrs, allowHomeWiFi: false) == nil
        && HostBindPolicy.classifyAllowedLocalDestination(localIP: "100.88.12.34", addresses: addrs, allowHomeWiFi: false) == .tailscale
        && HostBindPolicy.classifyAllowedLocalDestination(localIP: "192.168.35.10", addresses: addrs, allowHomeWiFi: true) == .homeWiFi
        && HostBindPolicy.classifyAllowedLocalDestination(localIP: "10.0.0.1", addresses: addrs, allowHomeWiFi: true) == nil
    check(okPolicy, "HostBindPolicy enforces Mac local receiving IP allowlist")

    let home = WiFiNetworkSignature(interfaceName: "en0", gatewayIP: "192.168.35.1", gatewayMAC: "aa:bb:cc:11:22:33")
    let cafe = WiFiNetworkSignature(interfaceName: "en0", gatewayIP: "192.168.35.1", gatewayMAC: "ff:ee:dd:44:55:66")
    var guardState = HomeWiFiGuard()
    guardState.setAllowHomeWiFi(true, currentWiFi: home)
    let disabled = guardState.evaluateNetworkChange(currentWiFi: cafe)
    check(disabled && !guardState.allowHomeWiFi, "HomeWiFiGuard auto-disables Home Wi-Fi when moving to another router")
}

// 4. UDP-only stream gate
do {
    let gate = HostStreamGate()
    gate.markAuthenticatedAwaitingUDP()
    let blockedBefore = !gate.canSendVideoOverUDP
    let obj = NSObject()
    let started = gate.markUDPVerified(path: .tailscale, connectionID: ObjectIdentifier(obj))
    check(blockedBefore && started && gate.canSendVideoOverUDP, "HostStreamGate blocks video until UDP path verified")
}

// 5. Mac 1.5s capture judgment + iPad HUD latency tracking
do {
    let cap = InputCaptureTracker(noChangeTimeoutSeconds: 1.5)
    cap.recordInjectedInput(inputID: 1, at: 10.0)
    let r1 = cap.onFrameCaptured(at: 10.015)
    cap.recordInjectedInput(inputID: 2, at: 11.0)
    let r2 = cap.collectExpiredNoChange(at: 12.6)
    check(r1.resolution.ackedInputID == 1 && r2 == [2], "InputCaptureTracker resolves Mac capture vs 1.5s no-change")

    let hud = LatencyMetricsTracker()
    hud.recordInputSent(inputID: 1, at: 100.0)
    hud.onInputCaptureResult(inputID: 1, captured: true, frameID: 10)
    hud.recordInputSent(inputID: 2, at: 100.1)
    hud.onInputCaptureResult(inputID: 2, captured: false, frameID: 0)
    hud.checkPendingStall(now: 104.0)
    let waitSnap = hud.snapshot(now: 104.0, pathKind: .homeWiFi, inFlightFrames: 5, fps: 60, bitrateMbps: 8, codec: .hevc, width: 2360, height: 1534)
    hud.onFramePresented(frameID: 10, ackedInputID: 1, encodeMs: 4, reassemblyMs: 2, decodeMs: 3, presentWaitMs: 5, hostTimestampUs: 0, frameCompletedAt: 105.1, presentedAt: 105.2)
    let doneSnap = hud.snapshot(now: 105.3, pathKind: .homeWiFi, inFlightFrames: 0, fps: 60, bitrateMbps: 8, codec: .hevc, width: 2360, height: 1534)
    check(waitSnap.noChangeExcludedCount == 1 && waitSnap.pendingCapturedClickWaitMs >= 3999 && (doneSnap.clickToDisplayP50Ms ?? 0) >= 5199,
          "LatencyMetricsTracker keeps 5.2s delayed clicks, counts no-change exclusions, and tracks live pending wait")
}

print("\n=== Results: \(passed) passed, \(failed) failed ===")
exit(failed == 0 ? 0 : 1)

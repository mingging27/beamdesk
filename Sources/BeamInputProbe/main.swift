import Foundation
import CoreGraphics
import ApplicationServices

/// Temporary macOS CGEvent input probe kept to verify Stardew Valley keyboard/mouse acceptance before game mode.
/// Tests whether Stardew Valley (Windowed & Fullscreen) accepts the exact same CGEvent
/// keyboard hold (1.0s) and mouse click injection path used by BeamHost's InputInjector.
/// Will be deleted once user confirms verification!

print("=== BeamInputProbe (스타듀밸리 입력 사전 확인용 임시 도구) ===")

guard AXIsProcessTrusted() else {
    print("""
    [오류] 터미널(또는 실행 앱)에 '손쉬운 사용(Accessibility)' 권한이 없습니다.
    1. 시스템 설정 → 개인정보 보호 및 보안 → 손쉬운 사용
    2. 터미널(또는 iTerm/VS Code 등 실행한 앱) 스위치를 켜세요.
    3. 확인이 끝나면 같은 화면에서 스위치를 다시 끄시면 됩니다.
    """)
    exit(1)
}

guard let source = CGEventSource(stateID: .hidSystemState) else {
    print("[오류] CGEventSource(.hidSystemState) 생성 실패")
    exit(1)
}

print("""
5초 후 아래 입력을 현재 활성 창에 주입합니다:
  1) 'D' 키를 1.0초 동안 누른 채 유지 (오른쪽으로 계속 걷는지 확인)
  2) 0.3초 후 현재 마우스 커서 위치에서 좌클릭 1회

지금 스타듀밸리 창(창 모드 또는 전체 화면)을 클릭해 포커스를 맞추세요!
""")

for sec in stride(from: 5, through: 1, by: -1) {
    print("  \(sec)...")
    fflush(stdout)
    Thread.sleep(forTimeInterval: 1.0)
}

let keyD: CGKeyCode = 0x02 // macOS virtual key code for 'D'

print("-> [1/2] 'D' 키 누름 (1.0초 유지)...")
if let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyD, keyDown: true) {
    keyDown.flags = []
    keyDown.post(tap: .cghidEventTap)
}
Thread.sleep(forTimeInterval: 1.0)

if let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyD, keyDown: false) {
    keyUp.flags = []
    keyUp.post(tap: .cghidEventTap)
}
print("-> 'D' 키 뗌 완료.")

Thread.sleep(forTimeInterval: 0.3)

let cursorPos = CGEvent(source: nil)?.location ?? CGPoint(x: 500, y: 500)
print("-> [2/2] 현재 커서 위치(\(Int(cursorPos.x)), \(Int(cursorPos.y)))에서 좌클릭...")
if let mouseDown = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: cursorPos, mouseButton: .left),
   let mouseUp = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: cursorPos, mouseButton: .left) {
    mouseDown.setIntegerValueField(.mouseEventClickState, value: 1)
    mouseDown.post(tap: .cghidEventTap)
    Thread.sleep(forTimeInterval: 0.06)
    mouseUp.post(tap: .cghidEventTap)
}

print("=== 완료! 캐릭터가 1초간 계속 걸었는지, 클릭이 반영됐는지 확인해 주세요. ===")

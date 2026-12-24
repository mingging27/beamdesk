import Foundation

// MARK: - 1. Multi-Click Resolver (Zero Double-Tap Wait, Unified Across Touch / Trackpad / Mouse)

/// Resolves click counts (1, 2, 3) immediately on every tap/click without waiting for a double-tap failure timer.
/// Shared identically across direct touch taps, virtual trackpad taps, and hardware mouse/trackpad clicks.
public final class MultiClickResolver: @unchecked Sendable {
    private let lock = NSLock()
    public let maxIntervalSeconds: TimeInterval
    public let maxDistancePoints: Double
    public let maxClickCount: UInt8

    private var lastButton: UInt8? = nil
    private var lastTime: TimeInterval? = nil
    private var lastX: Double = 0
    private var lastY: Double = 0
    private var lastWasRelative: Bool = false
    private var relativeMoveAccumX: Double = 0
    private var relativeMoveAccumY: Double = 0
    private var currentCount: UInt8 = 0

    public init(
        maxIntervalSeconds: TimeInterval = 0.32,
        maxDistancePoints: Double = 32.0,
        maxClickCount: UInt8 = 3
    ) {
        self.maxIntervalSeconds = max(0.05, maxIntervalSeconds)
        self.maxDistancePoints = max(1.0, maxDistancePoints)
        self.maxClickCount = max(2, maxClickCount)
    }

    public func reset() {
        lock.withLock {
            lastButton = nil
            lastTime = nil
            currentCount = 0
            relativeMoveAccumX = 0
            relativeMoveAccumY = 0
        }
    }

    /// Call on trackpad relative pointer movement so moving away between taps starts a fresh single click.
    public func noteRelativePointerMove(dx: Double, dy: Double) {
        lock.withLock {
            relativeMoveAccumX += dx
            relativeMoveAccumY += dy
        }
    }

    /// Registers a click IMMEDIATELY and returns its resolved `clickCount` (`1`, `2`, or `3`).
    public func registerClick(
        button: UInt8,
        x: Double,
        y: Double,
        isRelativeMode: Bool = false,
        at now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> UInt8 {
        lock.withLock {
            let isChained: Bool = {
                guard let prevBtn = lastButton,
                      let prevTime = lastTime,
                      prevBtn == button,
                      lastWasRelative == isRelativeMode,
                      now >= prevTime,
                      (now - prevTime) <= maxIntervalSeconds else {
                    return false
                }
                if isRelativeMode {
                    return hypot(relativeMoveAccumX, relativeMoveAccumY) <= maxDistancePoints
                } else {
                    return hypot(x - lastX, y - lastY) <= maxDistancePoints
                }
            }()

            if isChained {
                currentCount = (currentCount >= maxClickCount) ? 1 : (currentCount + 1)
            } else {
                currentCount = 1
            }

            lastButton = button
            lastTime = now
            lastX = x
            lastY = y
            lastWasRelative = isRelativeMode
            relativeMoveAccumX = 0
            relativeMoveAccumY = 0
            return currentCount
        }
    }
}

// MARK: - 2. Drag Start Anchor (Initial Touch-Down Position, Never Post-Recognition Drift)

/// Captures the exact initial finger/pointer touch-down coordinates so drags (e.g. text selection in VS Code)
/// always start where the finger first touched down rather than after UIPanGestureRecognizer's movement threshold.
public final class DragStartAnchor: @unchecked Sendable {
    public struct AnchorPoint: Equatable, Sendable {
        public let x: Double
        public let y: Double
        public let timestamp: TimeInterval

        public init(x: Double, y: Double, timestamp: TimeInterval) {
            self.x = x
            self.y = y
            self.timestamp = timestamp
        }
    }

    private let lock = NSLock()
    private var pendingPoint: AnchorPoint? = nil

    public init() {}

    public func recordTouchDown(x: Double, y: Double, timestamp: TimeInterval) {
        lock.withLock {
            pendingPoint = AnchorPoint(x: x, y: y, timestamp: timestamp)
        }
    }

    public func consumeOrFallback(currentX: Double, currentY: Double, fallbackTimestamp: TimeInterval) -> AnchorPoint {
        lock.withLock {
            if let p = pendingPoint {
                pendingPoint = nil
                return p
            }
            return AnchorPoint(x: currentX, y: currentY, timestamp: fallbackTimestamp)
        }
    }

    public func clear() {
        lock.withLock {
            pendingPoint = nil
        }
    }
}

// MARK: - 3. Input Transport Route Policy (Same Ordered TCP Path During Drag!)

/// Routes input events between ordered TCP and low-latency UDP while guaranteeing strict ordering during drags:
/// whenever any mouse button is held down, `mouseDown`, `mouseMove`/`mouseMoveDelta`, and `mouseUp` ALL travel on TCP.
public final class InputRoutePolicy: @unchecked Sendable {
    public enum TransportRoute: Equatable, Sendable {
        case orderedTCP
        case fastUDP
    }

    private let lock = NSLock()
    private var pressedButtons: Set<UInt8> = []

    public init() {}

    public func reset() {
        lock.withLock {
            pressedButtons.removeAll()
        }
    }

    public func route(for event: InputEvent) -> TransportRoute {
        lock.withLock {
            switch event {
            case let .mouseDown(button, _, _, _):
                pressedButtons.insert(button)
                return .orderedTCP
            case let .mouseUp(button, _, _):
                pressedButtons.remove(button)
                return .orderedTCP
            case .mouseMove, .mouseMoveDelta:
                // During active drag, MUST share the exact ordered TCP stream with mouseDown/mouseUp!
                return pressedButtons.isEmpty ? .fastUDP : .orderedTCP
            case .scroll:
                return .fastUDP
            case let .scrollEnd(vx, vy):
                // A lost flick only ends early, but a lost stop would leave the page running.
                return vx == 0 && vy == 0 ? .orderedTCP : .fastUDP
            case .keyDown, .keyUp, .keyHoldKeepAlive, .unicodeText, .systemShortcut:
                return .orderedTCP
            }
        }
    }
}

// MARK: - 4. Host Pressed Input Tracker (Real mouseUp / keyUp Release on Disconnect or Backgrounding)

/// Tracks all mouse buttons and keyboard keys currently held on Mac so disconnect / backgrounding
/// emits genuine `mouseUp` and `keyUp` release events instead of merely clearing local boolean flags.
public final class PressedInputTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var pressedButtons: Set<UInt8> = []
    private var pressedKeys: [UInt16: UInt32] = [:]

    public init() {}

    public var hasHeldInputs: Bool {
        lock.withLock { !pressedButtons.isEmpty || !pressedKeys.isEmpty }
    }

    public func isMouseButtonHeld(_ button: UInt8) -> Bool {
        lock.withLock { pressedButtons.contains(button) }
    }

    public func recordMouseDown(button: UInt8) {
        lock.withLock { _ = pressedButtons.insert(button) }
    }

    public func recordMouseUp(button: UInt8) {
        lock.withLock { _ = pressedButtons.remove(button) }
    }

    public func recordKeyDown(macKeyCode: UInt16, modifiers: UInt32) {
        lock.withLock { pressedKeys[macKeyCode] = modifiers }
    }

    public func recordKeyUp(macKeyCode: UInt16) {
        lock.withLock { _ = pressedKeys.removeValue(forKey: macKeyCode) }
    }

    /// Consumes all currently held buttons and keys and returns the exact release `InputEvent`s to inject on Mac.
    public func drainReleaseEvents(cursorX: Float = -1, cursorY: Float = -1) -> [InputEvent] {
        lock.withLock {
            var events: [InputEvent] = []
            for btn in pressedButtons.sorted() {
                events.append(.mouseUp(button: btn, x: cursorX, y: cursorY))
            }
            for code in pressedKeys.keys.sorted() {
                let mods = pressedKeys[code] ?? 0
                events.append(.keyUp(macKeyCode: code, modifiers: mods))
            }
            pressedButtons.removeAll()
            pressedKeys.removeAll()
            return events
        }
    }
}

// MARK: - 5. Mac-Side Key Repeat Controller (0.3s Keepalive Cutoff)

/// Generates macOS-style hardware key repeat on the Mac host while iPad sends 0.1s `keyHoldKeepAlive` heartbeats.
/// - Repeats non-modifier keys (arrows, backspace, characters, etc.) after `initialDelaySeconds` (0.40s) at `repeatIntervalSeconds` (0.035s).
/// - If NO keepalive arrives for `keepAliveTimeoutSeconds` (0.30s), IMMEDIATELY stops repeating and releases the stuck key.
/// - On disconnect / `releaseAll()`, IMMEDIATELY stops all repeat generation and returns release actions for every held key.
public final class MacKeyRepeatController: @unchecked Sendable {
    public enum Action: Equatable, Sendable {
        case repeatKeyDown(macKeyCode: UInt16, modifiers: UInt32)
        case releaseKey(macKeyCode: UInt16, modifiers: UInt32)
    }

    private struct HeldKeyState {
        var modifiers: UInt32
        var lastKeepAliveAt: TimeInterval
    }

    private let lock = NSLock()
    public let initialDelaySeconds: TimeInterval
    public let repeatIntervalSeconds: TimeInterval
    public let keepAliveTimeoutSeconds: TimeInterval

    private var heldKeys: [UInt16: HeldKeyState] = [:]
    private var repeatingKeyCode: UInt16? = nil
    private var nextRepeatAt: TimeInterval = .infinity

    public init(
        initialDelaySeconds: TimeInterval = 0.40,
        repeatIntervalSeconds: TimeInterval = 0.035,
        keepAliveTimeoutSeconds: TimeInterval = 0.30
    ) {
        self.initialDelaySeconds = max(0.10, initialDelaySeconds)
        self.repeatIntervalSeconds = max(0.015, repeatIntervalSeconds)
        self.keepAliveTimeoutSeconds = max(0.10, keepAliveTimeoutSeconds)
    }

    public var hasHeldKeys: Bool {
        lock.withLock { !heldKeys.isEmpty }
    }

    public func onKeyDown(
        macKeyCode: UInt16,
        modifiers: UInt32,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        lock.withLock {
            heldKeys[macKeyCode] = HeldKeyState(modifiers: modifiers, lastKeepAliveAt: now)
            if !KeyCodeMap.modifierKeyCodes.contains(macKeyCode) {
                repeatingKeyCode = macKeyCode
                nextRepeatAt = now + initialDelaySeconds
            }
        }
    }

    /// Refreshes the dead-man timer for a key already held down (never resurrects a released key).
    public func onKeepAlive(
        macKeyCode: UInt16,
        modifiers: UInt32,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        lock.withLock {
            guard var state = heldKeys[macKeyCode] else { return }
            state.modifiers = modifiers
            state.lastKeepAliveAt = max(state.lastKeepAliveAt, now)
            heldKeys[macKeyCode] = state
        }
    }

    public func onKeyUp(macKeyCode: UInt16) {
        lock.withLock {
            heldKeys.removeValue(forKey: macKeyCode)
            if repeatingKeyCode == macKeyCode {
                repeatingKeyCode = nil
                nextRepeatAt = .infinity
            }
        }
    }

    /// Evaluates dead-man 0.3s timeouts and due key repeat ticks at `now`.
    public func tick(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [Action] {
        lock.withLock {
            var actions: [Action] = []

            // 1. Dead-man 0.3s keepalive cutoff FIRST: release any key that missed keepalive for >= 0.30s
            let expiredCodes = heldKeys.compactMap { code, state -> (UInt16, UInt32)? in
                (now - state.lastKeepAliveAt) >= keepAliveTimeoutSeconds ? (code, state.modifiers) : nil
            }.sorted { $0.0 < $1.0 }

            for (code, mods) in expiredCodes {
                heldKeys.removeValue(forKey: code)
                if repeatingKeyCode == code {
                    repeatingKeyCode = nil
                    nextRepeatAt = .infinity
                }
                actions.append(.releaseKey(macKeyCode: code, modifiers: mods))
            }

            // 2. Emit macOS-style autorepeat for active non-modifier key while keepalive is fresh
            if let activeCode = repeatingKeyCode,
               let state = heldKeys[activeCode],
               now >= nextRepeatAt {
                actions.append(.repeatKeyDown(macKeyCode: activeCode, modifiers: state.modifiers))
                nextRepeatAt = now + repeatIntervalSeconds
            }

            return actions
        }
    }

    /// Immediately stops all repeating and returns `.releaseKey` for every currently held key (call on disconnect / background).
    public func releaseAll() -> [Action] {
        lock.withLock {
            let releases = heldKeys.keys.sorted().compactMap { code -> Action? in
                guard let st = heldKeys[code] else { return nil }
                return .releaseKey(macKeyCode: code, modifiers: st.modifiers)
            }
            heldKeys.removeAll()
            repeatingKeyCode = nil
            nextRepeatAt = .infinity
            return releases
        }
    }
}

// MARK: - 6. Soft Keyboard Korean Hangul IME Processor (No Jamo Splitting)

/// Incremental diff + committed-prefix processor for iPadOS soft keyboard (`UITextField`).
/// Solves two classic iPadOS Korean Hangul IME failure modes:
/// 1. Never wipes `UITextField.text` while `markedTextRange != nil`, instead streaming only the committed prefix strictly
///    before `markedRangeStart` so multi-syllable composition (`안` + `[ㄴ]` -> `안녕`) never splits jamo.
/// 2. Even if an iPadOS keyboard mutates Hangul syllables with `markedTextRange == nil` (`ㅎ` -> `하` -> `한`),
///    computes an exact common-prefix diff (`backspaceCount` + `textToCommit`) and only compacts the field on safe
///    non-Hangul word boundaries (whitespace/punctuation/buffer length limit).
public final class SoftKeyboardIMEProcessor: @unchecked Sendable {
    public struct Action: Equatable, Sendable {
        public let backspaceCount: Int
        public let textToCommit: String
        public let shouldResetFieldToSentinel: Bool

        public init(backspaceCount: Int, textToCommit: String, shouldResetFieldToSentinel: Bool) {
            self.backspaceCount = backspaceCount
            self.textToCommit = textToCommit
            self.shouldResetFieldToSentinel = shouldResetFieldToSentinel
        }

        public static let none = Action(backspaceCount: 0, textToCommit: "", shouldResetFieldToSentinel: false)
    }

    public static let sentinel = "\u{200B}"

    private let lock = NSLock()
    private var lastSentCommitted: String = ""

    public init() {}

    public func reset() {
        lock.withLock {
            lastSentCommitted = ""
        }
    }

    /// Processes an `editingChanged` update from the hidden `UITextField`.
    /// - Parameters:
    ///   - fullText: Current `textField.text ?? ""` including leading sentinel.
    ///   - markedStartUTF16Offset: UTF-16 offset of `markedTextRange.start` from `beginningOfDocument`, or `nil` if no marked text.
    public func processUpdate(fullText: String, markedStartUTF16Offset: Int?) -> Action {
        lock.withLock {
            // Case 1: Active IME composition (`markedTextRange != nil`)
            if let markedStart = markedStartUTF16Offset {
                let utf16 = fullText.utf16
                let clamped = max(0, min(markedStart, utf16.count))
                let prefixEndIdx = utf16.index(utf16.startIndex, offsetBy: clamped)
                let rawPrefix = String(fullText[..<prefixEndIdx])
                let committedPrefix = rawPrefix.replacingOccurrences(of: Self.sentinel, with: "")

                let (bs, ins) = diff(from: lastSentCommitted, to: committedPrefix)
                lastSentCommitted = committedPrefix
                // NEVER reset UITextField while markedTextRange != nil!
                return Action(backspaceCount: bs, textToCommit: ins, shouldResetFieldToSentinel: false)
            }

            // Case 2: No active marked text (`markedTextRange == nil`)
            if fullText.isEmpty {
                // Sentinel itself was deleted -> user pressed Backspace!
                let extraBackspaces = max(1, lastSentCommitted.count + (lastSentCommitted.isEmpty ? 1 : 0))
                lastSentCommitted = ""
                return Action(backspaceCount: extraBackspaces, textToCommit: "", shouldResetFieldToSentinel: true)
            }

            let committed = fullText.replacingOccurrences(of: Self.sentinel, with: "")
            let (bs, ins) = diff(from: lastSentCommitted, to: committed)
            lastSentCommitted = committed

            // Only reset the hidden field back to sentinel on safe boundaries (never right after a standalone Hangul char/jamo!)
            let safeToReset: Bool = {
                if committed.isEmpty { return false }
                if committed.count >= 48 { return true }
                guard let lastScalar = committed.unicodeScalars.last else { return false }
                return !Self.isHangulScalar(lastScalar) && (CharacterSet.whitespacesAndNewlines.contains(lastScalar) || CharacterSet.punctuationCharacters.contains(lastScalar))
            }()

            if safeToReset {
                lastSentCommitted = ""
            }
            return Action(backspaceCount: bs, textToCommit: ins, shouldResetFieldToSentinel: safeToReset)
        }
    }

    public var hasPendingCommittedBuffer: Bool {
        lock.withLock { !lastSentCommitted.isEmpty }
    }

    /// Commits any remaining unmarked/marked text and resets internal diff state before a cursor click,
    /// drag, arrow key, shortcut, Return, keyboard dismissal, or virtual bar button.
    public func commitAndReset(fullText: String) -> Action {
        lock.withLock {
            let committed = fullText.replacingOccurrences(of: Self.sentinel, with: "")
            let (bs, ins) = diff(from: lastSentCommitted, to: committed)
            lastSentCommitted = ""
            return Action(backspaceCount: bs, textToCommit: ins, shouldResetFieldToSentinel: true)
        }
    }

    private func diff(from old: String, to new: String) -> (backspaces: Int, insertion: String) {
        let oldChars = Array(old)
        let newChars = Array(new)
        var common = 0
        let limit = min(oldChars.count, newChars.count)
        while common < limit && oldChars[common] == newChars[common] {
            common += 1
        }
        let backspaces = oldChars.count - common
        let insertion = (common < newChars.count) ? String(newChars[common...]) : ""
        return (backspaces, insertion)
    }

    private static func isHangulScalar(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (0x1100...0x11FF).contains(v) // Hangul Jamo
            || (0x3130...0x318F).contains(v) // Hangul Compatibility Jamo
            || (0xA960...0xA97F).contains(v) // Hangul Jamo Extended-A
            || (0xAC00...0xD7AF).contains(v) // Hangul Syllables
            || (0xD7B0...0xD7FF).contains(v) // Hangul Jamo Extended-B
    }
}

// MARK: - 7. Coding Shortcut Catalog

public struct CodingShortcutSpec: Equatable, Sendable, Identifiable {
    public enum InterceptDisposition: String, Sendable {
        /// Request `UIKeyCommand.wantsPriorityOverSystemBehavior = true` on iPadOS; also exposed on virtual bar if desired.
        case priorityOverSystem
        /// iPadOS reserves or may intercept at OS/SpringBoard/Stage Manager level; ALSO placed on the virtual special-key bar.
        case osReservedFallbackOnBar
    }

    public let id: String
    public let label: String
    public let uiKeyInput: String
    public let macKeyCode: UInt16
    public let modifiers: BeamModifiers
    public let disposition: InterceptDisposition
    public let systemShortcutFallback: SystemShortcutAction?

    public init(
        id: String,
        label: String,
        uiKeyInput: String,
        macKeyCode: UInt16,
        modifiers: BeamModifiers,
        disposition: InterceptDisposition,
        systemShortcutFallback: SystemShortcutAction? = nil
    ) {
        self.id = id
        self.label = label
        self.uiKeyInput = uiKeyInput
        self.macKeyCode = macKeyCode
        self.modifiers = modifiers
        self.disposition = disposition
        self.systemShortcutFallback = systemShortcutFallback
    }
}

/// Complete catalog of coding shortcuts prioritized over iPadOS defaults and mirrored on the virtual key bar.
public enum CodingShortcutCatalog {
    public static let all: [CodingShortcutSpec] = [
        CodingShortcutSpec(id: "cmd-p", label: "⌘P", uiKeyInput: "p", macKeyCode: KeyCodeMap.macKeyP, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-shift-p", label: "⌘⇧P", uiKeyInput: "p", macKeyCode: KeyCodeMap.macKeyP, modifiers: [.command, .shift], disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-s", label: "⌘S", uiKeyInput: "s", macKeyCode: KeyCodeMap.macKeyS, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-w", label: "⌘W", uiKeyInput: "w", macKeyCode: KeyCodeMap.macKeyW, modifiers: .command, disposition: .osReservedFallbackOnBar),
        CodingShortcutSpec(id: "cmd-f", label: "⌘F", uiKeyInput: "f", macKeyCode: KeyCodeMap.macKeyF, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-shift-f", label: "⌘⇧F", uiKeyInput: "f", macKeyCode: KeyCodeMap.macKeyF, modifiers: [.command, .shift], disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-slash", label: "⌘/", uiKeyInput: "/", macKeyCode: KeyCodeMap.macKeySlash, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-d", label: "⌘D", uiKeyInput: "d", macKeyCode: KeyCodeMap.macKeyD, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-b", label: "⌘B", uiKeyInput: "b", macKeyCode: KeyCodeMap.macKeyB, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-z", label: "⌘Z", uiKeyInput: "z", macKeyCode: KeyCodeMap.macKeyZ, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-shift-z", label: "⌘⇧Z", uiKeyInput: "z", macKeyCode: KeyCodeMap.macKeyZ, modifiers: [.command, .shift], disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "ctrl-backtick", label: "⌃`", uiKeyInput: "`", macKeyCode: KeyCodeMap.macKeyGrave, modifiers: .control, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "opt-left", label: "⌥←", uiKeyInput: "UIKeyInputLeftArrow", macKeyCode: KeyCodeMap.macKeyLeftArrow, modifiers: .option, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "opt-right", label: "⌥→", uiKeyInput: "UIKeyInputRightArrow", macKeyCode: KeyCodeMap.macKeyRightArrow, modifiers: .option, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "opt-up", label: "⌥↑", uiKeyInput: "UIKeyInputUpArrow", macKeyCode: KeyCodeMap.macKeyUpArrow, modifiers: .option, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "opt-down", label: "⌥↓", uiKeyInput: "UIKeyInputDownArrow", macKeyCode: KeyCodeMap.macKeyDownArrow, modifiers: .option, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-left", label: "⌘←", uiKeyInput: "UIKeyInputLeftArrow", macKeyCode: KeyCodeMap.macKeyLeftArrow, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-right", label: "⌘→", uiKeyInput: "UIKeyInputRightArrow", macKeyCode: KeyCodeMap.macKeyRightArrow, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-up", label: "⌘↑", uiKeyInput: "UIKeyInputUpArrow", macKeyCode: KeyCodeMap.macKeyUpArrow, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-down", label: "⌘↓", uiKeyInput: "UIKeyInputDownArrow", macKeyCode: KeyCodeMap.macKeyDownArrow, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "esc", label: "Esc", uiKeyInput: "UIKeyInputEscape", macKeyCode: KeyCodeMap.macKeyEscape, modifiers: [], disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "tab", label: "Tab", uiKeyInput: "\t", macKeyCode: KeyCodeMap.macKeyTab, modifiers: [], disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "shift-tab", label: "⇧Tab", uiKeyInput: "\t", macKeyCode: KeyCodeMap.macKeyTab, modifiers: .shift, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "input-switch", label: "한/영", uiKeyInput: " ", macKeyCode: KeyCodeMap.macKeySpace, modifiers: .control, disposition: .osReservedFallbackOnBar, systemShortcutFallback: .switchInputSource),
        CodingShortcutSpec(id: "spotlight", label: "Spotlight", uiKeyInput: " ", macKeyCode: KeyCodeMap.macKeySpace, modifiers: .command, disposition: .osReservedFallbackOnBar, systemShortcutFallback: .spotlight)
    ]

    /// Shortcuts displayed in the leading section of the virtual special-key bar (derived from `all`).
    public static let virtualBarLeading: [CodingShortcutSpec] = selectByIDs([
        "esc", "tab", "shift-tab", "input-switch", "spotlight"
    ])

    /// Core VS Code / coding shortcuts displayed in the middle section of the virtual bar (derived from `all`).
    public static let virtualBarCoding: [CodingShortcutSpec] = selectByIDs([
        "cmd-w", "cmd-p", "cmd-shift-p", "cmd-s", "cmd-f", "cmd-shift-f",
        "cmd-slash", "cmd-d", "cmd-b", "cmd-z", "cmd-shift-z", "ctrl-backtick"
    ])

    /// Word/line navigation and clipboard shortcuts displayed in the trailing section of the virtual bar.
    public static let virtualBarNavigationAndEdit: [CodingShortcutSpec] = selectByIDs([
        "opt-left", "opt-right", "cmd-left", "cmd-right"
    ]) + [
        CodingShortcutSpec(id: "cmd-c", label: "⌘C", uiKeyInput: "c", macKeyCode: KeyCodeMap.macKeyC, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-v", label: "⌘V", uiKeyInput: "v", macKeyCode: KeyCodeMap.macKeyV, modifiers: .command, disposition: .priorityOverSystem)
    ]

    private static func selectByIDs(_ ids: [String]) -> [CodingShortcutSpec] {
        let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        return ids.compactMap { byID[$0] }
    }
}

// MARK: - 8. Hardware Keyboard Shortcut Deduplicator (Held-Key Tracking, Caps-Lock Agnostic)

/// Deduplicates `pressesBegan` and `UIKeyCommand` strictly using the set of currently held hardware keys:
/// - Whichever of `pressesBegan` or `UIKeyCommand` arrives first dispatches the key press exactly ONCE.
/// - Repeated `UIKeyCommand` callbacks while a key is held down are always ignored (Mac generates repeat via keepalive).
/// - `.capsLock` is stripped from modifier state so Caps Lock never breaks shortcut matching or equality.
/// - If iPadOS delivers ONLY `UIKeyCommand` (bypassing both `pressesBegan` and `pressesEnded`), calling
///   `finishCommandDispatchTurn()` on the next run-loop turn emits the matching release so subsequent presses work cleanly.
public final class KeyboardShortcutDeduplicator: @unchecked Sendable {
    private let lock = NSLock()
    private var activeHeldKeys: [UInt16: BeamModifiers] = [:]
    private var pendingCommandOnlyKeys: [UInt16: BeamModifiers] = [:]

    public init() {}

    public static func normalizedModifiers(_ mods: BeamModifiers) -> BeamModifiers {
        mods.subtracting(.capsLock)
    }

    public var heldKeys: [UInt16: BeamModifiers] {
        lock.withLock { activeHeldKeys }
    }

    public func reset() {
        lock.withLock {
            activeHeldKeys.removeAll()
            pendingCommandOnlyKeys.removeAll()
        }
    }

    /// Returns `true` if `pressesBegan` should send `.keyDown` (first arrival for this press).
    /// Returns `false` if `UIKeyCommand` already sent it (promotes to `activeHeldKeys` without double-sending) or key is already held.
    public func onPressesBegan(macKeyCode: UInt16, modifiers: BeamModifiers) -> Bool {
        let norm = Self.normalizedModifiers(modifiers)
        return lock.withLock {
            if pendingCommandOnlyKeys.removeValue(forKey: macKeyCode) != nil {
                activeHeldKeys[macKeyCode] = norm
                return false
            }
            if activeHeldKeys[macKeyCode] != nil {
                return false
            }
            activeHeldKeys[macKeyCode] = norm
            return true
        }
    }

    /// Returns `true` if `UIKeyCommand` arrived first and should send `.keyDown` (caller should schedule `finishCommandDispatchTurn()`).
    /// Returns `false` if `pressesBegan` already sent this key or the key is still held down (suppressing repeat `UIKeyCommand`s).
    public func onUIKeyCommand(macKeyCode: UInt16, modifiers: BeamModifiers) -> Bool {
        let norm = Self.normalizedModifiers(modifiers)
        return lock.withLock {
            if activeHeldKeys[macKeyCode] != nil || pendingCommandOnlyKeys[macKeyCode] != nil {
                return false
            }
            pendingCommandOnlyKeys[macKeyCode] = norm
            return true
        }
    }

    /// Drains any `UIKeyCommand`-initiated keys that were NOT claimed by `pressesBegan` during the same dispatch turn,
    /// returning them so the caller sends `.keyUp` cleanly.
    public func finishCommandDispatchTurn() -> [(macKeyCode: UInt16, modifiers: BeamModifiers)] {
        lock.withLock {
            guard !pendingCommandOnlyKeys.isEmpty else { return [] }
            let drained = pendingCommandOnlyKeys
                .sorted { $0.key < $1.key }
                .map { (macKeyCode: $0.key, modifiers: $0.value) }
            pendingCommandOnlyKeys.removeAll()
            return drained
        }
    }

    /// Removes a key on `pressesEnded` / `pressesCancelled` and returns its normalized modifiers if `.keyUp` should be sent.
    public func onPressesEndedOrCancelled(macKeyCode: UInt16) -> BeamModifiers? {
        lock.withLock {
            if let mods = activeHeldKeys.removeValue(forKey: macKeyCode) {
                pendingCommandOnlyKeys.removeValue(forKey: macKeyCode)
                return mods
            }
            if let mods = pendingCommandOnlyKeys.removeValue(forKey: macKeyCode) {
                return mods
            }
            return nil
        }
    }
}

/// A keyboard event can carry only a few characters, so longer text is typed in several events.
public enum TypedTextChunks {
    public static func split(_ text: String, maxUTF16Units: Int) -> [String] {
        var chunks = [""]
        func append(_ piece: String) {
            if chunks[chunks.count - 1].utf16.count + piece.utf16.count > maxUTF16Units { chunks.append("") }
            chunks[chunks.count - 1] += piece
        }
        for character in text {
            if character.utf16.count <= maxUTF16Units {
                append(String(character))
            } else {
                character.unicodeScalars.forEach { append(String($0)) }
            }
        }
        return chunks.filter { !$0.isEmpty }
    }
}

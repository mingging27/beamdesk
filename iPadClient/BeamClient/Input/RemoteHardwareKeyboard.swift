import UIKit
import BeamCore

/// External hardware keyboard handling for `RemoteInputSurfaceView`:
/// - Caps Lock, the 한/영 key and a lone tap on the right ⌘ switch the Mac between Korean and English
/// - Coding shortcut priority (`UIKeyCommand.wantsPriorityOverSystemBehavior`)
/// - `pressesBegan` / `pressesEnded` / `pressesCancelled` with held-key deduplication
/// - 0.1s `.common` RunLoop `keyHoldKeepAlive` heartbeats for Mac-side key repeat
extension RemoteInputSurfaceView {
    func buildCodingKeyCommands() -> [UIKeyCommand] {
        var commands: [UIKeyCommand] = []
        for (idx, spec) in CodingShortcutCatalog.all.enumerated() {
            let input: String
            switch spec.uiKeyInput {
            case "UIKeyInputLeftArrow": input = UIKeyCommand.inputLeftArrow
            case "UIKeyInputRightArrow": input = UIKeyCommand.inputRightArrow
            case "UIKeyInputUpArrow": input = UIKeyCommand.inputUpArrow
            case "UIKeyInputDownArrow": input = UIKeyCommand.inputDownArrow
            case "UIKeyInputEscape": input = UIKeyCommand.inputEscape
            default: input = spec.uiKeyInput
            }

            let cmd = UIKeyCommand(
                title: spec.label,
                image: nil,
                action: #selector(handleCodingKeyCommand(_:)),
                input: input,
                modifierFlags: uiModifierFlags(from: spec.modifiers),
                propertyList: idx
            )
            cmd.wantsPriorityOverSystemBehavior = true
            cmd.discoverabilityTitle = spec.label
            commands.append(cmd)
        }
        return commands
    }

    @objc func handleCodingKeyCommand(_ command: UIKeyCommand) {
        guard let idx = command.propertyList as? Int,
              idx >= 0 && idx < CodingShortcutCatalog.all.count else {
            return
        }
        let spec = CodingShortcutCatalog.all[idx]
        guard shortcutDeduplicator.onUIKeyCommand(macKeyCode: spec.macKeyCode) else { return }

        if let sysAction = spec.systemShortcutFallback {
            session?.sendInput(.systemShortcut(sysAction))
            _ = shortcutDeduplicator.finishCommandDispatchTurn()
        } else {
            session?.sendInput(.keyDown(macKeyCode: spec.macKeyCode, modifiers: spec.modifiers.union(stickyModifiers)))
            // If `pressesBegan` does not claim this press within the current turn (OS-only UIKeyCommand),
            // emit matching `.keyUp` on the next runloop turn so subsequent presses work cleanly.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.letGo(of: self.shortcutDeduplicator.finishCommandDispatchTurn())
            }
        }
        useUpStickyModifiers()
    }

    func handleHardwarePressesBegan(_ presses: Set<UIPress>, eventTimestamp: TimeInterval?) -> Bool {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            let hidUsage = Int(key.keyCode.rawValue)
            if KeyCodeMap.switchesInputSource(hidUsage: hidUsage) {
                session?.sendInput(.systemShortcut(.switchInputSource), occurredAt: eventTimestamp)
                handled = true
            } else if let macCode = KeyCodeMap.macKeyCode(fromHIDUsage: hidUsage) {
                languageKeyTap.keyDown(macCode, at: press.timestamp)
                let modifiers = beamModifiers(from: key.modifierFlags)
                if KeyCodeMap.modifier(of: macCode) == nil {
                    letGo(of: shortcutDeduplicator.releaseModifiers(notIn: modifiers))
                }
                if shortcutDeduplicator.onPressesBegan(macKeyCode: macCode) {
                    session?.sendInput(.keyDown(macKeyCode: macCode, modifiers: modifiers.union(stickyModifiers)), occurredAt: eventTimestamp)
                }
                ensureKeyKeepAliveTimerRunning()
                handled = true
            }
        }
        return handled
    }

    func handleHardwarePressRelease(_ presses: Set<UIPress>) -> Bool {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            let hidUsage = Int(key.keyCode.rawValue)
            if KeyCodeMap.switchesInputSource(hidUsage: hidUsage) {
                handled = true
            } else if let macCode = KeyCodeMap.macKeyCode(fromHIDUsage: hidUsage) {
                if shortcutDeduplicator.onPressesEndedOrCancelled(macKeyCode: macCode) { letGo(of: [macCode]) }
                if languageKeyTap.keyUp(macCode, at: press.timestamp) {
                    session?.sendInput(.systemShortcut(.switchInputSource))
                }
                useUpStickyModifiers()
                handled = true
            }
        }
        if shortcutDeduplicator.heldKeys.isEmpty { stopKeyKeepAliveTimer() }
        return handled
    }

    private func letGo(of macKeyCodes: [UInt16]) {
        macKeyCodes.forEach { session?.sendInput(.keyUp(macKeyCode: $0)) }
    }

    /// Sends 0.1s `keyHoldKeepAlive` heartbeats on `.common` RunLoop mode so scrolling/tracking never stalls Mac-side key repeat.
    private func ensureKeyKeepAliveTimerRunning() {
        guard keyKeepAliveTimer == nil else { return }
        let timer = Timer(timeInterval: 0.10, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            // The timer runs on the main run loop, so this closure is already on the main actor.
            MainActor.assumeIsolated { self.sendKeyHoldKeepAlives() }
        }
        RunLoop.main.add(timer, forMode: .common)
        keyKeepAliveTimer = timer
    }

    func stopKeyKeepAliveTimer() {
        keyKeepAliveTimer?.invalidate()
        keyKeepAliveTimer = nil
    }

    private func sendKeyHoldKeepAlives() {
        let held = shortcutDeduplicator.heldKeys
        if held.isEmpty { stopKeyKeepAliveTimer() }
        held.forEach { session?.sendInput(.keyHoldKeepAlive(macKeyCode: $0)) }
    }

    /// Without Caps Lock, which switches between Korean and English instead.
    private func beamModifiers(from flags: UIKeyModifierFlags) -> BeamModifiers {
        var mods: BeamModifiers = []
        if flags.contains(.shift) { mods.insert(.shift) }
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.alternate) { mods.insert(.option) }
        if flags.contains(.command) { mods.insert(.command) }
        return mods
    }

    private func uiModifierFlags(from mods: BeamModifiers) -> UIKeyModifierFlags {
        var flags: UIKeyModifierFlags = []
        if mods.contains(.shift) { flags.insert(.shift) }
        if mods.contains(.control) { flags.insert(.control) }
        if mods.contains(.option) { flags.insert(.alternate) }
        if mods.contains(.command) { flags.insert(.command) }
        return flags
    }
}

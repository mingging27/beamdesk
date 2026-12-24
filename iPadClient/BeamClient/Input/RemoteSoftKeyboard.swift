import UIKit
import BeamCore

/// Hidden UITextField proxy that forwards coding `UIKeyCommand`s to `RemoteInputSurfaceView` even while soft keyboard is open.
internal final class BeamIMETextField: UITextField {
    weak var shortcutDelegateView: RemoteInputSurfaceView?

    override var keyCommands: [UIKeyCommand]? {
        shortcutDelegateView?.codingPriorityKeyCommands
    }
}

/// On-screen iPadOS software keyboard & Korean Hangul IME proxy for `RemoteInputSurfaceView`.
extension RemoteInputSurfaceView: UITextFieldDelegate {
    internal func setupIMEProxy() {
        imeTextField.shortcutDelegateView = self
        imeTextField.alpha = 0.01
        imeTextField.autocorrectionType = .no
        imeTextField.autocapitalizationType = .none
        imeTextField.spellCheckingType = .no
        imeTextField.smartQuotesType = .no
        imeTextField.smartDashesType = .no
        imeTextField.returnKeyType = .default
        imeTextField.delegate = self
        imeTextField.addTarget(self, action: #selector(imeEditingChanged), for: .editingChanged)
        addSubview(imeTextField)
        resetIMESentinel()
    }

    internal func setSoftKeyboardVisible(_ visible: Bool) {
        if visible {
            if !imeTextField.isFirstResponder {
                resetIMESentinel()
                imeTextField.becomeFirstResponder()
            }
        } else {
            if imeTextField.isFirstResponder {
                flushPendingIMEText()
                imeTextField.resignFirstResponder()
                becomeFirstResponder()
            }
        }
    }

    internal func resetIMESentinel() {
        isResettingIMEField = true
        imeTextField.text = imeSentinel
        imeProcessor.reset()
        isResettingIMEField = false
    }

    /// Commits any pending Korean syllable and resets both the hidden field and `SoftKeyboardIMEProcessor`
    /// before clicks, drags, arrow keys, shortcuts, or virtual bar buttons so subsequent Hangul input never emits stray Backspaces.
    internal func commitAndResetSoftKeyboardIME() {
        guard !isApplyingIMEAction else { return }
        let currentText = imeTextField.text ?? ""
        let hasPending = (currentText != imeSentinel) || (imeTextField.markedTextRange != nil) || imeProcessor.hasPendingCommittedBuffer
        guard hasPending else { return }

        isApplyingIMEAction = true
        defer { isApplyingIMEAction = false }
        imeTextField.unmarkText()
        let action = imeProcessor.commitAndReset(fullText: imeTextField.text ?? currentText)
        applyIMEAction(action)
    }

    @objc internal func imeEditingChanged() {
        guard !isResettingIMEField else { return }
        let fullText = imeTextField.text ?? ""
        let markedStartOffset: Int? = imeTextField.markedTextRange.map { range in
            imeTextField.offset(from: imeTextField.beginningOfDocument, to: range.start)
        }

        isApplyingIMEAction = true
        defer { isApplyingIMEAction = false }
        let action = imeProcessor.processUpdate(fullText: fullText, markedStartUTF16Offset: markedStartOffset)
        applyIMEAction(action)
    }

    internal func flushPendingIMEText() {
        commitAndResetSoftKeyboardIME()
    }

    private func applyIMEAction(_ action: SoftKeyboardIMEProcessor.Action) {
        if action.backspaceCount > 0 {
            for _ in 0..<action.backspaceCount {
                session?.sendInput(.keyDown(macKeyCode: KeyCodeMap.macKeyDelete, modifiers: stickyModifiers.rawValue))
                session?.sendInput(.keyUp(macKeyCode: KeyCodeMap.macKeyDelete, modifiers: stickyModifiers.rawValue))
            }
        }

        if !action.textToCommit.isEmpty {
            if !stickyModifiers.isEmpty, action.textToCommit.count == 1,
               let asciiKey = asciiToMacKeyCode(action.textToCommit.lowercased()) {
                session?.sendInput(.keyDown(macKeyCode: asciiKey, modifiers: stickyModifiers.rawValue))
                session?.sendInput(.keyUp(macKeyCode: asciiKey, modifiers: stickyModifiers.rawValue))
                stickyModifiers = []
                onModifiersConsumed?()
            } else {
                session?.sendInput(.unicodeText(action.textToCommit))
            }
        }

        if action.shouldResetFieldToSentinel {
            isResettingIMEField = true
            imeTextField.text = imeSentinel
            isResettingIMEField = false
        }
    }

    public func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        // Commit any uncommitted marked Korean syllable before sending Return so the final syllable isn't lost.
        flushPendingIMEText()
        session?.sendInput(.keyDown(macKeyCode: KeyCodeMap.macKeyReturn, modifiers: stickyModifiers.rawValue))
        session?.sendInput(.keyUp(macKeyCode: KeyCodeMap.macKeyReturn, modifiers: stickyModifiers.rawValue))
        return false
    }

    public func textFieldDidEndEditing(_ textField: UITextField) {
        flushPendingIMEText()
        onSoftKeyboardDismissed?()
    }

    private func asciiToMacKeyCode(_ char: String) -> UInt16? {
        let map: [String: UInt16] = [
            "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06,
            "x": 0x07, "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E,
            "r": 0x0F, "y": 0x10, "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15,
            "6": 0x16, "5": 0x17, "=": 0x18, "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C,
            "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20, "[": 0x21, "i": 0x22, "p": 0x23,
            "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29, ",": 0x2B, "/": 0x2C,
            "n": 0x2D, "m": 0x2E, ".": 0x2F, "`": 0x32, " ": 0x31
        ]
        return map[char]
    }
}

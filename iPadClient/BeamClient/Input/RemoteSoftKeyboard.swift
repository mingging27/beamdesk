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
                commitAndResetIME()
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
    /// before clicks, drags, arrow keys, shortcuts, Return, keyboard dismissal, or virtual bar buttons.
    internal func commitAndResetIME() {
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

    private func applyIMEAction(_ action: SoftKeyboardIMEProcessor.Action) {
        if action.backspaceCount > 0 {
            for _ in 0..<action.backspaceCount {
                session?.sendInput(.keyDown(macKeyCode: KeyCodeMap.macKeyDelete, modifiers: stickyModifiers.rawValue))
                session?.sendInput(.keyUp(macKeyCode: KeyCodeMap.macKeyDelete, modifiers: stickyModifiers.rawValue))
            }
        }

        if !action.textToCommit.isEmpty {
            if !stickyModifiers.isEmpty, action.textToCommit.count == 1,
               let asciiKey = KeyCodeMap.macKeyCode(fromASCII: action.textToCommit) {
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
        commitAndResetIME()
        session?.sendInput(.keyDown(macKeyCode: KeyCodeMap.macKeyReturn, modifiers: stickyModifiers.rawValue))
        session?.sendInput(.keyUp(macKeyCode: KeyCodeMap.macKeyReturn, modifiers: stickyModifiers.rawValue))
        return false
    }

    public func textFieldDidEndEditing(_ textField: UITextField) {
        commitAndResetIME()
        onSoftKeyboardDismissed?()
    }
}

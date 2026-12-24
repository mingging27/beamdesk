import Foundation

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

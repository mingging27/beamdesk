import Foundation
import BeamCore

/// Inserts text at the Mac's cursor by pasting it, so that it arrives whole and a line break never sends half of it.
/// Afterwards the clipboard gets its old contents back.
@MainActor
final class TextPaster {
    private let pasteboard: any PasteboardAccess
    private let sleep: (TimeInterval) async -> Void
    private let pressKey: (_ macKeyCode: UInt16, _ modifiers: BeamModifiers) -> Void

    private var latest: (id: UUID, task: Task<String?, Never>)?
    private var oldContents: [PasteboardItem]?
    private var ownChangeCount: Int?
    private var restoring: Task<Void, Never>?

    init(
        pasteboard: any PasteboardAccess,
        sleep: @escaping (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
        pressKey: @escaping (_ macKeyCode: UInt16, _ modifiers: BeamModifiers) -> Void
    ) {
        self.pasteboard = pasteboard
        self.sleep = sleep
        self.pressKey = pressKey
    }

    /// Returns what went wrong, or `nil` once the text is in. A repeated `id` is not pasted again.
    func paste(id: UUID, text: String, pressReturn: Bool) async -> String? {
        if let latest, latest.id == id { return await latest.task.value }
        let previous = latest?.task
        let task = Task { () -> String? in
            _ = await previous?.value
            return await self.insert(text, pressReturn: pressReturn)
        }
        latest = (id, task)
        let failure = await task.value
        if failure != nil, latest?.id == id { latest = nil }
        return failure
    }

    private func insert(_ text: String, pressReturn: Bool) async -> String? {
        restoring?.cancel()
        if oldContents == nil || pasteboard.changeCount != ownChangeCount { oldContents = pasteboard.contents() }
        ownChangeCount = pasteboard.replaceContents(with: [Self.passingThrough(text)])
        guard ownChangeCount != nil else { return "맥의 클립보드를 쓸 수 없어 글을 넣지 못했습니다." }

        await sleep(0.08)
        guard pasteboard.text == text else { return "맥에서 방금 다른 것을 복사해서 글을 넣지 못했습니다. 다시 눌러 주세요." }
        pressKey(KeyCodeMap.macKeyV, .command)
        // The app has to finish pasting first, or Return would send an empty field.
        await sleep(0.4 + min(1, Double(text.utf8.count) / 100_000))
        if pressReturn { pressKey(KeyCodeMap.macKeyReturn, []) }

        restoring = Task { await self.restoreOldContents() }
        return nil
    }

    /// A busy app may read the clipboard late, and would then paste the old contents instead of the text.
    private func restoreOldContents() async {
        await sleep(2)
        guard !Task.isCancelled else { return }
        if let oldContents, pasteboard.changeCount == ownChangeCount {
            _ = pasteboard.replaceContents(with: oldContents)
        }
        oldContents = nil
    }

    /// The marker asks clipboard managers and `ClipboardMonitor` to ignore the text.
    private static func passingThrough(_ text: String) -> PasteboardItem {
        PasteboardItem(formats: PasteboardItem(text: text).formats + [.init(type: "org.nspasteboard.TransientType", data: Data())])
    }
}

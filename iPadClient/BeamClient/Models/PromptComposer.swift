import Combine
import Foundation
import BeamCore

/// The prompt window's text on its way to the Mac. An unsent draft also survives closing the app.
@MainActor
final class PromptComposer: ObservableObject {
    @Published var draft: PromptDraft {
        didSet {
            if draft.text != oldValue.text { UserDefaults.standard.set(draft.text, forKey: Self.savedTextKey) }
        }
    }

    private static let savedTextKey = "beamdesk.ipad.promptDraft"
    private let send: (ControlMessage) -> Void
    private let onPasted: () -> Void
    private var patience: Task<Void, Never>?

    init(send: @escaping (ControlMessage) -> Void, onPasted: @escaping () -> Void) {
        draft = PromptDraft(text: UserDefaults.standard.string(forKey: Self.savedTextKey) ?? "")
        self.send = send
        self.onPasted = onPasted
    }

    func submit(pressReturn: Bool) {
        guard let message = draft.submit(pressReturn: pressReturn) else { return }
        send(message)
        patience?.cancel()
        patience = Task { [weak self] in
            // Long enough for a reconnect on a phone hotspot.
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            if !Task.isCancelled { self?.draft.giveUpWaiting() }
        }
    }

    /// Call after every login.
    func connected() {
        if let message = draft.unanswered { send(message) }
    }

    func received(answerTo id: UUID, failure: String?) {
        if draft.received(answerTo: id, failure: failure), draft.text.isEmpty { onPasted() }
    }
}

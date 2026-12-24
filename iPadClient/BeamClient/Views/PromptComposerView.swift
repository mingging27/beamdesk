import SwiftUI
import UIKit
import BeamCore

/// Several lines are written here first and then go to the Mac's cursor in one piece, so neither a slow connection nor
/// the Mac's input method gets in the way of writing.
struct PromptComposerView: View {
    @ObservedObject var composer: PromptComposer
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PromptTextView(
                text: $composer.draft.text,
                onSubmit: { composer.submit(pressReturn: true) },
                onClose: onClose
            )
            .frame(minHeight: 80, maxHeight: 200)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            HStack(spacing: 10) {
                status
                    .font(.caption.weight(.semibold))
                Spacer()
                Button("닫기", action: onClose)
                    .buttonStyle(.bordered)
                Group {
                    Button("넣기") { composer.submit(pressReturn: false) }
                        .buttonStyle(.bordered)
                    Button("넣고 Enter") { composer.submit(pressReturn: true) }
                        .buttonStyle(.borderedProminent)
                }
                .disabled(composer.draft.text.isEmpty || composer.draft.status == .sending)
            }
        }
        .padding(14)
        .frame(maxWidth: 760)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
    }

    @ViewBuilder
    private var status: some View {
        switch composer.draft.status {
        case .idle:
            Text("맥에서 커서가 있는 곳에 들어갑니다.")
                .foregroundStyle(.secondary)
        case .sending:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("넣는 중")
            }
        case let .failed(reason):
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
    }
}

/// A text view without the automatic changes that would damage code and commands, such as curly quotes. ⌘Return sends
/// and Esc closes.
private struct PromptTextView: UIViewRepresentable {
    @Binding var text: String
    let onSubmit: () -> Void
    let onClose: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> TextView {
        let view = TextView()
        view.delegate = context.coordinator
        view.font = .preferredFont(forTextStyle: .body)
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: 10, left: 8, bottom: 10, right: 8)
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.smartQuotesType = .no
        view.smartDashesType = .no
        return view
    }

    func updateUIView(_ view: TextView, context: Context) {
        context.coordinator.textChanged = { text = $0 }
        view.onSubmit = onSubmit
        view.onClose = onClose
        // Setting the text again would interrupt a Hangul syllable that is still being composed.
        if view.text != text { view.text = text }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var textChanged: ((String) -> Void)?

        func textViewDidChange(_ textView: UITextView) {
            textChanged?(textView.text)
        }
    }

    final class TextView: UITextView {
        var onSubmit: (() -> Void)?
        var onClose: (() -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { becomeFirstResponder() }
        }

        override var keyCommands: [UIKeyCommand]? {
            let commands = [
                UIKeyCommand(input: "\r", modifierFlags: .command, action: #selector(submitPrompt)),
                UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(closePrompt))
            ]
            commands.forEach { $0.wantsPriorityOverSystemBehavior = true }
            return commands
        }

        @objc private func submitPrompt() { onSubmit?() }
        @objc private func closePrompt() { onClose?() }
    }
}

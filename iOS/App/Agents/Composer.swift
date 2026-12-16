import SwiftUI

/// The text the composer is about to send, shared with anything that fills
/// it in. A dictation engine writes here: `replaceDraft` for streaming
/// partial transcripts, `insert` for final text at the end, `submit` to
/// send what's there.
@MainActor @Observable
final class ComposerInput {
    var draft = ""
    /// The field's cursor or selection (dictation inserts there).
    var selection: TextSelection?
    /// Set by the chat screen; sends the draft.
    @ObservationIgnored var onSubmit: (() -> Void)?
    /// Bumped to put the cursor in the field (raising the keyboard).
    var focusRequest = 0

    func insert(_ text: String) {
        let needsSpace = !(draft.last?.isWhitespace ?? true) && !(text.first?.isWhitespace ?? true)
        draft += (needsSpace ? " " : "") + text
    }

    func replaceDraft(with text: String) { draft = text }

    func submit() { onSubmit?() }
}

// MARK: - Dictation seam

/// The mic control in the composer. This is the dictation engineer's slot:
/// provide a view for the composer's input and inject it at the root with
/// `.environment(\.composerMicControl, ComposerMicControl { input in AnyView(MyMicButton(input: input)) })`.
/// The view sits left of the text field, at the field's height; it may grow
/// the composer (a waveform while listening) and owns its own permissions
/// and audio session. Until then a disabled placeholder holds the place.
struct ComposerMicControl {
    let make: @MainActor (ComposerInput) -> AnyView
    /// Optional, shown above the field inside the composer's glass (the
    /// live transcript and waveform while dictating).
    var accessory: (@MainActor (ComposerInput) -> AnyView)?

    static let placeholder = ComposerMicControl { _ in AnyView(MicPlaceholder()) }
}

extension EnvironmentValues {
    @Entry var composerMicControl = ComposerMicControl.placeholder
}

private struct MicPlaceholder: View {
    @Environment(\.theme) private var theme

    var body: some View {
        Image(systemName: "mic")
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(theme.dim)
            .frame(width: 36, height: 36)
            .accessibilityLabel("Dictation (not available yet)")
            .accessibilityIdentifier("composer.mic")
    }
}

/// The message field: mic slot, growing text field, and send (or stop while
/// the agent works), on glass at the bottom of the chat.
struct Composer: View {
    @Bindable var input: ComposerInput
    var placeholder: String
    var isResponding: Bool
    var onSend: () -> Void
    var onStop: () -> Void
    /// Photos or files wait to be sent: Send works without text.
    var hasAttachments = false

    @Environment(\.theme) private var theme
    @Environment(\.composerMicControl) private var micControl
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
        micControl.accessory?(input)
        HStack(alignment: .bottom, spacing: 8) {
            micControl.make(input)
            TextField(placeholder, text: $input.draft, selection: $input.selection, axis: .vertical)
                .font(theme.body(.body))
                .lineLimit(1...8)
                .focused($focused)
                .onChange(of: input.focusRequest) { focused = true }
                .padding(.vertical, 8)
                .accessibilityIdentifier("composer.field")
            if isResponding && input.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button(action: onStop) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(theme.sendGlyph)
                        .frame(width: 34, height: 34)
                        .background(theme.send, in: Circle())
                }
                .accessibilityLabel("Stop")
                .accessibilityIdentifier("composer.stop")
            } else {
                Button(action: onSend) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(theme.sendGlyph)
                        .frame(width: 34, height: 34)
                        .background(theme.send.opacity(canSend ? 1 : 0.35), in: Circle())
                }
                .disabled(!canSend)
                .accessibilityLabel("Send")
                .accessibilityIdentifier("composer.send")
            }
        }
        }
        .padding(.leading, 6)
        .padding(.trailing, 6)
        .padding(.vertical, 5)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private var canSend: Bool { hasAttachments || !input.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

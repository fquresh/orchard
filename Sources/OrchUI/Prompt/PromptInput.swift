// The prompt input of the inspector: a multi-line field, a send button, the interrupt confirm and the disabled state.
import OrchCore
import SwiftUI

/// The prompt input of one agent.
///
/// Keys: Command-Return sends `agent.prompt`. Esc opens a confirm for `agent.interrupt`.
/// Up and down walk through the sent prompts when the caret is at the start or the end of the text.
public struct PromptInput: View {
    @Bindable var model: PromptInputModel
    let availability: PromptAvailability
    let canInterrupt: Bool

    /// The height of the text field in points. Reason: three lines of body text and the insets; it stays small in the inspector.
    static let fieldHeight: CGFloat = 76

    /// Creates the view.
    /// - Parameters:
    ///   - model: the model of the input. Keep one for each agent, so each agent has its own history and draft.
    ///   - availability: `PromptAvailability.evaluate(...)` for the agent.
    ///   - canInterrupt: `PromptAvailability.canInterrupt(...)` for the agent.
    public init(model: PromptInputModel, availability: PromptAvailability, canInterrupt: Bool) {
        self.model = model
        self.availability = availability
        self.canInterrupt = canInterrupt
    }

    public var body: some View {
        let _ = FleetTrace.body("PromptInput")
        VStack(alignment: .leading, spacing: Tokens.Space.s3) {
            field
            if model.interruptConfirm {
                interruptBar
            } else if let reason = availability.reason {
                Label(reason, systemImage: "lock.fill")
                    .font(Typeface.sub)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
                    .accessibilityLabel("Prompt is off. \(reason)")
            } else {
                footer
            }
            if case .failed(let message) = model.phase {
                Text(message)
                    .font(Typeface.sub)
                    .foregroundStyle(Tokens.Palette.statusFailed.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Error: \(message)")
            }
        }
        .padding(Tokens.Space.s4)
        .background(Tokens.Palette.bgRaised.color)
    }

    private var field: some View {
        PromptTextField(
            text: $model.text,
            isEditable: availability.isReady,
            onSend: send,
            onEscape: { model.escapePressed(canInterrupt: canInterrupt) },
            onHistoryUp: { model.historyUp(caret: $0) },
            onHistoryDown: { model.historyDown(caret: $0) },
            onConfirmReturn: {
                guard model.interruptConfirm else { return false }
                confirm()
                return true
            }
        )
        .frame(height: Self.fieldHeight)
        .background(Tokens.Palette.bgSunken.color, in: RoundedRectangle(cornerRadius: Tokens.Radius.input))
        .overlay(alignment: .topLeading) {
            if model.text.isEmpty {
                Text(availability.isReady ? "Prompt for the agent" : "Prompt is off")
                    .font(Typeface.body)
                    .foregroundStyle(Tokens.Palette.textTertiary.color)
                    .padding(.horizontal, Tokens.Space.s3 + 5)
                    .padding(.vertical, Tokens.Space.s3)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: Tokens.Radius.input)
                .strokeBorder(Tokens.Palette.borderSubtle.color, lineWidth: 1)
        )
        .accessibilityLabel("Prompt for the agent")
    }

    private var footer: some View {
        HStack(spacing: Tokens.Space.s3) {
            Text(canInterrupt ? "Cmd-Return sends. Esc interrupts." : "Cmd-Return sends.")
                .font(Typeface.sub)
                .foregroundStyle(Tokens.Palette.textTertiary.color)
            Spacer(minLength: 0)
            if model.phase == .sending {
                ProgressView().controlSize(.small)
            }
            Button("Send", action: send)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!model.canSend(availability))
        }
    }

    private var interruptBar: some View {
        HStack(spacing: Tokens.Space.s3) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Tokens.Palette.statusNeeds.color)
                .accessibilityHidden(true)
            Text("Interrupt the current turn?")
                .font(Typeface.sub)
                .foregroundStyle(Tokens.Palette.textPrimary.color)
            Spacer(minLength: 0)
            Button("Keep running") { model.cancelInterrupt() }
            Button("Interrupt", role: .destructive, action: confirm)
                .tint(Tokens.Palette.statusFailed.color)
                .buttonStyle(.borderedProminent)
        }
    }

    private func send() {
        Task { await model.send(availability: availability) }
    }

    private func confirm() {
        Task { await model.confirmInterrupt(canInterrupt: canInterrupt) }
    }
}

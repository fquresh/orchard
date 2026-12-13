// The state and the rules of the prompt input: send, interrupt with a confirm, history, and the failure texts.
import Observation
import OrchCore

/// The model of one `PromptInput`.
///
/// Guarantees:
/// - A prompt goes out only when the input is ready and the text has a visible character.
/// - A second send waits until the first one has its final outcome. A double click sends one command.
/// - The text stays in the field when the command does not end with `ok`.
/// - An interrupt goes out only after a confirm, and only for an agent with the `interrupt` capability.
@Observable
public final class PromptInputModel {
    /// Where a send is.
    public nonisolated enum Phase: Sendable, Equatable {
        /// No send is open.
        case idle
        /// A command waits for its outcome.
        case sending
        /// The last command did not end with `ok`. The text says why and what to do.
        case failed(String)
    }

    /// The entity that receives the prompt.
    public let target: EntityKey
    /// The text in the field.
    public var text = "" {
        didSet {
            guard text != oldValue else { return }
            if !recalling { history.detach() }
            if interruptConfirm { interruptConfirm = false }
            if case .failed = phase { phase = .idle }
        }
    }
    /// Where a send is.
    public private(set) var phase: Phase = .idle
    /// `true` while the confirm for an interrupt is open.
    public private(set) var interruptConfirm = false
    /// The sent prompts and the position in them.
    public private(set) var history: PromptHistory

    @ObservationIgnored private let sender: any PromptCommandSending
    @ObservationIgnored private var recalling = false

    /// Creates the model.
    public init(target: EntityKey, sender: any PromptCommandSending, history: PromptHistory = PromptHistory()) {
        self.target = target
        self.sender = sender
        self.history = history
    }

    /// `true` when the text has a character that is not white space.
    public var hasContent: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// `true` when a send would go out now.
    public func canSend(_ availability: PromptAvailability) -> Bool {
        availability.isReady && hasContent && phase != .sending
    }

    /// Sends the text as `agent.prompt`. Does nothing when `canSend` is `false`.
    public func send(availability: PromptAvailability) async {
        guard canSend(availability) else { return }
        let prompt = text
        phase = .sending
        interruptConfirm = false
        let command = Command(action: CommandAction.agentPrompt, target: target, args: ["text": .string(prompt)])
        let outcome = await sender.send(command)
        switch outcome.status {
        case .ok:
            history.record(prompt)
            phase = .idle
            // The user may have typed more while the command ran. Clear the field only when it still holds the prompt.
            if text == prompt { text = "" }
        case .failed, .rejected, .indeterminate, .unrecognized:
            phase = .failed(Self.failureText(outcome))
        }
    }

    /// The Esc key. The first press opens the confirm. A press while the confirm is open closes it.
    /// Returns `true` when the key had an effect.
    @discardableResult
    public func escapePressed(canInterrupt: Bool) -> Bool {
        if interruptConfirm {
            interruptConfirm = false
            return true
        }
        guard canInterrupt else { return false }
        interruptConfirm = true
        return true
    }

    /// Closes the confirm with no interrupt.
    public func cancelInterrupt() {
        interruptConfirm = false
    }

    /// Sends `agent.interrupt`. It needs an open confirm and the `interrupt` capability.
    public func confirmInterrupt(canInterrupt: Bool) async {
        guard interruptConfirm, canInterrupt, phase != .sending else { return }
        interruptConfirm = false
        phase = .sending
        let outcome = await sender.send(Command(action: CommandAction.agentInterrupt, target: target))
        if outcome.status == .ok {
            phase = .idle
        } else {
            phase = .failed(Self.failureText(outcome, subject: "The interrupt"))
        }
    }

    // MARK: - History

    /// The up key. Recalls an older prompt when the caret is at the start of the text.
    /// Returns `true` when the key was used. When it returns `false`, the field handles the key.
    @discardableResult
    public func historyUp(caret: Int) -> Bool {
        guard PromptCaretRule.shouldRecallOlder(caret: caret, selectionLength: 0, textLength: text.utf16.count) else {
            return false
        }
        guard let older = history.older(current: text) else { return false }
        setRecalled(older)
        return true
    }

    /// The down key. Recalls a newer prompt, or the draft, when the caret is at the end of the text.
    @discardableResult
    public func historyDown(caret: Int) -> Bool {
        guard PromptCaretRule.shouldRecallNewer(caret: caret, selectionLength: 0, textLength: text.utf16.count) else {
            return false
        }
        guard let newer = history.newer() else { return false }
        setRecalled(newer)
        return true
    }

    private func setRecalled(_ value: String) {
        // The recall itself is not an edit. It must not leave the history.
        recalling = true
        text = value
        recalling = false
    }

    /// The text for a command that did not end with `ok`.
    static func failureText(_ outcome: CommandOutcome, subject: String = "The prompt") -> String {
        switch outcome.status {
        case .indeterminate:
            return "\(subject) may have arrived. The link broke before the answer. Check the timeline before you send it again."
        case .rejected:
            return "\(subject) was not sent: \(Self.codeText(outcome.code))."
        default:
            return "\(subject) failed: \(Self.codeText(outcome.code))."
        }
    }

    private static func codeText(_ code: String?) -> String {
        switch code {
        case "not_live": return "the link is not live"
        case "unknown_agent", "not_found", "target_gone": return "the agent is gone"
        case "no_capability", "unsupported": return "the agent cannot do this"
        case let code?: return code.replacingOccurrences(of: "_", with: " ")
        case nil: return "no reason given"
        }
    }
}

/// When the up and down keys move through the history and when they move the caret.
public nonisolated enum PromptCaretRule {
    /// The up key recalls an older prompt when the caret is at the start of the text, or the field is empty.
    public static func shouldRecallOlder(caret: Int, selectionLength: Int, textLength: Int) -> Bool {
        selectionLength == 0 && (textLength == 0 || caret == 0)
    }

    /// The down key recalls a newer prompt when the caret is at the end of the text, or the field is empty.
    public static func shouldRecallNewer(caret: Int, selectionLength: Int, textLength: Int) -> Bool {
        selectionLength == 0 && (textLength == 0 || caret >= textLength)
    }
}

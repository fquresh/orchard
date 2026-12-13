// A fake command sender for the prompt tests.
import OrchCore

@testable import OrchUI

/// Records each command. The test chooses the outcome, and can hold the outcome back.
@MainActor
final class FakePromptSender: PromptCommandSending {
    private(set) var commands: [Command] = []
    /// The status that the next outcomes have.
    var status: CommandStatus = .ok
    var code: String?
    private var continuation: CheckedContinuation<CommandOutcome, Never>?
    /// When `true`, `send` waits until `release` is called.
    var holds = false

    func send(_ command: Command) async -> CommandOutcome {
        commands.append(command)
        let outcome = CommandOutcome(id: "c\(commands.count)", status: status, code: code)
        guard holds else { return outcome }
        return await withCheckedContinuation { continuation = $0 }
    }

    /// Ends a held send with the current status.
    func release() {
        continuation?.resume(returning: CommandOutcome(id: "c\(commands.count)", status: status, code: code))
        continuation = nil
        holds = false
    }

    var isWaiting: Bool { continuation != nil }
}

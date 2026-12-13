// The protocol through which the prompt input sends a command. The owner of the daemon link implements it.
import OrchCore

/// Sends one command and waits for its final outcome.
///
/// Guarantees of an implementation:
/// - It returns exactly one outcome for each call.
/// - When the link is not live, it returns a `rejected` outcome with the code `not_live`, and nothing goes out.
public protocol PromptCommandSending: AnyObject {
    /// Sends the command and returns its final outcome (`ok`, `failed`, `rejected` or `indeterminate`).
    func send(_ command: Command) async -> CommandOutcome
}

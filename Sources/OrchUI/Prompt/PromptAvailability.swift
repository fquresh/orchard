// When the prompt input is enabled, and the reason when it is not.
import OrchCore

/// Whether the user can send a prompt now.
public nonisolated enum PromptAvailability: Sendable, Equatable {
    /// The prompt input works.
    case ready
    /// The prompt input is off. The reason is a sentence for the user.
    case disabled(reason: String)

    /// The reason, or `nil` when the input is ready.
    public var reason: String? {
        if case .disabled(let reason) = self { return reason }
        return nil
    }

    /// `true` when the input is ready.
    public var isReady: Bool { self == .ready }

    /// The availability for an agent.
    /// - Parameters:
    ///   - capabilities: the capabilities of the agent record.
    ///   - state: the state of the agent. An ended session takes no prompt.
    ///   - linkLive: `true` when the link to the daemon is live.
    public static func evaluate(capabilities: [Capability], state: AgentState?, linkLive: Bool) -> PromptAvailability {
        if state == .ended { return .disabled(reason: "This session has ended.") }
        if !capabilities.contains(.prompt) {
            return .disabled(reason: "This agent cannot take a prompt from the app. The daemon has no way to send one.")
        }
        if !linkLive { return .disabled(reason: "The link to this device is not live. Wait for it to return.") }
        return .ready
    }

    /// `true` when the agent has the `interrupt` capability and the link is live.
    public static func canInterrupt(capabilities: [Capability], state: AgentState?, linkLive: Bool) -> Bool {
        capabilities.contains(.interrupt) && linkLive && state != .ended
    }
}

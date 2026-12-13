/// A command as the app makes it: what to do, for which entity, under which precondition.
///
/// The session adds the `id`, the `epoch` and the age when it sends the command.
public struct Command: Sendable, Equatable {
    /// The entity that the action is for.
    public var target: EntityKey?
    /// The action name. See `CommandAction`.
    public var action: String
    /// The arguments of the action. Always a JSON object.
    public var args: [String: JSONValue]
    /// The precondition: the entity must exist and have this `rev`. Use it for each answer to an attention item.
    public var pre: Precondition?

    /// Creates a command.
    public init(action: String, target: EntityKey?, args: [String: JSONValue] = [:], pre: Precondition? = nil) {
        self.action = action
        self.target = target
        self.args = args
        self.pre = pre
    }
}

/// The action names of version 1. The protocol carries each other string too.
public enum CommandAction {
    /// Approve a permission request.
    public static let agentApprove = "agent.approve"
    /// Deny a permission request.
    public static let agentDeny = "agent.deny"
    /// Answer a question of the agent.
    public static let agentAnswer = "agent.answer"
    /// Send a prompt to the agent.
    public static let agentPrompt = "agent.prompt"
    /// Interrupt the turn.
    public static let agentInterrupt = "agent.interrupt"
    /// Terminate the session.
    public static let agentTerminate = "agent.terminate"
    /// Mark the newest result as seen.
    public static let agentSeen = "agent.seen"
    /// Snooze the agent.
    public static let agentSnooze = "agent.snooze"
    /// Mute the agent.
    public static let agentMute = "agent.mute"
    /// Get the diff of a worktree.
    public static let worktreeDiff = "worktree.diff"

    /// Each action name of version 1. A hub rejects each other name with `unknown_action`, unless its configuration adds it.
    public static let all: Set<String> = [
        agentApprove, agentDeny, agentAnswer, agentPrompt, agentInterrupt, agentTerminate, agentSeen, agentSnooze, agentMute,
        worktreeDiff,
    ]
}

/// The final state of a command, as the client reports it to the app.
public struct CommandOutcome: Sendable, Equatable {
    /// The command.
    public var id: String
    /// `ok`, `failed`, `rejected` or `indeterminate`.
    public var status: CommandStatus
    /// A machine-readable reason. See `CommandCode`.
    public var code: String?
    /// More data about the result.
    public var detail: JSONValue?
    /// With `ok`: the `head` after the effect. The replica shows the effect when its cursor reaches it.
    public var atSeq: UInt64?
    /// `true` when this outcome replaces an earlier `indeterminate` outcome of the same command.
    public var replacesIndeterminate: Bool

    /// Creates an outcome.
    public init(
        id: String, status: CommandStatus, code: String? = nil, detail: JSONValue? = nil, atSeq: UInt64? = nil,
        replacesIndeterminate: Bool = false
    ) {
        self.id = id
        self.status = status
        self.code = code
        self.detail = detail
        self.atSeq = atSeq
        self.replacesIndeterminate = replacesIndeterminate
    }
}

/// The result of an action, as the command handler of a daemon gives it.
public struct CommandReply: Sendable, Equatable {
    /// `ok`, `failed` or `rejected`.
    public var status: CommandStatus
    /// A machine-readable reason.
    public var code: String?
    /// More data about the result.
    public var detail: JSONValue?

    /// Creates a reply.
    public init(status: CommandStatus, code: String? = nil, detail: JSONValue? = nil) {
        self.status = status
        self.code = code
        self.detail = detail
    }

    /// The daemon did it.
    public static let ok = CommandReply(status: .ok)

    /// The daemon tried and got an error.
    public static func failed(code: String, detail: JSONValue? = nil) -> CommandReply {
        CommandReply(status: .failed, code: code, detail: detail)
    }

    /// The daemon did not try.
    public static func rejected(code: String, detail: JSONValue? = nil) -> CommandReply {
        CommandReply(status: .rejected, code: code, detail: detail)
    }
}

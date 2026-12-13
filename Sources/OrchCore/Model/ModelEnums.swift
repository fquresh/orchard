// The enums of the entity model.
// Each one is open: an unknown string decodes to `unrecognized` and keeps its text.

/// The state of an agent. Each agent has exactly one.
public enum AgentState: WireEnum {
    /// A live request waits for an answer of the user.
    case needsInput
    /// The turn or the process ended with an error.
    case failed
    /// A heuristic says that the agent wastes time or left the task.
    case suspect
    /// A turn runs, or the agent continues with no user action.
    case working
    /// The turn ended. The user did not look at the result.
    case ready
    /// The daemon has no trusted signal. This is a real state of the model, not a decode fallback.
    case unknown
    /// The turn ended and the user saw it, or the turn end is old.
    case idle
    /// The process exited.
    case ended
    /// A state string that this build does not know.
    case unrecognized(String)

    /// The 8 states in rank order.
    public static let knownCases: [AgentState] = [.needsInput, .failed, .suspect, .working, .ready, .unknown, .idle, .ended]

    public var wireValue: String {
        switch self {
        case .needsInput: return "needs_input"
        case .failed: return "failed"
        case .suspect: return "suspect"
        case .working: return "working"
        case .ready: return "ready"
        case .unknown: return "unknown"
        case .idle: return "idle"
        case .ended: return "ended"
        case .unrecognized(let text): return text
        }
    }

    /// The rank from 1 (`needs_input`) to 8 (`ended`). A lower rank sorts first and wins a roll-up.
    /// An `unrecognized` state has the rank of `unknown`, because the app has no trusted meaning for it.
    public var rank: Int {
        switch self {
        case .needsInput: return 1
        case .failed: return 2
        case .suspect: return 3
        case .working: return 4
        case .ready: return 5
        case .unknown, .unrecognized: return 6
        case .idle: return 7
        case .ended: return 8
        }
    }

    /// The substates that belong to this state.
    public var substates: [AgentSubstate] {
        AgentSubstate.knownCases.filter { $0.state == self }
    }
}

/// The substate of an agent. A card shows the state and one substate.
public enum AgentSubstate: WireEnum {
    // needs_input
    /// A tool call needs approval.
    case permission
    /// The agent asked a question.
    case question
    /// The agent waits for plan approval.
    case plan
    /// An MCP server opened a form.
    case form
    /// A child process asks for a secret.
    case password
    /// A child process waits for keyboard input.
    case stdin
    // failed
    /// The process died during a turn.
    case crashed
    /// Login is missing or expired.
    case auth
    /// The account has a billing problem.
    case billing
    /// The API returned an error that retries did not clear.
    case api
    /// The response hit the output token limit.
    case outputLimit
    /// A usage limit stopped the turn.
    case limit
    // suspect
    /// The agent repeats the same calls.
    case loop
    /// The agent shows no activity during a turn.
    case stall
    /// The agent uses many tokens and changes nothing.
    case burn
    /// The agent reports success and the evidence disagrees.
    case falseDone
    /// The agent edits files outside its worktree.
    case drift
    // working
    /// The model writes a response. No tool call is open.
    case thinking
    /// A tool call is open.
    case tool
    /// Subagents run.
    case subagents
    /// A background task runs after the turn end.
    case background
    /// A scheduled wake-up is pending.
    case scheduled
    /// The agent compacts its context.
    case compacting
    /// The agent retries an API call.
    case retrying
    /// The agent waits for a usage limit to reset and resumes by itself.
    case limitWait
    // ready
    /// The turn ended.
    case turnEnded
    /// The last message of the agent asks the user something.
    case asks
    /// The user interrupted the turn.
    case interrupted
    // idle
    /// The user saw the result a short time ago.
    case recent
    /// The turn end is old.
    case dormant
    // ended
    /// The process exited in the normal way.
    case exited
    /// The process was killed.
    case killed
    /// A substate string that this build does not know.
    case unrecognized(String)

    public static let knownCases: [AgentSubstate] = [
        .permission, .question, .plan, .form, .password, .stdin,
        .crashed, .auth, .billing, .api, .outputLimit, .limit,
        .loop, .stall, .burn, .falseDone, .drift,
        .thinking, .tool, .subagents, .background, .scheduled, .compacting, .retrying, .limitWait,
        .turnEnded, .asks, .interrupted,
        .recent, .dormant,
        .exited, .killed,
    ]

    public var wireValue: String {
        switch self {
        case .permission: return "permission"
        case .question: return "question"
        case .plan: return "plan"
        case .form: return "form"
        case .password: return "password"
        case .stdin: return "stdin"
        case .crashed: return "crashed"
        case .auth: return "auth"
        case .billing: return "billing"
        case .api: return "api"
        case .outputLimit: return "output_limit"
        case .limit: return "limit"
        case .loop: return "loop"
        case .stall: return "stall"
        case .burn: return "burn"
        case .falseDone: return "false_done"
        case .drift: return "drift"
        case .thinking: return "thinking"
        case .tool: return "tool"
        case .subagents: return "subagents"
        case .background: return "background"
        case .scheduled: return "scheduled"
        case .compacting: return "compacting"
        case .retrying: return "retrying"
        case .limitWait: return "limit_wait"
        case .turnEnded: return "turn_ended"
        case .asks: return "asks"
        case .interrupted: return "interrupted"
        case .recent: return "recent"
        case .dormant: return "dormant"
        case .exited: return "exited"
        case .killed: return "killed"
        case .unrecognized(let text): return text
        }
    }

    /// The state that this substate belongs to. `nil` for an `unrecognized` substate.
    public var state: AgentState? {
        switch self {
        case .permission, .question, .plan, .form, .password, .stdin: return .needsInput
        case .crashed, .auth, .billing, .api, .outputLimit, .limit: return .failed
        case .loop, .stall, .burn, .falseDone, .drift: return .suspect
        case .thinking, .tool, .subagents, .background, .scheduled, .compacting, .retrying, .limitWait: return .working
        case .turnEnded, .asks, .interrupted: return .ready
        case .recent, .dormant: return .idle
        case .exited, .killed: return .ended
        case .unrecognized: return nil
        }
    }
}

/// How sure the daemon is about a state.
public enum Confidence: WireEnum {
    /// A direct signal, for example a hook.
    case high
    /// An indirect signal, for example a file state.
    case medium
    /// A heuristic.
    case low
    case unrecognized(String)

    public static let knownCases: [Confidence] = [.high, .medium, .low]
    public var wireValue: String {
        switch self {
        case .high: return "high"
        case .medium: return "medium"
        case .low: return "low"
        case .unrecognized(let text): return text
        }
    }
}

/// What the daemon can do with an agent. The app shows a control only when the agent has the capability.
public enum Capability: WireEnum {
    /// Approve or deny a permission request.
    case approve
    /// Answer a question.
    case answer
    /// Send a prompt.
    case prompt
    /// Interrupt the turn.
    case interrupt
    /// Terminate the session.
    case terminate
    /// Attach a terminal stream.
    case attach
    /// Give a timeline stream.
    case timeline
    /// Report token counts.
    case tokens
    case unrecognized(String)

    public static let knownCases: [Capability] = [
        .approve, .answer, .prompt, .interrupt, .terminate, .attach, .timeline, .tokens,
    ]
    public var wireValue: String {
        switch self {
        case .approve: return "approve"
        case .answer: return "answer"
        case .prompt: return "prompt"
        case .interrupt: return "interrupt"
        case .terminate: return "terminate"
        case .attach: return "attach"
        case .timeline: return "timeline"
        case .tokens: return "tokens"
        case .unrecognized(let text): return text
        }
    }
}

/// How the agent process was started.
public enum Entrypoint: WireEnum {
    /// The command line tool.
    case cli
    /// The desktop app. Such a session is read-only in version 1, except approve and deny.
    case desktop
    case unrecognized(String)

    public static let knownCases: [Entrypoint] = [.cli, .desktop]
    public var wireValue: String {
        switch self {
        case .cli: return "cli"
        case .desktop: return "desktop"
        case .unrecognized(let text): return text
        }
    }
}

/// Why an attention item is open.
public enum AttentionReason: WireEnum {
    /// A permission request.
    case permission
    /// A question of the agent.
    case question
    /// A plan approval.
    case plan
    /// A password prompt of a child process.
    case password
    /// A stdin prompt of a child process.
    case stdin
    /// A failure.
    case failure
    /// A suspect result of a heuristic.
    case suspect
    case unrecognized(String)

    public static let knownCases: [AttentionReason] = [.permission, .question, .plan, .password, .stdin, .failure, .suspect]
    public var wireValue: String {
        switch self {
        case .permission: return "permission"
        case .question: return "question"
        case .plan: return "plan"
        case .password: return "password"
        case .stdin: return "stdin"
        case .failure: return "failure"
        case .suspect: return "suspect"
        case .unrecognized(let text): return text
        }
    }
}

/// The health of one adapter of a daemon.
public enum AdapterHealth: WireEnum {
    /// The adapter works.
    case ok
    /// The adapter works in part, for example with no hooks.
    case degraded
    /// The adapter does not work.
    case down
    case unrecognized(String)

    public static let knownCases: [AdapterHealth] = [.ok, .degraded, .down]
    public var wireValue: String {
        switch self {
        case .ok: return "ok"
        case .degraded: return "degraded"
        case .down: return "down"
        case .unrecognized(let text): return text
        }
    }
}

/// The state of the Claude Code hook block on a machine.
public enum HookStatus: WireEnum {
    /// Each hook that the daemon needs is present.
    case installed
    /// Some hooks are present.
    case partial
    /// No hook is present. The machine works in "limited state detection" mode.
    case missing
    case unrecognized(String)

    public static let knownCases: [HookStatus] = [.installed, .partial, .missing]
    public var wireValue: String {
        switch self {
        case .installed: return "installed"
        case .partial: return "partial"
        case .missing: return "missing"
        case .unrecognized(let text): return text
        }
    }
}

/// The state of Tailscale on a machine, as its daemon sees it.
public enum TailnetState: WireEnum {
    /// Tailscale runs and the node is in the tailnet.
    case running
    /// Tailscale is stopped.
    case stopped
    /// The node needs a login.
    case needsLogin
    /// The node key is expired.
    case expired
    /// Tailscale is not installed, or the daemon cannot reach it.
    case absent
    case unrecognized(String)

    public static let knownCases: [TailnetState] = [.running, .stopped, .needsLogin, .expired, .absent]
    public var wireValue: String {
        switch self {
        case .running: return "running"
        case .stopped: return "stopped"
        case .needsLogin: return "needs_login"
        case .expired: return "expired"
        case .absent: return "absent"
        case .unrecognized(let text): return text
        }
    }
}

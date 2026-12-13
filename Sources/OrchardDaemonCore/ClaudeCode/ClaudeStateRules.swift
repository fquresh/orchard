import OrchCore

/// Where a `status` value comes from.
public enum ClaudeStatusSource: Sendable, Equatable {
    /// The session file `~/.claude/sessions/<pid>.json`.
    case sessionFile
    /// The output of `claude agents --json`.
    case agentsCommand

    var label: String {
        switch self {
        case .sessionFile: return "session file"
        case .agentsCommand: return "claude agents"
        }
    }
}

/// Each signal that the ClaudeCode adapter has for one session with no hooks.
public struct ClaudeStateInput: Sendable, Equatable {
    /// The process ID of the session.
    public var pid: Int32?
    /// The result of the process check.
    public var liveness: ClaudeLiveness
    /// `true` when the session file went away: Claude Code removes it at a clean exit.
    public var fileGone: Bool
    /// `status` of the session.
    public var status: String?
    /// The source of `status`.
    public var statusSource: ClaudeStatusSource
    /// `waitingFor` of the session.
    public var waitingFor: String?
    /// The time of the last status change.
    public var statusUpdatedAtMs: Int64?
    /// The time of the last rewrite of the session file.
    public var fileUpdatedAtMs: Int64?
    /// `state` of a background session in `claude agents --json`.
    public var backgroundState: String?
    /// The summary of the transcript, or `nil` when no transcript exists or the read did not reach its end.
    public var transcript: ClaudeTranscriptSummary?
    /// The wall time now.
    public var wallMs: Int64

    /// Creates the input.
    public init(
        pid: Int32? = nil, liveness: ClaudeLiveness = .alive, fileGone: Bool = false, status: String? = nil,
        statusSource: ClaudeStatusSource = .sessionFile, waitingFor: String? = nil, statusUpdatedAtMs: Int64? = nil,
        fileUpdatedAtMs: Int64? = nil, backgroundState: String? = nil, transcript: ClaudeTranscriptSummary? = nil, wallMs: Int64
    ) {
        self.pid = pid
        self.liveness = liveness
        self.fileGone = fileGone
        self.status = status
        self.statusSource = statusSource
        self.waitingFor = waitingFor
        self.statusUpdatedAtMs = statusUpdatedAtMs
        self.fileUpdatedAtMs = fileUpdatedAtMs
        self.backgroundState = backgroundState
        self.transcript = transcript
        self.wallMs = wallMs
    }
}

/// The state of one session, and the time of its last turn end when the state is a turn end.
public struct ClaudeStateResult: Sendable, Equatable {
    /// The state with its proof.
    public var claim: StateClaim
    /// The time at which the last turn ended. The reducer uses it for the seen flag and for the 24 h rule.
    public var turnEndedMs: Int64?
}

/// The state rules of a Claude Code session with no hooks. The rules are pure: the same input gives the same result.
///
/// The order follows: a dead process first, then a wait for the user, then a failure,
/// then an open turn, then a turn end. No rule gives `idle`: a turn end gives `ready`, and the reducer applies
/// the seen flag and the 24 h rule. No trusted signal gives `unknown`.
public enum ClaudeStateRules {
    /// How long a transcript line proves an open turn when the session has no `status`.
    ///
    public static let transcriptProofMs: Int64 = 60_000

    /// How long `status: shell` keeps a session in `working.background` after the last status change.
    ///
    public static let backgroundShellHoldMs: Int64 = 30 * 60_000

    /// The tool names that start subagents.
    static let subagentTools: Set<String> = ["Agent", "Task"]

    /// Derives the state of one session.
    public static func derive(_ input: ClaudeStateInput) -> ClaudeStateResult {
        if input.fileGone {
            return ClaudeStateResult(
                claim: StateClaim(
                    state: .ended, substate: .exited, confidence: .high,
                    evidence: "the session file is gone: Claude Code removes it at a clean exit", tier: .firstParty,
                    sinceMs: nil),
                turnEndedMs: nil)
        }
        if input.liveness.isDead {
            let pid = input.pid.map { " \($0)" } ?? ""
            var evidence =
                input.liveness == .pidReused
                ? "another process has pid\(pid) now; the session file is stale"
                : "process\(pid) is gone; the session file is stale"
            let turnWasOpen = input.status == "busy" || input.status == "waiting"
            if turnWasOpen { evidence += "; a turn was open" }
            return ClaudeStateResult(
                claim: StateClaim(
                    state: .ended, substate: turnWasOpen ? nil : .exited, confidence: .high, evidence: evidence,
                    tier: .processTable, sinceMs: input.fileUpdatedAtMs ?? input.statusUpdatedAtMs),
                turnEndedMs: nil)
        }

        var result: ClaudeStateResult
        if let status = input.status {
            result = fromStatus(status, input)
        } else if let state = input.backgroundState {
            result = fromBackgroundState(state, input)
        } else {
            result = fromTranscript(input)
        }
        if input.liveness == .aliveUnverified && result.claim.state != .unknown {
            // The file gives no start time, so a stale file with a reused pid can look the same.
            if result.claim.confidence == .high { result.claim.confidence = .medium }
            result.claim.evidence += "; the process start time is not verified"
        }
        return result
    }

    // MARK: - A first-party status

    private static func fromStatus(_ status: String, _ input: ClaudeStateInput) -> ClaudeStateResult {
        let source = input.statusSource.label
        let since = input.statusUpdatedAtMs
        let transcript = input.transcript
        switch status {
        case "waiting":
            let substate = waitingSubstate(input.waitingFor, openTools: transcript?.openTools ?? [])
            let reason = input.waitingFor.map { ", " + TextRules.token($0) } ?? ""
            return ClaudeStateResult(
                claim: StateClaim(
                    state: .needsInput, substate: substate, confidence: .high, evidence: "\(source): status waiting\(reason)",
                    tier: .firstParty, sinceMs: since),
                turnEndedMs: nil)
        case "busy":
            var substate: AgentSubstate?
            if let transcript, case .open = transcript.phase {
                if transcript.openTools.contains(where: { subagentTools.contains($0.name) }) {
                    substate = .subagents
                } else {
                    substate = transcript.openTools.isEmpty ? .thinking : .tool
                }
            }
            return ClaudeStateResult(
                claim: StateClaim(
                    state: .working, substate: substate, confidence: .high, evidence: "\(source): status busy", tier: .firstParty,
                    sinceMs: since),
                turnEndedMs: nil)
        case "shell":
            if let since, input.wallMs - since >= backgroundShellHoldMs {
                return ClaudeStateResult(
                    claim: StateClaim(
                        state: .ready, substate: .turnEnded, confidence: .medium,
                        evidence: "\(source): status shell for 30 min or more", tier: .firstParty, sinceMs: since),
                    turnEndedMs: since)
            }
            return ClaudeStateResult(
                claim: StateClaim(
                    state: .working, substate: .background, confidence: .medium, evidence: "\(source): status shell",
                    tier: .firstParty, sinceMs: since),
                turnEndedMs: nil)
        case "idle":
            var end = since
            var how = ClaudeTranscriptSummary.End.endTurn
            if let transcript, case .ended(let at, let ending) = transcript.phase {
                end = end ?? at
                how = ending
            }
            end = end ?? input.fileUpdatedAtMs
            switch how {
            case .apiError:
                return ClaudeStateResult(
                    claim: StateClaim(
                        state: .failed, substate: .api, confidence: .medium,
                        evidence: "\(source): status idle; the transcript ends with an API error", tier: .firstParty, sinceMs: end),
                    turnEndedMs: end)
            case .interrupted:
                return ClaudeStateResult(
                    claim: StateClaim(
                        state: .ready, substate: .interrupted, confidence: .high,
                        evidence: "\(source): status idle; the user interrupted the turn", tier: .firstParty, sinceMs: end),
                    turnEndedMs: end)
            case .endTurn:
                return ClaudeStateResult(
                    claim: StateClaim(
                        state: .ready, substate: .turnEnded, confidence: .high, evidence: "\(source): status idle",
                        tier: .firstParty, sinceMs: end),
                    turnEndedMs: end)
            }
        default:
            return ClaudeStateResult(
                claim: .unknown("\(source): status \(TextRules.token(status)) is not known", tier: .firstParty), turnEndedMs: nil)
        }
    }

    /// The substate of a wait, or `nil` for an unknown reason.
    public static func waitingSubstate(_ waitingFor: String?, openTools: [ClaudeOpenTool]) -> AgentSubstate? {
        let value = waitingFor?.lowercased() ?? ""
        let planIsOpen = openTools.contains { $0.name == "ExitPlanMode" }
        switch value {
        case "permission prompt", "sandbox request", "worker request":
            return .permission
        case "input needed", "dialog open":
            return planIsOpen ? .plan : .question
        default:
            if value.contains("permission") { return .permission }
            if value.contains("plan") || planIsOpen { return .plan }
            if openTools.contains(where: { $0.name == "AskUserQuestion" }) { return .question }
            // An unknown reason: the agent still waits for the user. The evidence line names the value.
            return nil
        }
    }

    // MARK: - A background session

    private static func fromBackgroundState(_ state: String, _ input: ClaudeStateInput) -> ClaudeStateResult {
        let evidence = "claude agents: state \(TextRules.token(state))"
        func claim(_ agentState: AgentState, _ substate: AgentSubstate?) -> StateClaim {
            StateClaim(state: agentState, substate: substate, confidence: .high, evidence: evidence, tier: .firstParty)
        }
        switch state {
        case "working": return ClaudeStateResult(claim: claim(.working, nil), turnEndedMs: nil)
        case "blocked": return ClaudeStateResult(claim: claim(.needsInput, nil), turnEndedMs: nil)
        case "done": return ClaudeStateResult(claim: claim(.ready, .turnEnded), turnEndedMs: input.statusUpdatedAtMs)
        case "failed": return ClaudeStateResult(claim: claim(.failed, nil), turnEndedMs: nil)
        case "stopped": return ClaudeStateResult(claim: claim(.ended, .killed), turnEndedMs: nil)
        default: return ClaudeStateResult(claim: .unknown(evidence + " is not known", tier: .firstParty), turnEndedMs: nil)
        }
    }

    // MARK: - The transcript alone

    private static func fromTranscript(_ input: ClaudeStateInput) -> ClaudeStateResult {
        guard let transcript = input.transcript else {
            return ClaudeStateResult(claim: .unknown("no status field and no transcript", tier: .transcript), turnEndedMs: nil)
        }
        func claim(_ state: AgentState, _ substate: AgentSubstate?, _ confidence: Confidence, _ text: String, since: Int64?)
            -> StateClaim
        {
            StateClaim(
                state: state, substate: substate, confidence: confidence, evidence: "transcript: \(text); no status field",
                tier: .transcript, sinceMs: since)
        }
        switch transcript.phase {
        case .noTurn:
            return ClaudeStateResult(claim: .unknown("transcript: no turn yet; no status field", tier: .transcript), turnEndedMs: nil)
        case .ended(let at, let how):
            switch how {
            case .endTurn:
                return ClaudeStateResult(claim: claim(.ready, .turnEnded, .medium, "the last turn ended", since: at), turnEndedMs: at)
            case .interrupted:
                return ClaudeStateResult(
                    claim: claim(.ready, .interrupted, .medium, "the user interrupted the turn", since: at), turnEndedMs: at)
            case .apiError:
                return ClaudeStateResult(
                    claim: claim(.failed, .api, .medium, "the last turn ended with an API error", since: at), turnEndedMs: at)
            }
        case .open:
            if let tool = transcript.openTools.last(where: { $0.name == "AskUserQuestion" || $0.name == "ExitPlanMode" }) {
                let substate: AgentSubstate = tool.name == "ExitPlanMode" ? .plan : .question
                return ClaudeStateResult(
                    claim: claim(.needsInput, substate, .medium, "\(tool.name) is open", since: tool.sinceMs), turnEndedMs: nil)
            }
            let lastProof = transcript.lastEventMs ?? transcript.turnStartedMs
            let fresh = lastProof.map { input.wallMs - $0 < transcriptProofMs } ?? false
            if let tool = transcript.openTools.last {
                if fresh {
                    let substate: AgentSubstate = subagentTools.contains(tool.name) ? .subagents : .tool
                    return ClaudeStateResult(
                        claim: claim(.working, substate, .low, "a tool call is open", since: transcript.turnStartedMs),
                        turnEndedMs: nil)
                }
                return ClaudeStateResult(
                    claim: .unknown(
                        "transcript: a tool call is open for 60 s or more; no status field; a permission prompt is possible",
                        tier: .transcript),
                    turnEndedMs: nil)
            }
            if fresh {
                return ClaudeStateResult(
                    claim: claim(.working, .thinking, .low, "a turn is open", since: transcript.turnStartedMs), turnEndedMs: nil)
            }
            return ClaudeStateResult(
                claim: .unknown("transcript: a turn is open with no new line for 60 s or more; no status field", tier: .transcript),
                turnEndedMs: nil)
        }
    }
}

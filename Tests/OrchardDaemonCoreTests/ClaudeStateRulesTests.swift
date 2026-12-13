import OrchCore
import OrchardDaemonCore
import Testing

private let now: Int64 = 1_796_904_000_000

private func summary(
    _ phase: ClaudeTranscriptSummary.Phase, tools: [String] = [], lastEventMs: Int64? = nil, turnStartedMs: Int64? = nil
) -> ClaudeTranscriptSummary {
    var value = ClaudeTranscriptSummary()
    value.phase = phase
    value.openTools = tools.enumerated().map { ClaudeOpenTool(callID: "c\($0.offset)", name: $0.element, sinceMs: lastEventMs) }
    value.lastEventMs = lastEventMs
    value.turnStartedMs = turnStartedMs
    return value
}

@Suite("ClaudeStateRules")
struct ClaudeStateRulesTests {
    struct Row: Sendable, CustomTestStringConvertible {
        var name: String
        var input: ClaudeStateInput
        var state: AgentState
        var substate: AgentSubstate?
        var confidence: Confidence
        var evidence: String
        var turnEndedMs: Int64?

        var testDescription: String { name }
    }

    static let rows: [Row] = [
        Row(
            name: "status busy with an open tool call",
            input: ClaudeStateInput(
                pid: 4242, status: "busy", statusUpdatedAtMs: now - 5_000, transcript: summary(.open, tools: ["Bash"]), wallMs: now),
            state: .working, substate: .tool, confidence: .high, evidence: "session file: status busy"),
        Row(
            name: "status busy with no transcript",
            input: ClaudeStateInput(pid: 4242, status: "busy", wallMs: now),
            state: .working, substate: nil, confidence: .high, evidence: "session file: status busy"),
        Row(
            name: "status busy while a subagent runs",
            input: ClaudeStateInput(pid: 4242, status: "busy", transcript: summary(.open, tools: ["Read", "Agent"]), wallMs: now),
            state: .working, substate: .subagents, confidence: .high, evidence: "session file: status busy"),
        Row(
            name: "status busy with an open turn and no tool",
            input: ClaudeStateInput(pid: 4242, status: "busy", transcript: summary(.open), wallMs: now),
            state: .working, substate: .thinking, confidence: .high, evidence: "session file: status busy"),
        Row(
            name: "status waiting for a permission prompt",
            input: ClaudeStateInput(pid: 4242, status: "waiting", waitingFor: "permission prompt", wallMs: now),
            state: .needsInput, substate: .permission, confidence: .high,
            evidence: "session file: status waiting, permission prompt"),
        Row(
            name: "status waiting for input with an open plan",
            input: ClaudeStateInput(
                pid: 4242, status: "waiting", waitingFor: "input needed", transcript: summary(.open, tools: ["ExitPlanMode"]),
                wallMs: now),
            state: .needsInput, substate: .plan, confidence: .high, evidence: "session file: status waiting, input needed"),
        Row(
            name: "status waiting for input with an open question",
            input: ClaudeStateInput(
                pid: 4242, status: "waiting", waitingFor: "input needed", transcript: summary(.open, tools: ["AskUserQuestion"]),
                wallMs: now),
            state: .needsInput, substate: .question, confidence: .high, evidence: "session file: status waiting, input needed"),
        Row(
            name: "status waiting for an unknown reason still waits",
            input: ClaudeStateInput(pid: 4242, status: "waiting", waitingFor: "Something NEW!", wallMs: now),
            state: .needsInput, substate: nil, confidence: .high, evidence: "session file: status waiting, something new?"),
        Row(
            name: "status waiting from the command",
            input: ClaudeStateInput(
                pid: 4242, status: "waiting", statusSource: .agentsCommand, waitingFor: "sandbox request", wallMs: now),
            state: .needsInput, substate: .permission, confidence: .high, evidence: "claude agents: status waiting, sandbox request"),
        Row(
            name: "status idle is ready with the turn end",
            input: ClaudeStateInput(pid: 4242, status: "idle", statusUpdatedAtMs: now - 60_000, wallMs: now),
            state: .ready, substate: .turnEnded, confidence: .high, evidence: "session file: status idle", turnEndedMs: now - 60_000),
        Row(
            name: "status idle after an interrupt",
            input: ClaudeStateInput(
                pid: 4242, status: "idle", statusUpdatedAtMs: now - 1_000,
                transcript: summary(.ended(atMs: now - 2_000, how: .interrupted)), wallMs: now),
            state: .ready, substate: .interrupted, confidence: .high,
            evidence: "session file: status idle; the user interrupted the turn", turnEndedMs: now - 1_000),
        Row(
            name: "status idle after an API error",
            input: ClaudeStateInput(
                pid: 4242, status: "idle", transcript: summary(.ended(atMs: now - 2_000, how: .apiError)), wallMs: now),
            state: .failed, substate: .api, confidence: .medium,
            evidence: "session file: status idle; the transcript ends with an API error", turnEndedMs: now - 2_000),
        Row(
            name: "status idle with no time uses the file time",
            input: ClaudeStateInput(pid: 4242, status: "idle", fileUpdatedAtMs: now - 9_000, wallMs: now),
            state: .ready, substate: .turnEnded, confidence: .high, evidence: "session file: status idle", turnEndedMs: now - 9_000),
        Row(
            name: "status shell is background work",
            input: ClaudeStateInput(pid: 4242, status: "shell", statusUpdatedAtMs: now - 60_000, wallMs: now),
            state: .working, substate: .background, confidence: .medium, evidence: "session file: status shell"),
        Row(
            name: "status shell for 30 min is ready",
            input: ClaudeStateInput(pid: 4242, status: "shell", statusUpdatedAtMs: now - 31 * 60_000, wallMs: now),
            state: .ready, substate: .turnEnded, confidence: .medium, evidence: "session file: status shell for 30 min or more",
            turnEndedMs: now - 31 * 60_000),
        Row(
            name: "an unknown status is unknown",
            input: ClaudeStateInput(pid: 4242, status: "compacting", wallMs: now),
            state: .unknown, substate: nil, confidence: .low, evidence: "session file: status compacting is not known"),
        Row(
            name: "a dead process is ended",
            input: ClaudeStateInput(pid: 4242, liveness: .dead, status: "idle", fileUpdatedAtMs: now - 1_000, wallMs: now),
            state: .ended, substate: .exited, confidence: .high, evidence: "process 4242 is gone; the session file is stale"),
        Row(
            name: "a dead process with an open turn is ended with no substate",
            input: ClaudeStateInput(pid: 4242, liveness: .dead, status: "busy", wallMs: now),
            state: .ended, substate: nil, confidence: .high,
            evidence: "process 4242 is gone; the session file is stale; a turn was open"),
        Row(
            name: "a reused pid is ended",
            input: ClaudeStateInput(pid: 4242, liveness: .pidReused, status: "waiting", wallMs: now),
            state: .ended, substate: nil, confidence: .high,
            evidence: "another process has pid 4242 now; the session file is stale; a turn was open"),
        Row(
            name: "a session file that went away is ended",
            input: ClaudeStateInput(pid: 4242, fileGone: true, status: "busy", wallMs: now),
            state: .ended, substate: .exited, confidence: .high,
            evidence: "the session file is gone: Claude Code removes it at a clean exit"),
        Row(
            name: "an unverified start time lowers the confidence",
            input: ClaudeStateInput(pid: 4242, liveness: .aliveUnverified, status: "busy", wallMs: now),
            state: .working, substate: nil, confidence: .medium,
            evidence: "session file: status busy; the process start time is not verified"),
        Row(
            name: "a background session that works",
            input: ClaudeStateInput(backgroundState: "working", wallMs: now),
            state: .working, substate: nil, confidence: .high, evidence: "claude agents: state working"),
        Row(
            name: "a background session that is blocked",
            input: ClaudeStateInput(backgroundState: "blocked", wallMs: now),
            state: .needsInput, substate: nil, confidence: .high, evidence: "claude agents: state blocked"),
        Row(
            name: "a background session that is done",
            input: ClaudeStateInput(backgroundState: "done", wallMs: now),
            state: .ready, substate: .turnEnded, confidence: .high, evidence: "claude agents: state done"),
        Row(
            name: "a background session that stopped",
            input: ClaudeStateInput(backgroundState: "stopped", wallMs: now),
            state: .ended, substate: .killed, confidence: .high, evidence: "claude agents: state stopped"),
        Row(
            name: "no status and no transcript",
            input: ClaudeStateInput(pid: 4242, wallMs: now),
            state: .unknown, substate: nil, confidence: .low, evidence: "no status field and no transcript"),
        Row(
            name: "no status, the transcript has no turn",
            input: ClaudeStateInput(pid: 4242, transcript: summary(.noTurn), wallMs: now),
            state: .unknown, substate: nil, confidence: .low, evidence: "transcript: no turn yet; no status field"),
        Row(
            name: "no status, a fresh open tool call is a weak working",
            input: ClaudeStateInput(pid: 4242, transcript: summary(.open, tools: ["Bash"], lastEventMs: now - 10_000), wallMs: now),
            state: .working, substate: .tool, confidence: .low, evidence: "transcript: a tool call is open; no status field"),
        Row(
            name: "no status, an old open tool call is unknown: a permission prompt is possible",
            input: ClaudeStateInput(pid: 4242, transcript: summary(.open, tools: ["Bash"], lastEventMs: now - 90_000), wallMs: now),
            state: .unknown, substate: nil, confidence: .low,
            evidence: "transcript: a tool call is open for 60 s or more; no status field; a permission prompt is possible"),
        Row(
            name: "no status, an open question waits for the user",
            input: ClaudeStateInput(
                pid: 4242, transcript: summary(.open, tools: ["AskUserQuestion"], lastEventMs: now - 900_000), wallMs: now),
            state: .needsInput, substate: .question, confidence: .medium,
            evidence: "transcript: AskUserQuestion is open; no status field"),
        Row(
            name: "no status, a fresh open turn is a weak working",
            input: ClaudeStateInput(pid: 4242, transcript: summary(.open, lastEventMs: now - 1_000), wallMs: now),
            state: .working, substate: .thinking, confidence: .low, evidence: "transcript: a turn is open; no status field"),
        Row(
            name: "no status, a quiet open turn is unknown",
            input: ClaudeStateInput(pid: 4242, transcript: summary(.open, lastEventMs: now - 600_000), wallMs: now),
            state: .unknown, substate: nil, confidence: .low,
            evidence: "transcript: a turn is open with no new line for 60 s or more; no status field"),
        Row(
            name: "no status, a turn end is a medium ready",
            input: ClaudeStateInput(pid: 4242, transcript: summary(.ended(atMs: now - 5_000, how: .endTurn)), wallMs: now),
            state: .ready, substate: .turnEnded, confidence: .medium, evidence: "transcript: the last turn ended; no status field",
            turnEndedMs: now - 5_000),
    ]

    @Test("each signal combination gives the expected state, confidence and evidence", arguments: rows)
    func table(row: Row) {
        let result = ClaudeStateRules.derive(row.input)
        #expect(result.claim.state == row.state)
        #expect(result.claim.substate == row.substate)
        #expect(result.claim.confidence == row.confidence)
        #expect(result.claim.evidence == row.evidence)
        #expect(result.turnEndedMs == row.turnEndedMs)
    }

    @Test("no input of the rules gives idle: a turn end is ready, and the reducer decides on idle")
    func neverIdle() {
        let statuses: [String?] = [nil, "busy", "waiting", "idle", "shell", "unknown-x"]
        let phases: [ClaudeTranscriptSummary.Phase?] = [
            nil, .noTurn, .open, .ended(atMs: now - 100 * 3_600_000, how: .endTurn), .ended(atMs: nil, how: .interrupted),
        ]
        let livenesses: [ClaudeLiveness] = [.alive, .aliveUnverified, .dead, .pidReused]
        for status in statuses {
            for phase in phases {
                for liveness in livenesses {
                    for background in [nil, "done", "working"] {
                        let input = ClaudeStateInput(
                            pid: 1, liveness: liveness, status: status, statusUpdatedAtMs: now - 100 * 3_600_000,
                            backgroundState: background, transcript: phase.map { summary($0, lastEventMs: now - 100 * 3_600_000) },
                            wallMs: now)
                        let claim = ClaudeStateRules.derive(input).claim
                        #expect(claim.state != .idle)
                        #expect(!claim.evidence.isEmpty)
                    }
                }
            }
        }
    }

    @Test("the waiting substate maps each known reason")
    func waitingSubstates() {
        #expect(ClaudeStateRules.waitingSubstate("permission prompt", openTools: []) == .permission)
        #expect(ClaudeStateRules.waitingSubstate("worker request", openTools: []) == .permission)
        #expect(ClaudeStateRules.waitingSubstate("dialog open", openTools: []) == .question)
        #expect(ClaudeStateRules.waitingSubstate("plan approval", openTools: []) == .plan)
        #expect(ClaudeStateRules.waitingSubstate(nil, openTools: [ClaudeOpenTool(callID: "c", name: "AskUserQuestion")]) == .question)
        #expect(ClaudeStateRules.waitingSubstate(nil, openTools: []) == nil)
    }
}

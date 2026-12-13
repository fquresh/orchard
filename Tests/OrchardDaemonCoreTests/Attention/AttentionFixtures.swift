import OrchCore
import OrchardDaemonCore

// Synthetic fixtures for the attention tests: invented agents, commands and paths only.

let attentionT0: Int64 = 1_800_000_000_000
let attentionMinute: Int64 = 60_000
let attentionSecond: Int64 = 1_000

/// An observation of the agent `cc:a1` with the fields that a test sets. Each other field has a quiet default.
func attentionObservation(
    _ agent: String = "cc:a1", state: AgentState = .working, substate: AgentSubstate? = nil,
    confidence: Confidence = .high, evidence: String = "", sinceMs: Int64? = nil, lastEventMs: Int64? = nil,
    turnStartedMs: Int64? = nil, progress: AgentProgress? = nil, flags: AgentFlags = AgentFlags(),
    capabilities: [Capability] = Capability.knownCases, worktree: WorktreeRecord? = nil, cpuMs: Int64? = nil,
    tail: String? = nil, child: String? = nil, calls: [ToolCallSample] = []
) -> AttentionObservation {
    let record = AgentRecord(
        title: "auth-fixes", harness: "claude-code", state: state, substate: substate, confidence: confidence,
        evidence: evidence, sinceMs: sinceMs, turnStartedMs: turnStartedMs, capabilities: capabilities, flags: flags,
        lastEventMs: lastEventMs, progress: progress)
    return AttentionObservation(
        agent: agent, record: record, worktree: worktree, cpuMs: cpuMs, terminalTail: tail, childProcess: child,
        toolCalls: calls)
}

/// A shell call with a command. The same `command` gives the same signature.
func shellCall(_ id: String, _ command: String, at ms: Int64?) -> ToolCallSample {
    ToolCallSample(id: id, atMs: ms, name: "Bash", input: .object(["command": .string(command)]))
}

/// A progress value with a turn count and milestones.
func progressWith(
    turns: Int = 1, check: AgentProgress.Check? = nil, milestones: [AgentProgress.Milestone] = []
) -> AgentProgress {
    AgentProgress(counts: .init(turns: turns), check: check, milestones: milestones)
}

/// A worktree record with changed files.
func dirtyWorktree(unstaged: Int64 = 2, untracked: Int64 = 0, lastCommitMs: Int64? = nil) -> WorktreeRecord {
    WorktreeRecord(
        repoRoot: "/work/demo-api", branch: "lane/auth-fixes", unstaged: unstaged, untracked: untracked,
        lastCommit: lastCommitMs.map { CommitInfo(hash: "abc1234", subject: "Add the limiter", tsMs: $0) })
}

/// The change kinds as short words, so a test can compare a list.
func summary(_ changes: [AttentionChange]) -> [String] {
    changes.map { change in
        switch change {
        case .opened(let item): return "opened \(item.kind.wireValue)"
        case .updated(let item): return "updated \(item.kind.wireValue)"
        case .closed(let item): return "closed \(item.kind.wireValue)"
        }
    }
}

/// A reference wrapper around `AttentionEngine`, so that `#expect` can call the mutating methods.
final class Rig {
    var engine = AttentionEngine()

    var items: [AttentionItem] { engine.items }
    func item(for agent: String) -> AttentionItem? { engine.item(for: agent) }
    func evaluate(_ observations: [AttentionObservation], nowMs: Int64) -> [AttentionChange] {
        engine.evaluate(observations, nowMs: nowMs)
    }
    func queue(nowMs: Int64) -> AttentionQueue { engine.queue(nowMs: nowMs) }
    func markSeen(agent: String) -> Bool { engine.markSeen(agent: agent) }
    func snooze(agent: String, span: SnoozeSpan, nowMs: Int64) -> Bool { engine.snooze(agent: agent, span: span, nowMs: nowMs) }
    func setMuted(agent: String, _ muted: Bool) { engine.setMuted(agent: agent, muted) }
    func notStuck(agent: String, nowMs: Int64) -> AttentionChange? { engine.notStuck(agent: agent, nowMs: nowMs) }
    func takeFeedback() -> [AttentionFeedback] { engine.takeFeedback() }
}

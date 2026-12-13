// The clean display values of one record, made once when the record arrives, off the main actor.
// A view and the layout read these values. No getter cleans text again.
import Foundation
import OrchCore

/// Each display text of one `AgentRecord`, clean and cut.
///
/// Guarantees:
/// - Each text went through the rules of no Markdown, no control character, no raw MCP tool name.
/// - The value depends on the record only. The worktree, the device and the clock join it later.
/// - `init` is pure and runs on any thread.
public nonisolated struct AgentDigest: Sendable, Equatable {
    /// The title (rule T2).
    public var title: String
    /// The harness.
    public var harness: HarnessStyle
    /// The model name, or `nil`.
    public var model: String?
    /// The activity line (rule T1), or `nil`.
    public var activity: String?
    /// The word of the state, with "?" for low confidence (rule C6), for example "Working?".
    public var stateLabel: String
    /// The label of the substate, or `nil` when it says nothing more than the state word.
    public var substate: String?
    /// The step that runs now, or `nil`.
    public var step: String?
    /// The start of the step, in ms since the Unix epoch.
    public var stepSinceMs: Int64?
    /// The latest sentence of the agent, or `nil`.
    public var update: String?
    /// The goal: the first prompt of the user, or `nil`.
    public var goal: String?
    /// The whole goal as plain lines, for the tooltip of the goal line, or `nil`.
    public var goalDetail: String?
    /// The latest prompt of the user, or `nil`.
    public var request: String?
    /// The plan, or `nil` when the agent has no plan with items.
    public var plan: PlanDigest?
    /// The last build or test command, or `nil`.
    public var check: CheckDigest?
    /// The context use, or `nil`.
    public var context: ContextDigest?
    /// The counts of the session, or `nil`.
    public var counts: AgentProgress.Counts?
    /// The last edited files, newest first, clean.
    public var files: [String]
    /// The milestones, newest first, clean.
    public var milestones: [MilestoneDigest]
    /// The last folder of the working directory, or `nil`.
    public var folder: String?
    /// The evidence of the state, as one line.
    public var evidence: String

    /// The largest count of characters of a file path in the inspector. Reason: the path list cuts in the middle by width.
    static let pathLimit = 200

    /// Makes the digest of a record.
    /// With `previous`, the digest of an earlier record of the same agent, each text whose source did not change
    /// keeps its clean value, so a burst of activity changes cleans the activity only.
    /// The result is equal to the digest with no `previous`.
    public init(_ record: AgentRecord, reusing previous: (record: AgentRecord, digest: AgentDigest)? = nil) {
        let progress = record.progress
        let style = StateStyle(record.state)
        let old = previous?.record
        let reuse = previous?.digest
        harness = reuse.flatMap { old?.harness == record.harness ? $0.harness : nil } ?? HarnessStyle(harness: record.harness)
        if let reuse, old?.model == record.model {
            model = reuse.model
        } else {
            model = Format.displayIfAny(record.model, limit: AgentProgress.Limits.nameCharacters)
        }
        if let reuse, old?.activity == record.activity {
            activity = reuse.activity
        } else {
            activity = DisplayText.summaryIfAny(record.activity)
        }
        stateLabel = style.label + (record.confidence == .low && record.state.isRecognized && record.state != .unknown ? "?" : "")
        let substateLabel = StateStyle.substateLabel(record.substate, confidence: record.confidence, activity: activity)
            .map { DisplayText.readableToolNames($0) }
        // "Unknown, Unknown" says nothing more than "Unknown".
        substate = substateLabel == style.label ? nil : substateLabel
        context = ContextDigest(progress?.context, tokens: record.tokens)
        if let reuse, old?.progress == progress {
            step = reuse.step
            stepSinceMs = reuse.stepSinceMs
            update = reuse.update
            goal = reuse.goal
            goalDetail = reuse.goalDetail
            request = reuse.request
            plan = reuse.plan
            check = reuse.check
            counts = reuse.counts
            files = reuse.files
            milestones = reuse.milestones
        } else {
            step = DisplayText.summaryIfAny(progress?.step?.text)
            stepSinceMs = progress?.step?.sinceMs
            update = DisplayText.summaryIfAny(progress?.update)
            goal = DisplayText.summaryIfAny(progress?.goal, limit: AgentProgress.Limits.promptCharacters)
            goalDetail = DisplayText.detail(progress?.goal)
            request = DisplayText.summaryIfAny(progress?.request, limit: AgentProgress.Limits.promptCharacters)
            plan = progress?.plan.flatMap(PlanDigest.init)
            check = progress?.check.map(CheckDigest.init)
            counts = progress?.counts
            files = (progress?.files ?? []).prefix(AgentProgress.Limits.files)
                .map { DisplayText.plain($0, limit: AgentDigest.pathLimit) }
                .filter { !$0.isEmpty }
            milestones = (progress?.milestones ?? []).suffix(AgentProgress.Limits.milestones).reversed()
                .compactMap(MilestoneDigest.init)
        }
        if let reuse, old?.cwd == record.cwd {
            folder = reuse.folder
        } else {
            folder = Format.lastFolder(record.cwd).map { DisplayText.plain($0, limit: TitleRule.limit) }
        }
        if let reuse, old?.evidence == record.evidence {
            evidence = reuse.evidence
        } else {
            evidence = DisplayText.summary(record.evidence)
        }
        if let reuse, let old, old.title == record.title, old.progress?.goal == progress?.goal,
            old.progress?.request == progress?.request, old.cwd == record.cwd, old.harness == record.harness,
            old.pid == record.pid
        {
            title = reuse.title
        } else {
            title = TitleRule.title(
                TitleRule.Input(
                    sessionName: record.title, goal: progress?.goal, request: progress?.request, cwd: record.cwd,
                    harness: harness.name, pid: record.pid))
        }
    }

    /// The text of row 4 of a calm card with no plan: "48 tool calls · 4 files", or `nil`.
    public var countsLine: String? {
        let calls = counts?.toolCalls ?? 0
        let edited = max(counts?.filesEdited ?? 0, files.count)
        guard calls > 0 || edited > 0 else { return nil }
        var parts: [String] = []
        if calls > 0 { parts.append(calls == 1 ? "1 tool call" : "\(DisplayText.integer(calls)) tool calls") }
        if edited > 0 { parts.append(edited == 1 ? "1 file" : "\(DisplayText.integer(edited)) files") }
        return parts.joined(separator: " · ")
    }
}

/// The plan of an agent, clean.
public nonisolated struct PlanDigest: Sendable, Equatable {
    /// One item of the plan.
    public struct Item: Sendable, Equatable {
        /// The text of the item.
        public var text: String
        /// The status of the item.
        public var status: PlanItemStatus
    }

    /// The items, in plan order.
    public var items: [Item]
    /// The count of done items, from 0 to `total`.
    public var done: Int
    /// The count of items, 1 or more.
    public var total: Int

    /// The plan, or `nil` for a plan with no item. A total of 0 draws no bar.
    init?(_ plan: AgentProgress.Plan) {
        let total = max(plan.total, plan.items.count)
        guard total > 0 else { return nil }
        items = plan.items.prefix(AgentProgress.Limits.planItems).map {
            Item(text: DisplayText.summary($0.text, limit: AgentProgress.Limits.lineCharacters), status: $0.status)
        }
        self.total = total
        done = min(max(0, plan.done), total)
    }

    /// The share of done items, from 0 to 1.
    public var fraction: Double { Double(done) / Double(total) }
    /// `true` when each item is done.
    public var isComplete: Bool { done == total }
    /// The card text (rule T6): "4/7".
    public var short: String { "\(done)/\(total)" }
    /// The inspector text (rule T6): "4 of 7".
    public var long: String { "\(done) of \(total)" }
}

/// The last build or test command of an agent, clean.
public nonisolated struct CheckDigest: Sendable, Equatable {
    /// The kind of the check in one word, for example "tests" or "build".
    public var kind: String
    /// The status.
    public var status: CheckStatus
    /// The time of the result, or of the start while it runs.
    public var atMs: Int64?
    /// The command, clean.
    public var command: String

    init(_ check: AgentProgress.Check) {
        command = DisplayText.plain(ProgressText.displayCommand(check.command))
        kind = CheckDigest.kind(of: check.command)
        status = check.status
        atMs = check.atMs
    }

    /// The kind of a command: "tests", "lint", "types" or "build". Reason: the card names what passed, not the command.
    static func kind(of command: String) -> String {
        let lower = command.lowercased()
        if lower.contains("test") || lower.contains("pytest") || lower.contains("jest") || lower.contains("vitest") {
            return "tests"
        }
        if lower.contains("lint") || lower.contains("clippy") || lower.contains("eslint") { return "lint" }
        if lower.contains("tsc") || lower.contains("typecheck") || lower.contains("mypy") { return "types" }
        return "build"
    }

    /// The word of the status: "running", "passed", "failed". A status this build does not know gives "ended".
    public var word: String {
        switch status {
        case .running: return "running"
        case .passed: return "passed"
        case .failed: return "failed"
        case .unrecognized: return "ended"
        }
    }

    /// The SF Symbol of the status.
    public var symbol: String {
        switch status {
        case .running: return "circle.dotted"
        case .passed: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .unrecognized: return "circle"
        }
    }
}

/// The context use of an agent: the size of the last model request, never a lifetime total (rule T3).
public nonisolated struct ContextDigest: Sendable, Equatable {
    /// The card text: "41%", or "82k" with no limit.
    public var short: String
    /// The inspector text: "82k of 200k", or "82k".
    public var long: String
    /// The share of the limit from 0 to 1, or `nil` with no limit.
    public var fraction: Double?

    /// The context of the progress record. With none, the context count of the token record, with no limit.
    init?(_ context: AgentProgress.ContextUse?, tokens: TokenUsage?) {
        let size: Int64
        let limit: Int64?
        if let context {
            size = context.tokens
            limit = context.limit
        } else if let tokens, tokens.context > 0 {
            size = tokens.context
            limit = nil
        } else {
            return nil
        }
        short = DisplayText.context(tokens: size, limit: limit)
        if let limit, limit > 0 {
            long = "\(Format.tokens(size)) of \(Format.tokens(limit))"
            fraction = min(1, max(0, Double(size) / Double(limit)))
        } else {
            long = Format.tokens(size)
            fraction = nil
        }
    }
}

/// One milestone of an agent, clean.
public nonisolated struct MilestoneDigest: Sendable, Equatable {
    /// The kind.
    public var kind: MilestoneKind
    /// The time, or `nil`.
    public var atMs: Int64?
    /// The text: one clean line.
    public var text: String
    /// The full text for the tooltip, in plain lines, or `nil` when it is the same as `text`.
    public var detail: String?

    init?(_ milestone: AgentProgress.Milestone) {
        let text = DisplayText.summary(milestone.text, limit: AgentProgress.Limits.lineCharacters)
        guard !text.isEmpty else { return nil }
        kind = milestone.kind
        atMs = milestone.atMs
        self.text = text
        let detail = DisplayText.detail(milestone.text)
        self.detail = detail == text ? nil : detail
    }

    /// The SF Symbol of the kind.
    public var symbol: String {
        switch kind {
        case .prompt: return "text.bubble"
        case .planItemDone: return "checklist"
        case .commit: return "arrow.triangle.branch"
        case .checkPassed: return "checkmark.circle.fill"
        case .checkFailed: return "xmark.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        case .approval: return "hand.raised"
        case .unrecognized: return "circle.fill"
        }
    }
}

/// The clean place of a worktree: the repo name and the branch.
public nonisolated struct WorktreeDigest: Sendable, Equatable {
    /// The repo name, or `nil` when the root gives none.
    public var repo: String?
    /// The branch, or "(detached)".
    public var branch: String

    /// Makes the digest of a worktree record.
    public init(_ record: WorktreeRecord) {
        repo = Format.displayIfAny(record.repoRoot).map { Format.repoName(root: $0) }
        branch = Format.displayIfAny(record.branch) ?? Format.detached
    }
}

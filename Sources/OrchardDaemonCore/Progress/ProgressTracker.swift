import OrchCore

/// Folds the `ProgressEvent`s of one session into an `AgentProgress`.
///
/// Guarantees:
/// - The memory has a fixed limit: `maxOpenTools` open calls, `maxPlanItems` plan items, `maxEditedPaths` paths
///   for the count of edited files, and the list limits of `AgentProgress.Limits`.
/// - The same events in the same order give the same progress. The tracker never reads the clock.
/// - Each text that leaves the tracker is plain text on one line, cut to its limit.
public struct ProgressTracker: Sendable {
    /// The most tool calls with no result that the tracker keeps. Older calls drop out.
    /// Reason: a damaged store must not grow the list; 64 is far above the parallel calls of any harness.
    public static let maxOpenTools = 64
    /// The most plan items that the tracker keeps. Above it, new items do not enter the list.
    /// Reason: `done` and `total` stay exact up to this size, and a longer plan is a fault of the source.
    public static let maxPlanItems = 200
    /// The most distinct paths for the count of edited files. Above it the count stops growing.
    public static let maxEditedPaths = 4_096
    /// The longest result text that the tracker reads, in characters. Reason: an exit code or a commit line
    /// sits in the first lines of a result.
    public static let maxResultCharacters = 2_048

    /// Where the last turn stands.
    public enum Phase: Sendable, Equatable {
        /// No prompt yet.
        case none
        /// A turn runs.
        case open
        /// The last turn ended.
        case ended
    }

    private struct OpenTool: Sendable {
        var id: String
        var name: String
        var family: ToolFamily
        var phrase: String
        var atMs: Int64?
        var command: String?
        var isCheck: Bool
        var commit: String?
        var paths: [String]
        var plan: PlanChange?
    }

    /// The working directory. Paths inside it show relative to it.
    public var cwd: String?
    /// Where the last turn stands.
    public private(set) var phase: Phase = .none
    /// The time of the last event with a time.
    public private(set) var lastEventMs: Int64?

    private var goal: String?
    private var request: String?
    private var update: String?
    private var counts = AgentProgress.Counts()
    private var countsKnown = false
    private var files: [String] = []
    private var edited: Set<String> = []
    private var check: AgentProgress.Check?
    private var contextTokens: Int64?
    private var contextModel: String?
    private var statedLimit: Int64?
    private var milestones: [AgentProgress.Milestone] = []
    private var open: [OpenTool] = []
    private var plan: [PlanRules.Item] = []
    private var planTotal: Int?
    private var planSource: String?
    private var lastActivityMs: Int64?
    private var approval: (tool: String?, atMs: Int64?)?

    /// Creates an empty tracker.
    public init(cwd: String? = nil) {
        self.cwd = cwd
    }

    // MARK: - Input

    /// Takes the next event.
    public mutating func apply(_ stamped: StampedProgressEvent) {
        apply(stamped.event, atMs: stamped.atMs)
    }

    /// Takes the next event with its time.
    public mutating func apply(_ event: ProgressEvent, atMs: Int64?) {
        if let atMs, TextRules.plausibleTimeMs.contains(atMs) {
            lastEventMs = max(lastEventMs ?? atMs, atMs)
        }
        let at = atMs.flatMap { TextRules.plausibleTimeMs.contains($0) ? $0 : nil }
        switch event {
        case .prompt(let raw):
            let text = ProgressText.prompt(raw)
            guard !text.isEmpty else { return }
            if goal == nil { goal = text }
            request = text
            countsKnown = true
            counts.turns += 1
            phase = .open
            open = []
            approval = nil
            lastActivityMs = at
            milestone(.prompt, at, text)
        case .assistantText(let raw):
            let text = ProgressText.update(raw)
            if !text.isEmpty { update = text }
            if phase == .none { phase = .open }
            lastActivityMs = at
        case .thinking:
            if phase != .open { phase = .open }
            lastActivityMs = at
        case .toolCall(let id, let name, let input):
            call(id: id, name: name, input: input, at: at)
        case .toolResult(let id, let isError, let exitCode, let text):
            result(id: id, isError: isError, exitCode: exitCode, text: text, at: at)
        case .context(let tokens, let model):
            contextTokens = max(0, tokens)
            if let model, !model.isEmpty { contextModel = model }
        case .contextLimit(let limit):
            if limit > 0 { statedLimit = limit }
        case .turnEnded:
            phase = .ended
            open = []
            approval = nil
            lastActivityMs = at
        case .apiError(let reason):
            countsKnown = true
            counts.errors += 1
            phase = .ended
            open = []
            let detail = reason.map { ProgressText.oneLine($0) }.flatMap { $0.isEmpty ? nil : $0 }
            milestone(.error, at, detail.map { "Model request failed: " + $0 } ?? "Model request failed")
        case .planSnapshot(let items, let total, let source):
            let old = plan
            plan = Array(items.prefix(Self.maxPlanItems)).map { PlanRules.Item(text: $0.text, status: $0.status) }
            planTotal = total
            planSource = source
            noteDone(old: old, at: at)
        }
    }

    /// Records that the agent waits for the approval of one tool call. The step shows it until the next event
    /// of the turn. A repeat of the same wait adds no second milestone.
    public mutating func noteApproval(tool: String?, atMs: Int64?) {
        if let approval, approval.tool == tool { return }
        approval = (tool, atMs)
        milestone(.approval, atMs, ProgressText.approvalPhrase(tool: tool))
    }

    /// `true` while the agent waits for the approval of a tool call. The next event of the turn clears it.
    public var awaitingApproval: Bool { approval != nil }

    /// Clears the approval wait, for example when the source says the agent works again.
    public mutating func clearApproval() {
        approval = nil
    }

    private mutating func call(id: String, name: String, input: JSONValue?, at: Int64?) {
        countsKnown = true
        counts.toolCalls += 1
        if phase != .open { phase = .open }
        approval = nil
        lastActivityMs = at
        let family = ProgressText.family(ofTool: name)
        var tool = OpenTool(
            id: id, name: name, family: family, phrase: ProgressText.stepPhrase(tool: name, input: input, cwd: cwd),
            atMs: at, command: nil, isCheck: false, commit: nil, paths: [], plan: nil)
        switch family {
        case .shell:
            counts.commands += 1
            if let command = ProgressText.command(in: input) {
                tool.command = command
                tool.isCheck = CheckRules.isCheck(command)
                tool.commit = CheckRules.commitMessage(command)
                if tool.isCheck {
                    check = AgentProgress.Check(command: ProgressText.displayCommand(command), status: .running, atMs: at)
                }
            }
        case .edit, .write:
            if let path = ProgressText.filePath(in: input) {
                tool.paths = [path]
            } else if let patch = input?["input"]?.stringValue ?? input?["patch"]?.stringValue {
                tool.paths = ProgressText.patchTargets(patch)
            }
        case .plan:
            tool.plan = PlanRules.change(tool: name, input: input)
            if case .replace(let items, let merge)? = tool.plan {
                // A list in the call is the plan at once. The result only confirms it.
                applyReplace(items, merge: merge, source: Self.planSource(name), at: at)
                tool.plan = nil
            }
        default:
            break
        }
        open.removeAll { $0.id == id }
        open.append(tool)
        if open.count > Self.maxOpenTools { open.removeFirst(open.count - Self.maxOpenTools) }
    }

    private mutating func result(id: String, isError: Bool, exitCode: Int?, text: String?, at: Int64?) {
        lastActivityMs = at
        approval = nil
        if phase != .open { phase = .open }
        guard let index = open.firstIndex(where: { $0.id == id }) else {
            if isError {
                countsKnown = true
                counts.errors += 1
            }
            return
        }
        let tool = open.remove(at: index)
        let output = text.map { String($0.prefix(Self.maxResultCharacters)) }
        let failed = isError || (exitCode.map { $0 != 0 } ?? false)
        if failed {
            countsKnown = true
            counts.errors += 1
        }
        if tool.isCheck, let command = tool.command {
            check = AgentProgress.Check(
                command: ProgressText.displayCommand(command), status: failed ? .failed : .passed, atMs: at ?? tool.atMs,
                exitCode: exitCode ?? (failed ? nil : 0))
            milestone(failed ? .checkFailed : .checkPassed, at, ProgressText.displayCommand(command))
        } else if failed {
            milestone(.error, at, "Failed: " + tool.phrase)
        }
        if !failed, let message = tool.commit {
            let subject = output.flatMap(CheckRules.commitSubject(fromOutput:)) ?? (message.isEmpty ? nil : message)
            milestone(.commit, at, subject ?? "git commit")
        }
        if !failed {
            for path in tool.paths { noteEdited(path) }
        }
        if !failed, let change = tool.plan {
            applyTaskChange(change, result: output, at: at)
        }
    }

    // MARK: - Plan

    private static func planSource(_ tool: String) -> String {
        switch tool {
        case "TaskCreate", "TaskUpdate": return "task tool"
        case "update_plan": return "plan tool"
        default: return "todo tool"
        }
    }

    private mutating func applyReplace(_ items: [PlanRules.Item], merge: Bool, source: String, at: Int64?) {
        let old = plan
        if merge {
            for item in items {
                if let id = item.id, let index = plan.firstIndex(where: { $0.id == id }) {
                    plan[index] = item
                } else if plan.count < Self.maxPlanItems {
                    plan.append(item)
                }
            }
        } else {
            plan = Array(items.prefix(Self.maxPlanItems))
        }
        planTotal = nil
        planSource = source
        noteDone(old: old, at: at)
    }

    private mutating func applyTaskChange(_ change: PlanChange, result: String?, at: Int64?) {
        let old = plan
        switch change {
        case .create(let text):
            guard plan.count < Self.maxPlanItems else { return }
            let id = result.flatMap(PlanRules.createdTaskID(fromResult:)) ?? String(plan.count + 1)
            plan.removeAll { $0.id == id }
            plan.append(PlanRules.Item(id: id, text: text, status: .pending))
        case .update(let id, let text, let status, let remove):
            guard let index = plan.firstIndex(where: { $0.id == id }) else { return }
            if remove {
                plan.remove(at: index)
            } else {
                if let text { plan[index].text = text }
                if let status { plan[index].status = status }
            }
        case .replace:
            return
        }
        planTotal = nil
        planSource = "task tool"
        noteDone(old: old, at: at)
    }

    /// Adds a milestone for each item that is done now and was not done before.
    private mutating func noteDone(old: [PlanRules.Item], at: Int64?) {
        func key(_ item: PlanRules.Item) -> String { item.id ?? item.text }
        let doneBefore = Set(old.filter { $0.status == .done }.map(key))
        for item in plan where item.status == .done && !doneBefore.contains(key(item)) {
            milestone(.planItemDone, at, item.text)
        }
    }

    // MARK: - Files and milestones

    private mutating func noteEdited(_ path: String) {
        let shown = ProgressText.displayPath(path, cwd: cwd)
        guard !shown.isEmpty else { return }
        if !edited.contains(path) && edited.count < Self.maxEditedPaths {
            edited.insert(path)
            countsKnown = true
            counts.filesEdited += 1
        }
        files.removeAll { $0 == shown }
        files.insert(shown, at: 0)
        if files.count > AgentProgress.Limits.files { files.removeLast(files.count - AgentProgress.Limits.files) }
    }

    private mutating func milestone(_ kind: MilestoneKind, _ at: Int64?, _ text: String) {
        let line = ProgressText.cut(ProgressText.oneLine(text), maxCharacters: AgentProgress.Limits.lineCharacters)
        milestones.append(AgentProgress.Milestone(kind: kind, atMs: at, text: line))
        if milestones.count > AgentProgress.Limits.milestones {
            milestones.removeFirst(milestones.count - AgentProgress.Limits.milestones)
        }
    }

    // MARK: - Output

    /// The step that runs now: an approval wait, the open tool calls, or "Thinking" in an open turn.
    /// `nil` when the turn ended or no turn started.
    public var step: AgentProgress.Step? {
        if let approval {
            return AgentProgress.Step(text: ProgressText.approvalPhrase(tool: approval.tool), sinceMs: approval.atMs)
        }
        guard phase == .open else { return nil }
        if let newest = open.last {
            // The newest calls of one family form a group, for example 4 parallel reads.
            let start = open.lastIndex { $0.family != newest.family }.map { $0 + 1 } ?? 0
            let group = open[start...]
            let text: String
            if group.count > 1 {
                text = ProgressText.stepPhrase(tools: group.map { (name: $0.name, input: JSONValue?.none) }, cwd: cwd) ?? newest.phrase
            } else {
                text = newest.phrase
            }
            return AgentProgress.Step(text: text, sinceMs: group.first?.atMs ?? newest.atMs)
        }
        return AgentProgress.Step(text: ProgressText.thinkingPhrase, sinceMs: lastActivityMs)
    }

    /// The tool calls with no result, oldest first: the name and the step phrase.
    public var openTools: [(name: String, phrase: String)] {
        open.map { ($0.name, $0.phrase) }
    }

    /// The progress now. A session with no event gives an empty value.
    public var progress: AgentProgress {
        var result = AgentProgress()
        result.goal = goal
        result.request = request
        result.update = update
        if !plan.isEmpty || planSource != nil {
            let items = plan.prefix(AgentProgress.Limits.planItems).map { AgentProgress.PlanItem(text: $0.text, status: $0.status) }
            let done = plan.filter { $0.status == .done }.count
            result.plan = AgentProgress.Plan(
                items: Array(items), done: done, total: max(planTotal ?? plan.count, plan.count), source: planSource)
        }
        result.step = step
        if countsKnown { result.counts = counts }
        if !files.isEmpty { result.files = files }
        result.check = check
        if let tokens = contextTokens {
            let limit = statedLimit ?? ContextLimits.limit(model: contextModel, tokens: tokens)
            result.context = AgentProgress.ContextUse(tokens: tokens, limit: limit)
        }
        if !milestones.isEmpty { result.milestones = milestones }
        return result.bounded()
    }
}

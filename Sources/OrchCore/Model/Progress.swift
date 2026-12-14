// The progress of one agent session: where the work is, what step runs now, how much of the plan is done.
// The daemon fills it from the store of each harness. The app shows it. Each field is optional:
// a harness fills only what its source gives.
// Each time is an integer of milliseconds since the Unix epoch, and its key ends in `_ms`.

/// The context-window utilization tier of an agent session.
public enum ContextPressure: String, Codable, Sendable, Equatable, CaseIterable {
    case normal
    case high
    case critical
}

/// The progress of one agent session.
///
/// Guarantees:
/// - Each field is optional. `nil` means "the source does not give it", never "zero".
/// - Each list and each text has a fixed limit (`Limits`). A decoded value is cut to the limits,
///   so the data of a peer can never grow a list or a text past them.
public struct AgentProgress: Codable, Sendable, Equatable {
    /// The size limits of the fields.
    public enum Limits {
        /// The longest `goal` and `request`, in characters (grapheme clusters).
        public static let promptCharacters = 200
        /// The longest `update`, in characters.
        public static let updateCharacters = 160
        /// The longest text of a step, a plan item, a check command or a milestone, in characters.
        public static let lineCharacters = 200
        /// The most plan items. Reason: a plan with more items does not fit a card, and `done` / `total` stay exact.
        public static let planItems = 50
        /// The most paths in `files`.
        public static let files = 10
        /// The most milestones.
        public static let milestones = 20
        /// The longest path in `files`, in characters. Reason: `PATH_MAX` of macOS is 1,024 bytes.
        public static let pathCharacters = 1_024
        /// The longest short name: a plan source, a tool name.
        public static let nameCharacters = 64
    }

    /// The task of the session: the first prompt of the user, as plain text.
    public var goal: String?
    /// The latest prompt of the user, as plain text.
    public var request: String?
    /// The plan of the agent.
    public var plan: Plan?
    /// The step that runs now.
    public var step: Step?
    /// The latest text of the agent: plain text, the first sentence.
    public var update: String?
    /// The counts of the session.
    public var counts: Counts?
    /// The last edited paths, newest first, relative to the working directory when they are inside it.
    public var files: [String]?
    /// The last build or test command.
    public var check: Check?
    /// The tokens in the context now, and the limit of the model.
    public var context: ContextUse?
    /// The newest events, oldest first.
    public var milestones: [Milestone]?

    /// Creates the value. Each field has the default "not known".
    public init(
        goal: String? = nil, request: String? = nil, plan: Plan? = nil, step: Step? = nil, update: String? = nil,
        counts: Counts? = nil, files: [String]? = nil, check: Check? = nil, context: ContextUse? = nil,
        milestones: [Milestone]? = nil
    ) {
        self.goal = goal
        self.request = request
        self.plan = plan
        self.step = step
        self.update = update
        self.counts = counts
        self.files = files
        self.check = check
        self.context = context
        self.milestones = milestones
    }

    /// `true` when no field is known.
    public var isEmpty: Bool {
        self == AgentProgress()
    }

    /// The plan of the agent: a todo list, a task list or a board.
    public struct Plan: Codable, Sendable, Equatable {
        /// The items, in the order of the source. At most `Limits.planItems`.
        public var items: [PlanItem]
        /// The count of done items in the whole plan. It can count items past the limit of `items`.
        public var done: Int
        /// The count of items in the whole plan.
        public var total: Int
        /// Where the plan comes from, for example `todo tool` or `kanban`.
        public var source: String?

        /// Creates the value. `done` and `total` default to the counts of `items`.
        public init(items: [PlanItem], done: Int? = nil, total: Int? = nil, source: String? = nil) {
            self.items = items
            self.done = done ?? items.filter { $0.status == .done }.count
            self.total = total ?? items.count
            self.source = source
        }

        /// The item that runs now: the first `active` item.
        public var activeItem: PlanItem? {
            items.first { $0.status == .active }
        }
    }

    /// One item of a plan.
    public struct PlanItem: Codable, Sendable, Equatable {
        /// The text of the item, as one line.
        public var text: String
        /// The status of the item.
        public var status: PlanItemStatus

        /// Creates the value.
        public init(text: String, status: PlanItemStatus) {
            self.text = text
            self.status = status
        }
    }

    /// The step that runs now, in plain words, for example "Editing Sources/App/Login.swift".
    public struct Step: Codable, Sendable, Equatable {
        /// The step in plain words.
        public var text: String
        /// The time at which the step started.
        public var sinceMs: Int64?

        /// Creates the value.
        public init(text: String, sinceMs: Int64? = nil) {
            self.text = text
            self.sinceMs = sinceMs
        }

        enum CodingKeys: String, CodingKey {
            case text
            case sinceMs = "since_ms"
        }
    }

    /// The counts of a session.
    public struct Counts: Codable, Sendable, Equatable {
        /// The prompts of the user.
        public var turns: Int
        /// The tool calls of the agent.
        public var toolCalls: Int
        /// The distinct files that the agent edited.
        public var filesEdited: Int
        /// The shell commands that the agent ran.
        public var commands: Int
        /// The failed tool calls and the errors of the model API.
        public var errors: Int

        /// Creates the value.
        public init(turns: Int = 0, toolCalls: Int = 0, filesEdited: Int = 0, commands: Int = 0, errors: Int = 0) {
            self.turns = turns
            self.toolCalls = toolCalls
            self.filesEdited = filesEdited
            self.commands = commands
            self.errors = errors
        }

        enum CodingKeys: String, CodingKey {
            case turns
            case toolCalls = "tool_calls"
            case filesEdited = "files_edited"
            case commands
            case errors
        }
    }

    /// The last build or test command.
    public struct Check: Codable, Sendable, Equatable {
        /// The command, as one line.
        public var command: String
        /// Whether it runs, passed or failed.
        public var status: CheckStatus
        /// The time of the start, or of the result when the command ended.
        public var atMs: Int64?
        /// The exit code, when the source gives it.
        public var exitCode: Int?

        /// Creates the value.
        public init(command: String, status: CheckStatus, atMs: Int64? = nil, exitCode: Int? = nil) {
            self.command = command
            self.status = status
            self.atMs = atMs
            self.exitCode = exitCode
        }

        enum CodingKeys: String, CodingKey {
            case command
            case status
            case atMs = "at_ms"
            case exitCode = "exit_code"
        }
    }

    /// The tokens in the context now. Never a lifetime total with cache reads.
    public struct ContextUse: Codable, Sendable, Equatable {
        public static let highThreshold: Double = 0.80
        public static let criticalThreshold: Double = 0.90

        public var pressure: ContextPressure? {
            guard let fraction else { return nil }
            if fraction >= Self.criticalThreshold { return .critical }
            if fraction >= Self.highThreshold { return .high }
            return .normal
        }

        /// The tokens in the context of the last model request.
        public var tokens: Int64
        /// The context window of the model, when it is known.
        public var limit: Int64?

        /// Creates the value.
        public init(tokens: Int64, limit: Int64? = nil) {
            self.tokens = tokens
            self.limit = limit
        }

        /// The share of the window in use, from 0 to 1, or `nil` when the limit is not known.
        public var fraction: Double? {
            guard let limit, limit > 0 else { return nil }
            return min(1, max(0, Double(tokens) / Double(limit)))
        }
    }

    /// One event of the session.
    public struct Milestone: Codable, Sendable, Equatable {
        /// What happened.
        public var kind: MilestoneKind
        /// When it happened.
        public var atMs: Int64?
        /// One line of text.
        public var text: String

        /// Creates the value.
        public init(kind: MilestoneKind, atMs: Int64? = nil, text: String) {
            self.kind = kind
            self.atMs = atMs
            self.text = text
        }

        enum CodingKeys: String, CodingKey {
            case kind
            case atMs = "at_ms"
            case text
        }
    }

    /// The value with each list and each text cut to `Limits`, and each count at 0 or more.
    public func bounded() -> AgentProgress {
        func line(_ text: String, _ max: Int) -> String { ProgressText.cut(text, maxCharacters: max) }
        var result = self
        result.goal = goal.map { line($0, Limits.promptCharacters) }
        result.request = request.map { line($0, Limits.promptCharacters) }
        result.update = update.map { line($0, Limits.updateCharacters) }
        if var plan {
            plan.items = plan.items.prefix(Limits.planItems).map { PlanItem(text: line($0.text, Limits.lineCharacters), status: $0.status) }
            plan.total = max(plan.total, plan.items.count)
            plan.done = min(max(0, plan.done), plan.total)
            plan.source = plan.source.map { line($0, Limits.nameCharacters) }
            result.plan = plan
        }
        result.step = step.map { Step(text: line($0.text, Limits.lineCharacters), sinceMs: $0.sinceMs) }
        if var counts {
            counts.turns = max(0, counts.turns)
            counts.toolCalls = max(0, counts.toolCalls)
            counts.filesEdited = max(0, counts.filesEdited)
            counts.commands = max(0, counts.commands)
            counts.errors = max(0, counts.errors)
            result.counts = counts
        }
        result.files = files.map { Array($0.prefix(Limits.files)).map { line($0, Limits.pathCharacters) } }
        result.check = check.map { Check(command: line($0.command, Limits.lineCharacters), status: $0.status, atMs: $0.atMs, exitCode: $0.exitCode) }
        if let context { result.context = ContextUse(tokens: max(0, context.tokens), limit: context.limit.map { max(0, $0) }) }
        result.milestones = milestones.map { list in
            Array(list.suffix(Limits.milestones)).map { Milestone(kind: $0.kind, atMs: $0.atMs, text: line($0.text, Limits.lineCharacters)) }
        }
        return result
    }

    // MARK: - Coding

    enum CodingKeys: String, CodingKey {
        case goal, request, plan, step, update, counts, files, check, context, milestones
    }

    /// Decodes the value and cuts it to `Limits`.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            goal: try c.decodeIfPresent(String.self, forKey: .goal), request: try c.decodeIfPresent(String.self, forKey: .request),
            plan: try c.decodeIfPresent(Plan.self, forKey: .plan), step: try c.decodeIfPresent(Step.self, forKey: .step),
            update: try c.decodeIfPresent(String.self, forKey: .update), counts: try c.decodeIfPresent(Counts.self, forKey: .counts),
            files: try c.decodeIfPresent([String].self, forKey: .files), check: try c.decodeIfPresent(Check.self, forKey: .check),
            context: try c.decodeIfPresent(ContextUse.self, forKey: .context),
            milestones: try c.decodeIfPresent([Milestone].self, forKey: .milestones))
        self = bounded()
    }

    /// Reads the value from the `progress` object of an `agent` entity, and cuts it to `Limits`.
    /// A field with a wrong type is an error, as in each other record.
    public init(json: JSONValue) throws(MessageError) {
        let r = try ObjectReader(type: EntityKind.agent, value: json)
        func path(_ key: String) -> String { "progress.\(key)" }
        let progress = ObjectReader(type: r.type, path: "progress", members: r.members)
        goal = try progress.optionalString("goal")
        request = try progress.optionalString("request")
        update = try progress.optionalString("update")
        if let p = try progress.optionalObject("plan") {
            var items: [PlanItem] = []
            for element in try p.optionalArray("items") ?? [] {
                guard case .object(let members) = element else { throw p.fail("items", "has an element that is not an object") }
                let item = ObjectReader(type: p.type, path: p.path + ".items", members: members)
                items.append(PlanItem(text: try item.string("text", default: ""), status: try item.optionalEnum("status") ?? .pending))
            }
            plan = Plan(
                items: items, done: try p.optionalInt("done").map { Int(clamping: $0) },
                total: try p.optionalInt("total").map { Int(clamping: $0) }, source: try p.optionalString("source"))
        } else {
            plan = nil
        }
        if let s = try progress.optionalObject("step") {
            step = Step(text: try s.string("text", default: ""), sinceMs: try s.optionalInt("since_ms"))
        } else {
            step = nil
        }
        if let c = try progress.optionalObject("counts") {
            func count(_ key: String) throws(MessageError) -> Int { Int(clamping: try c.optionalInt(key) ?? 0) }
            counts = Counts(
                turns: try count("turns"), toolCalls: try count("tool_calls"), filesEdited: try count("files_edited"),
                commands: try count("commands"), errors: try count("errors"))
        } else {
            counts = nil
        }
        files = try progress.optionalArray("files") == nil ? nil : try progress.strings("files")
        if let c = try progress.optionalObject("check") {
            check = Check(
                command: try c.string("command", default: ""), status: try c.optionalEnum("status") ?? .running,
                atMs: try c.optionalInt("at_ms"), exitCode: try c.optionalInt("exit_code").map { Int(clamping: $0) })
        } else {
            check = nil
        }
        if let c = try progress.optionalObject("context") {
            context = ContextUse(tokens: try c.optionalInt("tokens") ?? 0, limit: try c.optionalInt("limit"))
        } else {
            context = nil
        }
        if let list = try progress.optionalArray("milestones") {
            var result: [Milestone] = []
            for element in list.suffix(Limits.milestones) {
                guard case .object(let members) = element else {
                    throw progress.fail("milestones", "has an element that is not an object")
                }
                let m = ObjectReader(type: progress.type, path: path("milestones"), members: members)
                result.append(
                    Milestone(kind: try m.optionalEnum("kind") ?? .error, atMs: try m.optionalInt("at_ms"), text: try m.string("text", default: "")))
            }
            milestones = result
        } else {
            milestones = nil
        }
        self = bounded()
    }

    /// The `progress` object of an `agent` entity. A field with no value is left out.
    public var json: JSONValue {
        var w = ObjectWriter()
        w.set("goal", goal)
        w.set("request", request)
        if let plan {
            var p = ObjectWriter()
            p.set(
                "items",
                JSONValue.array(plan.items.map { .object(["text": .string($0.text), "status": .string($0.status.wireValue)]) }))
            p.set("done", plan.done)
            p.set("total", plan.total)
            p.set("source", plan.source)
            w.set("plan", p.json)
        }
        if let step {
            var s = ObjectWriter()
            s.set("text", step.text)
            s.set("since_ms", step.sinceMs)
            w.set("step", s.json)
        }
        w.set("update", update)
        if let counts {
            w.set(
                "counts",
                JSONValue.object([
                    "turns": .int(Int64(counts.turns)), "tool_calls": .int(Int64(counts.toolCalls)),
                    "files_edited": .int(Int64(counts.filesEdited)), "commands": .int(Int64(counts.commands)),
                    "errors": .int(Int64(counts.errors)),
                ]))
        }
        w.set("files", files)
        if let check {
            var c = ObjectWriter()
            c.set("command", check.command)
            c.set("status", check.status)
            c.set("at_ms", check.atMs)
            c.set("exit_code", check.exitCode)
            w.set("check", c.json)
        }
        if let context {
            var c = ObjectWriter()
            c.set("tokens", context.tokens)
            c.set("limit", context.limit)
            w.set("context", c.json)
        }
        if let milestones {
            w.set(
                "milestones",
                JSONValue.array(
                    milestones.map { m in
                        var o = ObjectWriter()
                        o.set("kind", m.kind)
                        o.set("at_ms", m.atMs)
                        o.set("text", m.text)
                        return o.json
                    }))
        }
        return w.json
    }
}

/// The status of one plan item.
public enum PlanItemStatus: WireEnum, Codable {
    /// Not started.
    case pending
    /// In progress.
    case active
    /// Finished.
    case done
    case unrecognized(String)

    public static let knownCases: [PlanItemStatus] = [.pending, .active, .done]
    public var wireValue: String {
        switch self {
        case .pending: return "pending"
        case .active: return "active"
        case .done: return "done"
        case .unrecognized(let text): return text
        }
    }

    public init(from decoder: any Decoder) throws { self.init(wireValue: try WireCoding.decode(decoder)) }
    public func encode(to encoder: any Encoder) throws { try WireCoding.encode(wireValue, encoder) }
}

/// The status of a build or test command.
public enum CheckStatus: WireEnum, Codable {
    /// The command runs.
    case running
    /// The command ended with success.
    case passed
    /// The command ended with a failure.
    case failed
    case unrecognized(String)

    public static let knownCases: [CheckStatus] = [.running, .passed, .failed]
    public var wireValue: String {
        switch self {
        case .running: return "running"
        case .passed: return "passed"
        case .failed: return "failed"
        case .unrecognized(let text): return text
        }
    }

    public init(from decoder: any Decoder) throws { self.init(wireValue: try WireCoding.decode(decoder)) }
    public func encode(to encoder: any Encoder) throws { try WireCoding.encode(wireValue, encoder) }
}

/// The kind of a milestone.
public enum MilestoneKind: WireEnum, Codable {
    /// The user sent a prompt.
    case prompt
    /// A plan item became done.
    case planItemDone
    /// The agent made a git commit.
    case commit
    /// A build or test command passed.
    case checkPassed
    /// A build or test command failed.
    case checkFailed
    /// A tool call or a model request failed.
    case error
    /// The agent waits for an approval.
    case approval
    case unrecognized(String)

    public static let knownCases: [MilestoneKind] = [.prompt, .planItemDone, .commit, .checkPassed, .checkFailed, .error, .approval]
    public var wireValue: String {
        switch self {
        case .prompt: return "prompt"
        case .planItemDone: return "plan_item_done"
        case .commit: return "commit"
        case .checkPassed: return "check_passed"
        case .checkFailed: return "check_failed"
        case .error: return "error"
        case .approval: return "approval"
        case .unrecognized(let text): return text
        }
    }

    public init(from decoder: any Decoder) throws { self.init(wireValue: try WireCoding.decode(decoder)) }
    public func encode(to encoder: any Encoder) throws { try WireCoding.encode(wireValue, encoder) }
}

/// The `Codable` form of a `WireEnum`: one string.
private enum WireCoding {
    static func decode(_ decoder: any Decoder) throws -> String {
        try decoder.singleValueContainer().decode(String.self)
    }

    static func encode(_ text: String, _ encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }
}

// MARK: - ProgressText

/// The family of a tool call, across harnesses. The step phrase and the progress rules use it.
public enum ToolFamily: String, Sendable, Equatable, CaseIterable {
    /// Reads a file.
    case read
    /// Changes part of a file.
    case edit
    /// Writes a whole file.
    case write
    /// Runs a shell command.
    case shell
    /// Searches files or lists a folder.
    case search
    /// Fetches a web page.
    case fetch
    /// Searches the web.
    case webSearch
    /// Changes the plan: a todo list or a task list.
    case plan
    /// Asks the user a question.
    case ask
    /// Starts a subagent.
    case subagent
    /// Each other tool.
    case other
}

/// Pure text rules for the progress of an agent. Both the daemon and the app use them.
///
/// Guarantees:
/// - Each function is pure and total: it never fails and never reads the clock or a file.
/// - Each result is one line with no control character, unless the doc comment says otherwise.
/// - `cut` never splits a grapheme cluster, so an emoji or a CJK character stays whole.
public enum ProgressText {
    /// The mark at the end of a cut text.
    public static let ellipsis = "\u{2026}"

    /// The longest command or argument inside a step phrase, in characters.
    /// Reason: a step phrase must fit one line of a card.
    public static let stepArgumentCharacters = 80

    // MARK: Cut and lines

    /// The text with at most `maxCharacters` grapheme clusters. A cut text ends with `ellipsis`,
    /// and the ellipsis counts in the limit. A limit below 1 gives "".
    public static func cut(_ text: String, maxCharacters: Int) -> String {
        guard maxCharacters > 0 else { return "" }
        guard text.count > maxCharacters else { return text }
        var head = String(text.prefix(maxCharacters - 1))
        while let last = head.last, last.isWhitespace { head.removeLast() }
        return head + ellipsis
    }

    /// One line: each run of white space and control characters becomes one space, and the ends are trimmed.
    public static func oneLine(_ text: String) -> String {
        var out = ""
        var pendingSpace = false
        for character in text {
            if character.isWhitespace || character.unicodeScalars.allSatisfy({ isControl($0) }) {
                pendingSpace = !out.isEmpty
                continue
            }
            if pendingSpace {
                out.append(" ")
                pendingSpace = false
            }
            out.append(character)
        }
        return out
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .unassigned: return true
        default: return false
        }
    }

    /// A prompt of the user as plain text on one line, cut to `AgentProgress.Limits.promptCharacters`.
    public static func prompt(_ markdown: String) -> String {
        cut(oneLine(plainText(markdown)), maxCharacters: AgentProgress.Limits.promptCharacters)
    }

    /// The first sentence of a text of the agent, as plain text, cut to `AgentProgress.Limits.updateCharacters`.
    /// A heading alone is skipped when a paragraph follows it.
    public static func update(_ markdown: String) -> String {
        let blocks = markdownBlocks(markdown)
        let body = blocks.first { !$0.isHeading } ?? blocks.first
        guard let body else { return "" }
        return cut(firstSentence(body.text), maxCharacters: AgentProgress.Limits.updateCharacters)
    }

    // MARK: Markdown

    /// Markdown as plain text: headings, emphasis, inline code, links, images, block quotes, list markers,
    /// rules and fences go away, and the words stay. Each block is one line, and the lines of a paragraph join.
    /// The result can hold `\n` between blocks. The text inside a code fence stays as it is, one line per line.
    public static func plainText(_ markdown: String) -> String {
        markdownBlocks(markdown).map(\.text).joined(separator: "\n")
    }

    private struct Block {
        var text: String
        var isHeading: Bool
    }

    private static func markdownBlocks(_ markdown: String) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var fence: String?
        func flush() {
            let text = oneLine(paragraph.joined(separator: " "))
            if !text.isEmpty { blocks.append(Block(text: text, isHeading: false)) }
            paragraph = []
        }
        for rawLine in markdown.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }) {
            let line = String(rawLine)
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            if let open = fence {
                if trimmed.hasPrefix(open) {
                    fence = nil
                } else {
                    let code = oneLine(line)
                    if !code.isEmpty { blocks.append(Block(text: code, isHeading: false)) }
                }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                fence = String(trimmed.prefix(3))
                continue
            }
            if trimmed.isEmpty || isRule(trimmed) || isTableSeparator(trimmed) {
                flush()
                continue
            }
            var rest = Substring(trimmed)
            // Block quotes, then one list marker and one task box.
            while rest.hasPrefix(">") { rest = rest.dropFirst().drop { $0 == " " } }
            if let heading = headingText(rest) {
                flush()
                let text = oneLine(inlinePlain(heading))
                if !text.isEmpty { blocks.append(Block(text: text, isHeading: true)) }
                continue
            }
            var isItem = false
            if let item = listItemText(rest) {
                rest = item
                isItem = true
            }
            if rest.hasPrefix("[ ] ") || rest.hasPrefix("[x] ") || rest.hasPrefix("[X] ") { rest = rest.dropFirst(4) }
            if rest.hasPrefix("|") {
                // A table row is a block of its own.
                isItem = true
                rest = rest.dropFirst()
                if rest.hasSuffix("|") { rest = rest.dropLast() }
            }
            if isItem { flush() }
            paragraph.append(inlinePlain(rest))
            if isItem { flush() }
        }
        flush()
        return blocks
    }

    private static func isRule(_ line: Substring) -> Bool {
        let marks = line.filter { $0 != " " }
        guard marks.count >= 3, let first = marks.first, "-*_".contains(first) else { return false }
        return marks.allSatisfy { $0 == first }
    }

    private static func isTableSeparator(_ line: Substring) -> Bool {
        line.contains("-") && line.contains("|") && line.allSatisfy { "|-: ".contains($0) }
    }

    private static func headingText(_ line: Substring) -> Substring? {
        let hashes = line.prefix { $0 == "#" }
        guard (1...6).contains(hashes.count) else { return nil }
        let rest = line.dropFirst(hashes.count)
        guard rest.isEmpty || rest.first == " " else { return nil }
        var text = rest.drop { $0 == " " }
        while text.hasSuffix("#") { text = text.dropLast() }
        return text
    }

    private static func listItemText(_ line: Substring) -> Substring? {
        if let first = line.first, "-*+".contains(first), line.dropFirst().first == " " {
            return line.dropFirst(2).drop { $0 == " " }
        }
        let digits = line.prefix { $0.isASCII && $0.isNumber }
        guard (1...9).contains(digits.count) else { return nil }
        let rest = line.dropFirst(digits.count)
        guard let mark = rest.first, mark == "." || mark == ")", rest.dropFirst().first == " " else { return nil }
        return rest.dropFirst(2).drop { $0 == " " }
    }

    /// The inline rules: code spans, images, links, autolinks, emphasis, strike and escapes.
    private static func inlinePlain(_ text: Substring) -> String {
        let chars = Array(text)
        var out = ""
        var i = 0
        func isWord(_ c: Character?) -> Bool { c.map { $0.isLetter || $0.isNumber } ?? false }
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "\\":
                if i + 1 < chars.count, chars[i + 1].isPunctuation || chars[i + 1].isSymbol {
                    out.append(chars[i + 1])
                    i += 2
                    continue
                }
            case "`":
                var run = 0
                while i + run < chars.count, chars[i + run] == "`" { run += 1 }
                if let close = findRun(chars, of: "`", length: run, from: i + run) {
                    out += String(chars[(i + run)..<close]).trimmingSpaces()
                    i = close + run
                    continue
                }
                out += String(repeating: "`", count: run)
                i += run
                continue
            case "!":
                if i + 1 < chars.count, chars[i + 1] == "[", let (label, end) = linkAt(chars, i + 1) {
                    out += label
                    i = end
                    continue
                }
            case "[":
                if let (label, end) = linkAt(chars, i) {
                    out += label
                    i = end
                    continue
                }
            case "<":
                if let close = chars[(i + 1)...].firstIndex(of: ">") {
                    let inner = String(chars[(i + 1)..<close])
                    if inner.hasPrefix("http://") || inner.hasPrefix("https://") || inner.hasPrefix("mailto:") {
                        out += inner
                        i = close + 1
                        continue
                    }
                    let lower = inner.lowercased()
                    if lower == "br" || lower == "br/" || lower == "br /" {
                        out += " "
                        i = close + 1
                        continue
                    }
                }
            case "*", "_", "~":
                var run = 0
                while i + run < chars.count, chars[i + run] == c { run += 1 }
                let before = i > 0 ? chars[i - 1] : nil
                let after = i + run < chars.count ? chars[i + run] : nil
                // `_` inside a word (snake_case, __init__) is not emphasis. `~` needs two marks.
                let opens = after.map { !$0.isWhitespace } ?? false
                let wordBound = c != "_" || !isWord(before)
                let validRun = c == "~" ? run == 2 : run <= 3
                if opens && wordBound && validRun, let close = findRun(chars, of: c, length: run, from: i + run),
                    close > i + run, !chars[close - 1].isWhitespace,
                    c != "_" || !isWord(close + run < chars.count ? chars[close + run] : nil)
                {
                    out += inlinePlain(Substring(String(chars[(i + run)..<close])))
                    i = close + run
                    continue
                }
                out += String(repeating: c, count: run)
                i += run
                continue
            default:
                break
            }
            out.append(c)
            i += 1
        }
        return out
    }

    /// The index of the next run of exactly `length` marks, from `start`.
    private static func findRun(_ chars: [Character], of mark: Character, length: Int, from start: Int) -> Int? {
        var j = start
        while j < chars.count {
            if chars[j] == mark {
                var run = 0
                while j + run < chars.count, chars[j + run] == mark { run += 1 }
                if run == length { return j }
                j += run
            } else {
                j += 1
            }
        }
        return nil
    }

    /// A link `[label](target)` or `[label][ref]` at `start`: the label as plain text and the index after the link.
    private static func linkAt(_ chars: [Character], _ start: Int) -> (String, Int)? {
        var depth = 0
        var j = start
        while j < chars.count {
            if chars[j] == "[" { depth += 1 }
            if chars[j] == "]" {
                depth -= 1
                if depth == 0 { break }
            }
            j += 1
        }
        guard j < chars.count, j + 1 < chars.count else { return nil }
        let label = inlinePlain(Substring(String(chars[(start + 1)..<j])))
        let open = chars[j + 1]
        guard open == "(" || open == "[" else { return nil }
        let closeMark: Character = open == "(" ? ")" : "]"
        guard let close = chars[(j + 2)...].firstIndex(of: closeMark) else { return nil }
        return (label, close + 1)
    }

    // MARK: Sentences

    /// The words that end with a dot but do not end a sentence.
    static let abbreviations: Set<String> = ["e.g", "i.e", "etc", "vs", "cf", "mr", "mrs", "ms", "dr", "approx", "no", "fig"]

    /// The first sentence of a plain text, as one line. A sentence ends at `.`, `!` or `?` before a space,
    /// at a CJK full stop, or at a line break. A dot inside a word (`Login.swift`, `2.5`) does not end it.
    public static func firstSentence(_ text: String) -> String {
        let line = text.split(omittingEmptySubsequences: true, whereSeparator: { $0.isNewline })
            .first { !oneLine(String($0)).isEmpty }
        guard let line else { return "" }
        let chars = Array(oneLine(String(line)))
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "\u{3002}" || c == "\u{FF01}" || c == "\u{FF1F}" {
                return String(chars[...i])
            }
            if c == "." || c == "!" || c == "?" {
                var end = i
                while end + 1 < chars.count, ".!?)\"'\u{201D}\u{2019}".contains(chars[end + 1]) { end += 1 }
                let atBreak = end + 1 >= chars.count || chars[end + 1] == " "
                if atBreak && !(c == "." && endsWithAbbreviation(chars, before: i)) {
                    return String(chars[...end])
                }
                i = end + 1
                continue
            }
            i += 1
        }
        return String(chars)
    }

    private static func endsWithAbbreviation(_ chars: [Character], before index: Int) -> Bool {
        var start = index
        while start > 0, chars[start - 1] != " " { start -= 1 }
        let word = String(chars[start..<index]).lowercased().trimmingCharacters(in: "(\"'")
        if abbreviations.contains(word) { return true }
        // One letter with a dot, as in "A. Smith", is an initial.
        return word.count == 1 && (word.first?.isLetter ?? false)
    }

    // MARK: Tools and steps

    /// The family of a tool, from its name in any harness: Claude Code, omp and pi, Hermes, Codex, Gemini CLI,
    /// Grok CLI and Antigravity CLI. An MCP tool (`mcp__server__tool`) is `other`.
    public static func family(ofTool name: String) -> ToolFamily {
        if name.hasPrefix("mcp__") { return .other }
        let key = String(name.lowercased().unicodeScalars.filter { CharacterSet.alnum($0) })
        return toolFamilies[key] ?? .other
    }

    /// The tool names of each family, lower case with no `_`, `-` or space.
    static let toolFamilies: [String: ToolFamily] = {
        let table: [ToolFamily: [String]] = [
            .read: ["read", "readfile", "view", "viewfile", "cat", "readmanyfiles", "readfiles", "notebookread", "openfile"],
            .edit: [
                "edit", "multiedit", "editfile", "replace", "patch", "applypatch", "strreplace", "strreplaceeditor",
                "strreplacebasededittool", "notebookedit", "searchreplace", "editnotebook", "replaceinfile", "editcode",
            ],
            .write: ["write", "writefile", "create", "createfile", "writetofile", "newfile"],
            .shell: [
                "bash", "shell", "runshellcommand", "terminal", "execcommand", "exec", "localshell", "runcommand",
                "command", "runterminalcommand", "executecommand", "runinterminal",
            ],
            .search: [
                "grep", "glob", "find", "ls", "listdirectory", "listdir", "searchfiles", "searchfilecontent", "codesearch",
                "codebasesearch", "filesearch", "listfiles", "grepsearch", "findfiles", "search",
            ],
            .fetch: ["webfetch", "fetch", "fetchurl", "readurl", "browse", "browsernavigate", "urlfetch"],
            .webSearch: ["websearch", "googlewebsearch", "searchweb", "webquery"],
            .plan: [
                "todowrite", "todo", "todos", "writetodos", "updateplan", "taskcreate", "taskupdate", "todoread", "plan", "updatetodos", "todolist", "updatesteps",
            ],
            .ask: ["askuserquestion", "askuser", "ask", "question", "clarify", "requestuserinput"],
            .subagent: ["task", "agent", "delegatetask", "spawnagent", "subagent", "dispatchagent", "runsubagent", "spawnsubagent", "invokeagent"],
        ]
        var result: [String: ToolFamily] = [:]
        for (family, names) in table {
            for name in names { result[name] = family }
        }
        return result
    }()

    /// The keys of a tool input that hold a file path, in order.
    public static let pathKeys = [
        "file_path", "filePath", "path", "absolute_path", "absolutePath", "target_file", "targetFile", "notebook_path",
        "file", "filename", "Path", "AbsolutePath", "TargetFile",
    ]

    /// The file path of a tool input, or `nil`.
    public static func filePath(in input: JSONValue?) -> String? {
        guard case .object(let members)? = input else { return nil }
        for key in pathKeys {
            if case .string(let path)? = members[key], !path.isEmpty { return path }
        }
        return nil
    }

    /// The shell command of a tool input, as one line, or `nil`. An array of arguments joins with spaces.
    /// The wrapper `bash -lc "<script>"` of Codex gives the script.
    public static func command(in input: JSONValue?) -> String? {
        guard case .object(let members)? = input else { return nil }
        for key in ["command", "cmd", "script", "commandLine", "command_line", "CommandLine", "Command"] {
            switch members[key] {
            case .string(let text)?:
                let line = oneLine(text)
                if !line.isEmpty { return line }
            case .array(let parts)?:
                var words = parts.compactMap(\.stringValue)
                if words.count == 3, ["bash", "sh", "zsh", "/bin/bash", "/bin/sh", "/bin/zsh"].contains(words[0]),
                    words[1] == "-lc" || words[1] == "-c"
                {
                    words = [words[2]]
                }
                let line = oneLine(words.joined(separator: " "))
                if !line.isEmpty { return line }
            default:
                continue
            }
        }
        return nil
    }

    /// A path for a step: relative to `cwd` when it is inside it.
    public static func displayPath(_ path: String, cwd: String?) -> String {
        guard let cwd, !cwd.isEmpty else { return path }
        let base = cwd.hasSuffix("/") ? String(cwd.dropLast()) : cwd
        if path == base { return "." }
        if path.hasPrefix(base + "/") { return String(path.dropFirst(base.count + 1)) }
        return path
    }

    /// A command for a step: one line, with a leading `cd <folder> &&` removed, cut to `stepArgumentCharacters`.
    public static func displayCommand(_ command: String) -> String {
        var line = oneLine(command)
        if line.hasPrefix("cd "), let range = line.firstRange(of: " && ") {
            line = String(line[range.upperBound...])
        }
        return cut(line, maxCharacters: stepArgumentCharacters)
    }

    /// The step phrase of one tool call, for example "Editing Sources/App/Login.swift" or "Running ./scripts/test.sh".
    public static func stepPhrase(tool: String, input: JSONValue?, cwd: String?) -> String {
        let family = family(ofTool: tool)
        let path = filePath(in: input).map { cut(displayPath($0, cwd: cwd), maxCharacters: stepArgumentCharacters) }
        let members = input?.objectValue ?? [:]
        func text(_ keys: [String]) -> String? {
            for key in keys {
                if let value = members[key]?.stringValue {
                    let line = oneLine(value)
                    if !line.isEmpty { return cut(line, maxCharacters: stepArgumentCharacters) }
                }
            }
            return nil
        }
        switch family {
        case .read:
            if let path { return "Reading " + path }
            if let paths = members["paths"]?.arrayValue ?? members["file_paths"]?.arrayValue, !paths.isEmpty {
                return paths.count == 1 ? "Reading 1 file" : "Reading \(paths.count) files"
            }
            return "Reading a file"
        case .edit:
            if let path { return "Editing " + path }
            if let patch = members["input"]?.stringValue ?? members["patch"]?.stringValue, let target = patchTarget(patch) {
                return "Editing " + cut(displayPath(target, cwd: cwd), maxCharacters: stepArgumentCharacters)
            }
            return "Editing files"
        case .write:
            return path.map { "Writing " + $0 } ?? "Writing a file"
        case .shell:
            return command(in: input).map { "Running " + displayCommand($0) } ?? "Running a command"
        case .search:
            if let pattern = text(["pattern", "query", "regex", "glob", "name"]) { return "Searching for " + pattern }
            if let path { return "Listing " + path }
            return "Searching files"
        case .fetch:
            if let url = text(["url", "uri"]) { return "Fetching " + host(of: url) }
            return "Fetching a page"
        case .webSearch:
            return text(["query", "q", "search_term"]).map { "Searching the web for " + $0 } ?? "Searching the web"
        case .plan:
            return "Updating the plan"
        case .ask:
            return "Asking a question"
        case .subagent:
            return text(["description", "subject", "task", "goal", "prompt"]).map { "Running a subagent: " + $0 } ?? "Running a subagent"
        case .other:
            if tool == "ExitPlanMode" { return "Presenting a plan" }
            if tool.hasPrefix("mcp__") {
                let parts = tool.split(separator: "_", omittingEmptySubsequences: true)
                if parts.count >= 3 { return "Using " + parts[1] + " " + parts[2...].joined(separator: "_") }
            }
            let name = cut(oneLine(tool), maxCharacters: AgentProgress.Limits.nameCharacters)
            return name.isEmpty ? "Using a tool" : "Using " + name
        }
    }

    /// The step phrase of several open tool calls. Calls of one family give a count, for example "Reading 4 files".
    /// Calls of mixed families give the phrase of the newest call. The list is oldest first.
    public static func stepPhrase(tools: [(name: String, input: JSONValue?)], cwd: String?) -> String? {
        guard let newest = tools.last else { return nil }
        if tools.count > 1 {
            let families = Set(tools.map { family(ofTool: $0.name) })
            if families.count == 1, let family = families.first {
                let n = tools.count
                switch family {
                case .read: return "Reading \(n) files"
                case .edit: return "Editing \(n) files"
                case .write: return "Writing \(n) files"
                case .shell: return "Running \(n) commands"
                case .search: return "Running \(n) searches"
                case .fetch: return "Fetching \(n) pages"
                case .webSearch: return "Running \(n) web searches"
                case .subagent: return "Running \(n) subagents"
                case .plan, .ask, .other: break
                }
            }
        }
        return stepPhrase(tool: newest.name, input: newest.input, cwd: cwd)
    }

    /// The phrase of a tool call that waits for the approval of the user.
    public static func approvalPhrase(tool: String?) -> String {
        guard let tool, !oneLine(tool).isEmpty else { return "Waiting for approval" }
        return "Waiting for approval: " + cut(oneLine(tool), maxCharacters: AgentProgress.Limits.nameCharacters)
    }

    /// The step phrase while the model works with no open tool call.
    public static let thinkingPhrase = "Thinking"

    /// The first file of a patch in the `apply_patch` format of Codex: `*** Update File: <path>`.
    static func patchTarget(_ patch: String) -> String? {
        for marker in ["*** Update File: ", "*** Add File: ", "*** Delete File: ", "+++ b/", "+++ "] {
            if let range = patch.firstRange(of: marker) {
                let rest = patch[range.upperBound...]
                let path = rest.prefix { !$0.isNewline }.trimmingCharacters(in: " ")
                if !path.isEmpty { return path }
            }
        }
        return nil
    }

    /// Each file of a patch in the `apply_patch` format, in order, at most `limit`.
    public static func patchTargets(_ patch: String, limit: Int = 16) -> [String] {
        var result: [String] = []
        for line in patch.split(whereSeparator: { $0.isNewline }) {
            for marker in ["*** Update File: ", "*** Add File: ", "*** Delete File: "] where line.hasPrefix(marker) {
                let path = String(line.dropFirst(marker.count)).trimmingCharacters(in: " ")
                if !path.isEmpty && !result.contains(path) { result.append(path) }
            }
            if result.count >= limit { break }
        }
        return result
    }

    private static func host(of url: String) -> String {
        guard let range = url.firstRange(of: "://") else { return url }
        let rest = url[range.upperBound...]
        let host = rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        return host.isEmpty ? url : String(host)
    }
}

extension String {
    fileprivate func trimmingSpaces() -> String {
        trimmingCharacters(in: " ")
    }

    fileprivate func trimmingCharacters(in set: String) -> String {
        var view = Substring(self)
        while let first = view.first, set.contains(first) { view = view.dropFirst() }
        while let last = view.last, set.contains(last) { view = view.dropLast() }
        return String(view)
    }
}

extension Substring {
    fileprivate func trimmingCharacters(in set: String) -> String {
        String(self).trimmingCharacters(in: set)
    }
}

/// Character classes with no Foundation.
private enum CharacterSet {
    static func alnum(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isAlphabetic || scalar.properties.numericType != nil
    }
}

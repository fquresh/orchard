import OrchCore

// VERSION NOTE - internal surface of Claude Code.
// The transcript `~/.claude/projects/<slug>/<sessionId>.jsonl` is not a documented interface.
// Seen on Claude Code 2.1.341 and 2.1.345 (macOS, 2026-12-10):
// - One JSON object for each line. The key `type` selects the shape. 18 values of `type` exist.
//   The daemon reads `user`, `assistant`, `custom-title` and `agent-name`, and it ignores each other value.
// - An `assistant` line holds ONE content block (`thinking`, `text` or `tool_use`).
//   The lines of one API response share `message.id`, `requestId` and `message.usage`.
// - A `user` line holds a prompt (`message.content` is a string or `text` blocks) or `tool_result` blocks.
// - `isSidechain: true` marks a line of a subagent.
// - UNVERIFIED on this machine: `isApiErrorMessage`, `isMeta`, `isCompactSummary`, and the text of an interrupt marker.
//   The parser treats each of them as optional.

/// The token counts of one API response, from `message.usage`.
public struct ClaudeUsage: Sendable, Equatable {
    /// `input_tokens`.
    public var input: Int64
    /// `output_tokens`.
    public var output: Int64
    /// `cache_read_input_tokens`.
    public var cacheRead: Int64
    /// `cache_creation_input_tokens`.
    public var cacheCreation: Int64

    /// Creates the value.
    public init(input: Int64 = 0, output: Int64 = 0, cacheRead: Int64 = 0, cacheCreation: Int64 = 0) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheCreation = cacheCreation
    }
}

/// One content block of an assistant line.
public enum ClaudeBlock: Sendable, Equatable {
    /// Text for the user.
    case text(String)
    /// A thinking block. The daemon does not keep its text.
    case thinking
    /// A tool call with its main argument as one line.
    case toolUse(id: String, name: String, argument: String?)
}

/// The parts of an `assistant` line that the daemon reads.
public struct ClaudeAssistantLine: Sendable, Equatable {
    /// `message.id`. The lines of one API response share it.
    public var messageID: String?
    /// `requestId`.
    public var requestID: String?
    /// `uuid` of the line.
    public var uuid: String?
    /// `message.model`.
    public var model: String?
    /// The effort setting.
    public var effort: String?
    /// `message.stop_reason`.
    public var stopReason: String?
    /// `message.usage`.
    public var usage: ClaudeUsage?
    /// `true` when Claude Code wrote the line for an API error.
    public var isAPIError: Bool
    /// The content blocks.
    public var blocks: [ClaudeBlock]
}

/// One tool result of a `user` line.
public struct ClaudeToolResult: Sendable, Equatable {
    /// `tool_use_id`.
    public var callID: String
    /// `is_error`.
    public var isError: Bool

    /// Creates the value.
    public init(callID: String, isError: Bool) {
        self.callID = callID
        self.isError = isError
    }
}

/// One transcript line, reduced to the parts that the daemon reads.
public struct ClaudeTranscriptEntry: Sendable, Equatable {
    /// The shape of a line.
    public enum Body: Sendable, Equatable {
        /// A prompt of the user. It starts a turn.
        case userPrompt(String)
        /// The marker that Claude Code writes when the user interrupts a turn.
        case interrupt
        /// Results of tool calls.
        case toolResults([ClaudeToolResult])
        /// A part of an API response.
        case assistant(ClaudeAssistantLine)
        /// A title of the session. `custom` is `true` for a title that the user set.
        case title(String, custom: Bool)
        /// Each other line.
        case other
    }

    /// `timestamp` in milliseconds since the Unix epoch.
    public var timestampMs: Int64?
    /// `true` for a line of a subagent.
    public var isSidechain: Bool
    /// `gitBranch`.
    public var gitBranch: String?
    /// `version` of Claude Code.
    public var version: String?
    /// The shape.
    public var body: Body
    /// The progress facts of the line, in order: the prompt, texts, thinking, tool calls and tool results.
    /// The turn end, the API error and the context size come from `ClaudeTranscriptState`, which knows the turn.
    public var progress: [ProgressEvent] = []
}

/// The one parser of a Claude Code transcript line.
public enum ClaudeTranscriptParser {
    /// The start of the text that Claude Code writes as a `user` line when the user interrupts a turn.
    static let interruptPrefix = "[Request interrupted by user"

    /// The starts of `user` lines that Claude Code writes itself. Such a line is not a prompt of the user.
    static let syntheticPrefixes = [
        "<command-name>", "<command-message>", "<local-command-", "<bash-input>", "<bash-stdout>", "<bash-stderr>",
        "<system-reminder>", "<task-notification>", "<user-prompt-submit-hook>",
    ]

    /// The largest token count of one response that the daemon accepts. A larger value is a parse fault.
    static let maxTokens: Int64 = 1_000_000_000

    /// The keys of a tool input that can be the main argument, in order. The first key with a string value wins.
    static let argumentKeys = [
        "command", "file_path", "notebook_path", "path", "pattern", "query", "url", "description", "skill", "subject", "prompt",
        "name",
    ]

    /// Reduces one parsed line. A line of an unknown shape gives `.other`. The call never fails.
    public static func parse(_ value: JSONValue) -> ClaudeTranscriptEntry {
        var entry = ClaudeTranscriptEntry(timestampMs: nil, isSidechain: false, gitBranch: nil, version: nil, body: .other, progress: [])
        guard let line = UntrustedObject(value), case .string(let type)? = line.members["type"] else { return entry }
        if case .string(let text)? = line.members["timestamp"] { entry.timestampMs = CivilTime.parseISO8601(text) }
        entry.isSidechain = line.bool("isSidechain") ?? false
        entry.gitBranch = line.text("gitBranch", maxLength: 200)
        entry.version = line.text("version", maxLength: 40)

        switch type {
        case "user":
            if line.bool("isMeta") == true || line.bool("isCompactSummary") == true { return entry }
            guard let message = line.object("message") else { return entry }
            entry.body = userBody(message)
            entry.progress = userProgress(message, body: entry.body)
        case "assistant":
            guard let message = line.object("message") else { return entry }
            var blocks: [ClaudeBlock] = []
            for element in message.array("content") ?? [] {
                guard let block = UntrustedObject(element), case .string(let kind)? = block.members["type"] else { continue }
                switch kind {
                case "text":
                    if case .string(let text)? = block.members["text"], !text.isEmpty {
                        blocks.append(.text(cut(text)))
                        entry.progress.append(.assistantText(text))
                    }
                case "thinking", "redacted_thinking":
                    blocks.append(.thinking)
                    entry.progress.append(.thinking)
                case "tool_use":
                    guard let id = block.text("id", maxLength: 128), let name = block.text("name", maxLength: 128) else { continue }
                    blocks.append(.toolUse(id: id, name: name, argument: mainArgument(tool: name, input: block.object("input"))))
                    entry.progress.append(.toolCall(id: id, name: name, input: block.members["input"]))
                default:
                    continue
                }
            }
            entry.body = .assistant(
                ClaudeAssistantLine(
                    messageID: message.text("id", maxLength: 128), requestID: line.text("requestId", maxLength: 128),
                    uuid: line.text("uuid", maxLength: 128), model: message.text("model", maxLength: 100),
                    effort: line.text("effort", maxLength: 40), stopReason: message.text("stop_reason", maxLength: 40),
                    usage: usage(message.object("usage")), isAPIError: line.bool("isApiErrorMessage") ?? false, blocks: blocks))
        case "custom-title":
            if let title = line.text("customTitle", maxLength: ClaudeSessionFileParser.maxNameLength) {
                entry.body = .title(title, custom: true)
            }
        case "agent-name":
            if let title = line.text("agentName", maxLength: ClaudeSessionFileParser.maxNameLength) {
                entry.body = .title(title, custom: false)
            }
        default:
            break
        }
        return entry
    }

    private static func userBody(_ message: UntrustedObject) -> ClaudeTranscriptEntry.Body {
        if case .string(let text)? = message.members["content"] {
            return promptBody(text)
        }
        var results: [ClaudeToolResult] = []
        var prompt: String?
        for element in message.array("content") ?? [] {
            guard let block = UntrustedObject(element), case .string(let kind)? = block.members["type"] else { continue }
            if kind == "tool_result", let id = block.text("tool_use_id", maxLength: 128) {
                results.append(ClaudeToolResult(callID: id, isError: block.bool("is_error") ?? false))
            } else if kind == "text", prompt == nil, case .string(let text)? = block.members["text"] {
                prompt = text
            }
        }
        if !results.isEmpty { return .toolResults(results) }
        if let prompt { return promptBody(prompt) }
        return .other
    }

    /// The progress facts of a `user` line: the prompt with its full text, or each tool result with its exit code.
    private static func userProgress(_ message: UntrustedObject, body: ClaudeTranscriptEntry.Body) -> [ProgressEvent] {
        switch body {
        case .userPrompt:
            if case .string(let text)? = message.members["content"] { return [.prompt(text)] }
            for element in message.array("content") ?? [] {
                if let block = UntrustedObject(element), block.members["type"]?.stringValue == "text",
                    case .string(let text)? = block.members["text"]
                {
                    return [.prompt(text)]
                }
            }
            return []
        case .toolResults:
            var events: [ProgressEvent] = []
            for element in message.array("content") ?? [] {
                guard let block = UntrustedObject(element), block.members["type"]?.stringValue == "tool_result",
                    let id = block.text("tool_use_id", maxLength: 128)
                else { continue }
                let isError = block.bool("is_error") ?? false
                let text = resultText(block.members["content"])
                events.append(.toolResult(id: id, isError: isError, exitCode: isError ? text.flatMap(exitCode) : nil, text: text))
            }
            return events
        default:
            return []
        }
    }

    /// The text of a tool result: a string, or the text blocks joined.
    private static func resultText(_ value: JSONValue?) -> String? {
        switch value {
        case .string(let text)?:
            return text
        case .array(let blocks)?:
            let texts = blocks.compactMap { UntrustedObject($0)?.members["text"]?.stringValue }
            return texts.isEmpty ? nil : texts.joined(separator: "\n")
        default:
            return nil
        }
    }

    /// The exit code of a failed `Bash` result: Claude Code starts the text with `Exit code <n>`.
    static func exitCode(_ text: String) -> Int? {
        let prefix = "Exit code "
        guard text.hasPrefix(prefix) else { return nil }
        let digits = text.dropFirst(prefix.count).prefix { $0 == "-" || ($0.isASCII && $0.isNumber) }
        return Int(digits).flatMap { (-1_000...1_000).contains($0) ? $0 : nil }
    }

    private static func promptBody(_ text: String) -> ClaudeTranscriptEntry.Body {
        let trimmed = text.drop { $0.isWhitespace }
        if trimmed.isEmpty { return .other }
        if trimmed.hasPrefix(interruptPrefix) { return .interrupt }
        for prefix in syntheticPrefixes where trimmed.hasPrefix(prefix) { return .other }
        return .userPrompt(cut(String(trimmed)))
    }

    private static func cut(_ text: String) -> String {
        text.count <= TimelineEvent.maxTextLength ? text : String(text.prefix(TimelineEvent.maxTextLength))
    }

    private static func usage(_ object: UntrustedObject?) -> ClaudeUsage? {
        guard let object else { return nil }
        let range: ClosedRange<Int64> = 0...maxTokens
        let input = object.integer("input_tokens", in: range)
        let output = object.integer("output_tokens", in: range)
        let cacheRead = object.integer("cache_read_input_tokens", in: range)
        let cacheCreation = object.integer("cache_creation_input_tokens", in: range)
        if input == nil && output == nil && cacheRead == nil && cacheCreation == nil { return nil }
        return ClaudeUsage(input: input ?? 0, output: output ?? 0, cacheRead: cacheRead ?? 0, cacheCreation: cacheCreation ?? 0)
    }

    /// The main argument of a tool call as one line: the value of the first known key that holds a string.
    /// `AskUserQuestion` gives its first question.
    static func mainArgument(tool: String, input: UntrustedObject?) -> String? {
        guard let input else { return nil }
        if tool == "AskUserQuestion", let first = input.array("questions")?.first, let question = UntrustedObject(first),
            let text = question.text("question", maxLength: TimelineEvent.maxArgumentLength)
        {
            return text
        }
        for key in argumentKeys {
            if case .string(let raw)? = input.members[key] {
                let line = TextRules.firstLine(raw, maxLength: TimelineEvent.maxArgumentLength)
                if !line.isEmpty { return line }
            }
        }
        return nil
    }
}

/// A tool call with no result yet.
public struct ClaudeOpenTool: Sendable, Equatable {
    /// The `id` of the call.
    public var callID: String
    /// The tool name.
    public var name: String
    /// The main argument as one line.
    public var argument: String?
    /// The time of the call.
    public var sinceMs: Int64?

    /// Creates the value.
    public init(callID: String, name: String, argument: String? = nil, sinceMs: Int64? = nil) {
        self.callID = callID
        self.name = name
        self.argument = argument
        self.sinceMs = sinceMs
    }
}

/// What the daemon derived from the transcript of one session.
public struct ClaudeTranscriptSummary: Sendable, Equatable {
    /// Where the last turn of the main conversation stands.
    public enum Phase: Sendable, Equatable {
        /// The transcript shows no turn.
        case noTurn
        /// A turn is open: a prompt, a tool call or a tool result is the last entry.
        case open
        /// The last turn ended.
        case ended(atMs: Int64?, how: End)
    }

    /// How a turn ended.
    public enum End: Sendable, Equatable {
        /// The model ended the turn.
        case endTurn
        /// The user interrupted the turn.
        case interrupted
        /// An API error ended the turn.
        case apiError
    }

    /// The title that the user set, or else the name of the agent.
    public var title: String?
    /// The model of the last response.
    public var model: String?
    /// The effort setting of the last response.
    public var effort: String?
    /// The git branch of the last line that names one.
    public var gitBranch: String?
    /// The Claude Code version of the last line that names one.
    public var version: String?
    /// The token totals, or `nil` when the transcript holds no usage.
    public var tokens: TokenUsage?
    /// The time of the last prompt of the user.
    public var turnStartedMs: Int64?
    /// The time of the last entry of the main conversation.
    public var lastEventMs: Int64?
    /// The phase of the last turn.
    public var phase: Phase = .noTurn
    /// The tool calls with no result, oldest first.
    public var openTools: [ClaudeOpenTool] = []
    /// The first line of the last text of the agent.
    public var lastAssistantLine: String?

    /// Creates an empty summary.
    public init() {}
}

/// Folds the lines of one transcript into a summary and a bounded timeline.
///
/// Guarantees:
/// - The memory has a fixed limit: `timelineCapacity` events, `maxOpenTools` open calls and `maxSeenResponses` keys.
/// - A response counts once in the token totals, also when its lines repeat later in the file
///   (a resume or a fork writes old lines again). The key is `message.id` plus `requestId`.
public struct ClaudeTranscriptState {
    /// The count of events that stay for the backfill of a timeline stream.
    public static let timelineCapacity = 200
    /// The largest count of open tool calls. Older calls drop out. Reason: a damaged transcript must not grow the list.
    public static let maxOpenTools = 64
    /// The count of newest responses whose usage a later line can replace.
    /// Reason: the lines of one response follow each other, and parallel subagents interleave only a few responses.
    public static let recentResponses = 64
    /// The largest count of response keys for the double count guard. Each key takes 8 bytes.
    /// Above the limit the guard starts again with the newest responses.
    public static let maxSeenResponses = 65_536
    /// The longest activity line, in characters.
    public static let maxActivityLength = 120

    /// The summary of the lines so far.
    public private(set) var summary = ClaudeTranscriptSummary()
    /// The newest events, oldest first. `seq` grows by 1 from event to event.
    public private(set) var timeline: [TimelineEvent] = []
    /// The `seq` of the next event.
    public private(set) var nextSeq: Int64 = 1

    private var customTitle: String?
    private var agentName: String?
    private var totals = ClaudeUsage()
    private var contextTokens: Int64 = 0
    private var hasUsage = false
    private var recent: [(key: UInt64, usage: ClaudeUsage)] = []
    private var seen: Set<UInt64> = []
    private var tracker = ProgressTracker()

    /// Creates an empty state.
    public init() {}

    /// The progress of the main conversation. Subagent lines do not change it.
    public var progress: AgentProgress { tracker.progress }

    /// The working directory of the session. Paths inside it show relative to it.
    public var cwd: String? {
        get { tracker.cwd }
        set { tracker.cwd = newValue }
    }

    /// Records that the session waits for the approval of a tool call. See `ProgressTracker.noteApproval`.
    public mutating func noteApproval(tool: String?, atMs: Int64?) {
        tracker.noteApproval(tool: tool, atMs: atMs)
    }

    /// Clears an approval wait.
    public mutating func clearApproval() {
        tracker.clearApproval()
    }

    /// Takes the next line of the transcript.
    public mutating func apply(_ entry: ClaudeTranscriptEntry) {
        if let branch = entry.gitBranch { summary.gitBranch = branch }
        if let version = entry.version { summary.version = version }

        if entry.isSidechain {
            // A subagent line adds tokens. It does not change the turn of the main conversation.
            if case .assistant(let line) = entry.body, !line.isAPIError { count(line, isMain: false) }
            return
        }

        for event in entry.progress { tracker.apply(event, atMs: entry.timestampMs) }
        switch entry.body {
        case .other:
            return
        case .title(let title, let custom):
            if custom { customTitle = title } else { agentName = title }
            summary.title = customTitle ?? agentName
            return
        case .userPrompt(let text):
            summary.phase = .open
            summary.turnStartedMs = entry.timestampMs
            summary.openTools = []
            append(TimelineEvent(seq: 0, kind: .userPrompt, tsMs: entry.timestampMs, text: text))
        case .interrupt:
            summary.phase = .ended(atMs: entry.timestampMs, how: .interrupted)
            summary.openTools = []
            tracker.apply(.turnEnded, atMs: entry.timestampMs)
        case .toolResults(let results):
            for result in results {
                let index = summary.openTools.firstIndex { $0.callID == result.callID }
                let tool = index.map { summary.openTools.remove(at: $0) }
                append(
                    TimelineEvent(
                        seq: 0, kind: .toolResult, tsMs: entry.timestampMs, tool: tool?.name, callID: result.callID,
                        isError: result.isError))
            }
            summary.phase = .open
        case .assistant(let line):
            var calledTool = false
            for block in line.blocks {
                switch block {
                case .thinking:
                    continue
                case .text(let text):
                    let first = TextRules.firstLine(text, maxLength: Self.maxActivityLength)
                    if !first.isEmpty { summary.lastAssistantLine = first }
                    append(TimelineEvent(seq: 0, kind: .assistantText, tsMs: entry.timestampMs, text: text))
                case .toolUse(let id, let name, let argument):
                    calledTool = true
                    summary.openTools.removeAll { $0.callID == id }
                    summary.openTools.append(ClaudeOpenTool(callID: id, name: name, argument: argument, sinceMs: entry.timestampMs))
                    if summary.openTools.count > Self.maxOpenTools {
                        summary.openTools.removeFirst(summary.openTools.count - Self.maxOpenTools)
                    }
                    append(
                        TimelineEvent(seq: 0, kind: .toolCall, tsMs: entry.timestampMs, tool: name, argument: argument, callID: id))
                }
            }
            if line.isAPIError {
                summary.phase = .ended(atMs: entry.timestampMs, how: .apiError)
                summary.openTools = []
                tracker.apply(.apiError(nil), atMs: entry.timestampMs)
            } else {
                count(line, isMain: true)
                if let model = line.model, !model.hasPrefix("<") { summary.model = model }
                if let effort = line.effort { summary.effort = effort }
                let ends = line.stopReason == "end_turn" || line.stopReason == "stop_sequence" || line.stopReason == "refusal"
                if ends && !calledTool {
                    summary.phase = .ended(atMs: entry.timestampMs, how: .endTurn)
                    summary.openTools = []
                    tracker.apply(.turnEnded, atMs: entry.timestampMs)
                } else {
                    summary.phase = .open
                }
            }
        }
        if let time = entry.timestampMs { summary.lastEventMs = max(summary.lastEventMs ?? time, time) }
    }

    private mutating func append(_ event: TimelineEvent) {
        var event = event
        event.seq = nextSeq
        nextSeq += 1
        timeline.append(event)
        if timeline.count > Self.timelineCapacity { timeline.removeFirst(timeline.count - Self.timelineCapacity) }
    }

    private mutating func count(_ line: ClaudeAssistantLine, isMain: Bool) {
        guard let usage = line.usage else { return }
        // A line with no `message.id` uses its own `uuid`, so it counts once.
        guard let identity = line.messageID ?? line.uuid else { return }
        let key = Self.key(identity, line.requestID ?? "")
        if let index = recent.firstIndex(where: { $0.key == key }) {
            // A later line of the same response replaces the usage: the newest value is the complete one.
            let old = recent[index].usage
            totals.input += usage.input - old.input
            totals.output += usage.output - old.output
            totals.cacheRead += usage.cacheRead - old.cacheRead
            totals.cacheCreation += usage.cacheCreation - old.cacheCreation
            recent[index].usage = usage
        } else if seen.contains(key) {
            // An old response appears again: a resume or a fork wrote the line a second time.
            return
        } else {
            if seen.count >= Self.maxSeenResponses {
                seen = Set(recent.map(\.key))
            }
            seen.insert(key)
            recent.append((key, usage))
            if recent.count > Self.recentResponses { recent.removeFirst(recent.count - Self.recentResponses) }
            totals.input += usage.input
            totals.output += usage.output
            totals.cacheRead += usage.cacheRead
            totals.cacheCreation += usage.cacheCreation
        }
        hasUsage = true
        if isMain {
            // The context of the next request holds the whole prompt of this response and its output.
            contextTokens = usage.input + usage.cacheRead + usage.cacheCreation + usage.output
            let model = line.model.flatMap { $0.hasPrefix("<") ? nil : $0 }
            tracker.apply(.context(tokens: contextTokens, model: model), atMs: nil)
        }
        summary.tokens = TokenUsage(
            input: totals.input, output: totals.output, cache: totals.cacheRead + totals.cacheCreation, context: contextTokens)
    }

    /// FNV-1a with 64 bits over both names, with a separator byte between them.
    private static func key(_ a: String, _ b: String) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in a.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
        hash = (hash ^ 0xFF) &* 0x0000_0100_0000_01B3
        for byte in b.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
        return hash
    }

    /// The activity line by rules: the newest open tool call with its main argument,
    /// or else the first line of the last text of the agent. No model call.
    public var activityLine: String? {
        if case .open = summary.phase, let tool = summary.openTools.last {
            let text = tool.argument.map { tool.name + ": " + $0 } ?? tool.name
            return TextRules.singleLine(text, maxLength: Self.maxActivityLength)
        }
        return summary.lastAssistantLine
    }
}

import OrchCore

/// The conversations of the Antigravity CLI `agy`: `~/.gemini/antigravity-cli`.
///
/// Sources: `conversation_summaries.db` (SQLite, read-only) for the title and the workspace folder, and
/// `brain/<conversation>/.system_generated/logs/transcript.jsonl` for the steps.
/// Experimental: `agy` 1.5.17 is installed on the build machine, but it had no CLI conversation, so the daemon
/// learned the format from the strings of the binary and from the same layout of the Antigravity app.
/// The `conversations/*.db` files hold protocol buffers; the daemon does not read them.
public struct AntigravitySessionFormat: SessionLogFormat {
    public let root: String
    public let rootLabel = "~/.gemini/antigravity-cli"
    public let adapterName = "antigravity"
    public let agent = "agy"
    public let idPrefix = "agy:"
    public let source = "antigravity transcript"
    public let formatCheck = FormatCheck.experimental
    public let turnEndKnown = true
    public let capabilities = AdapterCapabilities(
        discover: .exact, status: .heuristic, blocked: .none, toolCalls: .exact, tokens: .exact, timeline: .none, locator: .none,
        stability: .internal)

    /// The most summary rows that discovery reads.
    public static let maxSummaries = 256

    /// Creates the format for a home folder.
    public init(home: String) {
        root = home + "/.gemini/antigravity-cli"
    }

    /// The title and folder of each conversation, from the summary store.
    func summaries() -> [String: [SessionFact]] {
        let result = ReadOnlySQLite.read(root + "/conversation_summaries.db") { (db) throws(ReadOnlySQLite.Failure) -> [String: [SessionFact]] in
            let columns = try db.columns(of: "conversation_summaries")
            guard columns.contains("conversation_id") else { return [:] }
            let title = columns.contains("title") ? "title" : "NULL"
            let uris = columns.contains("workspace_uris") ? "workspace_uris" : "NULL"
            let rows = try db.query(
                "SELECT conversation_id, \(title), \(uris) FROM conversation_summaries LIMIT \(Self.maxSummaries)", maxRows: Self.maxSummaries)
            var byID: [String: [SessionFact]] = [:]
            for row in rows where row.count == 3 {
                guard let id = row[0].text.flatMap({ SessionFiles.line(.string($0), max: 128) }) else { continue }
                var facts: [SessionFact] = [.sessionID(id)]
                if let text = row[1].text.flatMap({ SessionFiles.line(.string($0)) }) { facts.append(.title(text)) }
                if let cwd = row[2].text.flatMap(Self.firstFolder) { facts.append(.cwd(cwd)) }
                byID[id] = facts
            }
            return byID
        }
        return (try? result.get()) ?? [:]
    }

    /// The first `file://` folder of a JSON list of workspace URIs.
    static func firstFolder(_ json: String) -> String? {
        guard let list = (try? JSONValue.parse(json, maxDepth: 4))?.arrayValue else { return nil }
        for entry in list {
            guard let uri = entry.stringValue ?? entry["uri"]?.stringValue, uri.hasPrefix("file://") else { continue }
            if let path = GrokSessionFormat.decode(String(uri.dropFirst("file://".count))) { return path }
        }
        return nil
    }

    public func discover(sinceMs: Int64, limit: Int) -> (candidates: [SessionFileCandidate], truncated: Bool) {
        let brain = root + "/brain"
        guard let folders = SessionFiles.entries(brain, limit: limit) else { return ([], false) }
        var known: [String: [SessionFact]]?
        var result: [SessionFileCandidate] = []
        for (id, status) in folders.entries where status.kind == .directory {
            let path = brain + "/" + id + "/.system_generated/logs/transcript.jsonl"
            guard let file = FileIO.status(path), file.kind == .file, file.modifiedMs >= sinceMs else { continue }
            if known == nil { known = summaries() }
            let hints = known?[id] ?? []
            var cwd: String?
            for case .cwd(let folder) in hints { cwd = folder }
            result.append(
                SessionFileCandidate(path: path, nativeID: id, cwd: cwd, modifiedMs: file.modifiedMs, size: file.size, hints: hints))
        }
        return (result, folders.truncated)
    }

    public func parser(for candidate: SessionFileCandidate) -> AntigravityLineParser {
        AntigravityLineParser()
    }
}

/// The parser of one Antigravity transcript. A tool result step answers the oldest open tool call.
///
/// The step types follow the Antigravity CLI source (`agy`, embedded in the binary, checked on the build machine):
/// `USER_INPUT` and `USER_EXPLICIT` are human prompts, `PLANNER_RESPONSE` is a model step, `GENERIC` is a tool result,
/// and `ERROR_MESSAGE` is a failed model request. A `RUNNING` tool result is a tool sent to the background.
public struct AntigravityLineParser: SessionLineParser {
    /// The most open calls that the parser keeps.
    public static let maxOpenCalls = 64

    private var open: [String] = []

    /// Creates the parser.
    public init() {}

    public mutating func parse(_ line: JSONValue) -> SessionLine? {
        guard let type = line["type"]?.stringValue else { return nil }
        let at = SessionFiles.isoMs(line["created_at"])
        let status = line["status"]?.stringValue ?? ""
        let step = line["step_index"]?.intValue ?? 0
        var facts: [SessionFact] = []
        switch type {
        case "USER_INPUT", "USER_EXPLICIT":
            if let text = SessionText.content(line["content"]) { facts.append(.progress(.prompt(text))) }
            open = []
        case "ERROR_MESSAGE":
            // A model error. Its text is in `error`; the content is the fallback.
            facts.append(.progress(.apiError(line["error"]?.stringValue ?? SessionText.content(line["content"]))))
        case "PLANNER_RESPONSE":
            let model = SessionFiles.line(line["model"], max: 128)
            if let model { facts.append(.model(model)) }
            if status == "ERROR" {
                facts.append(.progress(.apiError(line["error"]?.stringValue)))
                break
            }
            if let text = SessionText.content(line["content"]), !text.isEmpty { facts.append(.progress(.assistantText(text))) }
            let calls = line["tool_calls"]?.arrayValue ?? []
            for (index, call) in calls.enumerated() {
                guard let name = SessionFiles.line(call["name"], max: 128) else { continue }
                let id = "\(step)-\(index)"
                open.append(id)
                if open.count > Self.maxOpenCalls { open.removeFirst() }
                facts.append(.progress(.toolCall(id: id, name: name, input: Self.arguments(call["args"]))))
            }
            let tokens = ["input_tokens", "cache_read_tokens"].compactMap { line[$0]?.intValue }.reduce(0, +)
            if tokens > 0 { facts.append(.progress(.context(tokens: tokens, model: model))) }
            // The source ends a turn at a model step with no tool call. It checks no status.
            if calls.isEmpty { facts.append(.progress(.turnEnded)) }
        case "GENERIC":
            guard !open.isEmpty, status != "RUNNING" else { break }
            let id = open.removeFirst()
            let text = SessionText.content(line["content"])
            facts.append(
                .progress(.toolResult(id: id, isError: status == "ERROR", exitCode: text.flatMap(SessionText.exitCode(in:)), text: text)))
        default:
            break
        }
        return facts.isEmpty ? nil : SessionLine(atMs: at, facts)
    }

    /// The arguments of a tool call. Antigravity writes each string argument as a JSON string literal:
    /// the value `"\"/a/b.swift\""` holds the text `/a/b.swift`. The parser reads that text, so a path or a command has no extra quotes.
    static func arguments(_ value: JSONValue?) -> JSONValue? {
        guard case .object(let members)? = SessionText.embeddedJSON(value) else { return nil }
        var result: [String: JSONValue] = [:]
        for (key, member) in members {
            guard case .string(let raw) = member else {
                result[key] = member
                continue
            }
            result[key] = .string(unquoted(raw))
        }
        return .object(result)
    }

    /// The text of a JSON string literal, or the text without its outer quotes when it is not valid JSON.
    /// A value with no outer quotes stays as it is.
    static func unquoted(_ raw: String) -> String {
        guard raw.count >= 2, raw.hasPrefix("\""), raw.hasSuffix("\"") else { return raw }
        if let parsed = try? JSONValue.parse(raw, maxDepth: 2), let text = parsed.stringValue { return text }
        return String(raw.dropFirst().dropLast())
    }
}

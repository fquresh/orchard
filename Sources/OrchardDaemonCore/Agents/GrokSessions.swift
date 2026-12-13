import OrchCore

/// The sessions of Grok CLI: `~/.grok/sessions/<encoded cwd>/<session id>/updates.jsonl`,
/// and the live sessions in `~/.grok/active_sessions.json` with their pid.
///
/// Source: the Grok CLI user guide (`docs/user-guide/17-sessions.md`, installed with Grok CLI 1.0.50), the Agent Client
/// Protocol (ACP) session updates in the same guide, and the struct `ActiveSession` in the binary. The guide names
/// the files of a session: `summary.json` (title, model, folder), and `updates.jsonl` (the ACP stream).
/// The group folder of a long cwd (over 255 bytes) holds a `.cwd` file with the real path. No session file of this
/// version was on the build machine, so the line layout of `updates.jsonl` is not checked against a real file.
/// Each line is an ACP update, alone or wrapped as `{sessionId, update}`.
public struct GrokSessionFormat: SessionLogFormat {
    public let root: String
    public let rootLabel = "~/.grok"
    public let adapterName = "grok"
    public let agent = "grok"
    public let idPrefix = "grok:"
    public let source = "grok updates file"
    public let formatCheck = FormatCheck.experimental
    public let turnEndKnown = false
    public let capabilities = AdapterCapabilities(
        discover: .exact, status: .heuristic, blocked: .none, toolCalls: .exact, tokens: .heuristic, timeline: .none, locator: .none,
        stability: .internal)

    /// The largest `active_sessions.json` that the adapter reads. Reason: one entry has about 200 bytes.
    public static let maxActiveBytes = 262_144
    /// The largest `summary.json` that the adapter reads. Reason: the file holds a summary, a title and a recap of a few KB.
    public static let maxSummaryBytes = 262_144
    /// The largest `.cwd` file that the adapter reads. Reason: the file holds one absolute path, at most `PATH_MAX` (1024 bytes).
    public static let maxCwdFileBytes = 4_096

    /// Creates the format for a home folder. `GROK_HOME` moves the folder; the caller passes the resolved one.
    public init(grokHome: String) {
        root = grokHome
    }

    /// One entry of `active_sessions.json`.
    struct Active {
        var pid: Int32?
        var cwd: String?
        var openedMs: Int64?
    }

    /// The live sessions by session ID.
    func activeSessions() -> [String: Active] {
        guard case .content(let bytes) = FileIO.readFile(root + "/active_sessions.json", maxBytes: Self.maxActiveBytes),
            let value = try? JSONValue.parse(bytes, maxDepth: 8)
        else { return [:] }
        let list = value.arrayValue ?? value["sessions"]?.arrayValue ?? value.objectValue.map { Array($0.values) } ?? []
        var result: [String: Active] = [:]
        for entry in list.prefix(1_024) {
            guard let id = SessionFiles.line(entry["session_id"], max: 128) ?? SessionFiles.line(entry["sessionId"], max: 128) else {
                continue
            }
            let pid = entry["pid"]?.intValue.flatMap { (1...Int64(Int32.max)).contains($0) ? Int32($0) : nil }
            let opened = SessionFiles.isoMs(entry["opened_at"]) ?? entry["opened_at"]?.intValue.map { $0 < 10_000_000_000 ? $0 * 1_000 : $0 }
            result[id] = Active(pid: pid, cwd: SessionFiles.path(entry["cwd"]), openedMs: opened)
        }
        return result
    }

    public func discover(sinceMs: Int64, limit: Int) -> (candidates: [SessionFileCandidate], truncated: Bool) {
        let active = activeSessions()
        let sessions = root + "/sessions"
        guard let folders = SessionFiles.entries(sessions, limit: limit) else { return ([], false) }
        var truncated = folders.truncated
        var result: [SessionFileCandidate] = []
        for (folder, status) in folders.entries where status.kind == .directory {
            let group = sessions + "/" + folder
            guard let ids = SessionFiles.entries(group, limit: limit) else { continue }
            truncated = truncated || ids.truncated
            for (id, idStatus) in ids.entries where idStatus.kind == .directory {
                let directory = group + "/" + id
                let path = directory + "/updates.jsonl"
                guard let file = FileIO.status(path), file.kind == .file else { continue }
                let live = active[id]
                guard file.modifiedMs >= sinceMs || live != nil else { continue }
                let summary = Self.summary(directory + "/summary.json")
                // A live session names its folder in the registry. Else the summary names it, then the group.
                let cwd = live?.cwd ?? summary.cwd ?? Self.groupCwd(group, folder: folder)
                result.append(
                    SessionFileCandidate(
                        path: path, nativeID: id, cwd: cwd, pid: live?.pid, openedMs: live?.openedMs,
                        modifiedMs: file.modifiedMs, size: file.size, hints: summary.facts))
            }
        }
        return (result, truncated)
    }

    /// The facts of a `summary.json`: the generated title, the current model and the folder of the session.
    /// A missing or broken file gives no facts. Field names follow the Grok CLI user guide.
    static func summary(_ path: String) -> (facts: [SessionFact], cwd: String?) {
        guard case .content(let bytes) = FileIO.readFile(path, maxBytes: maxSummaryBytes),
            let value = try? JSONValue.parse(bytes, maxDepth: 8)
        else { return ([], nil) }
        var facts: [SessionFact] = []
        if let title = SessionFiles.line(value["generated_title"]) { facts.append(.title(title)) }
        if let model = SessionFiles.line(value["current_model_id"], max: 128) { facts.append(.model(model)) }
        let cwd = SessionFiles.path(value["info"]?["cwd"])
        return (facts, cwd)
    }

    /// The folder of a group of sessions: the `.cwd` file of the group for a long name, else the decoded folder name.
    static func groupCwd(_ group: String, folder: String) -> String? {
        if case .content(let bytes) = FileIO.readFile(group + "/.cwd", maxBytes: maxCwdFileBytes) {
            let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if let path = SessionFiles.path(.string(text)) { return path }
        }
        return decode(folder)
    }

    /// Decodes a URL-encoded folder name. A broken escape keeps the name as it is.
    static func decode(_ name: String) -> String? {
        var bytes: [UInt8] = []
        var utf8 = Array(name.utf8)[...]
        while let byte = utf8.first {
            utf8 = utf8.dropFirst()
            if byte == UInt8(ascii: "%"), utf8.count >= 2,
                let value = UInt8(String(decoding: utf8.prefix(2), as: UTF8.self), radix: 16)
            {
                bytes.append(value)
                utf8 = utf8.dropFirst(2)
            } else {
                bytes.append(byte)
            }
        }
        let text = String(decoding: bytes, as: UTF8.self)
        return text.hasPrefix("/") ? SessionFiles.path(.string(text)) : nil
    }

    public func parser(for candidate: SessionFileCandidate) -> GrokLineParser {
        GrokLineParser()
    }
}

/// The parser of one Grok updates file. It joins the text chunks of one message.
public struct GrokLineParser: SessionLineParser {
    /// The longest joined message text. Reason: the progress keeps at most one sentence of it.
    public static let maxMessageCharacters = 4_096

    /// The tool name for each ACP tool kind. The names are the Grok tool names, so `ProgressText` knows them.
    static let kindTools = [
        "read": "read_file", "edit": "search_replace", "delete": "delete_file", "move": "move_file", "search": "grep",
        "execute": "run_terminal_command", "fetch": "web_fetch", "think": "think",
    ]

    private var pendingUser = ""
    private var pendingAgent = ""

    /// Creates the parser.
    public init() {}

    public mutating func parse(_ line: JSONValue) -> SessionLine? {
        let update = line["update"] ?? line["params"]?["update"] ?? line
        guard let kind = update["sessionUpdate"]?.stringValue else { return nil }
        let at = SessionFiles.isoMs(line["timestamp"]) ?? line["timestamp"]?.intValue ?? SessionFiles.isoMs(update["timestamp"])
        var facts: [SessionFact] = []
        if let session = SessionFiles.line(line["sessionId"], max: 128) { facts.append(.sessionID(session)) }
        switch kind {
        case "user_message_chunk":
            flushAgent(into: &facts)
            append(&pendingUser, SessionText.content(update["content"]))
            return facts.isEmpty ? nil : SessionLine(atMs: at, facts)
        case "agent_message_chunk":
            flushUser(into: &facts)
            append(&pendingAgent, SessionText.content(update["content"]))
            // The text so far is the update at once; the next chunk replaces it.
            if !pendingAgent.isEmpty { facts.append(.progress(.assistantText(pendingAgent))) }
            return facts.isEmpty ? nil : SessionLine(atMs: at, facts)
        default:
            flushUser(into: &facts)
            flushAgent(into: &facts)
        }
        switch kind {
        case "agent_thought_chunk":
            facts.append(.progress(.thinking))
        case "tool_call", "tool_call_update":
            guard let id = SessionFiles.line(update["toolCallId"], max: 128) else { break }
            if kind == "tool_call" {
                let name = Self.kindTools[update["kind"]?.stringValue ?? ""] ?? SessionFiles.line(update["title"], max: 64) ?? "tool"
                facts.append(.progress(.toolCall(id: id, name: name, input: update["rawInput"])))
            }
            let status = update["status"]?.stringValue ?? ""
            if status == "completed" || status == "failed" {
                let output = update["rawOutput"]
                let text = SessionText.content(output) ?? output?["output"]?.stringValue ?? output?["stdout"]?.stringValue
                let exit = (output?["exit_code"] ?? output?["exitCode"])?.intValue.map { Int(clamping: $0) }
                facts.append(
                    .progress(
                        .toolResult(id: id, isError: status == "failed", exitCode: exit ?? text.flatMap(SessionText.exitCode(in:)), text: text)))
            }
        case "plan":
            var items: [AgentProgress.PlanItem] = []
            for entry in update["entries"]?.arrayValue ?? [] {
                guard let text = SessionFiles.line(entry["content"], max: AgentProgress.Limits.lineCharacters) else { continue }
                let raw = entry["status"]?.stringValue ?? "pending"
                if PlanRules.isRemoved(raw) { continue }
                items.append(AgentProgress.PlanItem(text: text, status: PlanRules.status(raw) ?? .pending))
            }
            facts.append(.progress(.planSnapshot(items: items, total: nil, source: "plan")))
        case "usage_update":
            if let used = update["used"]?.intValue, used > 0 { facts.append(.progress(.context(tokens: used, model: nil))) }
            if let size = update["size"]?.intValue, size > 0 { facts.append(.progress(.contextLimit(size))) }
        // Grok sends no model update: the model of a session comes from `summary.json` (`current_model_id`).
        case "session_info_update":
            if let title = SessionFiles.line(update["title"]) { facts.append(.title(title)) }
        default:
            break
        }
        if update["stopReason"] != nil || line["stopReason"] != nil { facts.append(.progress(.turnEnded)) }
        return facts.isEmpty ? nil : SessionLine(atMs: at, facts)
    }

    private func append(_ buffer: inout String, _ text: String?) {
        guard let text, buffer.count < Self.maxMessageCharacters else { return }
        buffer += String(text.prefix(Self.maxMessageCharacters - buffer.count))
    }

    private mutating func flushUser(into facts: inout [SessionFact]) {
        guard !pendingUser.isEmpty else { return }
        facts.append(.progress(.prompt(pendingUser)))
        pendingUser = ""
    }

    private mutating func flushAgent(into facts: inout [SessionFact]) {
        pendingAgent = ""
    }
}

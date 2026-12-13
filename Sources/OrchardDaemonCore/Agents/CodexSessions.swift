import OrchCore

/// The rollout files of Codex CLI: `~/.codex/sessions/YYYY/MM/DD/rollout-<time>-<uuid>.jsonl`.
///
/// Experimental: Codex is not installed on the build machine. Source: the public `codex-rs` protocol
/// (`RolloutItem`, `ResponseItem`, `EventMsg`), checked in December 2026.
/// Each line is `{timestamp, type, payload}`. Compressed `.jsonl.zst` files of old sessions are skipped.
public struct CodexSessionFormat: SessionLogFormat {
    public let root: String
    public let rootLabel = "~/.codex/sessions"
    public let adapterName = "codex"
    public let agent = "codex"
    public let idPrefix = "codex:"
    public let source = "codex rollout file"
    public let formatCheck = FormatCheck.experimental
    public let turnEndKnown = true
    public let capabilities = AdapterCapabilities(
        discover: .exact, status: .heuristic, blocked: .none, toolCalls: .exact, tokens: .exact, timeline: .none, locator: .none,
        stability: .internal)

    /// The count of newest day folders that discovery reads. Reason: the list window is 24 hours,
    /// and a session that started yesterday can still write today.
    public static let dayFolders = 3

    /// Creates the format for a home folder. `CODEX_HOME` moves the folder; the caller passes the resolved one.
    public init(codexHome: String) {
        root = codexHome + "/sessions"
    }

    public func discover(sinceMs: Int64, limit: Int) -> (candidates: [SessionFileCandidate], truncated: Bool) {
        // The folders are YYYY/MM/DD. The newest names sort last.
        var days: [String] = []
        for year in (FileIO.listDirectory(root, limit: 64)?.names ?? []).sorted().suffix(2) {
            for month in (FileIO.listDirectory(root + "/" + year, limit: 64)?.names ?? []).sorted() {
                for day in (FileIO.listDirectory(root + "/" + year + "/" + month, limit: 64)?.names ?? []).sorted() {
                    days.append(year + "/" + month + "/" + day)
                }
            }
        }
        var result: [SessionFileCandidate] = []
        var truncated = false
        for day in days.suffix(Self.dayFolders) {
            guard let files = SessionFiles.entries(root + "/" + day, limit: limit) else { continue }
            truncated = truncated || files.truncated
            for (name, file) in files.entries
            where file.kind == .file && name.hasPrefix("rollout-") && name.hasSuffix(".jsonl") && file.modifiedMs >= sinceMs {
                var base = name
                base.removeLast(".jsonl".count)
                // The UUID is the last 36 characters of the name.
                let id = base.count > 36 ? String(base.suffix(36)) : base
                result.append(
                    SessionFileCandidate(path: root + "/" + day + "/" + name, nativeID: id, modifiedMs: file.modifiedMs, size: file.size))
            }
        }
        return (result, truncated)
    }

    public func parser(for candidate: SessionFileCandidate) -> CodexLineParser {
        CodexLineParser()
    }
}

/// The parser of one Codex rollout file.
public struct CodexLineParser: SessionLineParser {
    private var model: String?

    /// Creates the parser.
    public init() {}

    public mutating func parse(_ line: JSONValue) -> SessionLine? {
        guard let type = line["type"]?.stringValue, let payload = line["payload"] else { return nil }
        let at = SessionFiles.isoMs(line["timestamp"])
        var facts: [SessionFact] = []
        switch type {
        case "session_meta":
            let meta = payload["meta"] ?? payload
            if let id = SessionFiles.line(meta["id"], max: 128) { facts.append(.sessionID(id)) }
            if let cwd = SessionFiles.path(meta["cwd"]) { facts.append(.cwd(cwd)) }
            if let version = SessionFiles.line(meta["cli_version"], max: 64) { facts.append(.version(version)) }
        case "turn_context":
            if let cwd = SessionFiles.path(payload["cwd"]) { facts.append(.cwd(cwd)) }
            if let name = SessionFiles.line(payload["model"], max: 128) {
                model = name
                facts.append(.model(name))
            }
        case "response_item":
            facts = responseItem(payload)
        case "event_msg":
            facts = event(payload)
        default:
            return nil
        }
        return facts.isEmpty ? nil : SessionLine(atMs: at, facts)
    }

    private func responseItem(_ item: JSONValue) -> [SessionFact] {
        switch item["type"]?.stringValue {
        case "reasoning":
            return [.progress(.thinking)]
        case "function_call":
            guard let id = SessionFiles.line(item["call_id"], max: 128), let name = SessionFiles.line(item["name"], max: 128) else {
                return []
            }
            return [.progress(.toolCall(id: id, name: name, input: SessionText.embeddedJSON(item["arguments"])))]
        case "custom_tool_call":
            guard let id = SessionFiles.line(item["call_id"], max: 128), let name = SessionFiles.line(item["name"], max: 128) else {
                return []
            }
            // The input of a custom tool is raw text, for example a patch of `apply_patch`.
            return [.progress(.toolCall(id: id, name: name, input: .object(["input": item["input"] ?? .null])))]
        case "local_shell_call":
            guard let id = SessionFiles.line(item["call_id"], max: 128) ?? SessionFiles.line(item["id"], max: 128) else { return [] }
            return [.progress(.toolCall(id: id, name: "shell", input: .object(["command": item["action"]?["command"] ?? .null])))]
        case "function_call_output", "custom_tool_call_output", "local_shell_call_output":
            guard let id = SessionFiles.line(item["call_id"], max: 128) else { return [] }
            let output = item["output"]
            // Old versions write `{"output": "...", "metadata": {"exit_code": N}}` as a string.
            let embedded = SessionText.embeddedJSON(output)
            let text = embedded?["output"]?.stringValue ?? SessionText.content(output)
            let exit = embedded?["metadata"]?["exit_code"]?.intValue.map { Int(clamping: $0) } ?? text.flatMap(SessionText.exitCode(in:))
            return [.progress(.toolResult(id: id, isError: false, exitCode: exit, text: text))]
        default:
            return []
        }
    }

    private func event(_ event: JSONValue) -> [SessionFact] {
        switch event["type"]?.stringValue {
        case "user_message":
            return event["message"]?.stringValue.map { [.progress(.prompt($0))] } ?? []
        case "agent_message":
            return event["message"]?.stringValue.map { [.progress(.assistantText($0))] } ?? []
        case "agent_reasoning":
            return [.progress(.thinking)]
        case "task_started":
            var facts: [SessionFact] = [.progress(.thinking)]
            if let window = event["model_context_window"]?.intValue, window > 0 { facts.append(.progress(.contextLimit(window))) }
            return facts
        case "task_complete", "turn_aborted":
            return [.progress(.turnEnded)]
        case "error":
            return [.progress(.apiError(event["message"]?.stringValue))]
        case "token_count":
            var facts: [SessionFact] = []
            let info = event["info"]
            if let tokens = info?["last_token_usage"]?["total_tokens"]?.intValue, tokens > 0 {
                facts.append(.progress(.context(tokens: tokens, model: model)))
            }
            if let window = info?["model_context_window"]?.intValue, window > 0 { facts.append(.progress(.contextLimit(window))) }
            return facts
        case "exec_approval_request", "apply_patch_approval_request":
            return [.approval(tool: event["type"]?.stringValue == "exec_approval_request" ? "shell" : "apply_patch")]
        default:
            return []
        }
    }
}

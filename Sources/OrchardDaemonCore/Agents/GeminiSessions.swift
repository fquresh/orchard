import OrchCore

/// The chat files of Gemini CLI: `~/.gemini/tmp/<project>/chats/session-<time>-<id>.jsonl`.
///
/// Experimental: Gemini CLI is not installed on the build machine. Source: the public `gemini-cli` repository,
/// `packages/core/src/services/chatRecordingService.ts`, checked in December 2026.
/// Line 1 holds the session metadata. Each later line is a message record; a record with a known `id` replaces
/// the earlier one, so the parser reports only what is new. `$set`, `$patch` and `$rewindTo` lines are skipped.
/// The older whole-file `.json` form is not read.
public struct GeminiSessionFormat: SessionLogFormat {
    public let root: String
    public let rootLabel = "~/.gemini/tmp"
    public let adapterName = "gemini-cli"
    public let agent = "gemini"
    public let idPrefix = "gemini:"
    public let source = "gemini chat file"
    public let formatCheck = FormatCheck.experimental
    public let turnEndKnown = false
    public let capabilities = AdapterCapabilities(
        discover: .exact, status: .heuristic, blocked: .none, toolCalls: .exact, tokens: .exact, timeline: .none, locator: .none,
        stability: .internal)

    /// The largest `.project_root` file that discovery reads.
    public static let maxProjectRootBytes = 4_096

    /// Creates the format for a home folder.
    public init(home: String) {
        root = home + "/.gemini/tmp"
    }

    public func discover(sinceMs: Int64, limit: Int) -> (candidates: [SessionFileCandidate], truncated: Bool) {
        guard let projects = SessionFiles.entries(root, limit: limit) else { return ([], false) }
        var truncated = projects.truncated
        var result: [SessionFileCandidate] = []
        for (project, status) in projects.entries where status.kind == .directory {
            let chats = root + "/" + project + "/chats"
            guard let files = SessionFiles.entries(chats, limit: limit) else { continue }
            truncated = truncated || files.truncated
            let recent = files.entries.filter { $0.status.kind == .file && $0.name.hasSuffix(".jsonl") && $0.status.modifiedMs >= sinceMs }
            guard !recent.isEmpty else { continue }
            let cwd = Self.projectRoot(root + "/" + project + "/.project_root")
            for (name, file) in recent {
                result.append(
                    SessionFileCandidate(
                        path: chats + "/" + name, nativeID: SessionText.sessionID(fileName: name, extension: ".jsonl"), cwd: cwd,
                        modifiedMs: file.modifiedMs, size: file.size))
            }
        }
        return (result, truncated)
    }

    /// The working directory in a `.project_root` file.
    static func projectRoot(_ path: String) -> String? {
        guard case .content(let bytes) = FileIO.readFile(path, maxBytes: maxProjectRootBytes) else { return nil }
        let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return SessionFiles.path(.string(text))
    }

    public func parser(for candidate: SessionFileCandidate) -> GeminiLineParser {
        GeminiLineParser()
    }
}

/// The parser of one Gemini CLI chat file. It remembers which messages and tool calls it reported.
public struct GeminiLineParser: SessionLineParser {
    /// The most record IDs that the parser remembers. Reason: a re-written record is recent, so an older ID
    /// that drops out costs at most one repeated fact.
    public static let maxRemembered = 4_096

    private var prompts: Set<String> = []
    private var texts: [String: Int] = [:]
    private var calls: Set<String> = []
    private var results: Set<String> = []

    /// Creates the parser.
    public init() {}

    public mutating func parse(_ line: JSONValue) -> SessionLine? {
        if prompts.count + texts.count + calls.count + results.count > Self.maxRemembered * 4 {
            prompts = []
            texts = [:]
            calls = []
            results = []
        }
        if line["$set"] != nil || line["$patch"] != nil || line["$rewindTo"] != nil { return nil }
        var facts: [SessionFact] = []
        if let session = SessionFiles.line(line["sessionId"], max: 128), line["type"] == nil {
            facts.append(.sessionID(session))
            return SessionLine(atMs: SessionFiles.isoMs(line["startTime"]), facts)
        }
        guard let type = line["type"]?.stringValue else { return nil }
        let id = SessionFiles.line(line["id"], max: 128) ?? ""
        let at = SessionFiles.isoMs(line["timestamp"])
        let model = SessionFiles.line(line["model"], max: 128)
        switch type {
        case "user":
            guard !prompts.contains(id), let text = SessionText.content(line["content"]) else { return nil }
            prompts.insert(id)
            facts.append(.progress(.prompt(text)))
        case "gemini":
            if let model { facts.append(.model(model)) }
            if line["thoughts"]?.arrayValue?.isEmpty == false { facts.append(.progress(.thinking)) }
            let text = SessionText.content(line["content"]) ?? ""
            if !text.isEmpty && texts[id] != text.hashValue {
                texts[id] = text.hashValue
                facts.append(.progress(.assistantText(text)))
            }
            let toolCalls = line["toolCalls"]?.arrayValue ?? []
            for call in toolCalls {
                guard let callID = SessionFiles.line(call["id"], max: 128), let name = SessionFiles.line(call["name"], max: 128) else {
                    continue
                }
                if !calls.contains(callID) {
                    calls.insert(callID)
                    facts.append(.progress(.toolCall(id: callID, name: name, input: call["args"])))
                }
                let status = call["status"]?.stringValue ?? ""
                if ["success", "error", "cancelled"].contains(status), !results.contains(callID) {
                    results.insert(callID)
                    let output = Self.resultText(call["result"])
                    facts.append(
                        .progress(
                            .toolResult(
                                id: callID, isError: status != "success", exitCode: output.flatMap(SessionText.exitCode(in:)), text: output)))
                }
            }
            if let input = line["tokens"]?["input"]?.intValue, input > 0 { facts.append(.progress(.context(tokens: input, model: model))) }
            // A model answer with text and no tool call ends the turn.
            if toolCalls.isEmpty && !text.isEmpty { facts.append(.progress(.turnEnded)) }
        case "error":
            facts.append(.progress(.apiError(SessionText.content(line["content"]))))
        default:
            return nil
        }
        return facts.isEmpty ? nil : SessionLine(atMs: at, facts)
    }

    /// The text of a tool result: the `output` of a function response, or the plain content.
    static func resultText(_ value: JSONValue?) -> String? {
        for part in value?.arrayValue ?? [] {
            if let output = part["functionResponse"]?["response"]?["output"]?.stringValue { return output }
            if let error = part["functionResponse"]?["response"]?["error"]?.stringValue { return error }
        }
        return SessionText.content(value)
    }
}

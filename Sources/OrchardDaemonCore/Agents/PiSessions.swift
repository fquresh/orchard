import OrchCore

/// Text helpers that the session parsers share.
public enum SessionText {
    /// The longest text that a parser reads for an exit code. Reason: the code sits in the first or last line.
    public static let exitCodeScanCharacters = 4_096

    /// The exit code in a tool result text: `Exit code 2`, `Exit Code: 2`, `exited with code 2`,
    /// `Process exited with code 2`. `nil` when the text names none.
    public static func exitCode(in text: String) -> Int? {
        let lower = String(text.prefix(exitCodeScanCharacters)).lowercased()
        for marker in ["exited with code", "exit code:", "exit code", "exit status"] {
            guard let range = lower.firstRange(of: marker) else { continue }
            let rest = lower[range.upperBound...].drop { $0 == " " || $0 == ":" }
            let digits = rest.prefix { $0 == "-" || ($0.isASCII && $0.isNumber) }
            if let value = Int(digits), (-1_000...1_000).contains(value) { return value }
        }
        return nil
    }

    /// The text of a content value: a string, an object with `text`, or a list of such parts joined by newlines.
    public static func content(_ value: JSONValue?) -> String? {
        switch value {
        case .string(let text)?:
            return text
        case .object(let members)?:
            return members["text"]?.stringValue
        case .array(let parts)?:
            let texts = parts.compactMap { part -> String? in
                if let text = part.stringValue { return text }
                guard part["type"]?.stringValue.map({ $0 == "text" || $0 == "input_text" || $0 == "output_text" }) ?? true else { return nil }
                return part["text"]?.stringValue
            }
            return texts.isEmpty ? nil : texts.joined(separator: "\n")
        default:
            return nil
        }
    }

    /// A JSON object from a string that holds JSON, as tool arguments of some formats are.
    public static func embeddedJSON(_ value: JSONValue?) -> JSONValue? {
        switch value {
        case .object?: return value
        case .string(let text)?:
            guard text.utf8.count <= BoundedJSONLines.maxStringBytes, let parsed = try? JSONValue.parse(text, maxDepth: 16) else {
                return nil
            }
            return parsed.objectValue == nil ? nil : parsed
        default: return nil
        }
    }

    /// The session ID at the end of a file name: the last part after `_`, without the extension.
    public static func sessionID(fileName: String, extension ext: String) -> String {
        var base = fileName
        if base.hasSuffix(ext) { base.removeLast(ext.count) }
        if let underscore = base.lastIndex(of: "_") { return String(base[base.index(after: underscore)...]) }
        return base
    }
}

/// The session files of pi (`~/.pi/agent/sessions`) and of omp, oh-my-pi (`~/.omp/agent/sessions`).
///
/// Source: the pi-coding-agent session format, version 3, and omp 18.8.9 (installed on the build machine).
/// Each folder below the root holds the sessions of one working directory. Line 1 of an omp file is a title record.
public struct PiSessionFormat: SessionLogFormat {
    /// The two harnesses that share the format.
    public enum Flavor: String, Sendable {
        /// pi, the coding agent.
        case pi
        /// omp, oh-my-pi.
        case omp
    }

    public let flavor: Flavor
    public let root: String
    public let rootLabel: String

    /// Creates the format for a home folder.
    public init(flavor: Flavor, home: String) {
        self.flavor = flavor
        root = home + (flavor == .pi ? "/.pi/agent/sessions" : "/.omp/agent/sessions")
        rootLabel = flavor == .pi ? "~/.pi/agent/sessions" : "~/.omp/agent/sessions"
    }

    public var adapterName: String { flavor.rawValue }
    public var agent: String { flavor.rawValue }
    public var idPrefix: String { flavor.rawValue + ":" }
    public var source: String { flavor.rawValue + " session file" }
    /// omp reads its format from its installed source (omp 18.8.9). pi is not installed on the build machine,
    /// so its format is not checked: omp is a fork that writes the same version 3 records, but that is not pi's source.
    public var formatCheck: FormatCheck { flavor == .pi ? .experimental : .installedSource("omp 18.8.9") }
    public var turnEndKnown: Bool { true }
    public var capabilities: AdapterCapabilities {
        AdapterCapabilities(
            discover: .exact, status: .heuristic, blocked: .none, toolCalls: .exact, tokens: .exact, timeline: .none, locator: .none,
            stability: .internal)
    }

    public func discover(sinceMs: Int64, limit: Int) -> (candidates: [SessionFileCandidate], truncated: Bool) {
        guard let folders = SessionFiles.entries(root, limit: limit) else { return ([], false) }
        var truncated = folders.truncated
        var result: [SessionFileCandidate] = []
        var listed = folders.entries.count
        for (folder, status) in folders.entries where status.kind == .directory {
            guard listed < limit, let files = SessionFiles.entries(root + "/" + folder, limit: limit - listed) else { continue }
            listed += files.entries.count
            truncated = truncated || files.truncated
            for (name, file) in files.entries where file.kind == .file && name.hasSuffix(".jsonl") && file.modifiedMs >= sinceMs {
                result.append(
                    SessionFileCandidate(
                        path: root + "/" + folder + "/" + name, nativeID: SessionText.sessionID(fileName: name, extension: ".jsonl"),
                        modifiedMs: file.modifiedMs, size: file.size))
            }
        }
        return (result, truncated)
    }

    public func parser(for candidate: SessionFileCandidate) -> PiLineParser {
        PiLineParser()
    }
}

/// The parser of one pi or omp session file.
public struct PiLineParser: SessionLineParser {
    /// Creates the parser.
    public init() {}

    public mutating func parse(_ line: JSONValue) -> SessionLine? {
        guard let type = line["type"]?.stringValue else { return nil }
        let at = SessionFiles.isoMs(line["timestamp"]) ?? line["timestamp"]?.intValue
        var facts: [SessionFact] = []
        switch type {
        case "title":
            if let title = SessionFiles.line(line["title"]) { facts.append(.title(title)) }
        case "session":
            if let id = SessionFiles.line(line["id"], max: 128) { facts.append(.sessionID(id)) }
            if let cwd = SessionFiles.path(line["cwd"]) { facts.append(.cwd(cwd)) }
            if let title = SessionFiles.line(line["title"]) { facts.append(.title(title)) }
        case "session_info":
            if let title = SessionFiles.line(line["name"]) { facts.append(.title(title)) }
        case "title_change":
            if let title = SessionFiles.line(line["title"]) { facts.append(.title(title)) }
        case "model_change":
            if let model = SessionFiles.line(line["modelId"], max: 128) ?? SessionFiles.line(line["model"], max: 128) {
                facts.append(.model(model))
            }
        case "message":
            guard let message = line["message"] else { return nil }
            facts = Self.message(message)
            let messageAt = message["timestamp"]?.intValue
            return facts.isEmpty ? nil : SessionLine(atMs: at ?? messageAt, facts)
        default:
            return nil
        }
        return facts.isEmpty ? nil : SessionLine(atMs: at, facts)
    }

    static func message(_ message: JSONValue) -> [SessionFact] {
        var facts: [SessionFact] = []
        switch message["role"]?.stringValue {
        case "user":
            if let text = SessionText.content(message["content"]) { facts.append(.progress(.prompt(text))) }
        case "assistant":
            let model = SessionFiles.line(message["model"], max: 128)
            if let model { facts.append(.model(model)) }
            for block in message["content"]?.arrayValue ?? [] {
                switch block["type"]?.stringValue {
                case "text":
                    if let text = block["text"]?.stringValue, !text.isEmpty { facts.append(.progress(.assistantText(text))) }
                case "thinking":
                    facts.append(.progress(.thinking))
                case "toolCall":
                    guard let id = SessionFiles.line(block["id"], max: 128), let name = SessionFiles.line(block["name"], max: 128) else {
                        continue
                    }
                    facts.append(.progress(.toolCall(id: id, name: name, input: block["arguments"])))
                default:
                    break
                }
            }
            if let usage = message["usage"] {
                let parts = ["input", "output", "cacheRead", "cacheWrite"].compactMap { usage[$0]?.intValue }
                let total = usage["totalTokens"]?.intValue ?? (parts.isEmpty ? nil : parts.reduce(0, +))
                if let total, total > 0 { facts.append(.progress(.context(tokens: total, model: model))) }
            }
            switch message["stopReason"]?.stringValue {
            case "stop", "length", "aborted", "endTurn", "end_turn":
                facts.append(.progress(.turnEnded))
            case "error":
                facts.append(.progress(.apiError(message["errorMessage"]?.stringValue)))
            default:
                break
            }
        case "toolResult":
            guard let id = SessionFiles.line(message["toolCallId"], max: 128) else { break }
            let isError = message["isError"]?.boolValue ?? false
            let text = SessionText.content(message["content"])
            let exit = message["details"]?["exitCode"]?.intValue.map { Int(clamping: $0) } ?? text.flatMap(SessionText.exitCode(in:))
            facts.append(.progress(.toolResult(id: id, isError: isError, exitCode: exit, text: text)))
            // The todo tool of omp keeps its whole list in the details of each result.
            if !isError, let phases = message["details"]?["phases"]?.arrayValue {
                var items: [AgentProgress.PlanItem] = []
                for phase in phases {
                    for task in phase["tasks"]?.arrayValue ?? [] {
                        guard let text = SessionFiles.line(task["content"], max: AgentProgress.Limits.lineCharacters) else { continue }
                        let raw = task["status"]?.stringValue ?? "pending"
                        if PlanRules.isRemoved(raw) { continue }
                        items.append(AgentProgress.PlanItem(text: text, status: PlanRules.status(raw) ?? .pending))
                    }
                }
                facts.append(.progress(.planSnapshot(items: items, total: nil, source: "todo tool")))
            }
        default:
            break
        }
        return facts
    }
}

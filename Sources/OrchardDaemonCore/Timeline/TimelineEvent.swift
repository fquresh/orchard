import OrchCore

/// One event in the timeline of one agent. A stream of kind `timeline` carries each event as one JSON line.
public struct TimelineEvent: Sendable, Equatable {
    /// The kind of a timeline event.
    public enum Kind: String, Sendable {
        /// The user sent a prompt.
        case userPrompt = "user_prompt"
        /// The agent wrote text.
        case assistantText = "assistant_text"
        /// The agent called a tool.
        case toolCall = "tool_call"
        /// A tool call ended.
        case toolResult = "tool_result"
    }

    /// The longest text of one event, in characters. Reason: the timeline shows a preview, and 200 events stay small.
    public static let maxTextLength = 1_000
    /// The longest main argument of a tool call, in characters.
    public static let maxArgumentLength = 200

    /// The position of the event in the session, from 1. It grows by 1 for each event.
    public var seq: Int64
    /// The kind.
    public var kind: Kind
    /// The time of the event.
    public var tsMs: Int64?
    /// The prompt text or the assistant text, cut to `maxTextLength`.
    public var text: String?
    /// The tool name, for a tool call and for a tool result.
    public var tool: String?
    /// The main argument of a tool call, as one line.
    public var argument: String?
    /// The `id` that joins a tool call and its result.
    public var callID: String?
    /// For a tool result: `true` when the tool reported an error.
    public var isError: Bool?

    /// Creates an event.
    public init(
        seq: Int64, kind: Kind, tsMs: Int64? = nil, text: String? = nil, tool: String? = nil, argument: String? = nil,
        callID: String? = nil, isError: Bool? = nil
    ) {
        self.seq = seq
        self.kind = kind
        self.tsMs = tsMs
        self.text = text
        self.tool = tool
        self.argument = argument
        self.callID = callID
        self.isError = isError
    }

    /// The event as a JSON object. Absent fields have no key.
    public var json: JSONValue {
        var members: [String: JSONValue] = ["seq": .int(seq), "kind": .string(kind.rawValue)]
        if let tsMs { members["ts_ms"] = .int(tsMs) }
        if let text { members["text"] = .string(text) }
        if let tool { members["tool"] = .string(tool) }
        if let argument { members["arg"] = .string(argument) }
        if let callID { members["call_id"] = .string(callID) }
        if let isError { members["status"] = .string(isError ? "error" : "ok") }
        return .object(members)
    }

    /// The event as one JSON line with a newline at the end.
    public var line: [UInt8] {
        json.encoded() + [0x0A]
    }
}

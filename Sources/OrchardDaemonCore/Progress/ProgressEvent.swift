import OrchCore

/// One fact of a session that changes its progress, in harness-neutral words.
/// Each adapter turns the records of its store into these events, and one `ProgressTracker` folds them.
public enum ProgressEvent: Sendable, Equatable {
    /// A prompt of the user. The text is raw: Markdown is allowed.
    case prompt(String)
    /// A text of the agent for the user. The text is raw: Markdown is allowed.
    case assistantText(String)
    /// The model thinks: a thinking block or a reasoning record.
    case thinking
    /// A tool call. `input` holds the arguments as a JSON object when the source gives them.
    case toolCall(id: String, name: String, input: JSONValue?)
    /// The result of a tool call. `text` holds the first lines of the output, when the source gives them.
    case toolResult(id: String, isError: Bool, exitCode: Int?, text: String?)
    /// The tokens in the context of the last model request, and the model of that request.
    case context(tokens: Int64, model: String?)
    /// The context window of the model, when the source states it.
    case contextLimit(Int64)
    /// The turn ended: the agent waits for the next prompt.
    case turnEnded
    /// The model request failed. The text says why, when the source gives it.
    case apiError(String?)
    /// The whole plan, from a source outside the tool calls: a task board, a plan file or a tool result.
    case planSnapshot(items: [AgentProgress.PlanItem], total: Int?, source: String)
}

/// A `ProgressEvent` with its time.
public struct StampedProgressEvent: Sendable, Equatable {
    /// The time of the event in milliseconds since the Unix epoch, when the source gives it.
    public var atMs: Int64?
    /// The event.
    public var event: ProgressEvent

    /// Creates the value.
    public init(atMs: Int64?, _ event: ProgressEvent) {
        self.atMs = atMs
        self.event = event
    }
}

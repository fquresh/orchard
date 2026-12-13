import OrchCore

/// One tool call of an agent, as the loop heuristic reads it.
///
/// Guarantees: the `signature` is equal for equal tool names and equal inputs, whatever the order of the
/// keys of the input. The `label` is one line, cut to `AttentionThresholds.callLabelCharacters`.
public struct ToolCallSample: Sendable, Equatable {
    /// The ID of the call in its harness. The engine counts a call with a known ID once.
    public var id: String
    /// The time of the call in milliseconds since the Unix epoch, or `nil` when the source gives none.
    public var atMs: Int64?
    /// The tool name.
    public var name: String
    /// The hash of the name and the canonical input.
    public var signature: String
    /// The call in plain words, for example the shell command.
    public var label: String

    /// Creates a sample from the fields of a `ProgressEvent.toolCall`.
    public init(id: String, atMs: Int64?, name: String, input: JSONValue?) {
        self.id = id
        self.atMs = atMs
        self.name = name
        self.signature = Self.signature(name: name, input: input)
        self.label = Self.label(name: name, input: input)
    }

    /// The hash of a call: FNV-1a (64 bit) of the name, a zero byte and the canonical JSON of the input.
    /// Reason: the hash is stable between runs, and it needs no crypto library. A collision is harmless here.
    public static func signature(name: String, input: JSONValue?) -> String {
        var hash = FNV.start
        FNV.add(Array(name.utf8), to: &hash)
        FNV.add([0], to: &hash)
        if let input { FNV.add(input.encoded(), to: &hash) }
        return String(hash, radix: 16)
    }

    /// The call in plain words: the `command`, the `file_path` or the `path` of the input, else the tool name.
    public static func label(name: String, input: JSONValue?) -> String {
        for key in ["command", "file_path", "path", "pattern", "url"] {
            if let text = input?[key]?.stringValue, !text.isEmpty {
                return ProgressText.cut(ProgressText.oneLine(text), maxCharacters: AttentionThresholds.callLabelCharacters)
            }
        }
        return ProgressText.cut(ProgressText.oneLine(name), maxCharacters: AttentionThresholds.callLabelCharacters)
    }

    /// `true` when repeats of this call say nothing about a loop: a read, a search, a plan update or a question.
    ///
    public var isLoopExempt: Bool {
        if name.lowercased() == "toolsearch" { return true }
        switch ProgressText.family(ofTool: name) {
        case .read, .search, .plan, .ask: return true
        default: return false
        }
    }
}

/// What the engine needs to know about one agent at one time.
/// The daemon builds it from the agent record, the worktree record and the live signals of the process.
public struct AttentionObservation: Sendable, Equatable {
    /// The `id` of the agent entity.
    public var agent: String
    /// The agent record, with its `progress`.
    public var record: AgentRecord
    /// The worktree record of the agent, or `nil` when the agent has none.
    public var worktree: WorktreeRecord?
    /// The CPU time that the process tree of the agent used so far, in milliseconds. `nil` when it is not known.
    public var cpuMs: Int64?
    /// The end of the terminal text or of the transcript text. `nil` when no source gives it.
    public var terminalTail: String?
    /// The name of the program that waits for input, for example `sudo`, when the daemon knows it.
    public var childProcess: String?
    /// The tool calls since the last observation, oldest first.
    public var toolCalls: [ToolCallSample]

    /// Creates the value.
    public init(
        agent: String, record: AgentRecord, worktree: WorktreeRecord? = nil, cpuMs: Int64? = nil,
        terminalTail: String? = nil, childProcess: String? = nil, toolCalls: [ToolCallSample] = []
    ) {
        self.agent = agent
        self.record = record
        self.worktree = worktree
        self.cpuMs = cpuMs
        self.terminalTail = terminalTail
        self.childProcess = childProcess
        self.toolCalls = toolCalls
    }
}

/// FNV-1a, 64 bit.
enum FNV {
    static let start: UInt64 = 0xcbf2_9ce4_8422_2325
    static let prime: UInt64 = 0x0000_0100_0000_01b3

    static func add(_ bytes: [UInt8], to hash: inout UInt64) {
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* prime
        }
    }

    static func hash(_ text: String) -> UInt64 {
        var value = start
        add(Array(text.utf8), to: &value)
        return value
    }
}

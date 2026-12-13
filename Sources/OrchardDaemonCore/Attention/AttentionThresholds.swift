/// The thresholds of the attention engine. Each value is a starting value: no source measures a detector
/// that runs outside the agent on live sessions.
/// Each value has a test in `Tests/OrchardDaemonCoreTests/Attention/AttentionHeuristicTests.swift`.
public enum AttentionThresholds {
    // MARK: Stall

    /// An agent in `working` with no event and no CPU for this long is stalled: 10 minutes.
    ///
    /// This leaves room for a slow model response.
    public static let stallMs: Int64 = 10 * 60_000

    // MARK: Loop

    /// The same tool call with the same input this many times in `loopWindowMs` is a loop with medium confidence.
    /// Source: heuristic H4. Gemini CLI, Cline and Pydantic use 5.
    public static let loopRepeats = 5
    /// The same call this many times in `loopWindowMs` is a loop with high confidence. Source: heuristic H4.
    public static let loopHighRepeats = 8
    /// The window of the loop count: 15 minutes.
    public static let loopWindowMs: Int64 = 15 * 60_000
    /// The most tool calls that the engine keeps for each agent. Reason: 64 is far above `loopHighRepeats`,
    /// and a flood of calls must not grow the memory.
    public static let maxTrackedCalls = 64
    /// The longest label of a tool call in a reason line, in characters. Reason: a reason shows on one line.
    public static let callLabelCharacters = 80

    // MARK: Hidden prompt

    /// The terminal text must stay the same for this long before a prompt counts: 20 seconds.
    /// Source: heuristic H1. A program that prints a prompt and then works changes the text within this time.
    public static let promptQuietMs: Int64 = 20_000
    /// The engine reads only this many characters from the end of the terminal text. Reason: untrusted input.
    public static let maxTailCharacters = 2_048
    /// The programs whose prompt gives high confidence. Source: heuristic H1.
    public static let trustedPromptPrograms: Set<String> = ["security", "sudo", "ssh", "gpg", "git"]

    // MARK: Snooze

    /// The longest snooze of a blocked item: 24 hours. Reason: a longer snooze hides a blocked agent for days.
    ///
    public static let maxBlockedSnoozeMs: Int64 = 24 * 60 * 60_000

    // MARK: Text

    /// The longest evidence text from an adapter in a reason line, in characters.
    public static let evidenceCharacters = 120
}

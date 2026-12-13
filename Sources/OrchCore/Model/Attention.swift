// The attention item: one thing that waits for the user.
// The daemon engine opens and closes the items. The app shows them in the queue, the count and the notifications.
// Each time is an integer of milliseconds since the Unix epoch, and its key ends in `_ms`.

/// The tier of an attention item. A lower tier ranks first.
public enum AttentionPriority: Int, Sendable, Hashable, Comparable, CaseIterable {
    /// Tier 1, "Blocked on You": a request that only the user can answer. It has no dismiss action.
    case blocked = 1
    /// Tier 2, "Broken": a failure, or a suspect result with high confidence.
    case broken = 2
    /// Tier 3, "Review": a suspect result with medium confidence.
    case review = 3

    /// `true` when `lhs` ranks before `rhs`: a lower tier number is a higher tier.
    public static func < (lhs: AttentionPriority, rhs: AttentionPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// The tier of an item of this kind and confidence.
    public static func of(kind: AttentionReason, confidence: Confidence) -> AttentionPriority {
        switch kind {
        case .permission, .question, .plan, .password, .stdin: return .blocked
        case .failure: return .broken
        case .suspect: return confidence == .high ? .broken : .review
        case .unrecognized: return .review
        }
    }
}

/// What the UI may offer for an item. The engine lists only the actions that the agent supports.
public enum AttentionAction: WireEnum, Codable {
    /// Approve a request. The command is `agent.approve`.
    case approve
    /// Deny a request. The command is `agent.deny`.
    case deny
    /// Answer a question. The command is `agent.answer`.
    case answer
    /// Open the terminal of the agent, for a password or a stdin prompt.
    case openTerminal
    /// Interrupt the turn. The command is `agent.interrupt`.
    case interrupt
    /// Send the retry prompt to the agent. The command is `agent.prompt`.
    case retry
    /// Start the session again in the same working directory.
    case resume
    /// Open the agent in the app.
    case open
    /// Acknowledge a failure. The command is `agent.seen`.
    case acknowledge
    /// Say that a suspect result is wrong. The engine turns the heuristics off for the agent until the turn ends.
    case notStuck
    /// Snooze the item. The command is `agent.snooze`.
    case snooze
    /// Mute the agent. The command is `agent.mute`.
    case mute
    case unrecognized(String)

    public static let knownCases: [AttentionAction] = [
        .approve, .deny, .answer, .openTerminal, .interrupt, .retry, .resume, .open, .acknowledge, .notStuck, .snooze, .mute,
    ]
    public var wireValue: String {
        switch self {
        case .approve: return "approve"
        case .deny: return "deny"
        case .answer: return "answer"
        case .openTerminal: return "open_terminal"
        case .interrupt: return "interrupt"
        case .retry: return "retry"
        case .resume: return "resume"
        case .open: return "open"
        case .acknowledge: return "acknowledge"
        case .notStuck: return "not_stuck"
        case .snooze: return "snooze"
        case .mute: return "mute"
        case .unrecognized(let text): return text
        }
    }

    /// The capability that the agent needs for the action, or `nil` when the daemon or the app does it alone.
    public var requiredCapability: Capability? {
        switch self {
        case .approve, .deny: return .approve
        case .answer: return .answer
        case .openTerminal: return .attach
        case .interrupt: return .interrupt
        case .retry: return .prompt
        case .resume, .open, .acknowledge, .notStuck, .snooze, .mute, .unrecognized: return nil
        }
    }

    public init(from decoder: any Decoder) throws {
        self.init(wireValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wireValue)
    }
}

/// How long a snooze lasts. The wire value is the `span` of the `agent.snooze` command.
public enum SnoozeSpan: WireEnum, Codable {
    /// 15 minutes.
    case fifteenMinutes
    /// 1 hour.
    case oneHour
    /// Until the item changes: its kind, substate or confidence. A T1 item returns after 24 hours at the latest.
    case untilChange
    case unrecognized(String)

    public static let knownCases: [SnoozeSpan] = [.fifteenMinutes, .oneHour, .untilChange]
    public var wireValue: String {
        switch self {
        case .fifteenMinutes: return "15m"
        case .oneHour: return "1h"
        case .untilChange: return "until_change"
        case .unrecognized(let text): return text
        }
    }

    /// The length in milliseconds, or `nil` for `untilChange` and for an unknown span.
    public var durationMs: Int64? {
        switch self {
        case .fifteenMinutes: return 15 * 60_000
        case .oneHour: return 60 * 60_000
        case .untilChange, .unrecognized: return nil
        }
    }

    public init(from decoder: any Decoder) throws {
        self.init(wireValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wireValue)
    }
}

/// One item that needs the user.
///
/// Guarantees:
/// - The JSON form uses snake_case keys, and `opened_ms` for the time.
/// - A decoded value is cut to the limits (`maxReasonCharacters`, `maxActions`).
///   A value of a peer can never grow the item past them.
/// - A decoder ignores each unknown key, and it maps each unknown enum string to `unrecognized`.
public struct AttentionItem: Codable, Sendable, Equatable, Identifiable {
    /// The longest `reason`, in characters. Reason: the reason shows on one line of a card or a notification.
    public static let maxReasonCharacters = 200
    /// The most actions.
    public static let maxActions = 16

    /// The item ID, `att:<n>`. It is the `id` of the `attention` entity.
    public var id: String
    /// The `id` of the agent entity.
    public var agent: String
    /// What kind of item it is.
    public var kind: AttentionReason
    /// The substate of the agent that belongs to the item, for example `loop` or `false_done`.
    public var substate: AgentSubstate?
    /// One line that says why the item is open. It holds the evidence.
    public var reason: String
    /// The time at which the item opened.
    public var openedMs: Int64
    /// The tier.
    public var priority: AttentionPriority
    /// How sure the daemon is.
    public var confidence: Confidence
    /// The id of the heuristic that opened the item, for example `stall`. `nil` for a request or a failure.
    public var rule: String?
    /// A count that grows each time the kind, the substate or the confidence changes. "Until next change" reads it.
    public var revision: Int
    /// The actions that the UI may offer, main action first.
    public var actions: [AttentionAction]

    /// Creates the value. `reason` is cut to one line of `maxReasonCharacters`.
    public init(
        id: String, agent: String, kind: AttentionReason, substate: AgentSubstate? = nil, reason: String,
        openedMs: Int64, priority: AttentionPriority? = nil, confidence: Confidence = .high, rule: String? = nil,
        revision: Int = 0, actions: [AttentionAction] = []
    ) {
        self.id = id
        self.agent = agent
        self.kind = kind
        self.substate = substate
        self.reason = Self.line(reason)
        self.openedMs = openedMs
        self.priority = priority ?? AttentionPriority.of(kind: kind, confidence: confidence)
        self.confidence = confidence
        self.rule = rule
        self.revision = max(0, revision)
        self.actions = Array(actions.prefix(Self.maxActions))
    }

    /// A reason as one line, cut to `maxReasonCharacters`.
    public static func line(_ reason: String) -> String {
        ProgressText.cut(ProgressText.oneLine(reason), maxCharacters: maxReasonCharacters)
    }

    /// The `attention` entity record of the item.
    /// The `request` object holds the `reason` line, the `priority`, the `revision`, the `actions` and the `rule` id,
    /// so a client that reads only entities sees the whole item.
    public func asRecord() -> AttentionRecord {
        var request: [String: JSONValue] = [
            "reason": .string(reason), "priority": .int(Int64(priority.rawValue)), "revision": .int(Int64(revision)),
            "actions": .array(actions.map { .string($0.wireValue) }),
        ]
        if let rule { request["rule"] = .string(rule) }
        return AttentionRecord(
            agent: agent, reason: kind, substate: substate, sinceMs: openedMs, request: .object(request),
            confidence: confidence)
    }

    // MARK: - Coding

    enum CodingKeys: String, CodingKey {
        case id, agent, kind, substate, reason, priority, confidence, rule, revision, actions
        case openedMs = "opened_ms"
    }

    /// Decodes the value and cuts it to the limits.
    /// A missing `id`, `agent`, `kind`, `reason` or `opened_ms` is an error. Each other key is optional.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = AttentionReason(wireValue: try c.decode(String.self, forKey: .kind))
        let confidence = (try c.decodeIfPresent(String.self, forKey: .confidence)).map { Confidence(wireValue: $0) } ?? .low
        let priority = (try c.decodeIfPresent(Int.self, forKey: .priority)).flatMap { AttentionPriority(rawValue: $0) }
        self.init(
            id: try c.decode(String.self, forKey: .id), agent: try c.decode(String.self, forKey: .agent), kind: kind,
            substate: (try c.decodeIfPresent(String.self, forKey: .substate)).map { AgentSubstate(wireValue: $0) },
            reason: try c.decode(String.self, forKey: .reason), openedMs: try c.decode(Int64.self, forKey: .openedMs),
            priority: priority, confidence: confidence, rule: try c.decodeIfPresent(String.self, forKey: .rule),
            revision: try c.decodeIfPresent(Int.self, forKey: .revision) ?? 0,
            actions: try c.decodeIfPresent([AttentionAction].self, forKey: .actions) ?? [])
    }

    /// Encodes the value. A `nil` field has no key.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(agent, forKey: .agent)
        try c.encode(kind.wireValue, forKey: .kind)
        try c.encodeIfPresent(substate?.wireValue, forKey: .substate)
        try c.encode(reason, forKey: .reason)
        try c.encode(openedMs, forKey: .openedMs)
        try c.encode(priority.rawValue, forKey: .priority)
        try c.encode(confidence.wireValue, forKey: .confidence)
        try c.encodeIfPresent(rule, forKey: .rule)
        try c.encode(revision, forKey: .revision)
        try c.encode(actions, forKey: .actions)
    }
}

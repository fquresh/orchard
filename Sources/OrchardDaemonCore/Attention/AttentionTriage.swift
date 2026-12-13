import OrchCore

/// How the queue shows an item.
public enum AttentionVisibility: Sendable, Equatable {
    /// The item shows in the queue and counts.
    case active
    /// The item shows under "Snoozed" and does not count. `untilMs` is `nil` for "until next change" with no time limit.
    case snoozed(untilMs: Int64?)
    /// The agent is muted. The item shows under "Muted" and does not count.
    case muted
    /// The user saw the item. It does not count. A blocked item is never `seen`.
    case seen
}

/// The state that the user sets on items and agents: seen, snooze and mute.
///
/// Guarantees:
/// - The type is pure state. It never reads the clock: each call gets the time.
/// - A blocked item (tier 1) is never `seen`. "Mark seen" never answers a request.
/// - A snooze ends at its time, when the item escalates to a higher tier, or, for "until next change",
///   when the item changes. A blocked item returns after `AttentionThresholds.maxBlockedSnoozeMs` at the latest.
/// - A seen mark ends when the item changes.
/// - The state of an item that no longer exists goes away with `prune`.
public struct AttentionTriage: Sendable, Equatable {
    private struct Snooze: Sendable, Equatable {
        /// The end of the snooze. `Int64.max` means "no time limit".
        var untilMs: Int64
        var revision: Int
        var priority: AttentionPriority
        var untilChange: Bool
    }

    private var seenRevision: [String: Int] = [:]
    private var snoozes: [String: Snooze] = [:]
    private var mutedAgents: Set<String> = []

    /// Creates an empty state.
    public init() {}

    // MARK: Seen

    /// Marks the item as seen. Returns `false` and changes nothing for a blocked item.
    @discardableResult
    public mutating func markSeen(_ item: AttentionItem) -> Bool {
        guard item.priority != .blocked else { return false }
        seenRevision[item.id] = item.revision
        return true
    }

    /// Takes the seen mark of the item away.
    public mutating func clearSeen(itemID: String) {
        seenRevision[itemID] = nil
    }

    // MARK: Snooze

    /// Snoozes the item from `nowMs` for `span`. An unknown span changes nothing and returns `false`.
    @discardableResult
    public mutating func snooze(_ item: AttentionItem, span: SnoozeSpan, nowMs: Int64) -> Bool {
        var until: Int64
        switch span {
        case .fifteenMinutes, .oneHour:
            guard let duration = span.durationMs else { return false }
            until = (Instant(milliseconds: nowMs) + duration).milliseconds
        case .untilChange:
            until = Int64.max
        case .unrecognized:
            return false
        }
        if item.priority == .blocked {
            until = min(until, (Instant(milliseconds: nowMs) + AttentionThresholds.maxBlockedSnoozeMs).milliseconds)
        }
        snoozes[item.id] = Snooze(untilMs: until, revision: item.revision, priority: item.priority, untilChange: span == .untilChange)
        return true
    }

    /// Ends the snooze of the item.
    public mutating func unsnooze(itemID: String) {
        snoozes[itemID] = nil
    }

    // MARK: Mute

    /// Mutes or unmutes an agent.
    public mutating func setMuted(agent: String, _ muted: Bool) {
        if muted { mutedAgents.insert(agent) } else { mutedAgents.remove(agent) }
    }

    /// `true` when the agent is muted here. The user flag of the agent record is a second source: see `visibility`.
    public func isMuted(agent: String) -> Bool {
        mutedAgents.contains(agent)
    }

    // MARK: Read

    /// How the queue shows the item at `nowMs`.
    /// `flags` are the user flags of the agent record. They count as a second source for mute and snooze:
    /// the reducer writes them when it applies `agent.mute` and `agent.snooze`.
    public func visibility(of item: AttentionItem, nowMs: Int64, flags: AgentFlags = AgentFlags()) -> AttentionVisibility {
        if mutedAgents.contains(item.agent) || flags.muted { return .muted }
        if let snooze = snoozes[item.id], isSnoozed(snooze, item: item, nowMs: nowMs) {
            return .snoozed(untilMs: snooze.untilMs == Int64.max ? nil : snooze.untilMs)
        }
        if let until = flags.snoozedUntilMs, nowMs < until, item.priority != .blocked || until - nowMs <= AttentionThresholds.maxBlockedSnoozeMs {
            return .snoozed(untilMs: until)
        }
        if item.priority != .blocked, seenRevision[item.id] == item.revision { return .seen }
        return .active
    }

    private func isSnoozed(_ snooze: Snooze, item: AttentionItem, nowMs: Int64) -> Bool {
        guard nowMs < snooze.untilMs else { return false }
        // A higher tier (a lower number) wakes the item at once.
        guard item.priority >= snooze.priority else { return false }
        if snooze.untilChange, item.revision != snooze.revision { return false }
        return true
    }

    /// Forgets the seen marks and the snoozes of each item that is not in `openIDs`.
    public mutating func prune(keeping openIDs: Set<String>) {
        seenRevision = seenRevision.filter { openIDs.contains($0.key) }
        snoozes = snoozes.filter { openIDs.contains($0.key) }
    }
}

/// The queue at one time: the items by how the UI shows them.
public struct AttentionQueue: Sendable, Equatable {
    /// The items that count, ranked: by tier, then oldest first.
    public var active: [AttentionItem]
    /// The snoozed items, ranked the same way.
    public var snoozed: [AttentionItem]
    /// The items of muted agents, ranked the same way.
    public var muted: [AttentionItem]
    /// The items that the user saw, ranked the same way.
    public var seen: [AttentionItem]

    /// The number that the sidebar, the Dock badge and the menu bar item show.
    public var count: Int { active.count }

    /// Ranks items by tier, then by the time they opened (oldest first), then by `id` so the order is total.
    static func ranked(_ items: [AttentionItem]) -> [AttentionItem] {
        items.sorted {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            if $0.openedMs != $1.openedMs { return $0.openedMs < $1.openedMs }
            return $0.id < $1.id
        }
    }
}

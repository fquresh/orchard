import OrchCore

/// A change of the set of open items. The daemon turns each change into a `put` or a `del` of an `attention` entity.
public enum AttentionChange: Sendable, Equatable {
    /// A new item opened.
    case opened(AttentionItem)
    /// An open item changed: its reason, its confidence, its tier or its actions.
    case updated(AttentionItem)
    /// An item closed. The value is the item as it was.
    case closed(AttentionItem)

    /// The item of the change.
    public var item: AttentionItem {
        switch self {
        case .opened(let item), .updated(let item), .closed(let item): return item
        }
    }
}

/// One press of "Not Stuck": the daemon keeps it to tune the thresholds.
public struct AttentionFeedback: Sendable, Equatable {
    /// The heuristic id.
    public var rule: String
    /// The agent.
    public var agent: String
    /// The reason line of the item that the user rejected.
    public var evidence: String
    /// The time of the press.
    public var atMs: Int64
}

/// The attention engine: it reads the agent records over time and opens and closes attention items.
///
/// Guarantees:
/// - The engine is a value. It never reads the clock, a file or a process: each call gets the time and the data.
/// - An agent has at most one open item. A request ranks before a hidden prompt, a hidden prompt before a failure,
///   a failure before a suspect result.
/// - An agent in `ended` has no item. An agent that is missing from an evaluation loses its item and its memory.
/// - A heuristic never opens an item while the agent waits for the user, or for a usage limit or a scheduled run.
/// - The memory for each agent has a fixed limit.
public struct AttentionEngine: Sendable {
    /// The open items by agent.
    public private(set) var itemsByAgent: [String: AttentionItem] = [:]
    /// The seen, snooze and mute state.
    public private(set) var triage = AttentionTriage()

    private var memory: [String: AttentionMemory] = [:]
    private var nextSerial: Int
    private var feedback: [AttentionFeedback] = []

    /// The most feedback records that the engine keeps until the daemon takes them.
    /// Reason: a daemon that never takes them must not grow the memory.
    public static let maxPendingFeedback = 256

    /// Creates an engine. The first item gets the ID `att:<firstSerial>`.
    public init(firstSerial: Int = 1) {
        self.nextSerial = max(1, firstSerial)
    }

    /// The open items, in no fixed order. Use `queue` for the ranked view.
    public var items: [AttentionItem] { Array(itemsByAgent.values) }

    /// The open item of an agent, or `nil`.
    public func item(for agent: String) -> AttentionItem? { itemsByAgent[agent] }

    // MARK: Evaluate

    /// Reads one observation for each agent at `nowMs` and returns the changes of the set of open items.
    /// An agent that is not in `observations` is gone: its item closes and its memory goes away.
    public mutating func evaluate(_ observations: [AttentionObservation], nowMs: Int64) -> [AttentionChange] {
        var changes: [AttentionChange] = []
        var present: Set<String> = []
        for observation in observations {
            present.insert(observation.agent)
            var agentMemory = memory[observation.agent] ?? AttentionMemory()
            agentMemory.observe(observation, nowMs: nowMs)
            memory[observation.agent] = agentMemory
            let candidate = finding(for: observation, memory: agentMemory, nowMs: nowMs)
            changes.append(contentsOf: apply(candidate, to: observation, nowMs: nowMs))
        }
        for agent in itemsByAgent.keys.sorted() where !present.contains(agent) {
            if let item = itemsByAgent.removeValue(forKey: agent) { changes.append(.closed(item)) }
        }
        let ended = Set(observations.filter { $0.record.state == .ended }.map(\.agent))
        memory = memory.filter { present.contains($0.key) && !ended.contains($0.key) }
        triage.prune(keeping: Set(itemsByAgent.values.map(\.id)))
        return changes
    }

    /// The finding of one agent: the first of the ranked rules that fires.
    private func finding(for observation: AttentionObservation, memory: AttentionMemory, nowMs: Int64) -> (AttentionFinding, openedMs: Int64?)? {
        let record = observation.record
        switch record.state {
        case .ended:
            return nil
        case .needsInput:
            return (requestFinding(record), record.sinceMs)
        case .failed:
            return (failureFinding(record), record.sinceMs)
        case .suspect:
            // An adapter that says `suspect` with low confidence stays out of the queue.
            guard record.confidence != .low else { return nil }
            let rule = record.substate?.wireValue
            guard rule.map({ !memory.suppressed.contains($0) }) ?? true else { return nil }
            return (
                AttentionFinding(
                    kind: .suspect, substate: record.substate, rule: rule, confidence: record.confidence,
                    reason: evidenceLine(record.evidence, fallback: "Suspect result")), record.sinceMs
            )
        case .working:
            let candidates = [
                AttentionHeuristics.hiddenPrompt(observation, memory: memory, nowMs: nowMs),
                AttentionHeuristics.loop(observation, memory: memory, nowMs: nowMs),
                AttentionHeuristics.stall(observation, memory: memory, nowMs: nowMs),
            ].compactMap { $0 }.filter { $0.rule.map { !memory.suppressed.contains($0) } ?? true }
            // The prompt ranks first. Between a loop and a stall, the higher confidence wins and the loop wins a tie.
            if let prompt = candidates.first(where: { $0.rule == AttentionHeuristics.Rule.prompt }) { return (prompt, nil) }
            let suspects = candidates.sorted { rank($0.confidence) > rank($1.confidence) }
            return suspects.first.map { ($0, nil) }
        case .ready:
            guard let found = AttentionHeuristics.falseDone(observation, nowMs: nowMs),
                !memory.suppressed.contains(AttentionHeuristics.Rule.falseDone)
            else { return nil }
            return (found, nil)
        case .unknown, .idle, .unrecognized:
            return nil
        }
    }

    private func rank(_ confidence: Confidence) -> Int {
        switch confidence {
        case .high: return 3
        case .medium: return 2
        case .low: return 1
        case .unrecognized: return 0
        }
    }

    private func requestFinding(_ record: AgentRecord) -> AttentionFinding {
        let kind: AttentionReason
        switch record.substate {
        case .permission: kind = .permission
        case .plan: kind = .plan
        case .password: kind = .password
        case .stdin: kind = .stdin
        default: kind = .question
        }
        let fallback: String
        switch kind {
        case .permission: fallback = "Waits for approval"
        case .plan: fallback = "Waits for plan approval"
        case .password: fallback = "A child process asks for a secret"
        case .stdin: fallback = "A child process waits for input"
        default: fallback = "Waits for your answer"
        }
        return AttentionFinding(
            kind: kind, substate: record.substate, rule: nil, confidence: record.confidence,
            reason: evidenceLine(record.evidence, fallback: fallback))
    }

    private func failureFinding(_ record: AgentRecord) -> AttentionFinding {
        AttentionFinding(
            kind: .failure, substate: record.substate, rule: nil, confidence: record.confidence,
            reason: evidenceLine(record.evidence, fallback: "The turn ended with an error"))
    }

    private func evidenceLine(_ evidence: String, fallback: String) -> String {
        let line = ProgressText.cut(ProgressText.oneLine(evidence), maxCharacters: AttentionThresholds.evidenceCharacters)
        return line.isEmpty ? fallback : line
    }

    /// Compares the finding with the open item of the agent, and opens, updates or closes.
    private mutating func apply(
        _ candidate: (AttentionFinding, openedMs: Int64?)?, to observation: AttentionObservation, nowMs: Int64
    ) -> [AttentionChange] {
        let agent = observation.agent
        guard let (found, openedMs) = candidate else {
            if let item = itemsByAgent.removeValue(forKey: agent) { return [.closed(item)] }
            return []
        }
        let priority = AttentionPriority.of(kind: found.kind, confidence: found.confidence)
        let actions = Self.actions(kind: found.kind, substate: found.substate, record: observation.record)

        if var open = itemsByAgent[agent], open.kind == found.kind, open.substate == found.substate, open.rule == found.rule {
            let before = open
            if open.confidence != found.confidence || open.priority != priority { open.revision += 1 }
            open.confidence = found.confidence
            open.priority = priority
            open.reason = AttentionItem.line(found.reason)
            open.actions = actions
            guard open != before else { return [] }
            itemsByAgent[agent] = open
            return [.updated(open)]
        }

        var changes: [AttentionChange] = []
        if let old = itemsByAgent.removeValue(forKey: agent) { changes.append(.closed(old)) }
        let item = AttentionItem(
            id: "att:\(nextSerial)", agent: agent, kind: found.kind, substate: found.substate, reason: found.reason,
            openedMs: openedMs ?? nowMs, priority: priority, confidence: found.confidence, rule: found.rule, revision: 0,
            actions: actions)
        nextSerial += 1
        itemsByAgent[agent] = item
        changes.append(.opened(item))
        return changes
    }

    // MARK: Actions

    /// The actions that the UI may offer for an item, main action first, limited to what the agent supports.
    /// The table follows.
    static func actions(kind: AttentionReason, substate: AgentSubstate?, record: AgentRecord) -> [AttentionAction] {
        var list: [AttentionAction]
        switch kind {
        case .permission, .plan:
            list = [.approve, .deny, .answer, .snooze, .mute]
        case .question:
            list = [.answer, .snooze, .mute]
        case .password, .stdin:
            list = [.openTerminal, .answer, .snooze, .mute]
        case .failure:
            switch substate {
            case .crashed: list = [.resume, .open]
            case .auth: list = [.openTerminal, .retry]
            case .api, .outputLimit, .limit: list = [.retry, .open]
            default: list = [.open]
            }
            list += [.acknowledge, .snooze, .mute]
        case .suspect:
            list = [.interrupt, .open, .notStuck, .snooze, .mute]
        case .unrecognized:
            list = [.open, .snooze, .mute]
        }
        return list.filter { action in action.requiredCapability.map { record.can($0) } ?? true }
    }

    // MARK: User commands

    /// Marks the open item of the agent as seen (`agent.seen`). Returns `false` when there is none or it is blocked.
    @discardableResult
    public mutating func markSeen(agent: String) -> Bool {
        guard let item = itemsByAgent[agent] else { return false }
        return triage.markSeen(item)
    }

    /// Snoozes the open item of the agent (`agent.snooze`). Returns `false` when there is none.
    @discardableResult
    public mutating func snooze(agent: String, span: SnoozeSpan, nowMs: Int64) -> Bool {
        guard let item = itemsByAgent[agent] else { return false }
        return triage.snooze(item, span: span, nowMs: nowMs)
    }

    /// Mutes or unmutes the agent (`agent.mute`).
    public mutating func setMuted(agent: String, _ muted: Bool) {
        triage.setMuted(agent: agent, muted)
    }

    /// "Not Stuck": closes the suspect item of the agent and turns its heuristic off until the turn ends.
    /// It writes one feedback record. Returns the change, or `nil` when the agent has no suspect item.
    public mutating func notStuck(agent: String, nowMs: Int64) -> AttentionChange? {
        guard let item = itemsByAgent[agent], item.kind == .suspect, let rule = item.rule else { return nil }
        memory[agent]?.suppressed.insert(rule)
        itemsByAgent[agent] = nil
        feedback.append(AttentionFeedback(rule: rule, agent: agent, evidence: item.reason, atMs: nowMs))
        if feedback.count > Self.maxPendingFeedback { feedback.removeFirst(feedback.count - Self.maxPendingFeedback) }
        triage.prune(keeping: Set(itemsByAgent.values.map(\.id)))
        return .closed(item)
    }

    /// The feedback records since the last call. The call empties the list.
    public mutating func takeFeedback() -> [AttentionFeedback] {
        defer { feedback = [] }
        return feedback
    }

    // MARK: Queue

    /// The queue at `nowMs`: each item in its group, ranked. The count is `queue.count`.
    public func queue(nowMs: Int64) -> AttentionQueue {
        var active: [AttentionItem] = []
        var snoozed: [AttentionItem] = []
        var muted: [AttentionItem] = []
        var seen: [AttentionItem] = []
        for item in itemsByAgent.values {
            let flags = memory[item.agent]?.flags ?? AgentFlags()
            switch triage.visibility(of: item, nowMs: nowMs, flags: flags) {
            case .active: active.append(item)
            case .snoozed: snoozed.append(item)
            case .muted: muted.append(item)
            case .seen: seen.append(item)
            }
        }
        return AttentionQueue(
            active: AttentionQueue.ranked(active), snoozed: AttentionQueue.ranked(snoozed),
            muted: AttentionQueue.ranked(muted), seen: AttentionQueue.ranked(seen))
    }
}

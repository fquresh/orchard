/// An allowlisted, one-shot view of one daemon. It never serializes a record wholesale.
/// Project numbers are scoped to a snapshot. They are not session IDs or control targets.
public enum FleetSummary {
    public static func snapshot(_ replica: Replica, nowMs: Int64, includeNames: Bool = false) -> JSONValue {
        let trees = Dictionary(uniqueKeysWithValues: replica.records(WorktreeRecord.self).map { ($0.id, $0.record) })
        let agents = replica.records(AgentRecord.self).sorted {
            if $0.record.state.rank != $1.record.state.rank { return $0.record.state.rank < $1.record.state.rank }
            return $0.id < $1.id
        }
        return snapshot(records: agents.map { ($0.record, $0.record.worktree.flatMap { trees[$0] }) },
                        unreadable: replica.entities(ofKind: EntityKind.agent).count - agents.count,
                        nowMs: nowMs, includeNames: includeNames)
    }

    /// Project the same allowlist from the dashboard's already decoded records.
    public static func snapshot(
        records: [(AgentRecord, WorktreeRecord?)], unreadable: Int = 0, nowMs: Int64, includeNames: Bool = false
    ) -> JSONValue {
        var counts: [String: Int] = [:]
        var projects: [String: Int] = [:]
        var rows: [JSONValue] = []
        var dormant = 0
        for (agent, tree) in records {
            var row = ObjectWriter()
            let state = agent.state.isRecognized ? agent.state : .unknown
            counts[state.wireValue, default: 0] += 1
            row.set("state", state)
            row.set("confidence", agent.confidence.isRecognized ? agent.confidence : .low)
            if let substate = agent.substate, substate.state == state { row.set("substate", substate) }
            row.set("provider", providers.contains(agent.harness) ? agent.harness : "other")
            row.set("last_event_ms", agent.lastEventMs)
            row.set("since_ms", agent.sinceMs)
            if isDormant(agent, nowMs: nowMs) {
                dormant += 1
                row.set("dormant", true)
            }
            if let root = tree?.repoRoot ?? agent.cwd, !root.isEmpty {
                if projects[root] == nil { projects[root] = projects.count + 1 }
                row.set("project", projects[root])
                if includeNames, let leaf = root.split(separator: "/").last {
                    row.set("name", label(String(leaf)))
                }
            }
            if includeNames, let branch = tree?.branch { row.set("branch", label(branch)) }
            if let context = agent.progress?.context {
                row.set("context_tokens", context.tokens)
                if let pressure = context.pressure, pressure != .normal {
                    row.set("context_pressure", .string(pressure.rawValue))
                }
                if let limit = context.limit, limit > 0 { row.set("context_limit", limit) }
            } else if let tokens = agent.tokens, tokens.context > 0 {
                row.set("context_tokens", tokens.context)
            }
            if state == .working, let text = agent.progress?.step?.text ?? agent.activity {
                row.set("activity", activity(text))
            }
            if let plan = agent.progress?.plan, plan.total > 0 {
                row.set("plan_done", plan.done)
                row.set("plan_total", plan.total)
            }
            rows.append(row.json)
        }
        var summary: [String: JSONValue] = [
            "schema": "orchard.summary.v1", "captured_ms": .int(nowMs), "records": .int(Int64(rows.count)),
            "unreadable_records": .int(Int64(unreadable)), "dormant": .int(Int64(dormant)),
            "counts": .object(counts.mapValues { .int(Int64($0)) }), "agents": .array(rows),
        ]
        let collisions = CollisionDetector.collisions(records: records.enumerated().map {
            (String($0.offset), $0.element.0, $0.element.1)
        })
        if !collisions.isEmpty {
            summary["collisions"] = .object(Dictionary(uniqueKeysWithValues: CollisionSeverity.allCases.map { severity in
                (severity.rawValue, JSONValue.int(Int64(collisions.count { $0.severity == severity })))
            }))
        }
        return .object(summary)
    }

    // Keep the default output free of arbitrary provider strings, even from a malformed peer.
    private static let providers: Set<String> = [
        "claude-code", "hermes", "omp", "pi", "antigravity", "grok", "gemini-cli", "codex",
        "opencode", "aider", "cursor-agent", "amp", "droid", "goose",
    ]

    // Match the dashboard's dormant section, preserving the original state alongside it.
    private static func isDormant(_ agent: AgentRecord, nowMs: Int64) -> Bool {
        switch agent.state {
        case .unknown, .ended, .unrecognized: return true
        case .idle:
            if agent.substate == .dormant { return true }
            if agent.substate == .recent { return false }
            guard let since = agent.sinceMs, since >= 0, nowMs >= since else { return false }
            return nowMs - since >= 86_400_000
        default: return false
        }
    }

    // Step text can include an entire command, query or prompt. Return only a fixed verb.
    private static func activity(_ text: String) -> String? {
        let verbs = ["Reading", "Editing", "Writing", "Running", "Searching", "Listing", "Fetching",
                     "Updating", "Asking", "Presenting", "Using", "Thinking", "Waiting"]
        return verbs.first { text == $0 || text.hasPrefix($0 + " ") }?.lowercased()
    }

    // Names are opt-in. Reject absolute paths, control characters and invisible formatting.
    private static func label(_ text: String) -> String? {
        guard !text.isEmpty, text.utf8.count <= 128, !text.hasPrefix("/"), !text.hasPrefix("."),
              text.split(separator: "/").allSatisfy({ $0 != ".." }),
              text.unicodeScalars.allSatisfy({ scalar in
                  scalar.properties.isAlphabetic || scalar.properties.numericType != nil || "-_./ ".unicodeScalars.contains(scalar)
              })
        else { return nil }
        return text
    }
}

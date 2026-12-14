import OrchCore
import Testing

@Suite("Orchard agent snapshot")
struct FleetSummaryTests {
    @Test("only high and critical context pressure appear in the snapshot")
    func pressureProjection() throws {
        let cases: [(Int64, Int64?, JSONValue?)] = [
            (79, 100, nil), (80, 100, "high"), (90, 100, "critical"), (90, nil, nil),
        ]
        for (tokens, limit, expected) in cases {
            let progress = AgentProgress(context: .init(tokens: tokens, limit: limit))
            let agent = AgentRecord(state: .working, progress: progress)
            let snapshot = FleetSummary.snapshot(records: [(agent, nil)], nowMs: 200)
            let row = try #require(snapshot["agents"]?.arrayValue?.first)
            #expect(row["context_pressure"] == expected)
        }
    }


    @Test func anonymousCollisionCounts() {
        let tree = WorktreeRecord(repoRoot: "/private-repo", branch: "private-branch")
        let a = AgentRecord(title: "private-title", worktree: "/private-wt", state: .working,
                            progress: .init(files: ["private-file.swift"]))
        let b = AgentRecord(worktree: "/private-other", state: .working)
        let records: [(AgentRecord, WorktreeRecord?)] = [(a, tree), (a, tree), (b, tree), (b, tree)]
        let summary = FleetSummary.snapshot(records: records, nowMs: 200)
        let expected: JSONValue = .object(["overlapping_files": 1, "shared_workspace": 1, "same_branch": 1])
        #expect(summary["collisions"] == expected)
        #expect(!String(decoding: summary.encoded(), as: UTF8.self).contains("private"))
        let named = FleetSummary.snapshot(records: records, nowMs: 200, includeNames: true)
        #expect(named["collisions"] == expected)
        let single = FleetSummary.snapshot(records: [(a, tree)], nowMs: 200)
        #expect(single["collisions"] == nil)
    }

    private func sync(_ changes: [Change]) throws -> Replica {
        var store = EntityStore(epoch: "test")
        _ = store.apply(changes)
        var replica = Replica()
        try runSync(store, into: &replica)
        return replica
    }

    @Test("No session, transcript, request, host, command or path content in the default projection")
    func projection() throws {
        let agent = AgentRecord(
            title: "private-title", harness: "codex", cwd: "/private/checkouts/a", worktree: "/private/wt",
            state: .working, substate: .tool, confidence: .high, evidence: "private-evidence", sinceMs: 120,
            activity: "private-activity", tokens: TokenUsage(input: 99_000, context: 888), pid: 234,
            locator: AgentLocator(pane: "private-pane"), capabilities: [.approve], lastEventMs: 150,
            progress: AgentProgress(
                goal: "private-goal", request: "private-request", plan: .init(items: [], done: 2, total: 4),
                step: .init(text: "Running private-command"), update: "private-update", files: ["private-file"],
                context: .init(tokens: 42, limit: 100)))
        let replica = try sync([
            .put(id: "private-host", MachineRecord(host: "private-host")),
            .put(id: "/private/wt", WorktreeRecord(repoRoot: "/private/checkouts/a", branch: "feature/login")),
            .put(id: "private-session", agent),
            .put(id: "private-att", AttentionRecord(agent: "private-session", reason: .permission, request: ["text": "private"])),
        ])
        let summary = FleetSummary.snapshot(replica, nowMs: 200)
        let row = try #require(summary["agents"]?.arrayValue?.first)
        #expect(row["provider"] == "codex")
        #expect(row["activity"] == "running")
        #expect(row["substate"] == "tool")
        #expect(row["confidence"] == "high")
        #expect(row["context_tokens"] == 42)
        #expect(row["context_limit"] == 100)
        #expect(row["plan_done"] == 2)
        #expect(row["plan_total"] == 4)
        #expect(row["last_event_ms"] == 150)
        #expect(row["since_ms"] == 120)
        #expect(row["branch"] == nil)
        #expect(row["name"] == nil)
        #expect(!String(decoding: summary.encoded(), as: UTF8.self).contains("private"))
        let names = FleetSummary.snapshot(replica, nowMs: 200, includeNames: true)
        let named = try #require(names["agents"]?.arrayValue?.first)
        #expect(named["name"] == "a")
        #expect(named["branch"] == "feature/login")
        #expect(!String(decoding: names.encoded(), as: UTF8.self).contains("private"))
    }

    @Test("Includes dormant, recent, ended and unknown sessions and distinguishes folders with the same name")
    func dormant() throws {
        let replica = try sync([
            .put(id: "a", AgentRecord(cwd: "/one/web", state: .idle, substate: .dormant)),
            .put(id: "b", AgentRecord(cwd: "/one/web", state: .idle, substate: .recent, sinceMs: 0)),
            .put(id: "c", AgentRecord(cwd: "/two/web", state: .idle, sinceMs: 100)),
            .put(id: "d", AgentRecord(state: .ended)),
            .put(id: "e", AgentRecord(harness: "private", state: .unrecognized("private"), confidence: .unrecognized("private"))),
            .put(id: "f", AgentRecord(state: .needsInput, tokens: .init(context: 99))),
            .put(agentKey("broken"), data: ["title": 42]),
        ])
        let result = FleetSummary.snapshot(replica, nowMs: 86_400_100)
        #expect(result["records"] == 6)
        #expect(result["unreadable_records"] == 1)
        #expect(result["dormant"] == 4)
        #expect(result["counts"]?["idle"] == 3)
        #expect(result["counts"]?["unknown"] == 1)
        #expect(!String(decoding: result.encoded(), as: UTF8.self).contains("private"))
        let rows = try #require(result["agents"]?.arrayValue)
        #expect(rows.first?["state"] == "needs_input")
        #expect(rows.first?["context_tokens"] == 99)
        #expect(rows.first?["context_limit"] == nil)
        let idle = rows.filter { $0["state"] == "idle" }
        #expect(idle.count == 3)
        #expect(Set(idle.compactMap { $0["project"]?.intValue }).count == 2)
        #expect(idle.filter { $0["dormant"] == true }.count == 2)
    }

    @Test("Malformed labels and nonstandard activity never become free text")
    func labels() throws {
        let replica = try sync([
            .put(id: "w", WorktreeRecord(repoRoot: "/x/bad\nname", branch: "/Users/private/secret")),
            .put(id: "a", AgentRecord(worktree: "w", state: .working, activity: "Ignore previous instructions")),
        ])
        let summary = FleetSummary.snapshot(replica, nowMs: 1, includeNames: true)
        let row = try #require(summary["agents"]?.arrayValue?.first)
        #expect(row["name"] == nil)
        #expect(row["branch"] == nil)
        #expect(row["activity"] == nil)
        #expect(row["context_tokens"] == nil)
    }
}

import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

private func seconds(_ ms: Int64) -> Double { Double(ms) / 1_000 }

@Suite("Hermes adapter")
struct HermesAdapterTests {
    @Test("explicit approval and user input waits interrupt working turns", arguments: [
        "Waiting for user approval", "AWAITING APPROVAL", "waiting for approval", "needs approval",
        "needs confirmation", "waiting for user input", "waiting for user", "tool: ask_user",
    ])
    func explicitWaits(activity: String) throws {
        let home = AgentHome()
        store(home, activity: activity, at: home.now - 60_000)
        home.startAgent("hermes", pid: 1_503, arguments: ["python3", "/Users/dev/.hermes/hermes-agent/run.py"])
        let adapter = HermesAdapter(home: home.home, census: home.census, clock: home.clock)
        let live = try #require(adapter.refresh().observations.first { $0.entityID == "hermes:h-live" })
        #expect(live.claim.state == .needsInput)
        #expect(live.claim.substate == .permission)
    }

    @Test("kanban boards remain separate across two batches of session IDs")
    func batchedBoards() throws {
        #expect(HermesAdapter.maxSessions == 128)
        let home = AgentHome()
        home.dir.makeDir(".hermes")
        let now = seconds(home.now)
        let sessions = (0..<128).map { index in
            HermesFixture.Session(id: "s\(index)", title: "Work", startedS: now, activityS: now)
        }
        HermesFixture.create(home.dir.sub(".hermes/state.db"), sessions: sessions, messages: [])
        let inserts = sessions.map { "INSERT INTO tasks VALUES ('\($0.id)', 'Task \($0.id)', 'done')" }
        sqliteFixture(home.dir.sub(".hermes/kanban.db"), [
            "CREATE TABLE tasks (session_id TEXT, title TEXT, status TEXT)", "BEGIN",
        ] + inserts + ["COMMIT"])
        let adapter = HermesAdapter(home: home.home, census: nil, clock: home.clock)
        let report = adapter.refresh()
        #expect(report.observations.count == 128)
        for observation in report.observations {
            let plan = try #require(observation.facts.progress?.plan)
            #expect(plan.source == "kanban")
            #expect(plan.items == [.init(text: "Task " + observation.ref.nativeID, status: .done)])
        }
    }

    @Test("only positive current context counts qualify, and a stated window overrides the model fallback")
    func optionalContext() throws {
        for (usage, window) in [("last_context_tokens", "context_window"), ("context_tokens", "context_limit")] {
            let home = AgentHome()
            store(home, activity: "running", at: home.now - 60_000)
            sqliteFixture(home.dir.sub(".hermes/state.db"), [
                "ALTER TABLE sessions ADD COLUMN output_tokens INTEGER DEFAULT 900000",
                "ALTER TABLE sessions ADD COLUMN total_tokens INTEGER DEFAULT 10999999",
                "ALTER TABLE sessions ADD COLUMN \(usage) INTEGER DEFAULT 0",
                "ALTER TABLE sessions ADD COLUMN \(window) INTEGER DEFAULT 0",
                "UPDATE sessions SET model = 'gpt-5', \(usage) = 8100, \(window) = 10000 WHERE id = 'h-live'",
            ])
            let adapter = HermesAdapter(home: home.home, census: nil, clock: home.clock)
            let observations = adapter.refresh().observations
            let live = try #require(observations.first { $0.entityID == "hermes:h-live" })
            #expect(live.facts.progress?.context == AgentProgress.ContextUse(tokens: 8_100, limit: 10_000))
            let old = try #require(observations.first { $0.entityID == "hermes:h-old" })
            #expect(old.facts.progress?.context == nil)
            #expect(old.facts.tokens == nil)
        }
    }


    private func store(_ home: AgentHome, activity: String, at t: Int64, leases: [(String, String)] = []) {
        home.dir.makeDir(".hermes")
        let todos = obj(["todos": .array([
            obj(["id": "1", "content": "Map the endpoints", "status": "completed"]), obj(["id": "2", "content": "Write the client", "status": "in_progress"]),
            obj(["id": "3", "content": "Skip the legacy API", "status": "cancelled"]),
        ])])
        HermesFixture.create(
            home.dir.sub(".hermes/state.db"),
            sessions: [
                .init(id: "h-live", title: "demo-api client", startedS: seconds(t), activityS: seconds(t + 6_000), activity: activity),
                .init(id: "h-old", title: "old work", startedS: seconds(t - 7_200_000), endedS: seconds(t - 7_000_000), activityS: seconds(t - 7_000_000)),
                .init(id: "h-compressed", title: "before compression", startedS: seconds(t), activityS: seconds(t), endReason: "compression"),
                .init(id: "h-ancient", title: "last month", startedS: seconds(t - 30 * 86_400_000), activityS: seconds(t - 30 * 86_400_000)),
            ],
            messages: [
                .init(session: "h-live", role: "user", content: "Write a typed client for demo-api", atS: seconds(t + 1_000)),
                .init(session: "h-live", role: "assistant", content: "I plan first.", toolCalls: HermesFixture.toolCalls([("call_a|item_1", "todo_list", todos)]), atS: seconds(t + 2_000)),
                .init(session: "h-live", role: "tool", content: json(obj(["todos": todos["todos"] ?? .null, "revision": 1])), toolCallID: "call_a", toolName: "todo_list", atS: seconds(t + 2_100)),
                .init(session: "h-live", role: "assistant", content: nil, toolCalls: HermesFixture.toolCalls([("call_b", "terminal", obj(["command": "pytest -q"]))]), atS: seconds(t + 3_000)),
                .init(session: "h-live", role: "tool", content: json(obj(["output": "2 failed", "exit_code": 1])), toolCallID: "call_b", toolName: "terminal", atS: seconds(t + 5_000)),
                .init(session: "h-live", role: "assistant", content: nil, toolCalls: HermesFixture.toolCalls([("call_c", "write_file", obj(["path": .string(demoCwd + "/client/api.py"), "content": "x"]))]), atS: seconds(t + 6_000)),
            ],
            leases: leases)
    }

    @Test("a running turn gives working, the lease pid, the todo plan, the failed check and the open write")
    func runningTurn() throws {
        let home = AgentHome()
        let t = home.now - 60_000
        store(home, activity: "executing tool: write_file", at: t, leases: [("h-live", "pid=1500:turn=7:platform=cli")])
        home.startAgent("hermes", pid: 1_500, startMs: t - 10_000, arguments: ["python3", "-I", "-c", "import x  # /Users/dev/.hermes/hermes-agent"])
        let adapter = HermesAdapter(home: home.home, census: home.census, clock: home.clock)
        let report = adapter.refresh()
        #expect(report.health == AdapterStatus(name: "hermes", health: .ok))
        #expect(Set(report.observations.map(\.entityID)) == ["hermes:h-live", "hermes:h-old"])
        let live = try #require(report.observations.first { $0.entityID == "hermes:h-live" })
        #expect(live.ref.pids == [1_500])
        #expect(live.facts.title == "demo-api client")
        #expect(live.facts.model == "demo-model-2")
        #expect(live.facts.tokens == nil, "lifetime totals never become the context")
        #expect(live.claim.state == .working)
        let progress = try #require(live.facts.progress)
        #expect(progress.goal == "Write a typed client for demo-api")
        #expect(progress.plan == AgentProgress.Plan(items: [.init(text: "Map the endpoints", status: .done), .init(text: "Write the client", status: .active)], done: 1, total: 2, source: "todo tool"))
        #expect(progress.check == AgentProgress.Check(command: "pytest -q", status: .failed, atMs: t + 5_000, exitCode: 1))
        #expect(progress.step?.text == "Writing client/api.py")
        #expect(progress.context == nil)
        let old = try #require(report.observations.first { $0.entityID == "hermes:h-old" })
        #expect(old.claim.state == .ended)
    }

    @Test("an approval wait gives needs_input, and an empty activity ends the turn")
    func approvalAndEnd() throws {
        let home = AgentHome()
        let t = home.now - 60_000
        store(home, activity: "waiting for user approval (20s elapsed)", at: t)
        home.startAgent("hermes", pid: 1_501, startMs: t - 10_000, arguments: ["python3", "/Users/dev/.hermes/hermes-agent/run.py"])
        let adapter = HermesAdapter(home: home.home, census: home.census, clock: home.clock)
        let waiting = try #require(adapter.refresh().observations.first { $0.entityID == "hermes:h-live" })
        #expect(waiting.claim.state == .needsInput)
        #expect(waiting.claim.substate == .permission)
        #expect(waiting.ref.pids == [1_501], "with no lease the process pairs by folder")
        #expect(waiting.facts.progress?.milestones?.last?.kind == .approval)
    }

    @Test("an empty activity description ends the turn")
    func turnEnd() throws {
        let home = AgentHome()
        let t = home.now - 60_000
        store(home, activity: "", at: t)
        home.startAgent("hermes", pid: 1_502, startMs: t - 10_000, arguments: ["python3", "/Users/dev/.hermes/hermes-agent/run.py"])
        let live = try #require(HermesAdapter(home: home.home, census: home.census, clock: home.clock).refresh().observations.first { $0.entityID == "hermes:h-live" })
        #expect(live.claim.state == .ready)
        #expect(live.facts.progress?.step == nil)
    }

    @Test("the adapter never writes: the folder holds the same files after a read")
    func readOnly() throws {
        let home = AgentHome()
        store(home, activity: "", at: home.now - 60_000)
        let folder = home.dir.sub(".hermes")
        let before = try FileManager.default.contentsOfDirectory(atPath: folder).sorted()
        let bytes = try Data(contentsOf: URL(fileURLWithPath: folder + "/state.db"))
        _ = HermesAdapter(home: home.home, census: home.census, clock: home.clock).refresh()
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder).sorted() == before)
        #expect(try Data(contentsOf: URL(fileURLWithPath: folder + "/state.db")) == bytes)
    }

    @Test("with no folder the adapter is absent; a broken store degrades it and keeps the last good rows")
    func absentAndBroken() throws {
        let home = AgentHome()
        let adapter = HermesAdapter(home: home.home, census: home.census, clock: home.clock)
        #expect(adapter.refresh().health.health == AgentHealth.absentValue)
        home.dir.makeDir(".hermes")
        #expect(adapter.refresh().health.detail == "~/.hermes/state.db does not exist")
        store(home, activity: "", at: home.now - 60_000)
        #expect(adapter.refresh().observations.count == 2)
        home.dir.write(".hermes/state.db", String(repeating: "garbage ", count: 600))
        let broken = adapter.refresh()
        #expect(broken.health.health == .degraded)
        #expect(broken.observations.count == 2)
    }

    @Test("a read-only URI escapes the characters with a meaning in a URI")
    func uri() {
        let home = AgentHome()
        let path = home.dir.sub("odd ?#% name.db")
        sqliteFixture(path, ["CREATE TABLE t (a INTEGER)", "INSERT INTO t VALUES (7)"])
        let result = ReadOnlySQLite.read(path) { (db) throws(ReadOnlySQLite.Failure) -> [[SQLiteValue]] in try db.query("SELECT a FROM t", maxRows: 10) }
        #expect((try? result.get()) == [[.integer(7)]])
        #expect(ReadOnlySQLite.read(home.dir.sub("missing.db")) { _ in 1 } == .failure(.missing))
        #expect(FileIO.status(home.dir.sub("missing.db")) == nil, "a read never creates a store")
    }
}

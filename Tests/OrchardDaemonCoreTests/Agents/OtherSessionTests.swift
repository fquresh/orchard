import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

@Suite("Codex, Gemini CLI, Grok and Antigravity sessions")
struct OtherSessionTests {
    @Test("a Codex rollout gives the plan, the patched file, the failed check, the context and the turn end")
    func codex() throws {
        let home = AgentHome()
        let t = home.now - 60_000
        let id = "01234567-89ab-cdef-0123-456789abcdef"
        let plan = json(obj(["plan": .array([
            obj(["step": "Find the flake", "status": "completed"]), obj(["step": "Fix the retry", "status": "in_progress"]),
            obj(["step": "Run the tests", "status": "pending"]),
        ])]))
        home.lines(
            ".codex/sessions/2026/12/10/rollout-2026-12-10T10-00-00-\(id).jsonl",
            [
                CodexFixture.line("session_meta", at: t, obj(["id": .string(id), "cwd": .string(demoCwd), "cli_version": "0.99.0"])),
                CodexFixture.line("turn_context", at: t, obj(["cwd": .string(demoCwd), "model": "demo-codex-model"])),
                CodexFixture.event("user_message", at: t + 1_000, ["message": "Fix the flaky retry test in demo-api"]),
                CodexFixture.event("task_started", at: t + 1_000, ["model_context_window": 272_000]),
                CodexFixture.item("reasoning", at: t + 2_000, [:]),
                CodexFixture.item("function_call", at: t + 3_000, ["name": "update_plan", "arguments": .string(plan), "call_id": "c1"]),
                CodexFixture.item("function_call_output", at: t + 3_100, ["call_id": "c1", "output": "Plan updated"]),
                CodexFixture.item(
                    "custom_tool_call", at: t + 4_000,
                    ["name": "apply_patch", "call_id": "c2", "input": "*** Begin Patch\n*** Update File: Sources/Retry.swift\n@@\n-a\n+b\n*** End Patch"]),
                CodexFixture.item("custom_tool_call_output", at: t + 4_100, ["call_id": "c2", "output": "Success"]),
                CodexFixture.item("function_call", at: t + 5_000, ["name": "exec_command", "arguments": .string(json(obj(["cmd": "cargo test"]))), "call_id": "c3"]),
                CodexFixture.item("function_call_output", at: t + 9_000, ["call_id": "c3", "output": "Process exited with code 101\nfailures: retry"]),
                CodexFixture.event("token_count", at: t + 9_100, ["info": obj(["last_token_usage": obj(["total_tokens": 30_000]), "model_context_window": 272_000])]),
                CodexFixture.event("agent_message", at: t + 10_000, ["message": "The retry test still fails. I look at the timer next."]),
                CodexFixture.event("task_complete", at: t + 10_000, [:]),
            ])
        home.startAgent("codex", pid: 1_100, startMs: t - 1_000)
        let adapter = SessionLogAdapter(format: CodexSessionFormat(codexHome: home.home + "/.codex"), census: home.census, clock: home.clock)
        let report = adapter.refresh()
        let observation = try #require(report.observations.first)
        #expect(observation.entityID == "codex:" + id)
        #expect(observation.facts.harnessVersion == "0.99.0")
        #expect(observation.facts.model == "demo-codex-model")
        #expect(observation.claim.state == .ready)
        #expect(observation.ref.pids == [1_100])
        let progress = try #require(observation.facts.progress)
        #expect(progress.goal == "Fix the flaky retry test in demo-api")
        #expect(
            progress.plan
                == AgentProgress.Plan(
                    items: [.init(text: "Find the flake", status: .done), .init(text: "Fix the retry", status: .active), .init(text: "Run the tests", status: .pending)],
                    done: 1, total: 3, source: "plan tool"))
        #expect(progress.files == ["Sources/Retry.swift"])
        #expect(progress.check == AgentProgress.Check(command: "cargo test", status: .failed, atMs: t + 9_000, exitCode: 101))
        #expect(progress.context == AgentProgress.ContextUse(tokens: 30_000, limit: 272_000))
        #expect(progress.counts == AgentProgress.Counts(turns: 1, toolCalls: 3, filesEdited: 1, commands: 1, errors: 1))
        #expect(progress.update == "The retry test still fails.")
        #expect(progress.step == nil)
        #expect(report.health.detail == AgentHealth.experimentalNote)
    }

    @Test("a Gemini chat reports a rewritten record once, and the folder comes from .project_root")
    func gemini() throws {
        let home = AgentHome()
        let t = home.now - 30_000
        home.dir.write(".gemini/tmp/demo-api/.project_root", demoCwd + "\n")
        let todos = obj(["todos": .array([obj(["description": "Add the checks", "status": "in_progress"]), obj(["description": "Test them", "status": "pending"])])])
        let first = obj(["id": "w1", "name": "write_todos", "args": todos, "status": "scheduled"])
        let done = obj(["id": "w1", "name": "write_todos", "args": todos, "status": "success", "result": .array([])])
        let test = obj(["id": "s1", "name": "run_shell_command", "args": obj(["command": "npm test"]), "status": "scheduled"])
        func model(_ calls: [JSONValue], at ms: Int64) -> String {
            json(obj(["id": "m2", "timestamp": .string(iso(ms)), "type": "gemini", "content": "", "toolCalls": .array(calls), "tokens": obj(["input": 5_000, "output": 40]), "model": "gemini-3-pro"]))
        }
        home.lines(
            ".gemini/tmp/demo-api/chats/session-2026-12-10T10-00-abcd1234.jsonl",
            [
                json(obj(["sessionId": "gem-1", "projectHash": "h", "startTime": .string(iso(t)), "lastUpdated": .string(iso(t)), "kind": "main"])),
                json(obj(["id": "m1", "timestamp": .string(iso(t + 1_000)), "type": "user", "content": .array([obj(["text": "Add input checks to demo-api"])])])),
                model([first], at: t + 2_000),
                model([done, test], at: t + 3_000),
                json(obj(["$set": obj(["lastUpdated": .string(iso(t + 3_000))])])),
            ])
        home.startAgent("gemini", pid: 1_300, startMs: t - 1_000, arguments: ["node", "/opt/lib/node_modules/@google/gemini-cli/dist/index.js"])
        let adapter = SessionLogAdapter(format: GeminiSessionFormat(home: home.home), census: home.census, clock: home.clock)
        let observation = try #require(adapter.refresh().observations.first)
        #expect(observation.ref.sessionID == "gem-1")
        #expect(observation.facts.cwd == demoCwd)
        #expect(observation.facts.harness == "gemini-cli")
        #expect(observation.claim.state == .working)
        let progress = try #require(observation.facts.progress)
        #expect(progress.counts?.toolCalls == 2)
        #expect(progress.plan?.items.map(\.text) == ["Add the checks", "Test them"])
        #expect(progress.step?.text == "Running npm test")
        #expect(progress.check?.status == .running)
        #expect(progress.context == AgentProgress.ContextUse(tokens: 5_000, limit: 1_048_576))
    }

    @Test("a Grok session takes its pid from active_sessions.json and joins the chunks of a message")
    func grok() throws {
        let home = AgentHome()
        let t = home.now - 20_000
        home.dir.write(
            ".grok/active_sessions.json",
            json(.array([obj(["session_id": "grok-s1", "pid": 1_200, "cwd": .string(demoCwd), "opened_at": .string(iso(t))])])))
        func update(_ members: KeyValuePairs<String, JSONValue>) -> String {
            json(obj(["sessionId": "grok-s1", "update": obj(members)]))
        }
        let path = ".grok/sessions/%2FUsers%2Fdev%2Fsrc%2Fdemo-api/grok-s1/updates.jsonl"
        home.lines(
            path,
            [
                update(["sessionUpdate": "user_message_chunk", "content": obj(["type": "text", "text": "Speed up the "])]),
                update(["sessionUpdate": "user_message_chunk", "content": obj(["type": "text", "text": "demo-api build"])]),
                update(["sessionUpdate": "agent_thought_chunk", "content": obj(["type": "text", "text": "x"])]),
                update(["sessionUpdate": "plan", "entries": .array([obj(["content": "Profile the build", "status": "completed"]), obj(["content": "Cache the deps", "status": "in_progress"])])]),
                update(["sessionUpdate": "tool_call", "toolCallId": "g1", "title": "Run make", "kind": "execute", "status": "pending", "rawInput": obj(["command": "make build"])]),
                update(["sessionUpdate": "agent_message_chunk", "content": obj(["type": "text", "text": "Profiling shows"])]),
                update(["sessionUpdate": "agent_message_chunk", "content": obj(["type": "text", "text": " the deps step is slow. Next I cache it."])]),
            ])
        home.startAgent("grok", pid: 1_200, startMs: t - 2_000, arguments: ["/Users/dev/.grok/downloads/grok-macos-aarch64"])
        home.startAgent("grok", pid: 1_201, startMs: t - 2_000, cwd: "/Users/dev/src/other")
        let adapter = SessionLogAdapter(format: GrokSessionFormat(grokHome: home.home + "/.grok"), census: home.census, clock: home.clock)
        let observation = try #require(adapter.refresh().observations.first)
        #expect(observation.entityID == "grok:grok-s1")
        #expect(observation.ref.pids == [1_200])
        #expect(observation.facts.cwd == demoCwd)
        #expect(observation.claim.state == .working)
        let progress = try #require(observation.facts.progress)
        #expect(progress.goal == "Speed up the demo-api build")
        #expect(progress.plan == AgentProgress.Plan(items: [.init(text: "Profile the build", status: .done), .init(text: "Cache the deps", status: .active)], done: 1, total: 2, source: "plan"))
        #expect(progress.step?.text == "Running make build")
        #expect(progress.update == "Profiling shows the deps step is slow.")
        #expect(progress.check?.status == .running)
        home.dir.append(path, update(["sessionUpdate": "tool_call_update", "toolCallId": "g1", "status": "completed", "rawOutput": obj(["exit_code": 0, "stdout": "ok"])]) + "\n")
        let after = try #require(adapter.refresh().observations.first?.facts.progress)
        #expect(after.check == AgentProgress.Check(command: "make build", status: .passed, atMs: nil, exitCode: 0))
    }

    @Test("a quiet Grok turn with no end record and no open tool is unknown, not working")
    func grokQuiet() throws {
        let home = AgentHome()
        let t = home.now - 600_000
        home.dir.write(".grok/active_sessions.json", json(.array([obj(["session_id": "grok-s2", "pid": 1_210, "cwd": .string(demoCwd)])])))
        let path = home.lines(
            ".grok/sessions/%2FUsers%2Fdev%2Fsrc%2Fdemo-api/grok-s2/updates.jsonl",
            [json(obj(["update": obj(["sessionUpdate": "user_message_chunk", "content": obj(["type": "text", "text": "hi"])])])),
             json(obj(["update": obj(["sessionUpdate": "agent_message_chunk", "content": obj(["type": "text", "text": "Hello."])])]))])
        setModified(path, ms: t)
        home.startAgent("grok", pid: 1_210, startMs: t - 1_000)
        let adapter = SessionLogAdapter(format: GrokSessionFormat(grokHome: home.home + "/.grok"), census: home.census, clock: home.clock)
        #expect(try #require(adapter.refresh().observations.first).claim.state == .unknown)
    }

    @Test("an Antigravity conversation takes its title and folder from the summary store and its steps from the transcript")
    func antigravity() throws {
        let home = AgentHome()
        let t = home.now - 40_000
        let cid = "c0ffee00-1111-2222-3333-444455556666"
        home.dir.makeDir(".gemini/antigravity-cli")
        sqliteFixture(
            home.dir.sub(".gemini/antigravity-cli/conversation_summaries.db"),
            [
                "CREATE TABLE conversation_summaries (conversation_id TEXT, title TEXT, step_count INTEGER, workspace_uris TEXT, status TEXT)",
                "INSERT INTO conversation_summaries VALUES ('\(cid)', 'Demo API docs', 6, '[\"file:///Users/dev/src/demo-api\"]', 'CASCADE_RUN_STATUS_IDLE')",
            ])
        func step(_ index: Int, _ type: String, at ms: Int64, _ extra: KeyValuePairs<String, JSONValue> = [:]) -> String {
            var members: [String: JSONValue] = ["step_index": .int(Int64(index)), "type": .string(type), "status": "DONE", "created_at": .string(iso(ms))]
            for (key, value) in extra { members[key] = value }
            return json(.object(members))
        }
        let steps = obj(["steps": .array([obj(["title": "Outline", "status": "done"]), obj(["title": "Write", "status": "in_progress"])])])
        home.lines(
            ".gemini/antigravity-cli/brain/\(cid)/.system_generated/logs/transcript.jsonl",
            [
                step(0, "USER_INPUT", at: t, ["content": "Write the API docs for demo-api"]),
                step(1, "PLANNER_RESPONSE", at: t + 1_000, ["content": "I start with a plan.", "model": "demo-agy-model", "input_tokens": 7_000, "cache_read_tokens": 1_000, "tool_calls": .array([obj(["name": "update_steps", "args": steps])])]),
                step(2, "GENERIC", at: t + 1_500, ["content": "Steps updated"]),
                step(3, "PLANNER_RESPONSE", at: t + 2_000, ["tool_calls": .array([AntigravityFixture.call("write_file", ["TargetFile": demoCwd + "/docs/api.md"])])]),
                step(4, "GENERIC", at: t + 2_500, ["content": "File written"]),
                step(5, "PLANNER_RESPONSE", at: t + 3_000, ["content": "The docs are written. Review them."]),
            ])
        home.startAgent("agy", pid: 1_400, startMs: t - 1_000)
        let adapter = SessionLogAdapter(format: AntigravitySessionFormat(home: home.home), census: home.census, clock: home.clock)
        let observation = try #require(adapter.refresh().observations.first)
        #expect(observation.entityID == "agy:" + cid)
        #expect(observation.facts.title == "Demo API docs")
        #expect(observation.facts.cwd == demoCwd)
        #expect(observation.facts.harness == "antigravity")
        #expect(observation.ref.pids == [1_400])
        #expect(observation.claim.state == .ready)
        let progress = try #require(observation.facts.progress)
        #expect(progress.plan?.done == 1)
        #expect(progress.plan?.total == 2)
        #expect(progress.files == ["docs/api.md"])
        #expect(progress.context?.tokens == 8_000)
        #expect(progress.update == "The docs are written.")
    }

    @Test("an Antigravity model error (ERROR_MESSAGE) gives the state failed, and a USER_EXPLICIT step is the goal")
    func antigravityModelError() throws {
        let home = AgentHome()
        let t = home.now - 40_000
        let cid = "d0ffee00-1111-2222-3333-444455556677"
        // The summary store gives the folder, so the process of the session pairs with it.
        home.dir.makeDir(".gemini/antigravity-cli")
        sqliteFixture(
            home.dir.sub(".gemini/antigravity-cli/conversation_summaries.db"),
            [
                "CREATE TABLE conversation_summaries (conversation_id TEXT, title TEXT, workspace_uris TEXT)",
                "INSERT INTO conversation_summaries VALUES ('\(cid)', 'Checks', '[\"file:///Users/dev/src/demo-api\"]')",
            ])
        home.lines(
            ".gemini/antigravity-cli/brain/\(cid)/.system_generated/logs/transcript.jsonl",
            [
                AntigravityFixture.step(0, "USER_EXPLICIT", at: t, ["content": "Run the checks on demo-api"]),
                AntigravityFixture.step(1, "PLANNER_RESPONSE", at: t + 1_000, ["tool_calls": .array([AntigravityFixture.call("run_command", ["CommandLine": "swift test"])])]),
                AntigravityFixture.step(2, "GENERIC", at: t + 2_000, ["content": "Exit code 1"]),
                AntigravityFixture.step(3, "ERROR_MESSAGE", at: t + 3_000, status: "ERROR", ["error": "Quota exceeded for demo-agy-model"]),
            ])
        home.startAgent("agy", pid: 1_401, startMs: t - 1_000)
        let adapter = SessionLogAdapter(format: AntigravitySessionFormat(home: home.home), census: home.census, clock: home.clock)
        let observation = try #require(adapter.refresh().observations.first)
        #expect(observation.entityID == "agy:" + cid)
        #expect(observation.claim.state == .failed)
        #expect(observation.claim.substate == .api)
        let progress = try #require(observation.facts.progress)
        #expect(progress.goal == "Run the checks on demo-api")
        #expect(progress.milestones?.last == AgentProgress.Milestone(kind: .error, atMs: t + 3_000, text: "Model request failed: Quota exceeded for demo-agy-model"))
        #expect(progress.check?.command == "swift test")
        #expect(progress.check?.exitCode == 1)
    }

    @Test("Antigravity arguments lose their JSON quotes, and a final model step with no status ends the turn")
    func antigravityQuotedArguments() throws {
        let home = AgentHome()
        let t = home.now - 40_000
        let cid = "e0ffee00-1111-2222-3333-444455556688"
        home.dir.makeDir(".gemini/antigravity-cli")
        sqliteFixture(
            home.dir.sub(".gemini/antigravity-cli/conversation_summaries.db"),
            [
                "CREATE TABLE conversation_summaries (conversation_id TEXT, title TEXT, workspace_uris TEXT)",
                "INSERT INTO conversation_summaries VALUES ('\(cid)', 'Cache fix', '[\"file:///Users/dev/src/demo-api\"]')",
            ])
        home.lines(
            ".gemini/antigravity-cli/brain/\(cid)/.system_generated/logs/transcript.jsonl",
            [
                AntigravityFixture.step(0, "USER_INPUT", at: t, ["content": "Fix the cache in demo-api"]),
                AntigravityFixture.step(1, "PLANNER_RESPONSE", at: t + 1_000, ["tool_calls": .array([AntigravityFixture.call("edit_file", ["TargetFile": demoCwd + "/Sources/Cache.swift"])])]),
                AntigravityFixture.step(2, "GENERIC", at: t + 1_500, ["content": "Edited"]),
                AntigravityFixture.step(3, "PLANNER_RESPONSE", at: t + 2_000, ["tool_calls": .array([AntigravityFixture.call("run_command", ["CommandLine": "swift test"])])]),
                AntigravityFixture.step(4, "GENERIC", at: t + 2_500, ["content": "Exit code 0"]),
                AntigravityFixture.step(5, "PLANNER_RESPONSE", at: t + 3_000, status: nil, ["content": "The cache is fixed."]),
            ])
        home.startAgent("agy", pid: 1_402, startMs: t - 1_000)
        let adapter = SessionLogAdapter(format: AntigravitySessionFormat(home: home.home), census: home.census, clock: home.clock)
        let observation = try #require(adapter.refresh().observations.first)
        #expect(observation.claim.state == .ready)
        #expect(observation.facts.cwd == demoCwd)
        let progress = try #require(observation.facts.progress)
        #expect(progress.goal == "Fix the cache in demo-api")
        #expect(progress.files == ["Sources/Cache.swift"])
        #expect(progress.check?.command == "swift test")
        #expect(progress.check?.exitCode == 0)
        #expect(progress.update == "The cache is fixed.")
        #expect(progress.counts?.toolCalls == 2)
    }

    @Test("a Grok session takes its title, model and folder from summary.json, and a long group folder names its path in .cwd")
    func grokSummary() throws {
        let home = AgentHome()
        // The encoded cwd was over 255 bytes, so Grok names the group with a slug and a hash, and writes the real path to `.cwd`.
        let longGroup = "demo-api-0123456789abcdef-1a2b3c4d"
        home.dir.write(".grok/sessions/\(longGroup)/.cwd", demoCwd + "\n")
        home.dir.write(
            ".grok/sessions/\(longGroup)/grok-s3/summary.json",
            json(obj(["info": obj(["session_id": "grok-s3"]), "generated_title": "Refactor the cache", "current_model_id": "demo-grok-model", "num_messages": 4])))
        home.lines(
            ".grok/sessions/\(longGroup)/grok-s3/updates.jsonl",
            [
                json(obj(["sessionId": "grok-s3", "update": obj(["sessionUpdate": "user_message_chunk", "content": obj(["type": "text", "text": "Refactor the demo-api cache"])])])),
                json(obj(["sessionId": "grok-s3", "update": obj(["sessionUpdate": "agent_message_chunk", "content": obj(["type": "text", "text": "Refactoring now."])])])),
            ])
        // A folder that decodes to another path: the summary's own folder wins over the decoded name.
        home.dir.write(
            ".grok/sessions/%2FUsers%2Fdev%2Fsrc%2Fold/grok-s4/summary.json",
            json(obj(["info": obj(["session_id": "grok-s4", "cwd": .string(demoCwd)]), "generated_title": "Old folder"])))
        home.lines(
            ".grok/sessions/%2FUsers%2Fdev%2Fsrc%2Fold/grok-s4/updates.jsonl",
            [json(obj(["sessionId": "grok-s4", "update": obj(["sessionUpdate": "agent_message_chunk", "content": obj(["type": "text", "text": "Hi."])])]))])
        let adapter = SessionLogAdapter(format: GrokSessionFormat(grokHome: home.home + "/.grok"), census: home.census, clock: home.clock)
        let observations = adapter.refresh().observations
        let first = try #require(observations.first { $0.entityID == "grok:grok-s3" })
        #expect(first.facts.title == "Refactor the cache")
        #expect(first.facts.model == "demo-grok-model")
        #expect(first.facts.cwd == demoCwd)
        let second = try #require(observations.first { $0.entityID == "grok:grok-s4" })
        #expect(second.facts.cwd == demoCwd)
        #expect(second.facts.title == "Old folder")
    }

    @Test("each format is absent with no store, and survives a file of garbage")
    func absentAndGarbage() {
        let home = AgentHome()
        let adapters: [any AgentAdapter] = [
            SessionLogAdapter(format: CodexSessionFormat(codexHome: home.home + "/.codex"), census: home.census, clock: home.clock),
            SessionLogAdapter(format: GeminiSessionFormat(home: home.home), census: home.census, clock: home.clock),
            SessionLogAdapter(format: GrokSessionFormat(grokHome: home.home + "/.grok"), census: home.census, clock: home.clock),
            SessionLogAdapter(format: AntigravitySessionFormat(home: home.home), census: home.census, clock: home.clock),
        ]
        for adapter in adapters {
            #expect(adapter.refresh().health.health == AgentHealth.absentValue, "\(adapter.name)")
        }
        let garbage = (0..<50).map { index in index % 2 == 0 ? "\u{0}\u{1}garbage \(index)" : json(obj(["type": .int(3), "payload": .array([])])) }
        home.lines(".codex/sessions/2026/12/10/rollout-2026-12-10T10-00-00-01234567-89ab-cdef-0123-456789abcdef.jsonl", garbage)
        home.lines(".gemini/tmp/x/chats/session-a.jsonl", garbage)
        home.lines(".grok/sessions/%2Fx/s/updates.jsonl", garbage)
        home.dir.write(".grok/active_sessions.json", "{broken")
        home.lines(".gemini/antigravity-cli/brain/c/.system_generated/logs/transcript.jsonl", garbage)
        home.dir.write(".gemini/antigravity-cli/conversation_summaries.db", "not a database")
        for adapter in adapters {
            let report = adapter.refresh()
            #expect(report.health.health != AgentHealth.absentValue, "\(adapter.name)")
            #expect(report.observations.allSatisfy { $0.facts.progress == nil }, "\(adapter.name)")
        }
    }
}

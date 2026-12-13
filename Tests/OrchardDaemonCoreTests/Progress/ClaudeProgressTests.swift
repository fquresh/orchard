import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

/// Transcript lines of Claude Code with a tool result text. All content is invented.
private enum ProgressLine {
    static func result(id: String, at ms: Int64, text: String, isError: Bool = false) -> String {
        """
        {"type":"user","uuid":"r-\(ms)","timestamp":"\(isoTime(ms))","isSidechain":false,\
        "message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\(id)","is_error":\(isError),\
        "content":\(jsonString(text))}]}}
        """
    }

    static func text(_ text: String, at ms: Int64, message: String) -> String {
        Line.assistantText(text, at: ms, message: message, request: "req-" + message, stop: nil)
    }

    static func tool(_ name: String, id: String, input: String, at ms: Int64, message: String) -> String {
        Line.toolUse(name, id: id, input: input, at: ms, message: message, request: "req-" + message)
    }
}

private let session = "5e551011-aaaa-4bbb-8ccc-000000000001"
private let cwd = "/Users/dev/src/demo-api"

/// A turn with a todo list of 5 items (2 done), an edit, a commit and a test run that still runs.
private func demoTurn(at t: Int64) -> [String] {
    let todos = """
        {"todos":[\
        {"content":"Read the login route","status":"completed","activeForm":"Reading the login route"},\
        {"content":"Add the **limiter** type","status":"completed","activeForm":"Adding the limiter type"},\
        {"content":"Wire the limiter into Login.swift","status":"in_progress","activeForm":"Wiring the limiter"},\
        {"content":"Run the tests","status":"pending","activeForm":"Running the tests"},\
        {"content":"Commit the change","status":"pending","activeForm":"Committing the change"}]}
        """
    return [
        Line.prompt("Add a rate limit to the **login** route of `demo-api`", at: t),
        ProgressLine.text("I will start with a plan.", at: t + 1_000, message: "m1"),
        ProgressLine.tool("TodoWrite", id: "c1", input: todos, at: t + 2_000, message: "m2"),
        ProgressLine.result(id: "c1", at: t + 2_500, text: "Todos have been modified successfully."),
        ProgressLine.tool(
            "Edit", id: "c2",
            input: "{\"file_path\":\"\(cwd)/Sources/App/Login.swift\",\"old_string\":\"a\",\"new_string\":\"b\"}",
            at: t + 3_000, message: "m3"),
        ProgressLine.result(id: "c2", at: t + 3_500, text: "The file has been updated."),
        ProgressLine.tool(
            "Bash", id: "c3", input: "{\"command\":\"git add -A && git commit -m \\\"Add the login rate limit\\\"\"}",
            at: t + 4_000, message: "m4"),
        ProgressLine.result(
            id: "c3", at: t + 4_500, text: "[main 1a2b3c4] Add the login rate limit\n 1 file changed, 12 insertions(+)"),
        ProgressLine.text(
            "Next I run the **tests** in [demo-api](https://example.com/demo-api). Then I report.", at: t + 5_000,
            message: "m5"),
        ProgressLine.tool("Bash", id: "c4", input: "{\"command\":\"./scripts/test.sh\"}", at: t + 6_000, message: "m6"),
    ]
}

/// The exact progress of `demoTurn`.
private func demoProgress(at t: Int64) -> AgentProgress {
    let goal = "Add a rate limit to the login route of demo-api"
    return AgentProgress(
        goal: goal,
        request: goal,
        plan: AgentProgress.Plan(
            items: [
                .init(text: "Read the login route", status: .done),
                .init(text: "Add the limiter type", status: .done),
                .init(text: "Wire the limiter into Login.swift", status: .active),
                .init(text: "Run the tests", status: .pending),
                .init(text: "Commit the change", status: .pending),
            ], done: 2, total: 5, source: "todo tool"),
        step: AgentProgress.Step(text: "Running ./scripts/test.sh", sinceMs: t + 6_000),
        update: "Next I run the tests in demo-api.",
        counts: AgentProgress.Counts(turns: 1, toolCalls: 4, filesEdited: 1, commands: 2, errors: 0),
        files: ["Sources/App/Login.swift"],
        check: AgentProgress.Check(command: "./scripts/test.sh", status: .running, atMs: t + 6_000),
        context: AgentProgress.ContextUse(tokens: 100, limit: 200_000),
        milestones: [
            .init(kind: .prompt, atMs: t, text: goal),
            .init(kind: .planItemDone, atMs: t + 2_000, text: "Read the login route"),
            .init(kind: .planItemDone, atMs: t + 2_000, text: "Add the limiter type"),
            .init(kind: .commit, atMs: t + 4_500, text: "Add the login rate limit"),
        ])
}

@Suite("Claude Code progress")
struct ClaudeProgressTests {
    @Test("the transcript state gives the exact progress of a turn")
    func stateProgress() {
        let t: Int64 = 1_796_904_000_000
        // The state shows paths relative to the cwd that it has while it reads.
        var withCwd = ClaudeTranscriptState()
        withCwd.cwd = cwd
        for line in demoTurn(at: t) {
            guard let value = try? JSONValue.parse(line) else { continue }
            withCwd.apply(ClaudeTranscriptParser.parse(value))
        }
        #expect(withCwd.progress == demoProgress(at: t))
    }

    @Test("the adapter puts the progress in the facts, and the reducer puts it in the record")
    func adapterProgress() throws {
        let fixture = ClaudeFixture()
        let t = fixture.clock.wallMs() - 10_000
        fixture.session(pid: 4242, id: session, cwd: cwd, status: "busy")
        fixture.transcript(id: session, cwd: cwd, demoTurn(at: t))
        let report = fixture.adapter().refresh()
        let observation = try #require(report.observations.first)
        #expect(observation.facts.progress == demoProgress(at: t))
        var reducer = AgentReducer()
        let output = reducer.reduce(report.observations, now: fixture.clock.now(), wallMs: fixture.clock.wallMs())
        #expect(output.agents.values.first?.progress == demoProgress(at: t))
    }

    @Test("the test result ends the check, and a later end of turn clears the step")
    func checkPasses() throws {
        let fixture = ClaudeFixture()
        let t = fixture.clock.wallMs() - 10_000
        fixture.session(pid: 4242, id: session, cwd: cwd, status: "busy")
        fixture.transcript(
            id: session, cwd: cwd,
            demoTurn(at: t) + [
                ProgressLine.result(id: "c4", at: t + 7_000, text: "test.sh: OK (12 tests)"),
                Line.assistantText("All **12** tests pass.", at: t + 8_000, message: "m7", request: "req-m7"),
            ])
        let progress = try #require(fixture.adapter().refresh().observations.first?.facts.progress)
        #expect(progress.check == AgentProgress.Check(command: "./scripts/test.sh", status: .passed, atMs: t + 7_000, exitCode: 0))
        #expect(progress.milestones?.last == AgentProgress.Milestone(kind: .checkPassed, atMs: t + 7_000, text: "./scripts/test.sh"))
        #expect(progress.step == nil)
        #expect(progress.update == "All 12 tests pass.")
    }

    @Test("a failed test gives the exit code and a failed milestone")
    func checkFails() throws {
        let fixture = ClaudeFixture()
        let t = fixture.clock.wallMs() - 10_000
        fixture.session(pid: 4242, id: session, cwd: cwd, status: "busy")
        fixture.transcript(
            id: session, cwd: cwd,
            demoTurn(at: t) + [ProgressLine.result(id: "c4", at: t + 7_000, text: "Exit code 2\nFAIL LoginTests", isError: true)])
        let progress = try #require(fixture.adapter().refresh().observations.first?.facts.progress)
        #expect(progress.check == AgentProgress.Check(command: "./scripts/test.sh", status: .failed, atMs: t + 7_000, exitCode: 2))
        #expect(progress.counts?.errors == 1)
        #expect(progress.milestones?.last?.kind == .checkFailed)
        #expect(progress.step?.text == "Thinking")
    }

    @Test("a permission wait shows as the step and adds one approval milestone")
    func approval() throws {
        let fixture = ClaudeFixture()
        let t = fixture.clock.wallMs() - 10_000
        fixture.session(pid: 4242, id: session, cwd: cwd, status: "waiting", waitingFor: "permission prompt")
        fixture.transcript(id: session, cwd: cwd, demoTurn(at: t))
        let adapter = fixture.adapter()
        let first = try #require(adapter.refresh().observations.first?.facts.progress)
        #expect(first.step?.text == "Waiting for approval: Bash")
        #expect(first.milestones?.last?.kind == .approval)
        fixture.clock.advance(ms: 2_000)
        let second = try #require(adapter.refresh().observations.first?.facts.progress)
        #expect(second.milestones?.filter { $0.kind == .approval }.count == 1)
    }

    @Test("task tools build the plan from TaskCreate results and TaskUpdate changes")
    func taskTools() {
        let t: Int64 = 1_796_904_000_000
        let lines = [
            Line.prompt("Split the demo-api router", at: t),
            ProgressLine.tool("TaskCreate", id: "k1", input: "{\"subject\":\"Move the routes\",\"description\":\"x\"}", at: t + 1, message: "n1"),
            ProgressLine.result(id: "k1", at: t + 2, text: "Task #1 created successfully: Move the routes"),
            ProgressLine.tool("TaskCreate", id: "k2", input: "{\"subject\":\"Update the tests\",\"description\":\"y\"}", at: t + 3, message: "n2"),
            ProgressLine.result(id: "k2", at: t + 4, text: "Task #2 created successfully: Update the tests"),
            ProgressLine.tool("TaskUpdate", id: "k3", input: "{\"taskId\":\"1\",\"status\":\"completed\"}", at: t + 5, message: "n3"),
            ProgressLine.result(id: "k3", at: t + 6, text: "Updated task #1 status"),
            ProgressLine.tool("TaskUpdate", id: "k4", input: "{\"taskId\":\"2\",\"status\":\"in_progress\"}", at: t + 7, message: "n4"),
            ProgressLine.result(id: "k4", at: t + 8, text: "Updated task #2 status"),
        ]
        let plan = fold(lines).progress.plan
        #expect(
            plan
                == AgentProgress.Plan(
                    items: [.init(text: "Move the routes", status: .done), .init(text: "Update the tests", status: .active)],
                    done: 1, total: 2, source: "task tool"))
    }

    @Test("subagent lines do not change the progress of the main conversation")
    func sidechain() {
        let t: Int64 = 1_796_904_000_000
        let state = fold([Line.prompt("main goal", at: t), Line.prompt("subagent prompt", at: t + 1, sidechain: true)])
        #expect(state.progress.goal == "main goal")
        #expect(state.progress.request == "main goal")
    }

    @Test("a background task after the turn end shows as the step")
    func backgroundStep() throws {
        let fixture = ClaudeFixture()
        let t = fixture.clock.wallMs() - 10_000
        fixture.session(pid: 4242, id: session, cwd: cwd, status: "shell")
        fixture.transcript(
            id: session, cwd: cwd,
            [Line.prompt("Start the demo-api server in the background", at: t), Line.assistantText("It runs.", at: t + 1_000, message: "b1", request: "req-b1")])
        let observation = try #require(fixture.adapter().refresh().observations.first)
        #expect(observation.claim.state == .working)
        #expect(observation.claim.substate == .background)
        #expect(observation.facts.progress?.step?.text == ClaudeCodeAdapter.backgroundStep)
    }

    @Test("a dead session has no step")
    func deadSession() throws {
        let fixture = ClaudeFixture()
        let t = fixture.clock.wallMs() - 10_000
        fixture.session(pid: 4242, id: session, cwd: cwd, status: "busy", alive: false)
        fixture.transcript(id: session, cwd: cwd, demoTurn(at: t))
        let observation = try #require(fixture.adapter().refresh().observations.first)
        #expect(observation.facts.progress?.step == nil)
    }
}

import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

/// The `procStart` text of a wall time, in the format of `ps -o lstart` in UTC.
func procStartText(_ ms: Int64) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
    return formatter.string(from: Date(timeIntervalSince1970: Double(ms) / 1_000))
}

/// A synthetic `~/.claude` folder with the parts that the adapter reads.
final class ClaudeFixture: @unchecked Sendable {
    let dir = TempDir("claude-home")
    let clock = FakeClock()
    let processes = FakeProcessTable()
    let runner = FakeProcessRunner()
    var options: ClaudeCodeOptions

    var home: String { dir.path }

    init(sessionsFolder: Bool = true) {
        options = ClaudeCodeOptions(claudeHome: dir.path)
        if sessionsFolder { dir.makeDir("sessions") }
        dir.makeDir("projects")
    }

    func adapter() -> ClaudeCodeAdapter {
        ClaudeCodeAdapter(options: options, runner: runner, processTable: processes, clock: clock)
    }

    /// Writes a session file and starts a matching live process, unless `alive` is `false`.
    @discardableResult
    func session(
        pid: Int32, id: String, cwd: String = "/home/dev/api-tests", status: String? = nil, waitingFor: String? = nil,
        entrypoint: String = "cli", startMs: Int64? = nil, alive: Bool = true, name: String? = nil
    ) -> String {
        let start = startMs ?? clock.wallMs() - 3_600_000
        var members: [String: JSONValue] = [
            "pid": .int(Int64(pid)), "sessionId": .string(id), "cwd": .string(cwd), "startedAt": .int(start + 300),
            "procStart": .string(procStartText(start)), "pidDomain": .string("darwin"), "version": .string("2.1.345"),
            "kind": .string("interactive"), "entrypoint": .string(entrypoint), "updatedAt": .int(clock.wallMs()),
            "messagingSocketPath": .string("/tmp/invented.sock"),
        ]
        if let status {
            members["status"] = .string(status)
            members["statusUpdatedAt"] = .int(clock.wallMs())
        }
        if let waitingFor { members["waitingFor"] = .string(waitingFor) }
        if let name { members["name"] = .string(name) }
        if alive { processes.set(pid: pid, startMs: start + 400) }
        return dir.write("sessions/\(pid).json", bytes: JSONValue.object(members).encoded())
    }

    /// Appends lines to the transcript of a session in the folder of its `cwd`.
    func transcript(id: String, cwd: String = "/home/dev/api-tests", _ lines: [String]) {
        let relative = "projects/" + ClaudeNames.projectSlug(cwd: cwd) + "/" + id + ".jsonl"
        if FileManager.default.fileExists(atPath: dir.sub(relative)) {
            dir.append(relative, lines.map { $0 + "\n" }.joined())
        } else {
            dir.write(relative, lines.map { $0 + "\n" }.joined())
        }
    }

    /// Creates an executable file that stands for the `claude` binary. The fake runner answers for it.
    func installBinary() -> String {
        let path = dir.write("bin/claude", "#!/bin/sh\nexit 0\n")
        chmod(path, 0o755)
        options.executables = [dir.sub("missing/claude"), path]
        return path
    }
}

private let s1 = "0a1b2c3d-1111-4222-8333-444455556666"
private let s2 = "ffff0000-1111-4222-8333-444455556666"

@Suite("ClaudeCodeAdapter")
struct ClaudeCodeAdapterTests {
    private func only(_ report: AdapterReport) -> AgentObservation? {
        #expect(report.observations.count == 1)
        return report.observations.first
    }

    @Test("with no sessions folder the adapter is down and sees no agent")
    func noFolder() {
        let fixture = ClaudeFixture(sessionsFolder: false)
        let report = fixture.adapter().refresh()
        #expect(report.observations.isEmpty)
        #expect(report.health.health == .down)
        #expect(report.watchPaths == [fixture.home])
    }

    @Test("a live session with a status gives a first-party observation")
    func liveSession() {
        let fixture = ClaudeFixture()
        fixture.session(pid: 4242, id: s1, status: "waiting", waitingFor: "permission prompt", name: "auth-fixes")
        let adapter = fixture.adapter()
        let report = adapter.refresh()
        guard let observation = only(report) else { return }
        #expect(observation.entityID == "cc:" + s1)
        #expect(observation.identity == .firstParty)
        #expect(observation.ref.sessionID == s1)
        #expect(observation.ref.pids == [4242])
        #expect(observation.ref.cwd == "/home/dev/api-tests")
        #expect(observation.claim.state == .needsInput)
        #expect(observation.claim.substate == .permission)
        #expect(observation.claim.confidence == .high)
        #expect(observation.claim.evidence == "session file: status waiting, permission prompt")
        #expect(observation.facts.title == "auth-fixes")
        #expect(observation.facts.harness == "claude-code")
        #expect(observation.facts.harnessVersion == "2.1.345")
        #expect(observation.facts.entrypoint == .cli)
        #expect(observation.facts.pid == 4242)
        #expect(report.health.health == .ok)
        #expect(report.health.detail == "session files only: no claude binary")
        #expect(report.watchPaths.contains(fixture.dir.sub("sessions")))
        #expect(report.watchPaths.contains(fixture.dir.sub("sessions/4242.json")))
        // The adapter never runs a program when no binary exists.
        #expect(fixture.runner.requests.isEmpty)
    }

    @Test("the transcript gives the model, the branch, the tokens, the activity and the timeline")
    func transcript() {
        let fixture = ClaudeFixture()
        let t = fixture.clock.wallMs() - 10_000
        fixture.session(pid: 4242, id: s1, status: "busy")
        fixture.transcript(
            id: s1,
            [
                Line.prompt("fix the login test", at: t),
                Line.toolUse("Bash", id: "c1", input: "{\"command\":\"make test\"}", at: t + 1_000, message: "m1"),
            ])
        let adapter = fixture.adapter()
        let report = adapter.refresh()
        guard let observation = only(report) else { return }
        #expect(observation.claim.state == .working)
        #expect(observation.claim.substate == .tool)
        #expect(observation.facts.model == "claude-test-1")
        #expect(observation.facts.activity == "Bash: make test")
        #expect(observation.facts.tokens == TokenUsage(input: 10, output: 20, cache: 70, context: 100))
        #expect(observation.facts.turnStartedMs == t)
        #expect(observation.facts.capabilities == [.timeline, .tokens])
        let transcriptPath = fixture.dir.sub("projects/-home-dev-api-tests/\(s1).jsonl")
        #expect(report.watchPaths.contains(transcriptPath))
        let timeline = adapter.timeline(entityID: "cc:" + s1)
        #expect(timeline?.events.map(\.kind) == [.userPrompt, .toolCall])
        #expect(timeline?.nextSeq == 3)
        #expect(adapter.timeline(entityID: "cc:other") == nil)

        // New lines arrive. The next refresh reads only them.
        fixture.transcript(id: s1, [Line.toolResult(id: "c1", at: t + 2_000), Line.assistantText("All green.", at: t + 3_000, message: "m2", request: "r2")])
        fixture.session(pid: 4242, id: s1, status: "idle")
        let second = adapter.refresh()
        guard let after = only(second) else { return }
        #expect(after.claim.state == .ready)
        #expect(after.claim.substate == .turnEnded)
        #expect(after.facts.activity == "All green.")
        #expect(adapter.timeline(entityID: "cc:" + s1)?.events.count == 4)
    }

    @Test("a transcript in another project folder is found by a search")
    func transcriptSearch() {
        let fixture = ClaudeFixture()
        fixture.session(pid: 4242, id: s1, cwd: "/home/dev/api-tests/sub", status: "busy")
        fixture.transcript(id: s1, cwd: "/home/dev/api-tests", [Line.prompt("go", at: fixture.clock.wallMs())])
        let report = fixture.adapter().refresh()
        #expect(report.watchPaths.contains(fixture.dir.sub("projects/-home-dev-api-tests/\(s1).jsonl")))
        #expect(only(report)?.facts.turnStartedMs == fixture.clock.wallMs())
    }

    @Test("a large transcript is read over several refreshes, and the state waits for the end")
    func transcriptBudget() {
        let fixture = ClaudeFixture()
        fixture.options.transcriptBudgetBytes = 100_000
        let t = fixture.clock.wallMs() - 100_000
        fixture.session(pid: 4242, id: s1, status: "busy")
        var lines = [Line.prompt("go", at: t)]
        for index in 0..<2_000 {
            lines.append(Line.assistantText("step \(index)", at: t + Int64(index), message: "m\(index)", request: "r\(index)", stop: nil))
        }
        fixture.transcript(id: s1, lines)
        let adapter = fixture.adapter()
        var report = adapter.refresh()
        #expect(report.moreWork)
        // The state does not use a transcript that is not read to its end.
        #expect(report.observations.first?.claim.substate == nil)
        var rounds = 1
        while report.moreWork && rounds < 100 {
            report = adapter.refresh()
            rounds += 1
        }
        #expect(!report.moreWork)
        #expect(rounds > 3)
        #expect(report.observations.first?.claim.substate == .thinking)
        #expect(report.observations.first?.facts.tokens?.input == 20_000)
    }

    @Test("a dead process gives ended, and a crash older than 24 h is not in the fleet")
    func deadProcess() {
        let fixture = ClaudeFixture()
        fixture.session(pid: 4242, id: s1, status: "busy", alive: false)
        let adapter = fixture.adapter()
        guard let observation = only(adapter.refresh()) else { return }
        #expect(observation.claim.state == .ended)
        #expect(observation.claim.evidence == "process 4242 is gone; the session file is stale; a turn was open")
        #expect(observation.ref.pids.isEmpty)
        #expect(observation.facts.pid == nil)
        #expect(observation.facts.capabilities.isEmpty)
        fixture.clock.advance(ms: 25 * 3_600_000)
        #expect(adapter.refresh().observations.isEmpty)
    }

    @Test("a reused pid cannot bring a dead session back")
    func pidReuse() {
        let fixture = ClaudeFixture()
        fixture.session(pid: 4242, id: s1, status: "idle", alive: false)
        // Another program got the same pid 10 min later.
        fixture.processes.set(pid: 4242, startMs: fixture.clock.wallMs() - 600_000, name: "zsh")
        guard let observation = only(fixture.adapter().refresh()) else { return }
        #expect(observation.claim.state == .ended)
        #expect(observation.claim.substate == .exited)
        #expect(observation.claim.evidence == "another process has pid 4242 now; the session file is stale")
    }

    @Test("a session whose file goes away is ended for 24 h")
    func fileGone() {
        let fixture = ClaudeFixture()
        fixture.session(pid: 4242, id: s1, status: "busy")
        let adapter = fixture.adapter()
        #expect(only(adapter.refresh())?.claim.state == .working)
        fixture.dir.remove("sessions/4242.json")
        fixture.processes.remove(pid: 4242)
        guard let observation = only(adapter.refresh()) else { return }
        #expect(observation.claim.state == .ended)
        #expect(observation.claim.substate == .exited)
        #expect(observation.claim.sinceMs == fixture.clock.wallMs())
        #expect(observation.facts.activity == nil)
        fixture.clock.advance(ms: 23 * 3_600_000)
        #expect(adapter.refresh().observations.count == 1)
        fixture.clock.advance(ms: 2 * 3_600_000)
        #expect(adapter.refresh().observations.isEmpty)
    }

    @Test("the ended list keeps the newest sessions only")
    func endedBound() {
        let fixture = ClaudeFixture()
        fixture.options.maxEnded = 3
        let adapter = fixture.adapter()
        for index in 0..<5 {
            let pid = Int32(1_000 + index)
            fixture.session(pid: pid, id: "sess-\(index)", status: "idle")
            _ = adapter.refresh()
            fixture.dir.remove("sessions/\(pid).json")
            fixture.clock.advance(ms: 1_000)
            _ = adapter.refresh()
        }
        let ids = adapter.refresh().observations.map(\.entityID)
        #expect(ids == ["cc:sess-2", "cc:sess-3", "cc:sess-4"])
    }

    @Test("a partial rewrite keeps the last good facts, and a lasting fault lowers the health")
    func partialFile() {
        let fixture = ClaudeFixture()
        fixture.session(pid: 4242, id: s1, status: "busy")
        let adapter = fixture.adapter()
        #expect(only(adapter.refresh())?.claim.state == .working)
        fixture.dir.write("sessions/4242.json", "{\"pid\":4242,\"stat")
        var report = adapter.refresh()
        #expect(only(report)?.claim.state == .working)
        #expect(report.health.health == .ok)
        fixture.clock.advance(ms: 6_000)
        report = adapter.refresh()
        #expect(only(report)?.claim.state == .working)
        #expect(report.health.health == .degraded)
        #expect(report.health.detail == "1 session files do not parse")
        fixture.session(pid: 4242, id: s1, status: "idle")
        report = adapter.refresh()
        #expect(only(report)?.claim.state == .ready)
        #expect(report.health.health == .ok)
    }

    @Test("a key file and a file of another name are never read")
    func otherFiles() {
        let fixture = ClaudeFixture()
        fixture.dir.write("sessions/4242.0a1b.key", "secret")
        fixture.dir.write("sessions/notes.json", "{}")
        fixture.dir.makeDir("sessions/77.json")
        #expect(fixture.adapter().refresh().observations.isEmpty)
    }

    @Test("a desktop session is marked, and the reducer allows only its capabilities")
    func desktop() {
        let fixture = ClaudeFixture()
        fixture.session(pid: 4242, id: s1, status: "busy", entrypoint: "claude-desktop")
        fixture.transcript(id: s1, [Line.prompt("go", at: fixture.clock.wallMs())])
        let report = fixture.adapter().refresh()
        #expect(report.observations.first?.facts.entrypoint == .desktop)
        var reducer = AgentReducer()
        let output = reducer.reduce(report.observations, now: fixture.clock.now(), wallMs: fixture.clock.wallMs())
        let agent = output.agents["cc:" + s1]
        #expect(agent?.entrypoint == .desktop)
        #expect(agent?.capabilities.allSatisfy { Capability.desktopAllowed.contains($0) } == true)
        #expect(agent?.can(.attach) == false)
        #expect(agent?.can(.prompt) == false)
    }

    @Test("a /clear in the same process starts a new transcript")
    func clear() {
        let fixture = ClaudeFixture()
        let t = fixture.clock.wallMs()
        fixture.session(pid: 4242, id: s1, status: "busy")
        fixture.transcript(id: s1, [Line.prompt("first", at: t)])
        let adapter = fixture.adapter()
        _ = adapter.refresh()
        let before = adapter.timeline(entityID: "cc:" + s1)
        fixture.session(pid: 4242, id: s2, status: "busy")
        fixture.transcript(id: s2, [Line.prompt("second", at: t + 1)])
        let report = adapter.refresh()
        #expect(report.observations.map(\.entityID) == ["cc:" + s2])
        let after = adapter.timeline(entityID: "cc:" + s2)
        #expect(after?.events.first?.text == "second")
        #expect((after?.generation ?? 0) > (before?.generation ?? 0))
    }

    @Test("a resumed session in a new process wins against its stale file")
    func resumed() {
        let fixture = ClaudeFixture()
        fixture.session(pid: 100, id: s1, status: "busy", startMs: fixture.clock.wallMs() - 7_200_000, alive: false)
        fixture.session(pid: 200, id: s1, status: "waiting", waitingFor: "input needed")
        guard let observation = only(fixture.adapter().refresh()) else { return }
        #expect(observation.ref.pids == [200])
        #expect(observation.claim.state == .needsInput)
    }

    // MARK: - claude agents --json

    @Test("the command fills a missing status and adds background sessions")
    func agentsCommand() {
        let fixture = ClaudeFixture()
        let binary = fixture.installBinary()
        fixture.session(pid: 4242, id: s1)
        fixture.runner.on { request in
            guard request.executable == binary, request.arguments == ["agents", "--json"] else { return nil }
            return .ok(
                """
                [{"pid":4242,"sessionId":"\(s1)","status":"waiting","waitingFor":"input needed","cwd":"/home/dev/api-tests"},
                 {"id":"bg-1","kind":"background","state":"working","cwd":"/home/dev/worker","name":"nightly"}]
                """)
        }
        let adapter = fixture.adapter()
        let report = adapter.refresh()
        #expect(report.observations.count == 2)
        let main = report.observations.first { $0.entityID == "cc:" + s1 }
        #expect(main?.claim.state == .needsInput)
        #expect(main?.claim.evidence == "claude agents: status waiting, input needed")
        let background = report.observations.first { $0.entityID == "cc:bg-1" }
        #expect(background?.claim.state == .working)
        #expect(background?.claim.confidence == .high)
        #expect(background?.claim.evidence == "claude agents: state working")
        #expect(background?.facts.title == "nightly")
        #expect(report.health.health == .ok)
        #expect(report.health.detail == nil)
        #expect(fixture.runner.requests.count == 1)
        #expect(fixture.runner.requests.first?.timeoutMs == 10_000)

        // A file with no status asks for the command again after the short gap, not before.
        fixture.clock.advance(ms: 1_000)
        _ = adapter.refresh()
        #expect(fixture.runner.requests.count == 1)
        fixture.clock.advance(ms: 5_000)
        _ = adapter.refresh()
        #expect(fixture.runner.requests.count == 2)
    }

    @Test("with status in each file the command runs each 60 s only")
    func agentsInterval() {
        let fixture = ClaudeFixture()
        _ = fixture.installBinary()
        fixture.session(pid: 4242, id: s1, status: "busy")
        fixture.runner.on { _ in .ok("[]") }
        let adapter = fixture.adapter()
        for _ in 0..<59 {
            _ = adapter.refresh()
            fixture.clock.advance(ms: 1_000)
        }
        #expect(fixture.runner.requests.count == 1)
        fixture.clock.advance(ms: 1_000)
        _ = adapter.refresh()
        #expect(fixture.runner.requests.count == 2)
    }

    @Test("a failure of the command lowers the health, and the session files still work")
    func agentsFailure() {
        let fixture = ClaudeFixture()
        _ = fixture.installBinary()
        fixture.session(pid: 4242, id: s1, status: "busy")
        fixture.runner.on { _ in .timedOut }
        let report = fixture.adapter().refresh()
        #expect(only(report)?.claim.state == .working)
        #expect(report.health.health == .degraded)
        #expect(report.health.detail == "claude agents --json: no result in 10 s")

        let second = ClaudeFixture()
        _ = second.installBinary()
        second.runner.on { _ in .ok("not json") }
        let damaged = second.adapter().refresh()
        #expect(damaged.health.detail == "claude agents --json: the output does not parse (notJSON)")
    }

    @Test("an old output of the command is not used")
    func agentsStale() {
        let fixture = ClaudeFixture()
        _ = fixture.installBinary()
        fixture.session(pid: 4242, id: s1)
        let answer = Locked(true)
        fixture.runner.on { _ in
            answer.value ? .ok("[{\"pid\":4242,\"sessionId\":\"\(s1)\",\"status\":\"busy\"}]") : .failedToStart("gone")
        }
        let adapter = fixture.adapter()
        #expect(only(adapter.refresh())?.claim.state == .working)
        answer.value = false
        fixture.clock.advance(ms: 181_000)
        let report = adapter.refresh()
        #expect(only(report)?.claim.state == .unknown)
        #expect(report.health.detail == "claude agents --json: did not start (gone)")
    }
}

/// A value behind a lock, for a test handler.
final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    /// Reads and changes the value under one lock.
    func update<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.withLock { body(&stored) }
    }
}

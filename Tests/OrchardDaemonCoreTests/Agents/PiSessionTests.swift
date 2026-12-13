import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

private let ompID = "0192f3a4-5b6c-7d8e-9f00-112233445566"
private let ompPath = ".omp/agent/sessions/-src-demo-api/2026-12-10T10-00-00-000Z_\(ompID).jsonl"

private func ompAdapter(_ home: AgentHome, limits: SessionLogLimits = SessionLogLimits()) -> SessionLogAdapter<PiSessionFormat> {
    SessionLogAdapter(format: PiSessionFormat(flavor: .omp, home: home.home), census: home.census, clock: home.clock, limits: limits)
}

/// The exact progress of `PiFixture.ompTurn`.
private func ompProgress(at t: Int64) -> AgentProgress {
    let goal = "Add a cache to the router of demo-api"
    return AgentProgress(
        goal: goal, request: goal,
        plan: AgentProgress.Plan(
            items: [
                .init(text: "Read the router", status: .done), .init(text: "Add the cache layer", status: .active),
                .init(text: "Run the tests", status: .pending), .init(text: "Commit", status: .pending),
            ], done: 1, total: 4, source: "todo tool"),
        step: AgentProgress.Step(text: "Running swift test", sinceMs: t + 5_000),
        update: "The cache is in.",
        counts: AgentProgress.Counts(turns: 1, toolCalls: 4, filesEdited: 1, commands: 2, errors: 0),
        files: ["Sources/Router.swift"],
        check: AgentProgress.Check(command: "swift test", status: .running, atMs: t + 5_000),
        context: AgentProgress.ContextUse(tokens: 48_000, limit: nil),
        milestones: [
            .init(kind: .prompt, atMs: t + 1_000, text: goal),
            .init(kind: .planItemDone, atMs: t + 2_500, text: "Read the router"),
            .init(kind: .commit, atMs: t + 4_500, text: "Cache the router"),
        ])
}

@Suite("pi and omp sessions")
struct PiSessionTests {
    @Test("an omp session gives its title, its state, its process and the exact progress")
    func ompProgressExact() throws {
        let home = AgentHome()
        let t = home.now - 60_000
        home.lines(ompPath, PiFixture.ompTurn(id: ompID, at: t))
        home.startAgent("omp", pid: 700, startMs: t - 5_000)
        let report = ompAdapter(home).refresh()
        let observation = try #require(report.observations.first)
        #expect(report.observations.count == 1)
        #expect(observation.entityID == "omp:" + ompID)
        #expect(observation.identity == .firstParty)
        #expect(observation.ref.sessionID == ompID)
        #expect(observation.ref.pids == [700])
        #expect(observation.facts.title == "Cache the demo-api router")
        #expect(observation.facts.harness == "omp")
        #expect(observation.facts.model == "demo-model-1")
        #expect(observation.facts.cwd == demoCwd)
        #expect(observation.facts.activity == "Running swift test")
        #expect(observation.claim.state == .working)
        #expect(observation.claim.confidence == .medium)
        #expect(observation.claim.tier == .transcript)
        #expect(observation.facts.progress == ompProgress(at: t))
        #expect(report.health.health == .ok)
        #expect(report.health.detail == AgentHealth.verifiedNote("omp 18.8.9"))
    }

    @Test("omp is verified against its installed source, and pi stays experimental")
    func formatChecks() {
        #expect(PiSessionFormat(flavor: .omp, home: "/h").formatCheck == .installedSource("omp 18.8.9"))
        #expect(PiSessionFormat(flavor: .pi, home: "/h").formatCheck == .experimental)
    }

    @Test("the title record of omp is a 256-byte slot that still reads its title")
    func ompTitleSlot() throws {
        let line = PiFixture.title("Cache the router", at: 1_000)
        #expect(line.utf8.count == 256)
        let value = try JSONValue.parse(line, maxDepth: 4)
        #expect(value["type"]?.stringValue == "title")
        #expect(value["title"]?.stringValue == "Cache the router")
    }

    @Test("the reducer merges the process record and the session record of the same pid")
    func mergeWithProcess() throws {
        let home = AgentHome()
        let t = home.now - 60_000
        home.lines(ompPath, PiFixture.ompTurn(id: ompID, at: t))
        home.startAgent("omp", pid: 700, startMs: t - 5_000)
        home.startAgent("aider", pid: 800, arguments: ["python3", "-m", "aider"])
        let observations = ProcessAdapter(census: home.census).refresh().observations + ompAdapter(home).refresh().observations
        var reducer = AgentReducer()
        let output = reducer.reduce(observations, now: home.clock.now(), wallMs: home.now)
        #expect(output.agents.count == 2)
        let omp = try #require(output.agents["omp:" + ompID])
        #expect(omp.pid == 700)
        #expect(omp.state == .working)
        #expect(omp.progress == ompProgress(at: t))
        let aider = try #require(output.agents.values.first { $0.harness == "aider" })
        #expect(aider.state == .unknown)
        #expect(aider.progress == nil)
    }

    @Test("a session with no process and no update for 10 minutes is ended, or idle when the process table is not readable")
    func livenessRule() throws {
        let home = AgentHome()
        let t = home.now - 900_000
        let path = home.lines(ompPath, PiFixture.ompTurn(id: ompID, at: t))
        setModified(path, ms: t + 5_000)
        let adapter = ompAdapter(home)
        let ended = try #require(adapter.refresh().observations.first)
        #expect(ended.claim.state == .ended)
        #expect(ended.facts.progress?.step == nil)
        #expect(ended.facts.activity == nil)
        home.lister.setReadable(false)
        #expect(adapter.refresh().observations.first?.claim.state == .idle)
        #expect(adapter.refresh().observations.first?.claim.confidence == .low)
    }

    @Test("a recent open turn with no process found is working with low confidence")
    func recentNoProcess() throws {
        let home = AgentHome()
        home.lines(ompPath, PiFixture.ompTurn(id: ompID, at: home.now - 60_000))
        let claim = try #require(ompAdapter(home).refresh().observations.first?.claim)
        #expect(claim.state == .working)
        #expect(claim.confidence == .low)
    }

    @Test("a process that started after the last update does not pair with the old session")
    func noPairWithNewerProcess() throws {
        let home = AgentHome()
        let t = home.now - 300_000
        let path = home.lines(ompPath, PiFixture.ompTurn(id: ompID, at: t))
        setModified(path, ms: t + 5_000)
        home.startAgent("omp", pid: 701, startMs: home.now - 10_000)
        let observation = try #require(ompAdapter(home).refresh().observations.first)
        #expect(observation.ref.pids.isEmpty)
    }

    @Test("with no store the adapter is absent and costs nothing")
    func absent() {
        let home = AgentHome()
        let report = ompAdapter(home).refresh()
        #expect(report.observations.isEmpty)
        #expect(report.health.health.wireValue == "absent")
        #expect(report.health.detail == "~/.omp/agent/sessions does not exist")
        #expect(report.watchPaths.isEmpty)
        #expect(home.lister.argumentReads == 0, "an absent harness does not scan the processes")
    }

    @Test("damaged lines are skipped and counted; the rest of the file still counts")
    func brokenFile() throws {
        let home = AgentHome()
        let t = home.now - 60_000
        var lines = PiFixture.ompTurn(id: ompID, at: t)
        lines.insert("{not json", at: 3)
        lines.insert("[1,2,", at: 5)
        lines.insert(json(obj(["type": "message", "message": .string("wrong shape")])), at: 6)
        lines.insert(json(obj(["type": "message", "message": obj(["role": "assistant", "content": .int(3), "usage": .string("x")])])), at: 7)
        home.lines(ompPath, lines)
        let report = ompAdapter(home).refresh()
        let progress = try #require(report.observations.first?.facts.progress)
        #expect(progress.goal == "Add a cache to the router of demo-api")
        #expect(progress.plan?.done == 1)
        #expect(report.health.detail == AgentHealth.verifiedNote("omp 18.8.9") + "; 2 damaged lines skipped")
    }

    @Test("a huge file costs a bounded read: the head gives the goal and the tail gives the last step")
    func hugeFile() throws {
        let home = AgentHome()
        let t = home.now - 120_000
        var lines = [PiFixture.header(id: ompID, at: t), PiFixture.user("First goal of the session", at: t + 1)]
        let filler = String(repeating: "x", count: 900)
        for index in 0..<400 {
            lines.append(PiFixture.assistant([PiFixture.text("Old answer \(index). " + filler)], at: t + 10 + Int64(index), stop: "stop"))
        }
        lines.append(PiFixture.user("Now fix the login test", at: t + 50_000))
        lines.append(PiFixture.assistant([PiFixture.call("z1", "read", obj(["path": .string(demoCwd + "/Tests/LoginTests.swift")]))], at: t + 51_000, stop: "toolUse"))
        let path = home.lines(ompPath, lines)
        let size = try #require(FileIO.status(path)).size
        #expect(size > 300_000)
        var limits = SessionLogLimits()
        limits.largeFileBytes = 65_536
        limits.tailBytes = 16_384
        limits.headBytes = 8_192
        limits.budgetBytes = 8_192
        let adapter = ompAdapter(home, limits: limits)
        let first = adapter.refresh()
        #expect(first.moreWork)
        var report = first
        for _ in 0..<4 where report.moreWork { report = adapter.refresh() }
        #expect(!report.moreWork)
        let progress = try #require(report.observations.first?.facts.progress)
        #expect(progress.goal == "First goal of the session")
        #expect(progress.request == "Now fix the login test")
        #expect(progress.step?.text == "Reading Tests/LoginTests.swift")
    }

    @Test("pi is experimental, and a failed model request gives the state failed")
    func piFailed() throws {
        let home = AgentHome()
        let t = home.now - 30_000
        let id = "0192f3a4-0000-7000-8000-aaaaaaaaaaaa"
        home.lines(
            ".pi/agent/sessions/--Users-dev-src-demo-api--/2026-12-10T10-00-00-000Z_\(id).jsonl",
            [
                PiFixture.header(id: id, at: t), PiFixture.user("Rename the demo-api handler", at: t + 1_000),
                PiFixture.assistant([], at: t + 2_000, stop: "error", error: "overloaded"),
            ])
        home.startAgent("pi", pid: 900, startMs: t - 1_000)
        let adapter = SessionLogAdapter(format: PiSessionFormat(flavor: .pi, home: home.home), census: home.census, clock: home.clock)
        let report = adapter.refresh()
        let observation = try #require(report.observations.first)
        #expect(observation.entityID == "pi:" + id)
        #expect(observation.claim.state == .failed)
        #expect(observation.claim.substate == .api)
        #expect(observation.facts.progress?.milestones?.last == AgentProgress.Milestone(kind: .error, atMs: t + 2_000, text: "Model request failed: overloaded"))
        #expect(report.health.detail == AgentHealth.experimentalNote)
    }

    @Test("a tail that starts inside a file skips the partial line")
    func tailOffset() throws {
        let dir = TempDir("tail-offset")
        let path = dir.write("a.jsonl", "{\"n\":1}\n{\"n\":2}\n{\"n\":3}\n")
        var tail = TranscriptTail(path: path, startingAt: 3)
        var seen: [Int64] = []
        _ = tail.step(maxBytes: 1_000, onRestart: {}, onLine: { if let n = $0["n"]?.intValue { seen.append(n) } })
        #expect(seen == [2, 3])
        var exact = TranscriptTail(path: path, startingAt: 8)
        seen = []
        _ = exact.step(maxBytes: 1_000, onRestart: {}, onLine: { if let n = $0["n"]?.intValue { seen.append(n) } })
        #expect(seen == [3], "an offset at a line start also skips to the next newline")
    }

    @Test("pairing gives the newest process to the newest session of a folder")
    func pairing() {
        let processes = [
            AgentProcess(pid: 1, startMs: 1_000_000_000_000, agent: "pi", cwd: "/a"),
            AgentProcess(pid: 2, startMs: 1_000_000_500_000, agent: "pi", cwd: "/a"),
            AgentProcess(pid: 3, startMs: 1_000_000_000_000, agent: "pi", cwd: "/b"),
        ]
        let pairs = SessionRules.pairByFolder(
            sessions: [("/a", 1_000_000_100_000), ("/a", 1_000_000_900_000), ("/c", 1_000_000_900_000), (nil, 1_000_000_900_000)],
            processes: processes)
        #expect(pairs[1]?.pid == 2)
        #expect(pairs[0]?.pid == 1)
        #expect(pairs[2] == nil)
        #expect(pairs[3] == nil)
    }
}

import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

@Suite("Agent processes")
struct AgentProcessTests {
    @Test("the rules find each agent by its program or its script, and nothing else")
    func rules() {
        let cases: [([String], String, String?)] = [
            (["/Users/dev/.local/share/claude/versions/2.1.345"], "2.1.345", "claude"),
            (["claude", "--resume"], "claude", "claude"),
            (["/opt/homebrew/bin/omp"], "omp", "omp"),
            (["/Users/dev/.grok/downloads/grok-macos-aarch64"], "grok-macos-aarch", "grok"),
            (["node", "--no-warnings", "/opt/lib/node_modules/@google/gemini-cli/dist/index.js"], "node", "gemini"),
            (["node", "/opt/lib/node_modules/@openai/codex/bin/codex.js"], "node", "codex"),
            (["python3", "-I", "-c", "import sys; sys.path.insert(0, '/Users/dev/.hermes/hermes-agent')"], "python3", "hermes"),
            (["python3.12", "-m", "aider", "--model", "x"], "python3.12", "aider"),
            (["/usr/local/bin/agy"], "agy", "agy"),
            (["bun", "/Users/dev/.bun/bin/opencode"], "bun", "opencode"),
            (["/Applications/Claude.app/Contents/MacOS/Claude"], "Claude", nil),
            (["node", "/Users/dev/src/demo-api/server.js"], "node", nil),
            (["python3", "-m", "http.server"], "python3", nil),
            (["zsh"], "zsh", nil),
            ([], "codex", "codex"),
        ]
        for (arguments, name, expected) in cases {
            #expect(AgentProcessRules.agent(arguments: arguments, name: name) == expected, "\(arguments)")
        }
        #expect(AgentProcessRules.harness(of: "claude") == "claude-code")
        #expect(AgentProcessRules.harness(of: "omp") == "omp")
    }

    @Test("the census drops helpers of the same agent, caches its scan, and reads arguments once per process")
    func census() {
        let clock = realTimeClock()
        let lister = FakeLister()
        let census = AgentProcessCensus(lister: lister, clock: clock, minIntervalMs: 3_000)
        lister.add(pid: 100, startMs: 1_796_900_000_000, name: "omp", arguments: ["omp"], cwd: demoCwd)
        lister.add(pid: 101, parent: 100, startMs: 1_796_900_000_500, name: "omp", arguments: ["omp", "--worker"], cwd: demoCwd)
        lister.add(pid: 102, parent: 101, startMs: 1_796_900_001_000, name: "zsh", arguments: ["zsh"])
        lister.add(pid: 200, startMs: 1_796_900_000_000, name: "zsh", arguments: ["zsh"])
        let first = census.snapshot()
        #expect(first.complete)
        #expect(first.processes.map(\.pid) == [100])
        #expect(first.processes.first?.cwd == demoCwd)
        // Only the agent process costs a cwd read.
        #expect(lister.cwdReads == 1)
        lister.add(pid: 300, startMs: 1_796_900_002_000, name: "grok-macos-aarch", arguments: ["grok"], cwd: demoCwd)
        #expect(census.snapshot().processes.map(\.pid) == [100], "the cache serves calls within the interval")
        clock.advance(ms: 3_000)
        let reads = lister.argumentReads
        #expect(census.snapshot().processes.map(\.pid) == [100, 300])
        #expect(lister.argumentReads == reads + 1, "only the new process costs an argument read")
        lister.setReadable(false)
        clock.advance(ms: 3_000)
        #expect(census.snapshot() == AgentProcessSnapshot(processes: [], complete: false, atMs: clock.wallMs()))
    }

    @Test("a pid that a new process reuses does not match a session that started earlier")
    func pidReuse() {
        let snapshot = AgentProcessSnapshot(
            processes: [AgentProcess(pid: 42, startMs: 1_796_900_100_000, agent: "grok")], complete: true, atMs: 1_796_900_200_000)
        #expect(snapshot.process(pid: 42, startedBeforeMs: 1_796_900_100_000) != nil)
        #expect(snapshot.process(pid: 42, startedBeforeMs: 1_796_900_000_000) == nil)
        #expect(snapshot.process(pid: 43) == nil)
    }

    @Test("the system lister reads this test process")
    func systemLister() throws {
        let lister = SystemProcessLister()
        let pid = getpid()
        #expect(try #require(lister.allPids()).contains(pid))
        #expect(lister.entry(pid: pid)?.pid == pid)
        #expect(try #require(lister.arguments(pid: pid)).isEmpty == false)
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let cwd = getcwd(&buffer, buffer.count).map { String(cString: $0) }
        #expect(lister.cwd(pid: pid) == cwd)
        #expect(try #require(lister.cpuMs(pid: pid)) >= 0)
        #expect(lister.arguments(pid: -1) == nil)
    }

    @Test("the process adapter claims unknown, then working with low confidence while the process uses CPU")
    func processAdapter() {
        let home = AgentHome()
        home.startAgent("droid", pid: 500)
        let adapter = ProcessAdapter(census: home.census)
        let first = adapter.refresh()
        #expect(first.observations.count == 1)
        let observation = first.observations.first
        #expect(observation?.claim.state == .unknown)
        #expect(observation?.identity == .derived)
        #expect(observation?.ref.pids == [500])
        #expect(observation?.facts.harness == "droid")
        #expect(observation?.facts.cwd == demoCwd)
        home.clock.advance(ms: 10_000)
        home.lister.setCPU(pid: 500, ms: 2_000)
        let busy = adapter.refresh().observations.first?.claim
        #expect(busy?.state == .working)
        #expect(busy?.confidence == .low)
        home.clock.advance(ms: 10_000)
        #expect(adapter.refresh().observations.first?.claim.state == .unknown)
        home.lister.setReadable(false)
        home.clock.advance(ms: 10_000)
        let down = adapter.refresh()
        #expect(down.observations.isEmpty)
        #expect(down.health.health == .down)
    }
}

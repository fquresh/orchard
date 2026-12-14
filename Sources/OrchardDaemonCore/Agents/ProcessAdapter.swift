import OrchCore

/// Finds each coding agent in the process table, for agents with no richer adapter and as a join key for the rest.
///
/// Trust tier: `processTable`. The adapter knows that a process lives, its pid, its folder and its start time.
/// It never knows the turn: the claim is `unknown`, or `working` with the confidence `low` while the process uses CPU.
/// A rich adapter that names the same pid joins its record, and its claim wins.
public final class ProcessAdapter: AgentAdapter {
    public let name = "process"

    public let capabilities = AdapterCapabilities(
        discover: .exact, status: .heuristic, blocked: .none, toolCalls: .none, tokens: .none, timeline: .none, locator: .none,
        stability: .documented)

    /// The prefix of the `id` of an `agent` entity of this adapter.
    public static let idPrefix = "proc:"
    /// The share of one CPU core above which a process counts as busy. Reason: an idle agent waits on its terminal
    /// and uses well below 1 %; streaming a model answer or running a tool uses more than 5 %.
    public static let busyCPUShare = 0.05

    private struct Sample {
        var cpuMs: Int64
        var atMs: Int64
        var busy: Bool
    }

    private let census: AgentProcessCensus
    private var samples: [String: Sample] = [:]

    /// Creates the adapter.
    public init(census: AgentProcessCensus) {
        self.census = census
    }

    public func refresh() -> AdapterReport {
        let snapshot = census.snapshot()
        guard snapshot.complete else {
            samples = [:]
            return AdapterReport(
                observations: [], health: AdapterStatus(name: name, health: .down, detail: "the process table cannot be read"))
        }
        var observations: [AgentObservation] = []
        var next: [String: Sample] = [:]
        for process in snapshot.processes {
            let native = "\(process.pid)-\(process.startMs)"
            var busy = false
            if let cpu = process.cpuMs {
                if let old = samples[native] {
                    if snapshot.atMs > old.atMs {
                        let share = Double(max(0, cpu - old.cpuMs)) / Double(snapshot.atMs - old.atMs)
                        busy = share >= Self.busyCPUShare
                        next[native] = Sample(cpuMs: cpu, atMs: snapshot.atMs, busy: busy)
                    } else {
                        // The same cached snapshot: the last decision stays.
                        busy = old.busy
                        next[native] = old
                    }
                } else {
                    next[native] = Sample(cpuMs: cpu, atMs: snapshot.atMs, busy: false)
                }
            }
            let claim =
                busy
                ? StateClaim(state: .working, confidence: .low, evidence: "process table: CPU use", tier: .processTable)
                : StateClaim.unknown("process table: alive", tier: .processTable)
            let facts = AgentFacts(
                harness: AgentProcessRules.harness(of: process.agent), cwd: process.cwd, pid: process.pid,
                cpuMs: process.cpuMs)
            let ref = AgentRef(adapter: name, nativeID: native, pids: [process.pid], pidsKnown: true, cwd: process.cwd, agent: process.agent)
            observations.append(
                AgentObservation(ref: ref, entityID: Self.idPrefix + native, identity: .derived, facts: facts, claim: claim))
        }
        samples = next
        return AdapterReport(observations: observations, health: AdapterStatus(name: name, health: .ok))
    }
}

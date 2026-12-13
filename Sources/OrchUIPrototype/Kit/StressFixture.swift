// The stress fixture: a synthetic fleet of N agents on one machine, and a stream of updates.
// Each name, path and text is invented. The same seed gives the same fleet and the same updates on each run.
import Foundation
import OrchCore

/// A small deterministic random source (SplitMix64). It needs no system entropy, so each run repeats.
public nonisolated struct SeededRandom: Sendable {
    private var state: UInt64

    /// Creates the source from a seed.
    public init(seed: UInt64) {
        state = seed
    }

    /// The next 64-bit value.
    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// A value in `0..<bound`. A bound of 0 gives 0.
    public mutating func below(_ bound: Int) -> Int {
        bound <= 0 ? 0 : Int(next() % UInt64(bound))
    }

    /// One element of a non-empty array.
    public mutating func pick<T>(_ items: [T]) -> T {
        items[below(items.count)]
    }
}

/// One agent of the stress fleet, with the record and the worktree that the server publishes.
public nonisolated struct StressAgent: Sendable, Equatable {
    /// The `id` of the agent in its daemon.
    public var id: String
    /// The record of the agent.
    public var record: AgentRecord
    /// The worktree `id` and its record, or `nil` for an agent with no repo.
    public var worktree: (id: String, record: WorktreeRecord)?

    public static func == (lhs: StressAgent, rhs: StressAgent) -> Bool {
        lhs.id == rhs.id && lhs.record == rhs.record && lhs.worktree?.id == rhs.worktree?.id
            && lhs.worktree?.record == rhs.worktree?.record
    }
}

/// The stress fleet: its agents, its machine, and the update stream.
///
/// Guarantees:
/// - `make(count:seed:nowMs:)` gives `count` agents with unique `id` values. The same input gives the same fleet.
/// - The state mix follows the census, section 6g, scaled up: few agents need the user, most are idle.
/// - `updates(tick:)` changes `perTick` agents in a round robin, so each agent changes at the same rate.
public nonisolated struct StressFleet: Sendable {
    /// The machine `id` of the stress daemon.
    public static let machineID = "m-stress"
    /// The host name of the stress daemon. Invented.
    public static let host = "stress-host.local"

    /// The agents, in the order of their creation.
    public private(set) var agents: [StressAgent]
    /// The count of agents that one tick changes.
    public let perTick: Int
    /// A state move (a card that changes its section) happens each `moveEvery` ticks. 0 turns moves off.
    public let moveEvery: Int
    /// `true`: only live agents (Needs you, Failed, Suspect, Working, Ready) change, as in a real fleet.
    /// `false`: each agent changes, the worst case.
    public let liveOnly: Bool
    /// The updates of each agent in each second, and the batches in each second.
    let rate: Double
    let ticksPerSecond: Int
    private var cursor = 0
    private var random: SeededRandom

    /// The share of each state in the fleet, in parts of 200.
    /// scaled to a large fleet, with more attention items so that the attention section is not empty.
    static let mix: [(state: AgentState, substate: AgentSubstate?, parts: Int)] = [
        (.needsInput, .permission, 4), (.needsInput, .question, 2), (.failed, .api, 2), (.failed, .crashed, 1),
        (.suspect, .loop, 2), (.suspect, .stall, 1), (.working, .tool, 24), (.working, .thinking, 10),
        (.working, .background, 4), (.ready, .turnEnded, 14), (.ready, .asks, 4), (.idle, .recent, 32),
        (.idle, .dormant, 70), (.ended, .exited, 26), (.unknown, nil, 4),
    ]

    static let words = [
        "auth", "billing", "search", "checkout", "payments", "inbox", "export", "importer", "metrics", "router",
        "cache", "schema", "upload", "profile", "invoice", "session", "webhook", "queue", "parser", "renderer",
    ]
    static let tasks = ["fixes", "tests", "refactor", "spike", "docs", "perf", "audit", "cleanup", "port", "review"]
    static let repos = ["shop-api", "web-app", "infra-tools", "mobile-app", "data-pipe", "docs-site", "design-kit"]
    static let tools = ["Edit", "Read", "Bash", "Grep", "Write", "Glob"]
    static let files = ["Sources/App/Main.swift", "src/routes/index.ts", "lib/parser.rb", "docs/guide.md", "Package.swift"]

    /// Creates the fleet.
    /// - Parameters:
    ///   - count: the count of agents.
    ///   - updatesPerAgentPerSecond: how often each agent changes.
    ///   - ticksPerSecond: how often the server publishes one batch.
    ///   - movesPerSecond: how often one agent changes its state, so a card moves between sections.
    ///   - liveOnly: `true` changes only the live agents, as in a real fleet.
    ///   - seed: the seed of the random source.
    ///   - nowMs: the wall clock at the start.
    public static func make(
        count: Int, updatesPerAgentPerSecond: Double, ticksPerSecond: Int, movesPerSecond: Double, liveOnly: Bool = false,
        seed: UInt64 = 7, nowMs: Int64
    ) -> StressFleet {
        var random = SeededRandom(seed: seed)
        let total = mix.reduce(0) { $0 + $1.parts }
        var slots: [(AgentState, AgentSubstate?)] = []
        for entry in mix {
            let share = max(1, Int((Double(entry.parts) / Double(total) * Double(count)).rounded()))
            slots += Array(repeating: (entry.state, entry.substate), count: share)
        }
        while slots.count < count { slots.append((.idle, .dormant)) }
        slots = Array(slots.prefix(count))
        var agents: [StressAgent] = []
        for (index, slot) in slots.enumerated() {
            agents.append(makeAgent(index: index, state: slot.0, substate: slot.1, random: &random, nowMs: nowMs))
        }
        let perTick = max(1, Int((Double(count) * updatesPerAgentPerSecond / Double(max(1, ticksPerSecond))).rounded()))
        let moveEvery = movesPerSecond > 0 ? max(1, Int((Double(ticksPerSecond) / movesPerSecond).rounded())) : 0
        return StressFleet(
            agents: agents, perTick: perTick, moveEvery: moveEvery, liveOnly: liveOnly, rate: updatesPerAgentPerSecond,
            ticksPerSecond: max(1, ticksPerSecond), random: random)
    }

    private init(
        agents: [StressAgent], perTick: Int, moveEvery: Int, liveOnly: Bool, rate: Double, ticksPerSecond: Int,
        random: SeededRandom
    ) {
        self.agents = agents
        self.perTick = perTick
        self.moveEvery = moveEvery
        self.liveOnly = liveOnly
        self.rate = rate
        self.ticksPerSecond = ticksPerSecond
        self.random = random
    }

    /// `true` for a state whose agent sends events in a real fleet.
    static func isLive(_ state: AgentState) -> Bool {
        switch state {
        case .needsInput, .failed, .suspect, .working, .ready: return true
        default: return false
        }
    }

    static func makeAgent(
        index: Int, state: AgentState, substate: AgentSubstate?, random: inout SeededRandom, nowMs: Int64
    ) -> StressAgent {
        let name = "\(random.pick(words))-\(random.pick(tasks))-\(index)"
        let id = "cc:stress-\(index)"
        let repo: String? = index % 9 == 8 ? nil : random.pick(repos)
        let branch = "lane/\(name)"
        let ageSeconds: Int64
        switch state {
        case .idle where substate == .dormant, .ended: ageSeconds = Int64(2 + random.below(50)) * 86_400
        case .idle: ageSeconds = Int64(1 + random.below(20)) * 3_600
        case .ready: ageSeconds = Int64(1 + random.below(50)) * 60
        default: ageSeconds = Int64(5 + random.below(1_800))
        }
        let sinceMs = nowMs - ageSeconds * 1_000
        let input = Int64(20_000 + random.below(400_000))
        let worktreeID = repo.map { "wt:\($0):\(branch)" }
        let record = AgentRecord(
            title: name, harness: "claude-code", harnessVersion: "2.1.170", entrypoint: .cli, model: "claude-sonnet-5-5",
            effort: "high", cwd: repo.map { "/Users/dev/src/\($0)" } ?? "/Users/dev/scratch", worktree: worktreeID,
            state: state, substate: substate, confidence: .high, evidence: "stress fixture", sinceMs: sinceMs,
            activity: activity(state: state, substate: substate, step: 0, random: &random),
            turnStartedMs: state == .working ? sinceMs : nil,
            tokens: TokenUsage(input: input, output: input / 8, cache: input * 30, context: min(input, 180_000)),
            costUSD: Double(input) / 1_000_000 * 4.2, pid: 50_000 + Int64(index),
            locator: AgentLocator(session: "main", workspace: repo, tab: "1", pane: "p\(index)"),
            capabilities: [.prompt, .interrupt], flags: AgentFlags(seen: state != .ready), lastEventMs: sinceMs)
        let worktree = repo.map { repo in
            (
                id: "wt:\(repo):\(branch)",
                record: WorktreeRecord(
                    repoRoot: "/Users/dev/src/\(repo)", branch: branch, upstream: "origin/\(branch)", ahead: 1, behind: 0,
                    staged: Int64(random.below(4)), unstaged: Int64(random.below(9)), untracked: Int64(random.below(3)))
            )
        }
        return StressAgent(id: id, record: record, worktree: worktree)
    }

    static func activity(state: AgentState, substate: AgentSubstate?, step: Int, random: inout SeededRandom) -> String? {
        switch state {
        case .needsInput: return "Bash: swift test --filter Case\(step % 40)"
        case .failed: return "API error 529: the service is overloaded"
        case .suspect: return "Edit: \(random.pick(files)) (same edit \(3 + step % 5) times)"
        case .working where substate == .thinking: return "Thinking"
        case .working: return "\(random.pick(tools)): \(random.pick(files)) (step \(step))"
        case .ready: return "Added the change and \(step % 30) tests. All tests pass."
        case .idle, .ended, .unknown, .unrecognized: return nil
        }
    }

    /// The changes that publish the machine and each agent: worktrees first, then the agents.
    public func initialChanges(machine: MachineRecord) -> [Change] {
        var changes: [Change] = [.put(id: StressFleet.machineID, machine)]
        for agent in agents {
            if let worktree = agent.worktree { changes.append(.put(id: worktree.id, worktree.record)) }
            changes.append(.put(id: agent.id, agent.record))
        }
        return changes
    }

    /// The changes of one tick: `perTick` agents get a new activity, more tokens and a new event time.
    /// Each `moveEvery` ticks one agent also changes its state, so its card moves to another section.
    public mutating func updates(tick: Int, nowMs: Int64) -> [Change] {
        guard !agents.isEmpty else { return [] }
        var changes: [Change] = []
        let eligible = liveOnly ? agents.indices.filter { StressFleet.isLive(agents[$0].record.state) } : Array(agents.indices)
        // In live-only mode the rate applies to the live agents, so the count of changes follows the live count.
        let count = liveOnly ? Int((Double(eligible.count) * rate / Double(ticksPerSecond)).rounded()) : perTick
        changes.reserveCapacity(count + 1)
        for _ in 0..<min(count, eligible.count) {
            let index = eligible[cursor % eligible.count]
            cursor += 1
            var record = agents[index].record
            record.activity =
                StressFleet.activity(state: record.state, substate: record.substate, step: tick, random: &random)
                ?? record.activity
            if var tokens = record.tokens {
                tokens.output += 120
                tokens.context = min(200_000, tokens.context + 120)
                record.tokens = tokens
            }
            record.lastEventMs = nowMs
            agents[index].record = record
            changes.append(.put(id: agents[index].id, record))
        }
        if moveEvery > 0, tick % moveEvery == 0 {
            let index = random.below(agents.count)
            var record = agents[index].record
            switch record.state {
            case .working: (record.state, record.substate) = (.ready, .turnEnded)
            case .ready: (record.state, record.substate) = (.needsInput, .permission)
            case .needsInput: (record.state, record.substate) = (.working, .tool)
            default: (record.state, record.substate) = (.working, .thinking)
            }
            record.sinceMs = nowMs
            agents[index].record = record
            changes.append(.put(id: agents[index].id, record))
        }
        return changes
    }
}

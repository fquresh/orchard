// Synthetic fleets for tests, pictures and the fixture server.
// Each name, path and text here is invented. No value comes from a real session.
import Foundation
import OrchCore

/// One synthetic device.
public nonisolated struct FixtureMachine: Sendable, Equatable {
    /// The local name of the link to the device.
    public var daemon: DaemonID
    /// The install UUID of the daemon.
    public var machineID: String
    /// The host name.
    public var host: String
    /// The state of the Claude Code hooks.
    public var hooks: HookStatus

    /// The `machine` record of the device.
    public var record: MachineRecord {
        MachineRecord(
            host: host, os: "macOS 26.5", daemonVersion: FixtureDaemon.version,
            adapters: [AdapterStatus(name: "claude-code", health: .ok), AdapterStatus(name: "herdr", health: .ok)],
            hooks: hooks, tailnet: .running)
    }
}

/// One synthetic agent with its worktree.
public nonisolated struct FixtureAgent: Sendable, Equatable {
    /// The `id` of the agent in its daemon.
    public var id: String
    /// The device of the agent.
    public var daemon: DaemonID
    /// The record of the agent.
    public var record: AgentRecord
    /// The record of the worktree, or `nil` for an agent with no repo.
    public var worktree: WorktreeRecord?

    /// The changes that publish the agent: the worktree first, then the agent, then its attention item.
    public var changes: [Change] {
        var changes: [Change] = []
        if let worktree, let worktreeID = record.worktree { changes.append(.put(id: worktreeID, worktree)) }
        changes.append(.put(id: id, record))
        if let reason = FixtureAgent.attentionReason(record) {
            changes.append(
                .put(
                    id: "att:\(id)",
                    AttentionRecord(
                        agent: id, reason: reason, substate: record.substate, sinceMs: record.sinceMs,
                        confidence: record.confidence)))
        }
        return changes
    }

    static func attentionReason(_ record: AgentRecord) -> AttentionReason? {
        switch record.state {
        case .needsInput:
            switch record.substate {
            case .question: return .question
            case .plan: return .plan
            case .password: return .password
            case .stdin: return .stdin
            default: return .permission
            }
        case .failed: return .failure
        case .suspect: return record.confidence == .low ? nil : .suspect
        default: return nil
        }
    }
}

/// The scenes of the picture set. Each scene is one fleet in one UI state.
public nonisolated enum FleetScene: String, Sendable, CaseIterable {
    /// A live daemon with no agent.
    case emptyFleet
    /// 3 agents, none needs the user.
    case threeAgents
    /// 20 agents on 2 devices, with each state.
    case twentyAgents
    /// A fleet with 2 attention items.
    case attention
    /// One of 2 links is stale.
    case staleLink
    /// The inspector of an agent, with its timeline.
    case inspector
    /// 20 agents in the table mode.
    case table
    /// No daemon answers on the socket.
    case noDaemon
    /// The hooks are not installed, so the state detection is limited.
    case limitedDetection
    /// 2 devices, each link live, and the device list with each count.
    case twoDevices
    /// One of 2 devices is stale. 2 more peers of the tailnet show only in the device list: no daemon, not allowed.
    case staleDevice
    /// The 20 agents in a window of 900 pt.
    case fleet900
    /// The 20 agents in a window of 1280 pt, with the first card selected and the inspector open (rule I1).
    case fleet1280
    /// 4 cards side by side: Claude Code with a plan, Hermes, a plain process, and an attention card.
    case harnessCards

    /// The file name of the picture, with no appearance and no extension.
    public var fileName: String {
        switch self {
        case .emptyFleet: return "01-empty-fleet"
        case .threeAgents: return "02-three-agents"
        case .twentyAgents: return "03-twenty-agents"
        case .attention: return "04-two-attention-items"
        case .staleLink: return "05-stale-link"
        case .inspector: return "06-inspector-progress"
        case .table: return "07-table-mode"
        case .noDaemon: return "08-no-daemon"
        case .limitedDetection: return "09-limited-detection"
        case .twoDevices: return "10-two-devices"
        case .staleDevice: return "11-stale-device"
        case .fleet900: return "12-fleet-900"
        case .fleet1280: return "13-fleet-1280"
        case .harnessCards: return "14-harness-cards"
        }
    }
}

/// The synthetic data.
public nonisolated enum FleetFixtures {
    /// The fixed wall clock of each fixture: 2026-03-02 16:32:00 UTC.
    public static let nowMs: Int64 = 1_772_469_120_000
    /// The time zone of each fixture, so a picture does not depend on the machine.
    public static let timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt

    /// The first synthetic device. Its link is the local one.
    public static let laptop = FixtureMachine(daemon: .local, machineID: "m-laptop", host: "laptop.local", hooks: .installed)
    /// The second synthetic device.
    public static let worker = FixtureMachine(
        daemon: DaemonID("worker"), machineID: "m-worker", host: "worker.local", hooks: .installed)

    /// The 20 agents: each state occurs, and one agent has a state that this build does not know.
    public static let agents: [FixtureAgent] = baseAgents.map(ProgressFixtures.enrich)

    private static let baseAgents: [FixtureAgent] = [
        agent(
            "auth-fixes", laptop, .needsInput, .permission, .high, age: 4 * 60, "Bash: swift test --filter LoginFlow",
            repo: "shop-api", branch: "lane/auth-fixes", tokens: 214_000, files: (2, 5, 1),
            evidence: "hook PermissionRequest, no answer yet"),
        agent(
            "api-tests", laptop, .needsInput, .question, .high, age: 12 * 60, "Which database do the tests use: SQLite or Postgres?",
            repo: "shop-api", branch: "lane/api-tests", tokens: 88_400, files: (0, 3, 2),
            evidence: "transcript: AskUserQuestion is open"),
        agent(
            "checkout-flow", laptop, .failed, .api, .high, age: 9 * 60, "API error 529: the service is overloaded",
            repo: "web-app", branch: "feature/checkout", tokens: 402_000, files: (0, 9, 0),
            evidence: "transcript: api_error, 3 retries failed"),
        agent(
            "search-index", laptop, .suspect, .loop, .medium, age: 21 * 60, "Edit: Sources/Search/Indexer.swift (same edit 6 times)",
            repo: "shop-api", branch: "lane/search-index", tokens: 1_260_000, files: (0, 1, 0),
            evidence: "6 equal tool calls in 21 minutes"),
        agent(
            "docs-site", laptop, .working, .tool, .high, age: 2 * 60, "Edit: docs/guide/install.md",
            repo: "web-app", branch: "docs/site", tokens: 56_300, files: (1, 4, 0), evidence: "hook PreToolUse, 12 s ago"),
        agent(
            "image-resize", laptop, .working, .thinking, .high, age: 45, "Plans the resize pipeline for 4 image sizes",
            repo: "web-app", branch: "perf/images", tokens: 23_900, files: (0, 0, 0), evidence: "hook UserPromptSubmit, 45 s ago"),
        agent(
            "db-migration", laptop, .working, .subagents, .high, age: 7 * 60, "3 subagents: schema, backfill, checks",
            repo: "shop-api", branch: "lane/db-migration", tokens: 731_000, files: (4, 11, 3),
            evidence: "hook SubagentStart, 3 open"),
        agent(
            "ci-cache", laptop, .working, .background, .medium, age: 31 * 60, "Background: ./scripts/ci.sh --cache",
            repo: "infra-tools", branch: "main", tokens: 142_000, files: (0, 2, 0),
            evidence: "a background task runs, no hook for 31 minutes"),
        agent(
            "rate-limits", laptop, .ready, .turnEnded, .high, age: 3 * 60, "Added the token bucket and 14 tests. All tests pass.",
            repo: "shop-api", branch: "lane/rate-limits", tokens: 318_000, files: (6, 0, 0), evidence: "hook Stop, 3 minutes ago"),
        agent(
            "onboarding-copy", laptop, .ready, .asks, .high, age: 18 * 60, "Do you want the short text or the long text?",
            repo: "web-app", branch: "copy/onboarding", tokens: 47_100, files: (0, 2, 0),
            evidence: "hook Stop, the last text ends with a question"),
        agent(
            "log-parser", laptop, .idle, .recent, .high, age: 2 * 3_600, "Parser reads the 3 log formats.",
            repo: "infra-tools", branch: "lane/log-parser", tokens: 96_000, files: (0, 0, 0), evidence: "seen, 2 hours ago"),
        agent(
            "flaky-test-hunt", laptop, .idle, .recent, .high, age: 5 * 3_600, "Found 2 tests that depend on the clock.",
            repo: "shop-api", branch: "main", tokens: 505_000, files: (0, 1, 0), evidence: "seen, 5 hours ago"),
        agent(
            "release-notes", laptop, .idle, .dormant, .high, age: 3 * 86_400, "Wrote the notes for version 2.4.",
            repo: "web-app", branch: "main", tokens: 31_000, files: (0, 0, 0), evidence: "no event for 3 days"),
        agent(
            "old-spike", laptop, .ended, .exited, .high, age: 6 * 86_400, nil, repo: nil, branch: nil, tokens: 12_500,
            files: (0, 0, 0), evidence: "hook SessionEnd"),
        agent(
            "payments-refactor", worker, .failed, .crashed, .high, age: 3_600, "The process ended with exit code 137",
            repo: "shop-api", branch: "lane/payments", tokens: 880_000, files: (0, 14, 2),
            evidence: "the process is gone, no SessionEnd hook"),
        agent(
            "nightly-bench", worker, .suspect, .stall, .high, age: 52 * 60, "Bash: ./bench/run.sh --suite nightly",
            repo: "infra-tools", branch: "bench/nightly", tokens: 64_000, files: (0, 0, 1),
            evidence: "a tool runs, no output for 52 minutes"),
        agent(
            "load-test", worker, .suspect, .burn, .low, age: 16 * 60, "Bash: ./load/run.sh checkout --users 200",
            repo: "web-app", branch: "perf/load", tokens: 2_340_000, files: (0, 3, 0),
            evidence: "token use is 3 times the median of the fleet"),
        agent(
            "schema-check", worker, .working, .limitWait, .high, age: 14 * 60, "Waits for the rate limit, reset at 16:45",
            repo: "shop-api", branch: "lane/schema-check", tokens: 451_000, files: (0, 6, 0),
            evidence: "transcript: rate limit, reset time known"),
        agent(
            "dep-updates", worker, .unknown, nil, .low, age: 40 * 60, nil, repo: "infra-tools", branch: "deps/updates",
            tokens: 9_800, files: (0, 0, 0), evidence: "the process runs, no transcript found"),
        agent(
            "telemetry-export", worker, .unrecognized("paused"), .unrecognized("by_policy"), .unrecognized("certain"),
            age: 26 * 60, "Paused by a policy of a newer daemon", repo: "infra-tools", branch: "lane/telemetry",
            tokens: 77_000, files: (0, 2, 0), evidence: "state 'paused' from a newer daemon"),
    ]

    /// The agents of a scene.
    public static func agents(for scene: FleetScene) -> [FixtureAgent] {
        switch scene {
        case .emptyFleet, .noDaemon:
            return []
        case .threeAgents:
            return pick(["docs-site", "rate-limits", "log-parser"])
        case .limitedDetection:
            // With no hooks, each state has medium confidence at most.
            return pick(["docs-site", "rate-limits", "log-parser"]).map { agent in
                var agent = agent
                agent.record.confidence = .medium
                agent.record.evidence = "transcript only, the hooks are not installed"
                return agent
            }
        case .twentyAgents, .table, .fleet900, .fleet1280:
            return agents
        case .harnessCards:
            return pick(["docs-site", "image-resize", "ci-cache", "auth-fixes"])
        case .attention, .inspector:
            return pick([
                "auth-fixes", "checkout-flow", "docs-site", "image-resize", "db-migration", "rate-limits", "schema-check",
                "log-parser", "flaky-test-hunt", "release-notes",
            ])
        case .twoDevices, .staleDevice:
            return pick([
                "auth-fixes", "docs-site", "image-resize", "rate-limits", "log-parser", "payments-refactor", "nightly-bench",
                "schema-check", "dep-updates",
            ]).map { agent in
                // The worker runs 2 working agents here, so the stale picture shows them leave the Working count.
                guard agent.record.title == "dep-updates" else { return agent }
                var agent = agent
                agent.record.state = .working
                agent.record.substate = .tool
                agent.record.confidence = .high
                agent.record.activity = "Bash: swift build -c release"
                agent.record.evidence = "hook PreToolUse, 20 s ago"
                return agent
            }
        case .staleLink:
            return pick([
                "auth-fixes", "payments-refactor", "docs-site", "db-migration", "schema-check", "rate-limits", "load-test",
                "log-parser", "release-notes",
            ])
        }
    }

    /// The devices of a scene.
    public static func machines(for scene: FleetScene) -> [FixtureMachine] {
        switch scene {
        case .emptyFleet, .threeAgents, .noDaemon, .harnessCards:
            return [laptop]
        case .limitedDetection:
            var machine = laptop
            machine.hooks = .missing
            return [machine]
        default:
            return [laptop, worker]
        }
    }

    /// The changes that publish one device and its agents of a scene.
    public static func changes(for scene: FleetScene, machine: FixtureMachine) -> [Change] {
        var changes: [Change] = [.put(id: machine.machineID, machine.record)]
        for agent in agents(for: scene) where agent.daemon == machine.daemon {
            changes.append(contentsOf: agent.changes)
        }
        return changes
    }

    /// The time, in minutes, for which the stale link of the scene `staleLink` has no frame.
    static let staleMinutes: Int64 = 12

    /// Builds the store of a scene, with a fixed clock.
    @MainActor
    public static func store(for scene: FleetScene) throws -> FleetStore {
        let store = FleetStore(clock: FleetClock(nowMs: nowMs, timeZone: timeZone))
        for machine in machines(for: scene) {
            let name = machine.daemon == .local ? "This Mac" : machine.daemon.rawValue
            store.addDaemon(
                id: machine.daemon, endpoint: endpoint(of: machine), fallbackName: name,
                port: machine.daemon == .local ? nil : OrchProtocol.defaultPort)
            var daemon = FixtureDaemon(machineID: machine.machineID)
            if scene == .noDaemon {
                store.apply(
                    DaemonBatch(status: daemon.status(.backoff, lastEnd: .connectFailed(refused: true))), from: machine.daemon)
                continue
            }
            try daemon.publish(changes(for: scene, machine: machine))
            store.apply(DaemonBatch(status: daemon.status(.live), updates: [try daemon.sync()]), from: machine.daemon)
            if scene == .staleLink || scene == .staleDevice, machine.daemon != .local {
                let silent = staleMinutes * 60_000
                store.apply(
                    DaemonBatch(status: daemon.status(.stale, at: 60_000 + silent, silentMs: silent)), from: machine.daemon)
            }
        }
        if scene == .staleDevice {
            for peer in silentPeers {
                store.addDaemon(
                    id: peer.id, endpoint: "\(peer.name):\(OrchProtocol.defaultPort)", fallbackName: peer.name,
                    port: OrchProtocol.defaultPort)
                let status = LinkStatus(state: .backoff, since: Instant(milliseconds: 60_000), attempt: 3, lastEnd: peer.end)
                store.apply(DaemonBatch(status: status), from: peer.id)
            }
        }
        switch scene {
        case .inspector:
            store.selection = AgentKey(machine: laptop.machineID, id: "docs-site")
            store.isInspectorPresented = true
            store.timelineSource = FixtureTimelineSource(entries: timeline(count: 60))
        case .table:
            store.viewMode = .table
        case .fleet1280:
            store.selection = store.layout.ordered.first
            store.isInspectorPresented = true
        default:
            break
        }
        return store
    }

    /// The peers of the scene `staleDevice` that run no daemon for this app: a phone and a Mac that denies it.
    static let silentPeers: [(id: DaemonID, name: String, end: LinkEndReason)] = [
        (DaemonID("tailnet:n-phone"), "phone", .connectFailed(refused: true)),
        (DaemonID("tailnet:n-build"), "build-box", .rejected(Reject(code: .forbidden, msg: "node not in allowed_nodes"))),
    ]

    static func endpoint(of machine: FixtureMachine) -> String {
        machine.daemon == .local ? "~/.orchard/orchard.sock" : "\(machine.host):\(OrchProtocol.defaultPort)"
    }

    // MARK: - Timeline

    private static let timelinePattern: [(kind: String, text: String)] = [
        ("User", "Fix the login flow: a second login must not drop the session."),
        ("Text", "I read the session code first."),
        ("Read", "Sources/Auth/LoginFlow.swift"),
        ("Read", "Sources/Auth/SessionStore.swift"),
        ("Grep", "\"invalidate(\" in Sources/Auth - 4 results"),
        ("Text", "The second login calls invalidate() before the new session is saved."),
        ("Edit", "Sources/Auth/LoginFlow.swift (+12 -3)"),
        ("Edit", "Tests/AuthTests/LoginFlowTests.swift (+41 -0)"),
        ("Bash", "swift build - Build complete (14.2 s)"),
        ("Bash", "swift test --filter LoginFlow - 1 test failed"),
        ("Text", "The test for the expired token fails. The clock of the test is not injected."),
        ("Edit", "Sources/Auth/SessionStore.swift (+6 -2)"),
    ]

    /// Synthetic timeline entries, oldest first. The last entry is the open permission request.
    public static func timeline(count: Int) -> [TimelineEntry] {
        guard count > 0 else { return [] }
        // The spacing between 2 entries. Reason: the last entry is 4 minutes old, like the state of the agent.
        let stepMs: Int64 = 9_000
        let lastMs = nowMs - 4 * 60_000
        var entries: [TimelineEntry] = []
        for index in 0..<(count - 1) {
            let item = timelinePattern[index % timelinePattern.count]
            entries.append(
                TimelineEntry(tsMs: lastMs - Int64(count - 1 - index) * stepMs, kind: item.kind, text: item.text))
        }
        entries.append(TimelineEntry(tsMs: lastMs, kind: "Permission", text: "Bash: swift test --filter LoginFlow"))
        return entries
    }

    /// One synthetic timeline line as the JSON text of the stream, with no line end.
    public static func timelineLine(step: Int, tsMs: Int64) -> String {
        let item = timelinePattern[((step % timelinePattern.count) + timelinePattern.count) % timelinePattern.count]
        let value: JSONValue = ["ts_ms": .int(tsMs), "kind": .string(item.kind), "text": .string("\(item.text) [\(step)]")]
        return String(decoding: value.encoded(), as: UTF8.self)
    }

    /// The slow change of the fixture server: step `n` changes the activity and the tokens of one working agent,
    /// and each 10th step moves the agent `image-resize` between `working` and `ready`.
    public static func tickChanges(step: Int, nowMs: Int64) -> [Change] {
        guard var docs = agents.first(where: { $0.id == "docs-site" }),
            var resize = agents.first(where: { $0.id == "image-resize" })
        else { return [] }
        let files = ["install.md", "configure.md", "upgrade.md", "faq.md"]
        docs.record.activity = "Edit: docs/guide/\(files[((step % files.count) + files.count) % files.count])"
        docs.record.tokens = TokenUsage(input: 40_000 + Int64(step) * 350, output: 16_300 + Int64(step) * 40, context: 56_300)
        docs.record.lastEventMs = nowMs
        var changes: [Change] = [.put(id: docs.id, docs.record)]
        if step % 10 == 0 {
            let ready = (step / 10) % 2 == 1
            resize.record.state = ready ? .ready : .working
            resize.record.substate = ready ? .turnEnded : .thinking
            resize.record.sinceMs = nowMs
            resize.record.activity = ready ? "The resize pipeline is ready for a review." : "Plans the resize pipeline for 4 image sizes"
            changes.append(.put(id: resize.id, resize.record))
        }
        return changes
    }

    // MARK: - Builders

    private static func pick(_ ids: [String]) -> [FixtureAgent] {
        ids.compactMap { id in agents.first { $0.id == id } }
    }

    private static func agent(
        _ id: String, _ machine: FixtureMachine, _ state: AgentState, _ substate: AgentSubstate?, _ confidence: Confidence,
        age: Int64, _ activity: String?, repo: String?, branch: String?, tokens: Int64, files: (Int64, Int64, Int64),
        evidence: String
    ) -> FixtureAgent {
        let sinceMs = nowMs - age * 1_000
        let worktreeID = repo.map { "wt:\($0):\(branch ?? "detached")" }
        let record = AgentRecord(
            title: id, harness: "claude-code", harnessVersion: "2.1.170", entrypoint: .cli, model: "claude-sonnet-5-5",
            effort: "high", cwd: repo.map { "/Users/dev/src/\($0)" } ?? "/Users/dev/scratch", worktree: worktreeID,
            state: state, substate: substate, confidence: confidence, evidence: evidence, sinceMs: sinceMs,
            activity: activity, turnStartedMs: state == .working ? sinceMs : nil,
            tokens: TokenUsage(input: tokens * 7 / 10, output: tokens / 10, cache: tokens * 2 / 10, context: min(tokens, 180_000)),
            costUSD: Double(tokens) / 1_000_000 * 4.2, pid: 40_000 + Int64(id.utf8.count) * 17,
            locator: AgentLocator(session: "main", workspace: repo, tab: "1", pane: id),
            capabilities: [.prompt, .interrupt], flags: AgentFlags(seen: state != .ready), lastEventMs: sinceMs)
        let worktree = repo.map { repo in
            WorktreeRecord(
                repoRoot: "/Users/dev/src/\(repo)", branch: branch, upstream: branch.map { "origin/\($0)" },
                ahead: files.0 + 1, behind: files.2, staged: files.0, unstaged: files.1, untracked: files.2,
                lastCommit: CommitInfo(hash: "4f1c2a9", subject: "Add the first tests for \(id)", tsMs: sinceMs - 3_600_000))
        }
        return FixtureAgent(id: id, daemon: machine.daemon, record: record, worktree: worktree)
    }
}

/// A timeline source with fixed entries. Each open stream gets the same entries one time.
public final class FixtureTimelineSource: TimelineSource {
    private let entries: [TimelineEntry]
    private var next: UInt64 = 0

    /// Creates the source.
    public init(entries: [TimelineEntry]) {
        self.entries = entries
    }

    public func openTimeline(for key: AgentKey, into feed: TimelineFeed) -> TimelineToken {
        next += 1
        feed.reset()
        feed.append(entries: entries)
        return TimelineToken(rawValue: next)
    }

    public func closeTimeline(_ token: TimelineToken) {}
}

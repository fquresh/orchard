import OrchCore

/// The result of one engine tick.
public struct EngineTick: Sendable, Equatable {
    /// The changes for the store: a `put` for each entity that exists now, and a `delete` for each one that went away.
    /// The store drops a `put` with unchanged data, so a repeated `put` costs nothing.
    public var changes: [Change]
    /// The paths whose change must start the next tick at once.
    public var watchPaths: [String]
    /// The time of the next tick that a timer rule needs: the hold timer, the 24 h rule or a git poll.
    public var wakeAt: Instant?
    /// `true` when an adapter has more to read now.
    public var moreWork: Bool
}

/// The daemon logic of one machine, with no I/O of its own: each input comes through the injected parts.
///
/// One tick refreshes each adapter, merges the observations into `agent` entities, links each agent to its worktree,
/// runs the due git polls, and builds the `machine` entity. The owner calls `tick` from one serial queue.
public final class DaemonEngine {
    /// The fixed facts of the `machine` entity.
    public struct MachineFacts: Sendable, Equatable {
        /// The install UUID: the `id` of the `machine` entity.
        public var id: String
        /// The host name.
        public var host: String
        /// The operating system, for example `macOS 26.5.1`.
        public var os: String

        /// Creates the value.
        public init(id: String, host: String, os: String) {
            self.id = id
            self.host = host
            self.os = os
        }
    }

    /// The most git commands of one tick. Reason: one poll costs about 13 ms, so a tick stays short.
    public static let gitRunsPerTick = 4

    private let machine: MachineFacts
    private let adapters: [any AgentAdapter]
    private let git: GitPoller?
    private let clock: any DaemonClock
    private var reducer = AgentReducer()
    private var published: Set<EntityKey> = []
    private var lastReports: [String: AdapterReport] = [:]
    private var reducerNote: String?
    private var tailnet = TailnetReport()
    private var attention = AttentionEngine()
    private let heldRequests: @Sendable () -> [PermissionBroker.Request]
    /// The agents of the last tick, by `id`. The stream closures read them.
    private var lastAgents: [String: AgentRecord] = [:]

    /// Creates the engine. `git` is `nil` when the daemon runs with no git poller.
    /// `heldRequests` gives the held `PermissionRequest` hooks. Each attention item of such an agent carries the request detail.
    public init(
        machine: MachineFacts, adapters: [any AgentAdapter], git: GitPoller?, clock: any DaemonClock,
        heldRequests: @escaping @Sendable () -> [PermissionBroker.Request] = { [] }
    ) {
        self.machine = machine
        self.adapters = adapters
        self.git = git
        self.clock = clock
        self.heldRequests = heldRequests
    }

    /// Runs one tick and returns the changes since the last tick.
    public func tick() -> EngineTick {
        var observations: [AgentObservation] = []
        var watch: [String] = []
        var moreWork = false
        var health: [AdapterStatus] = []
        for adapter in adapters {
            let report = adapter.refresh()
            lastReports[adapter.name] = report
            observations += report.observations
            watch += report.watchPaths
            moreWork = moreWork || report.moreWork
            health.append(report.health)
        }

        let now = clock.now()
        var output = reducer.reduce(observations, now: now, wallMs: clock.wallMs())

        var notes: [String] = []
        if !output.conflicts.isEmpty {
            notes.append("\(output.conflicts.count) agent groups share an id with another group; the daemon shows the first")
        }
        if output.droppedTimes > 0 { notes.append("\(output.droppedTimes) times outside 2001 to 2100 were dropped") }
        reducerNote = notes.isEmpty ? nil : notes.joined(separator: "; ")
        if let reducerNote { health.append(AdapterStatus(name: "reducer", health: .degraded, detail: reducerNote)) }

        var wake = output.wakeAt
        if let git {
            var folders: Set<String> = []
            var active: Set<String> = []
            for agent in output.agents.values where agent.state != .ended {
                guard let cwd = agent.cwd else { continue }
                folders.insert(cwd)
                if agent.state == .working { active.insert(cwd) }
            }
            git.setFolders(folders, active: active)
            git.poll(maxRuns: Self.gitRunsPerTick)
            for (id, agent) in output.agents {
                guard let cwd = agent.cwd else { continue }
                output.agents[id]?.worktree = git.worktreeID(cwd: cwd)
            }
            health.append(git.health)
            if let due = git.nextDue() { wake = min(wake ?? due, due) }
        }

        if let tailnetHealth = tailnet.health { health.append(tailnetHealth) }
        let wallMs = clock.wallMs()
        let attentionRecords = evaluateAttention(&output.agents, worktrees: git?.worktrees ?? [:], wallMs: wallMs)
        if let due = attentionWake(output.agents, wallMs: wallMs) { wake = min(wake ?? due, due) }
        lastAgents = output.agents
        var changes: [Change] = []
        var current: Set<EntityKey> = []
        let machineRecord = MachineRecord(
            host: machine.host, os: machine.os, daemonVersion: OrchardDaemonInfo.version, adapters: health, tailnet: tailnet.state)
        changes.append(.put(id: machine.id, machineRecord))
        current.insert(EntityKey(kind: EntityKind.machine, id: machine.id))
        for id in output.agents.keys.sorted() {
            guard let agent = output.agents[id] else { continue }
            changes.append(.put(id: id, agent))
            current.insert(EntityKey(kind: EntityKind.agent, id: id))
        }
        for (id, record) in attentionRecords {
            changes.append(.put(id: id, record))
            current.insert(EntityKey(kind: EntityKind.attention, id: id))
        }
        if let git {
            let worktrees = git.worktrees
            for id in worktrees.keys.sorted() {
                guard let record = worktrees[id] else { continue }
                changes.append(.put(id: id, record))
                current.insert(EntityKey(kind: EntityKind.worktree, id: id))
            }
        }
        for key in published.subtracting(current).sorted(by: { ($0.kind, $0.id) < ($1.kind, $1.id) }) {
            changes.append(.delete(key))
        }
        published = current
        return EngineTick(changes: changes, watchPaths: watch, wakeAt: wake, moreWork: moreWork)
    }

    /// Sets the tailnet part of the `machine` entity. The next tick shows it.
    public func setTailnet(_ report: TailnetReport) {
        tailnet = report
    }

    /// Records that the user saw an agent. The next tick shows the effect.
    public func markSeen(agentID: String) {
        reducer.markSeen(agentID: agentID, atMs: clock.wallMs())
        attention.markSeen(agent: agentID)
    }

    /// Snoozes the open attention item of an agent (`agent.snooze`). Returns `false` when the agent has no open item
    /// or the span is unknown. The next tick shows the effect.
    public func snooze(agentID: String, span: SnoozeSpan) -> Bool {
        attention.snooze(agent: agentID, span: span, nowMs: clock.wallMs())
    }

    /// Mutes or unmutes an agent (`agent.mute`). The next tick shows the effect.
    public func setMuted(agentID: String, _ muted: Bool) {
        attention.setMuted(agent: agentID, muted)
    }

    /// "Not Stuck": closes the suspect item of the agent and turns its rule off until the turn ends.
    /// Returns the feedback records for the audit log, or `nil` when the agent has no suspect item.
    public func notStuck(agentID: String) -> [AttentionFeedback]? {
        guard attention.notStuck(agent: agentID, nowMs: clock.wallMs()) != nil else { return nil }
        return attention.takeFeedback()
    }

    // MARK: - Attention

    /// Runs the attention engine on the agents of this tick and returns the visible items as `attention` entities.
    ///
    /// A snoozed or muted item is not published: the app shows and counts only the items that need the user now.
    /// The agent record carries the mute and the snooze in its flags, so the inspector can say why an item is hidden.
    private func evaluateAttention(
        _ agents: inout [String: AgentRecord], worktrees: [String: WorktreeRecord], wallMs: Int64
    ) -> [(String, AttentionRecord)] {
        let observations = agents.keys.sorted().compactMap { id -> AttentionObservation? in
            guard let agent = agents[id] else { return nil }
            // cpuMs, terminalTail, childProcess and toolCalls need the process table, the pane text and the tool call
            // events of each agent. They are not wired yet, so the stall rule reads `lastEventMs` only.
            return AttentionObservation(agent: id, record: agent, worktree: agent.worktree.flatMap { worktrees[$0] })
        }
        _ = attention.evaluate(observations, nowMs: wallMs)
        let queue = attention.queue(nowMs: wallMs)
        for agent in agents.keys where attention.triage.isMuted(agent: agent) { agents[agent]?.flags.muted = true }
        for item in queue.snoozed {
            // A snooze "until the next change" has no end time, so the flag stays empty for it.
            if case .snoozed(let until?) = attention.triage.visibility(of: item, nowMs: wallMs) {
                agents[item.agent]?.flags.snoozedUntilMs = until
            }
        }
        var held: [String: PermissionBroker.Request] = [:]
        for request in heldRequests().sorted(by: { $0.openedWallMs < $1.openedWallMs }) where held[request.agentID] == nil {
            held[request.agentID] = request
        }
        return (queue.active + queue.seen).sorted { $0.id < $1.id }.map { item in
            var record = item.asRecord()
            if let request = held[item.agent] {
                // The app reads the tool, the input and the request `id` for its buttons.
                var members = record.request?.objectValue ?? [:]
                for (key, value) in request.detail.objectValue ?? [:] where key != "kind" { members[key] = value }
                members["request_id"] = .string(request.id)
                record.request = .object(members)
                record.sinceMs = request.openedWallMs
            }
            return (item.id, record)
        }
    }

    /// The next wall time at which an attention rule can change its result, as a monotonic instant:
    /// the stall time of a working agent, or the end of a snooze.
    private func attentionWake(_ agents: [String: AgentRecord], wallMs: Int64) -> Instant? {
        var due: Int64?
        func consider(_ value: Int64) {
            guard value > wallMs else { return }
            due = min(due ?? value, value)
        }
        for agent in agents.values where agent.state == .working {
            if let last = agent.lastEventMs { consider(last + AttentionThresholds.stallMs) }
        }
        for agent in agents.values {
            if let until = agent.flags.snoozedUntilMs { consider(until) }
        }
        return due.map { clock.now() + ($0 - wallMs) }
    }

    // MARK: - Stream lookups

    /// The herdr pane of an agent, or `nil` when the agent ended, is gone, or has no pane.
    public func pane(ofAgent id: String) -> PaneKey? {
        guard let agent = lastAgents[id], agent.state != .ended,
            let pane = agent.locator?.pane, !pane.isEmpty
        else { return nil }
        return PaneKey(session: agent.locator?.session ?? "", pane: pane)
    }

    /// `false` when the agent ended or is gone.
    public func isLive(agentID id: String) -> Bool {
        guard let agent = lastAgents[id] else { return false }
        return agent.state != .ended
    }

    /// The timeline of a Claude Code agent from its adapter, or `nil`.
    public func claudeTimeline(entityID: String) -> TimelineSnapshot? {
        for adapter in adapters {
            if let claude = adapter as? ClaudeCodeAdapter, let snapshot = claude.timeline(entityID: entityID) { return snapshot }
        }
        return nil
    }

    /// The session file of a pi or omp agent, or `nil`.
    public func transcriptLocation(entityID: String) -> TranscriptLocation? {
        for adapter in adapters {
            if let locating = adapter as? any TranscriptLocating, let location = locating.transcriptLocation(entityID: entityID) {
                return location
            }
        }
        return nil
    }

    /// Counts for the log: agents by state, and adapter health. It holds no session text.
    public func summary(of tick: EngineTick) -> String {
        var states: [String: Int] = [:]
        var worktrees = 0
        for change in tick.changes {
            guard case .put(let key, let data) = change else { continue }
            if key.kind == EntityKind.agent, case .string(let state)? = data["state"] { states[state, default: 0] += 1 }
            if key.kind == EntityKind.worktree { worktrees += 1 }
        }
        let parts = states.keys.sorted().map { "\($0) \(states[$0] ?? 0)" }
        let health = lastReports.keys.sorted().compactMap { name in lastReports[name].map { "\(name) \($0.health.health.wireValue)" } }
        return "agents: " + (parts.isEmpty ? "none" : parts.joined(separator: ", ")) + "; worktrees: \(worktrees); "
            + health.joined(separator: ", ") + (reducerNote.map { "; reducer: " + $0 } ?? "")
    }
}

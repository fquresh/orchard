// The typed records of the 4 entity kinds.
// Each time is an integer of milliseconds since the Unix epoch, and its key ends in `_ms`.

/// The token counts of an agent session.
public struct TokenUsage: Sendable, Equatable {
    /// Input tokens.
    public var input: Int64
    /// Output tokens.
    public var output: Int64
    /// Tokens that the cache served or stored.
    public var cache: Int64
    /// The size of the context at the last response, in tokens.
    public var context: Int64

    /// Creates the value.
    public init(input: Int64 = 0, output: Int64 = 0, cache: Int64 = 0, context: Int64 = 0) {
        self.input = input
        self.output = output
        self.cache = cache
        self.context = context
    }
}

/// Where the agent runs in herdr. Each part can change during the life of the agent.
public struct AgentLocator: Sendable, Equatable {
    /// The herdr session.
    public var session: String?
    /// The herdr workspace.
    public var workspace: String?
    /// The herdr tab.
    public var tab: String?
    /// The herdr pane.
    public var pane: String?

    /// Creates the value.
    public init(session: String? = nil, workspace: String? = nil, tab: String? = nil, pane: String? = nil) {
        self.session = session
        self.workspace = workspace
        self.tab = tab
        self.pane = pane
    }
}

/// The flags that the user sets for an agent. The daemon of the agent owns them.
public struct AgentFlags: Sendable, Equatable {
    /// The user saw the newest result.
    public var seen: Bool
    /// The agent is snoozed until this time, or `nil`.
    public var snoozedUntilMs: Int64?
    /// The agent sends no notification.
    public var muted: Bool

    /// Creates the value.
    public init(seen: Bool = false, snoozedUntilMs: Int64? = nil, muted: Bool = false) {
        self.seen = seen
        self.snoozedUntilMs = snoozedUntilMs
        self.muted = muted
    }
}

/// The record of an `agent` entity.
public struct AgentRecord: EntityRecord {
    public static let kind = EntityKind.agent

    /// The title of the session.
    public var title: String
    /// The harness, for example `claude-code`.
    public var harness: String
    /// The version of the harness.
    public var harnessVersion: String?
    /// How the process was started.
    public var entrypoint: Entrypoint?
    /// The model name.
    public var model: String?
    /// The effort setting.
    public var effort: String?
    /// The working directory.
    public var cwd: String?
    /// The `id` of the worktree entity.
    public var worktree: String?
    /// The state. An absent field gives `unknown`: no trusted signal never means idle.
    public var state: AgentState
    /// The substate.
    public var substate: AgentSubstate?
    /// How sure the daemon is about the state. An absent field gives `low`.
    public var confidence: Confidence
    /// One line that says why the daemon chose the state.
    public var evidence: String
    /// The time at which the state started.
    public var sinceMs: Int64?
    /// One line that says what the agent does now.
    public var activity: String?
    /// The time at which the current turn started.
    public var turnStartedMs: Int64?
    /// The token counts.
    public var tokens: TokenUsage?
    /// The cost estimate in US dollars, from a local price table.
    public var costUSD: Double?
    /// The process ID.
    public var pid: Int64?
    /// The herdr location.
    public var locator: AgentLocator?
    /// What the daemon can do with the agent.
    public var capabilities: [Capability]
    /// The user flags.
    public var flags: AgentFlags
    /// The time of the last event that the daemon saw.
    public var lastEventMs: Int64?
    /// The progress of the session: plan, step, counts and the rest. `nil` when no source gives it.
    public var progress: AgentProgress?

    /// Creates a record. Each field has a default.
    public init(
        title: String = "", harness: String = "", harnessVersion: String? = nil, entrypoint: Entrypoint? = nil,
        model: String? = nil, effort: String? = nil, cwd: String? = nil, worktree: String? = nil,
        state: AgentState = .unknown, substate: AgentSubstate? = nil, confidence: Confidence = .low,
        evidence: String = "", sinceMs: Int64? = nil, activity: String? = nil, turnStartedMs: Int64? = nil,
        tokens: TokenUsage? = nil, costUSD: Double? = nil, pid: Int64? = nil, locator: AgentLocator? = nil,
        capabilities: [Capability] = [], flags: AgentFlags = AgentFlags(), lastEventMs: Int64? = nil,
        progress: AgentProgress? = nil
    ) {
        self.title = title
        self.harness = harness
        self.harnessVersion = harnessVersion
        self.entrypoint = entrypoint
        self.model = model
        self.effort = effort
        self.cwd = cwd
        self.worktree = worktree
        self.state = state
        self.substate = substate
        self.confidence = confidence
        self.evidence = evidence
        self.sinceMs = sinceMs
        self.activity = activity
        self.turnStartedMs = turnStartedMs
        self.tokens = tokens
        self.costUSD = costUSD
        self.pid = pid
        self.locator = locator
        self.capabilities = capabilities
        self.flags = flags
        self.lastEventMs = lastEventMs
        self.progress = progress
    }

    public init(data: JSONValue) throws(MessageError) {
        let r = try ObjectReader(type: Self.kind, value: data)
        title = try r.string("title", default: "")
        harness = try r.string("harness", default: "")
        harnessVersion = try r.optionalString("harness_version")
        entrypoint = try r.optionalEnum("entrypoint")
        model = try r.optionalString("model")
        effort = try r.optionalString("effort")
        cwd = try r.optionalString("cwd")
        worktree = try r.optionalString("worktree")
        state = try r.optionalEnum("state") ?? .unknown
        substate = try r.optionalEnum("substate")
        confidence = try r.optionalEnum("confidence") ?? .low
        evidence = try r.string("evidence", default: "")
        sinceMs = try r.optionalInt("since_ms")
        activity = try r.optionalString("activity")
        turnStartedMs = try r.optionalInt("turn_started_ms")
        if let t = try r.optionalObject("tokens") {
            tokens = TokenUsage(
                input: try t.optionalInt("input") ?? 0, output: try t.optionalInt("output") ?? 0,
                cache: try t.optionalInt("cache") ?? 0, context: try t.optionalInt("context") ?? 0)
        } else {
            tokens = nil
        }
        costUSD = try r.optionalDouble("cost_usd")
        pid = try r.optionalInt("pid")
        if let l = try r.optionalObject("locator") {
            locator = AgentLocator(
                session: try l.optionalString("session"), workspace: try l.optionalString("workspace"),
                tab: try l.optionalString("tab"), pane: try l.optionalString("pane"))
        } else {
            locator = nil
        }
        capabilities = try r.strings("capabilities").map { Capability(wireValue: $0) }
        if let f = try r.optionalObject("flags") {
            flags = AgentFlags(
                seen: try f.bool("seen", default: false), snoozedUntilMs: try f.optionalInt("snoozed_until_ms"),
                muted: try f.bool("muted", default: false))
        } else {
            flags = AgentFlags()
        }
        lastEventMs = try r.optionalInt("last_event_ms")
        progress = try r.value("progress").map { value throws(MessageError) in try AgentProgress(json: value) }
    }

    public var data: JSONValue {
        var w = ObjectWriter()
        w.set("title", title)
        w.set("harness", harness)
        w.set("harness_version", harnessVersion)
        w.set("entrypoint", entrypoint)
        w.set("model", model)
        w.set("effort", effort)
        w.set("cwd", cwd)
        w.set("worktree", worktree)
        w.set("state", state)
        w.set("substate", substate)
        w.set("confidence", confidence)
        w.set("evidence", evidence)
        w.set("since_ms", sinceMs)
        w.set("activity", activity)
        w.set("turn_started_ms", turnStartedMs)
        if let tokens {
            w.set(
                "tokens",
                JSONValue.object([
                    "input": .int(tokens.input), "output": .int(tokens.output), "cache": .int(tokens.cache),
                    "context": .int(tokens.context),
                ]))
        }
        w.set("cost_usd", costUSD)
        w.set("pid", pid)
        if let locator {
            var l = ObjectWriter()
            l.set("session", locator.session)
            l.set("workspace", locator.workspace)
            l.set("tab", locator.tab)
            l.set("pane", locator.pane)
            w.set("locator", l.json)
        }
        w.set("capabilities", capabilities.map(\.wireValue))
        var f = ObjectWriter()
        f.set("seen", flags.seen)
        f.set("snoozed_until_ms", flags.snoozedUntilMs)
        f.set("muted", flags.muted)
        w.set("flags", f.json)
        w.set("last_event_ms", lastEventMs)
        if let progress { w.set("progress", progress.json) }
        return w.json
    }

    /// `true` when the agent has the capability.
    public func can(_ capability: Capability) -> Bool {
        capabilities.contains(capability)
    }
}

/// One adapter of a daemon and its health.
public struct AdapterStatus: Sendable, Equatable {
    /// The adapter name, for example `claude-code` or `herdr`.
    public var name: String
    /// The health.
    public var health: AdapterHealth
    /// One line that says why the adapter is not `ok`.
    public var detail: String?

    /// Creates the value.
    public init(name: String, health: AdapterHealth, detail: String? = nil) {
        self.name = name
        self.health = health
        self.detail = detail
    }
}

/// The record of a `machine` entity.
public struct MachineRecord: EntityRecord {
    public static let kind = EntityKind.machine

    /// The host name.
    public var host: String
    /// The operating system and its version.
    public var os: String
    /// The version of the daemon.
    public var daemonVersion: String
    /// The adapters and their health.
    public var adapters: [AdapterStatus]
    /// The state of the hook block.
    public var hooks: HookStatus?
    /// The state of Tailscale.
    public var tailnet: TailnetState?

    /// Creates a record.
    public init(
        host: String = "", os: String = "", daemonVersion: String = "", adapters: [AdapterStatus] = [],
        hooks: HookStatus? = nil, tailnet: TailnetState? = nil
    ) {
        self.host = host
        self.os = os
        self.daemonVersion = daemonVersion
        self.adapters = adapters
        self.hooks = hooks
        self.tailnet = tailnet
    }

    public init(data: JSONValue) throws(MessageError) {
        let r = try ObjectReader(type: Self.kind, value: data)
        host = try r.string("host", default: "")
        os = try r.string("os", default: "")
        daemonVersion = try r.string("daemon_version", default: "")
        var list: [AdapterStatus] = []
        for element in try r.optionalArray("adapters") ?? [] {
            guard case .object(let members) = element else { throw r.fail("adapters", "has an element that is not an object") }
            let a = ObjectReader(type: Self.kind, path: "adapters", members: members)
            list.append(
                AdapterStatus(
                    name: try a.string("name", default: ""), health: try a.optionalEnum("health") ?? .unrecognized(""),
                    detail: try a.optionalString("detail")))
        }
        adapters = list
        hooks = try r.optionalEnum("hooks")
        tailnet = try r.optionalEnum("tailnet")
    }

    public var data: JSONValue {
        var w = ObjectWriter()
        w.set("host", host)
        w.set("os", os)
        w.set("daemon_version", daemonVersion)
        w.set(
            "adapters",
            JSONValue.array(
                adapters.map { adapter in
                    var a = ObjectWriter()
                    a.set("name", adapter.name)
                    a.set("health", adapter.health)
                    a.set("detail", adapter.detail)
                    return a.json
                }))
        w.set("hooks", hooks)
        w.set("tailnet", tailnet)
        return w.json
    }
}

/// The last commit of a worktree.
public struct CommitInfo: Sendable, Equatable {
    /// The commit hash.
    public var hash: String
    /// The first line of the commit message.
    public var subject: String
    /// The commit time.
    public var tsMs: Int64?

    /// Creates the value.
    public init(hash: String, subject: String, tsMs: Int64? = nil) {
        self.hash = hash
        self.subject = subject
        self.tsMs = tsMs
    }
}

/// The record of a `worktree` entity.
public struct WorktreeRecord: EntityRecord {
    public static let kind = EntityKind.worktree

    /// The root of the repo that the worktree belongs to.
    public var repoRoot: String
    /// The branch, or `nil` for a detached head.
    public var branch: String?
    /// The upstream branch.
    public var upstream: String?
    /// The count of commits ahead of the upstream.
    public var ahead: Int64
    /// The count of commits behind the upstream.
    public var behind: Int64
    /// The count of files with staged changes.
    public var staged: Int64
    /// The count of files with changes that are not staged.
    public var unstaged: Int64
    /// The count of files that git does not track.
    public var untracked: Int64
    /// The last commit.
    public var lastCommit: CommitInfo?

    /// Creates a record.
    public init(
        repoRoot: String = "", branch: String? = nil, upstream: String? = nil, ahead: Int64 = 0, behind: Int64 = 0,
        staged: Int64 = 0, unstaged: Int64 = 0, untracked: Int64 = 0, lastCommit: CommitInfo? = nil
    ) {
        self.repoRoot = repoRoot
        self.branch = branch
        self.upstream = upstream
        self.ahead = ahead
        self.behind = behind
        self.staged = staged
        self.unstaged = unstaged
        self.untracked = untracked
        self.lastCommit = lastCommit
    }

    public init(data: JSONValue) throws(MessageError) {
        let r = try ObjectReader(type: Self.kind, value: data)
        repoRoot = try r.string("repo_root", default: "")
        branch = try r.optionalString("branch")
        upstream = try r.optionalString("upstream")
        ahead = try r.optionalInt("ahead") ?? 0
        behind = try r.optionalInt("behind") ?? 0
        let changed = try r.optionalObject("changed")
        staged = try changed?.optionalInt("staged") ?? 0
        unstaged = try changed?.optionalInt("unstaged") ?? 0
        untracked = try changed?.optionalInt("untracked") ?? 0
        if let c = try r.optionalObject("last_commit") {
            lastCommit = CommitInfo(
                hash: try c.string("hash", default: ""), subject: try c.string("subject", default: ""),
                tsMs: try c.optionalInt("ts_ms"))
        } else {
            lastCommit = nil
        }
    }

    public var data: JSONValue {
        var w = ObjectWriter()
        w.set("repo_root", repoRoot)
        w.set("branch", branch)
        w.set("upstream", upstream)
        w.set("ahead", ahead)
        w.set("behind", behind)
        w.set(
            "changed",
            JSONValue.object(["staged": .int(staged), "unstaged": .int(unstaged), "untracked": .int(untracked)]))
        if let lastCommit {
            var c = ObjectWriter()
            c.set("hash", lastCommit.hash)
            c.set("subject", lastCommit.subject)
            c.set("ts_ms", lastCommit.tsMs)
            w.set("last_commit", c.json)
        }
        return w.json
    }
}

/// The record of an `attention` entity: one item that needs the user.
public struct AttentionRecord: EntityRecord {
    public static let kind = EntityKind.attention

    /// The `id` of the agent.
    public var agent: String
    /// Why the item is open.
    public var reason: AttentionReason
    /// The substate of the agent that belongs to the item.
    public var substate: AgentSubstate?
    /// The time at which the item opened.
    public var sinceMs: Int64?
    /// The detail of the request, for example the tool name and its input. The adapter defines its fields.
    public var request: JSONValue?
    /// How sure the daemon is. An absent field gives `low`.
    public var confidence: Confidence

    /// Creates a record.
    public init(
        agent: String, reason: AttentionReason, substate: AgentSubstate? = nil, sinceMs: Int64? = nil,
        request: JSONValue? = nil, confidence: Confidence = .low
    ) {
        self.agent = agent
        self.reason = reason
        self.substate = substate
        self.sinceMs = sinceMs
        self.request = request
        self.confidence = confidence
    }

    public init(data: JSONValue) throws(MessageError) {
        let r = try ObjectReader(type: Self.kind, value: data)
        agent = try r.string("agent")
        reason = try r.optionalEnum("reason") ?? .unrecognized("")
        substate = try r.optionalEnum("substate")
        sinceMs = try r.optionalInt("since_ms")
        request = r.value("request")
        confidence = try r.optionalEnum("confidence") ?? .low
    }

    public var data: JSONValue {
        var w = ObjectWriter()
        w.set("agent", agent)
        w.set("reason", reason)
        w.set("substate", substate)
        w.set("since_ms", sinceMs)
        w.set("request", request)
        w.set("confidence", confidence)
        return w.json
    }
}

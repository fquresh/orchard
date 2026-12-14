import OrchCore

// The adapter interface, with the model types of `OrchCore`.
// An adapter reads one source of agent facts. The reducer merges the facts of each adapter into `agent` entities.

/// How much the daemon trusts the source of a state. The order comes.
public enum TrustTier: Int, Sendable, Comparable, CaseIterable {
    /// Text patterns of a terminal that the daemon reads itself.
    case screenText = 1
    /// The `agent_status` of a terminal multiplexer such as herdr. It comes from screen patterns.
    case multiplexer = 2
    /// The tail of a transcript file. It can lag.
    case transcript = 3
    /// The process table.
    case processTable = 4
    /// A first-party status that the daemon polls: `claude agents --json` and the session file.
    case firstParty = 5
    /// A first-party hook event with its payload.
    case hook = 6

    public static func < (lhs: TrustTier, rhs: TrustTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Whether a source of this tier can prove that an agent is idle.
    /// Screen patterns cannot: herdr reports `idle` when no rule matches.
    public var canProveIdle: Bool { self >= .transcript }

    /// Whether a state of this tier waits for the hold time before it replaces another state.
    public var needsHold: Bool { self <= .multiplexer }
}

/// One state that one adapter derived for one agent, with the proof.
public struct StateClaim: Sendable, Equatable {
    /// The state.
    public var state: AgentState
    /// The substate.
    public var substate: AgentSubstate?
    /// How sure the adapter is.
    public var confidence: Confidence
    /// One line that says which signal gave the state. It holds no session text and no age, so it is stable.
    public var evidence: String
    /// The trust level of the best signal behind the state.
    public var tier: TrustTier
    /// The wall time at which the state started, when the source gives it.
    public var sinceMs: Int64?

    /// Creates a claim.
    public init(
        state: AgentState, substate: AgentSubstate? = nil, confidence: Confidence, evidence: String, tier: TrustTier,
        sinceMs: Int64? = nil
    ) {
        self.state = state
        self.substate = substate
        self.confidence = confidence
        self.evidence = evidence
        self.tier = tier
        self.sinceMs = sinceMs
    }

    /// The claim of an adapter that has no trusted signal.
    public static func unknown(_ evidence: String, tier: TrustTier) -> StateClaim {
        StateClaim(state: .unknown, confidence: .low, evidence: evidence, tier: tier)
    }
}

/// A pane of a terminal multiplexer.
public struct PaneKey: Sendable, Hashable {
    /// The multiplexer session.
    public var session: String
    /// The pane `id` in that session.
    public var pane: String

    /// Creates the key.
    public init(session: String, pane: String) {
        self.session = session
        self.pane = pane
    }
}

/// How one adapter names one agent, with the keys that join it to the facts of other adapters.
public struct AgentRef: Sendable, Equatable {
    /// The adapter name, for example `claude-code`.
    public var adapter: String
    /// The `id` of the agent inside the adapter: a session ID or a pane ID.
    public var nativeID: String
    /// The session ID of the harness. It is the first join key.
    public var sessionID: String?
    /// The process IDs that belong to the agent. They are the second join key.
    public var pids: [Int32]
    /// Whether `pids` is the complete answer of the source. `false` means that the adapter could not read the processes.
    public var pidsKnown: Bool
    /// The multiplexer pane. It is the third join key.
    public var pane: PaneKey?
    /// The working directory. It is the last join key, for a locator only.
    public var cwd: String?
    /// The program name of the agent, for example `claude`.
    public var agent: String?

    /// Creates a reference.
    public init(
        adapter: String, nativeID: String, sessionID: String? = nil, pids: [Int32] = [], pidsKnown: Bool = true,
        pane: PaneKey? = nil, cwd: String? = nil, agent: String? = nil
    ) {
        self.adapter = adapter
        self.nativeID = nativeID
        self.sessionID = sessionID
        self.pids = pids
        self.pidsKnown = pidsKnown
        self.pane = pane
        self.cwd = cwd
        self.agent = agent
    }
}

/// How strong the `id` of an observation is. The strongest one names the `agent` entity.
public enum IdentityStrength: Int, Sendable, Comparable {
    /// An `id` from a place, for example a pane. It can name another agent later.
    case derived = 1
    /// An `id` that the harness gives to the session.
    case firstParty = 2

    public static func < (lhs: IdentityStrength, rhs: IdentityStrength) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// The fields of an `agent` entity that one adapter knows. `nil` means "this adapter does not know".
public struct AgentFacts: Sendable, Equatable {
    /// The title of the session.
    public var title: String?
    /// The harness, for example `claude-code`.
    public var harness: String?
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
    /// One line that says what the agent does now.
    public var activity: String?
    /// The time at which the current turn started.
    public var turnStartedMs: Int64?
    /// The time at which the last turn ended. The seen flag and the 24 h rule compare with it.
    public var turnEndedMs: Int64?
    /// The token counts.
    public var tokens: TokenUsage?
    /// The process ID of the agent.
    public var pid: Int32?
    /// The multiplexer location.
    public var locator: AgentLocator?
    /// What the daemon can do with the agent through this adapter.
    public var capabilities: [Capability]
    /// The time of the last event that the adapter saw.
    public var lastEventMs: Int64?
    /// The progress of the session: plan, step, counts and the rest.
    public var progress: AgentProgress?
    /// Cumulative process CPU time for daemon-side stall detection.
    public var cpuMs: Int64? = nil

    /// Creates the value. Each field has the default "not known".
    public init(
        title: String? = nil, harness: String? = nil, harnessVersion: String? = nil, entrypoint: Entrypoint? = nil,
        model: String? = nil, effort: String? = nil, cwd: String? = nil, activity: String? = nil,
        turnStartedMs: Int64? = nil, turnEndedMs: Int64? = nil, tokens: TokenUsage? = nil, pid: Int32? = nil,
        locator: AgentLocator? = nil, capabilities: [Capability] = [], lastEventMs: Int64? = nil,
        progress: AgentProgress? = nil, cpuMs: Int64? = nil
    ) {
        self.title = title
        self.harness = harness
        self.harnessVersion = harnessVersion
        self.entrypoint = entrypoint
        self.model = model
        self.effort = effort
        self.cwd = cwd
        self.activity = activity
        self.turnStartedMs = turnStartedMs
        self.turnEndedMs = turnEndedMs
        self.tokens = tokens
        self.pid = pid
        self.locator = locator
        self.capabilities = capabilities
        self.lastEventMs = lastEventMs
        self.progress = progress
        self.cpuMs = cpuMs
    }
}

/// What one adapter knows about one agent at one time.
public struct AgentObservation: Sendable, Equatable {
    /// The name and the join keys.
    public var ref: AgentRef
    /// The `id` of the `agent` entity when this observation names it: `<adapter prefix>:<native id>`.
    public var entityID: String
    /// How strong `entityID` is.
    public var identity: IdentityStrength
    /// The fields that the adapter knows.
    public var facts: AgentFacts
    /// The state that the adapter derived.
    public var claim: StateClaim

    /// Creates an observation.
    public init(ref: AgentRef, entityID: String, identity: IdentityStrength, facts: AgentFacts, claim: StateClaim) {
        self.ref = ref
        self.entityID = entityID
        self.identity = identity
        self.facts = facts
        self.claim = claim
    }
}

/// What one source can give, in the words.
public struct AdapterCapabilities: Sendable, Equatable {
    /// How exact one kind of fact is.
    public enum Level: String, Sendable {
        /// The source does not give the fact.
        case none
        /// The source guesses the fact from patterns.
        case heuristic
        /// The source states the fact.
        case exact
    }

    /// How stable the surface of the source is.
    public enum Stability: String, Sendable {
        /// A documented interface.
        case documented
        /// A preview interface.
        case preview
        /// An internal surface of another program. It can change with each release.
        case `internal`
        /// Patterns only.
        case heuristic
    }

    /// Whether the adapter finds agents.
    public var discover: Level
    /// Whether the adapter gives the turn state.
    public var status: Level
    /// Whether the adapter sees that an agent waits for the user.
    public var blocked: Level
    /// Whether the adapter sees tool calls.
    public var toolCalls: Level
    /// Whether the adapter gives token counts.
    public var tokens: Level
    /// Whether the adapter gives a timeline.
    public var timeline: Level
    /// Whether the adapter gives a multiplexer location.
    public var locator: Level
    /// The stability of the surface.
    public var stability: Stability

    /// Creates the value.
    public init(
        discover: Level, status: Level, blocked: Level, toolCalls: Level, tokens: Level, timeline: Level,
        locator: Level, stability: Stability
    ) {
        self.discover = discover
        self.status = status
        self.blocked = blocked
        self.toolCalls = toolCalls
        self.tokens = tokens
        self.timeline = timeline
        self.locator = locator
        self.stability = stability
    }
}

/// The result of one refresh of one adapter.
public struct AdapterReport: Sendable, Equatable {
    /// Each agent that the adapter sees now. An agent that is not in the list is gone for this adapter.
    public var observations: [AgentObservation]
    /// The health of the adapter. The `machine` entity shows it.
    public var health: AdapterStatus
    /// The paths whose change must start the next refresh at once: folders and files.
    public var watchPaths: [String]
    /// `true` when the adapter stopped at its work budget and has more to read. The owner calls `refresh` again soon.
    public var moreWork: Bool

    /// Creates a report.
    public init(observations: [AgentObservation], health: AdapterStatus, watchPaths: [String] = [], moreWork: Bool = false) {
        self.observations = observations
        self.health = health
        self.watchPaths = watchPaths
        self.moreWork = moreWork
    }
}

/// An action that the daemon asks an adapter to do for one agent.
public enum AdapterAction: Sendable, Equatable {
    /// Allow or deny an open permission request.
    case approve(requestID: String, allow: Bool)
    /// Send a prompt.
    case prompt(String)
    /// Stop the turn and keep the session.
    case interrupt
    /// End the session.
    case terminate
}

/// The answer of an adapter to an action.
public enum AdapterActionResult: Sendable, Equatable {
    /// The adapter did the action.
    case done
    /// The adapter has no capability for the action.
    case unsupported
    /// The action failed. The text says why.
    case failed(String)
}

/// One source of agent facts.
///
/// An adapter is passive: it reads its source when the owner calls `refresh`, and it never waits for an event.
/// The owner calls each method of one adapter from one serial queue, so an adapter needs no lock.
/// An adapter takes each input through an injected part: a root folder, a process runner, a process table and a clock.
public protocol AgentAdapter: AnyObject {
    /// The adapter name in the `machine` entity, for example `claude-code`.
    var name: String { get }
    /// What the source can give.
    var capabilities: AdapterCapabilities { get }
    /// Reads the source and returns each agent that the adapter sees now.
    /// It never throws: a fault lowers the health in the report, and the facts that still hold stay.
    func refresh() -> AdapterReport
    /// Does an action for one agent. An adapter with no capability for it returns `.unsupported`.
    func execute(_ action: AdapterAction, on agent: AgentRef) -> AdapterActionResult
}

extension AgentAdapter {
    public func execute(_ action: AdapterAction, on agent: AgentRef) -> AdapterActionResult {
        .unsupported
    }
}

extension Capability {
    /// The capabilities that a session of the Claude desktop app can have in version 1.
    /// Such a session is read-only, except approve and deny through the hook. It has no attach.
    public static let desktopAllowed: [Capability] = [.approve, .timeline, .tokens]
}

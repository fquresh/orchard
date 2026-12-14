import OrchCore

/// One fact of a session record, in harness-neutral words. Each session parser gives these.
public enum SessionFact: Sendable, Equatable {
    /// The session ID of the harness.
    case sessionID(String)
    /// The working directory.
    case cwd(String)
    /// The title of the session.
    case title(String)
    /// The model name.
    case model(String)
    /// The version of the harness.
    case version(String)
    /// The process ID that the store names for the session.
    case pid(Int32)
    /// A fact of the progress model.
    case progress(ProgressEvent)
    /// The agent waits for the approval of a tool call.
    case approval(tool: String?)
}

/// The facts of one record of a session store, with the time of the record.
public struct SessionLine: Sendable, Equatable {
    /// The time of the record in milliseconds since the Unix epoch.
    public var atMs: Int64?
    /// The facts, in order.
    public var facts: [SessionFact]

    /// Creates the value.
    public init(atMs: Int64?, _ facts: [SessionFact]) {
        self.atMs = atMs
        self.facts = facts
    }
}

/// Folds the `SessionLine`s of one session: the names, the turn and the progress.
///
/// Guarantees: the memory has the fixed limit of `ProgressTracker`. The same lines give the same result.
public struct SessionFold: Sendable {
    /// The session ID.
    public private(set) var sessionID: String?
    /// The working directory.
    public private(set) var cwd: String?
    /// The title.
    public private(set) var title: String?
    /// The latest model.
    public private(set) var model: String?
    /// The version of the harness.
    public private(set) var version: String?
    /// The process ID that the store names.
    public private(set) var pid: Int32?
    /// The time of the first record with a time.
    public private(set) var firstMs: Int64?
    /// The time of the last record with a time.
    public private(set) var lastMs: Int64?
    /// The start time of the current or last turn.
    public private(set) var turnStartedMs: Int64?
    /// The end time of the last turn, when it ended.
    public private(set) var turnEndedMs: Int64?
    /// `true` when the last turn ended with a failed model request.
    public private(set) var failed = false
    /// The progress state.
    public private(set) var tracker = ProgressTracker()

    /// Creates an empty fold. `cwd` is a first guess, for example from the folder name; a record can replace it.
    public init(cwd: String? = nil) {
        self.cwd = cwd
        tracker.cwd = cwd
    }

    /// Takes the next record.
    public mutating func apply(_ line: SessionLine) {
        let at = line.atMs.flatMap { TextRules.plausibleTimeMs.contains($0) ? $0 : nil }
        if let at {
            firstMs = min(firstMs ?? at, at)
            lastMs = max(lastMs ?? at, at)
        }
        for fact in line.facts {
            switch fact {
            case .sessionID(let id): if sessionID == nil { sessionID = id }
            case .cwd(let path):
                cwd = path
                tracker.cwd = path
            case .title(let text): title = text
            case .model(let name): model = name
            case .version(let text): version = text
            case .pid(let value): pid = value
            case .approval(let tool): tracker.noteApproval(tool: tool, atMs: at)
            case .progress(let event):
                let wasOpen = tracker.phase == .open
                tracker.apply(event, atMs: at)
                switch event {
                case .turnEnded:
                    if wasOpen || turnEndedMs == nil { turnEndedMs = at ?? turnEndedMs }
                    failed = false
                case .apiError:
                    turnEndedMs = at ?? turnEndedMs
                    failed = true
                case .prompt:
                    turnStartedMs = at ?? turnStartedMs
                    turnEndedMs = nil
                    failed = false
                default:
                    if !wasOpen && tracker.phase == .open {
                        turnStartedMs = at ?? turnStartedMs
                        turnEndedMs = nil
                        failed = false
                    }
                }
            }
        }
    }

    /// The progress now. An empty progress gives `nil`.
    public var progress: AgentProgress? {
        let value = tracker.progress
        return value.isEmpty ? nil : value
    }
}

/// The state rules for a session that the daemon reads from a store of the harness.
///
/// Guarantees:
/// - A session with no live process and no update for `staleAfterMs` is `ended` when the process scan was complete,
///   and `idle` when it was not. It is never `working`.
/// - A claim with no live process has the confidence `low`.
/// - The rules read no clock: the caller gives the wall time.
public enum SessionRules {
    /// The quiet time after which a session with no live process is over.
    /// (the 10 minute liveness rule). Reason: a turn of a live agent writes a record at least each few minutes.
    public static let staleAfterMs: Int64 = 600_000
    /// The age of the last update at which an adapter drops a session with no live process from its list.
    /// Reason: the reducer turns a turn end into `idle.dormant` after 24 h, so an older session adds nothing.
    public static let listWindowMs: Int64 = 24 * 3_600_000
    /// The quiet time after which an open turn with no tool call and no turn-end signal in the format is `unknown`.
    /// Reason: a model answer streams within this time, so a longer silence means the source missed the turn end.
    public static let silentTurnMs: Int64 = 120_000

    /// What the rules know about the process of a session.
    public enum Liveness: Sendable, Equatable {
        /// A live process belongs to the session.
        case alive(AgentProcess)
        /// The process scan was complete and found no process for the session.
        case noProcess
        /// The daemon could not read the process table.
        case unknown
    }

    /// The claim for a session.
    /// - Parameters:
    ///   - fold: the folded records.
    ///   - updatedMs: the time of the last change of the store for this session.
    ///   - liveness: the process facts.
    ///   - turnEndKnown: `true` when the format records the end of each turn.
    ///   - tier: the trust tier of the store.
    ///   - wallMs: the wall time now.
    public static func claim(
        fold: SessionFold, updatedMs: Int64?, liveness: Liveness, turnEndKnown: Bool, tier: TrustTier, source: String,
        wallMs: Int64
    ) -> StateClaim {
        let last = max(updatedMs ?? 0, fold.lastMs ?? 0)
        let quietMs = last > 0 ? wallMs - last : Int64.max
        let phase = fold.tracker.phase
        switch liveness {
        case .alive:
            if fold.tracker.awaitingApproval {
                return StateClaim(
                    state: .needsInput, substate: .permission, confidence: .medium, evidence: source + ": approval wait", tier: tier,
                    sinceMs: fold.tracker.step?.sinceMs)
            }
            switch phase {
            case .open:
                if !turnEndKnown && fold.tracker.openTools.isEmpty && quietMs > silentTurnMs {
                    return .unknown(source + ": quiet turn with no end record", tier: tier)
                }
                return StateClaim(
                    state: .working, confidence: .medium, evidence: source + ": turn in progress", tier: tier,
                    sinceMs: fold.turnStartedMs)
            case .ended:
                if fold.failed {
                    return StateClaim(
                        state: .failed, substate: .api, confidence: .medium, evidence: source + ": model request failed", tier: tier,
                        sinceMs: fold.turnEndedMs)
                }
                return StateClaim(
                    state: .ready, confidence: .medium, evidence: source + ": turn ended", tier: tier, sinceMs: fold.turnEndedMs)
            case .none:
                return StateClaim(
                    state: .ready, confidence: .medium, evidence: source + ": no turn yet", tier: tier, sinceMs: fold.firstMs)
            }
        case .noProcess, .unknown:
            if quietMs > staleAfterMs {
                if liveness == .noProcess {
                    return StateClaim(
                        state: .ended, confidence: .medium, evidence: source + ": no process and no update for 10 minutes",
                        tier: tier, sinceMs: last > 0 ? last : nil)
                }
                return StateClaim(
                    state: .idle, confidence: .low, evidence: source + ": no update for 10 minutes", tier: tier,
                    sinceMs: last > 0 ? last : nil)
            }
            if phase == .open {
                return StateClaim(
                    state: .working, confidence: .low, evidence: source + ": recent turn, no process found", tier: tier,
                    sinceMs: fold.turnStartedMs)
            }
            return StateClaim(
                state: .ready, confidence: .low, evidence: source + ": turn ended, no process found", tier: tier,
                sinceMs: fold.turnEndedMs ?? fold.firstMs)
        }
    }

    /// Pairs sessions with live processes of the same agent and the same working directory, when the store
    /// names no pid. In each folder the newest session gets the newest process, and so on.
    /// A process never pairs with a session whose last update is older than the start of the process.
    /// - Returns: the process for each session index.
    public static func pairByFolder(
        sessions: [(cwd: String?, updatedMs: Int64)], processes: [AgentProcess]
    ) -> [Int: AgentProcess] {
        var result: [Int: AgentProcess] = [:]
        var byFolder: [String: [Int]] = [:]
        for (index, session) in sessions.enumerated() {
            guard let cwd = session.cwd, !cwd.isEmpty else { continue }
            byFolder[cwd, default: []].append(index)
        }
        for (cwd, indexes) in byFolder {
            var free = processes.filter { $0.cwd == cwd }.sorted { ($0.startMs, $0.pid) > ($1.startMs, $1.pid) }
            let ordered = indexes.sorted { (sessions[$0].updatedMs, $0) > (sessions[$1].updatedMs, $1) }
            for index in ordered {
                guard let position = free.firstIndex(where: { $0.startMs <= sessions[index].updatedMs + AgentProcessRules.startSlackMs })
                else { continue }
                result[index] = free.remove(at: position)
            }
        }
        return result
    }

    /// The observation of a session.
    public static func observation(
        adapter: String, idPrefix: String, agent: String, nativeID: String, fold: SessionFold, claim: StateClaim,
        process: AgentProcess?, processKnown: Bool, wallMs: Int64
    ) -> AgentObservation {
        let ended = claim.state == .ended
        var progress = fold.progress
        if ended || process == nil && claim.state != .working { progress?.step = nil }
        let facts = AgentFacts(
            title: fold.title, harness: AgentProcessRules.harness(of: agent), harnessVersion: fold.version, model: fold.model,
            cwd: fold.cwd ?? process?.cwd, activity: ended ? nil : progress?.step?.text, turnStartedMs: fold.turnStartedMs,
            turnEndedMs: fold.turnEndedMs, tokens: progress?.context.map { TokenUsage(context: $0.tokens) },
            pid: process?.pid, lastEventMs: fold.lastMs, progress: progress, cpuMs: process?.cpuMs)
        let ref = AgentRef(
            adapter: adapter, nativeID: nativeID, sessionID: fold.sessionID ?? nativeID, pids: process.map { [$0.pid] } ?? [],
            pidsKnown: processKnown, cwd: fold.cwd ?? process?.cwd, agent: agent)
        return AgentObservation(ref: ref, entityID: idPrefix + nativeID, identity: .firstParty, facts: facts, claim: claim)
    }
}

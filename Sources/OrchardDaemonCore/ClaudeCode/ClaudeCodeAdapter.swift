import OrchCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The settings of the ClaudeCode adapter. Each timing or size value has its reason at its declaration.
public struct ClaudeCodeOptions: Sendable, Equatable {
    /// The Claude Code folder. The daemon gives `~/.claude`. A test gives a temporary folder.
    public var claudeHome: String
    /// The paths where the `claude` binary can be, in order. An empty list means "never run it".
    public var executables: [String]
    /// The environment of the `claude` child process.
    public var environment: [String: String]

    /// How often the adapter runs `claude agents --json` as a safety net.
    /// Reason: one run costs 0.14 s of CPU time (measured on Claude Code 2.1.345), so 60 s gives 0.23% of one core.
    /// The session files are the fast path, so the command does not need the 30 s.
    public var agentsCommandIntervalMs: Int64 = 60_000
    /// The shortest time between two runs of the command, when a session file gives no `status`.
    public var agentsCommandMinGapMs: Int64 = 5_000
    /// The longest run of the command. A normal run takes 0.2 s.
    public var agentsCommandTimeoutMs: Int64 = 10_000
    /// The age at which the adapter stops to use the last output of the command: 3 missed runs.
    public var agentsCommandMaxAgeMs: Int64 = 180_000
    /// The transcript bytes that one refresh reads at most, for all sessions together.
    /// Reason: the read of 8 MiB takes less than 0.1 s, so a file event of another session never waits long.
    public var transcriptBudgetBytes = 8 * 1_048_576
    /// The largest count of session files that the adapter tracks. A larger count is a fault of the folder.
    public var maxSessions = 512
    /// How long an ended session stays in the fleet.
    public var endedRetentionMs: Int64 = 24 * 3_600_000
    /// The largest count of ended sessions that stay.
    public var maxEnded = 64
    /// The shortest time between two searches for a transcript that is not at its expected path.
    public var transcriptSearchGapMs: Int64 = 30_000
    /// How long a session file must fail to parse before the adapter reports it.
    /// Reason: Claude Code rewrites the file in place, so a reader sees a partial file for a moment.
    public var parseFailureGraceMs: Int64 = 5_000

    /// Creates the settings.
    public init(claudeHome: String, executables: [String] = [], environment: [String: String] = [:]) {
        self.claudeHome = claudeHome
        self.executables = executables
        self.environment = environment
    }
}

/// The events and the position of the timeline of one agent, for a stream provider.
public struct TimelineSnapshot: Sendable, Equatable {
    /// A number that changes when the adapter read the transcript again from its start. `seq` starts again then.
    public var generation: Int
    /// The newest events, oldest first.
    public var events: [TimelineEvent]
    /// The `seq` of the next event.
    public var nextSeq: Int64
}

/// Finds Claude Code sessions with no hooks and derives their state.
///
/// Sources, in the order of their use:
/// 1. The session files `<claudeHome>/sessions/<pid>.json`. The owner watches the paths of the report.
/// 2. `claude agents --json`, when the binary exists: a safety net each 60 s, and the source of `status`
///    when a session file has none. The adapter works with no binary.
/// 3. The process table: a session whose process is gone, or whose pid belongs to another process, is `ended`.
/// 4. The transcript tail: timeline, model, branch, token totals, and the substate.
///
/// The adapter reads only. It never reads a `.key` file, it never opens the messaging socket,
/// and it never writes below `claudeHome`.
public final class ClaudeCodeAdapter: AgentAdapter {
    public let name = "claude-code"

    public let capabilities = AdapterCapabilities(
        discover: .exact, status: .exact, blocked: .exact, toolCalls: .exact, tokens: .exact, timeline: .exact, locator: .none,
        stability: .internal)

    /// The prefix of the `id` of an `agent` entity of this adapter.
    public static let idPrefix = "cc:"
    /// The step of a session whose turn ended while a background task still runs.
    public static let backgroundStep = "Running a background task"

    private struct Tracked {
        let pid: Int32
        var stamp: FileStatus?
        var file: ClaudeSessionFile?
        var failingSince: Instant?
        var tail: TranscriptTail?
        var tailSessionID: String?
        var transcript = ClaudeTranscriptState()
        var generation = 0
        var caughtUp = false
        var transcriptPath: String?
        var searchedAt: Instant?
        var published: AgentObservation?
    }

    private struct Ended {
        var observation: AgentObservation
        var endedAtMs: Int64
    }

    private struct AgentsResult {
        var byPid: [Int32: ClaudeAgentEntry] = [:]
        var bySession: [String: ClaudeAgentEntry] = [:]
        var entries: [ClaudeAgentEntry] = []
        var fetchedAt: Instant
    }

    private let options: ClaudeCodeOptions
    private let runner: any ProcessRunner
    private let processTable: any ProcessTable
    private let clock: any DaemonClock
    private var tracked: [Int32: Tracked] = [:]
    private var ended: [String: Ended] = [:]
    private var agents: AgentsResult?
    private var agentsFailure: String?
    /// The session files that the last refresh did not read, because of a limit. Shown in the health.
    private var skippedSessionFiles = 0
    private var listingTruncated = false
    private var lastAgentsRun: Instant?
    private var timelines: [String: Int32] = [:]

    /// Creates the adapter. Each input comes through an injected part.
    public init(options: ClaudeCodeOptions, runner: any ProcessRunner, processTable: any ProcessTable, clock: any DaemonClock) {
        self.options = options
        self.runner = runner
        self.processTable = processTable
        self.clock = clock
    }

    private var sessionsFolder: String { options.claudeHome + "/sessions" }
    private var projectsFolder: String { options.claudeHome + "/projects" }

    // MARK: - Refresh

    public func refresh() -> AdapterReport {
        let now = clock.now()
        let wall = clock.wallMs()

        guard let listing = FileIO.listDirectory(sessionsFolder, limit: options.maxSessions * 4) else {
            for pid in Array(tracked.keys) { retire(pid, wallMs: wall) }
            pruneEnded(wallMs: wall)
            return AdapterReport(
                observations: endedObservations(),
                health: AdapterStatus(name: name, health: .down, detail: "the folder ~/.claude/sessions does not exist"),
                watchPaths: [options.claudeHome])
        }

        // 1. The session files.
        var present: Set<Int32> = []
        listingTruncated = listing.truncated
        skippedSessionFiles = 0
        for fileName in listing.names {
            guard let pid = ClaudeSessionFileParser.pid(fromFileName: fileName) else { continue }
            guard present.count < options.maxSessions else {
                skippedSessionFiles += 1
                continue
            }
            let path = sessionsFolder + "/" + fileName
            guard let status = FileIO.status(path), status.kind == .file else { continue }
            present.insert(pid)
            var entry = tracked[pid] ?? Tracked(pid: pid)
            if entry.stamp != status || entry.failingSince != nil {
                entry.stamp = status
                var parsed: ClaudeSessionFile?
                if case .content(let bytes) = FileIO.readFile(path, maxBytes: ClaudeSessionFileParser.maxBytes),
                    case .success(let file) = ClaudeSessionFileParser.parse(bytes, filePid: pid)
                {
                    parsed = file
                }
                if let parsed {
                    entry.file = parsed
                    entry.failingSince = nil
                } else if entry.failingSince == nil {
                    // The last good facts stay. The next refresh reads the file again.
                    entry.failingSince = now
                }
            }
            tracked[pid] = entry
        }
        for pid in Array(tracked.keys) where !present.contains(pid) { retire(pid, wallMs: wall) }

        // 2. `claude agents --json`.
        runAgentsCommandIfDue(now: now)
        var freshAgents: AgentsResult?
        if let agents, now - agents.fetchedAt <= options.agentsCommandMaxAgeMs { freshAgents = agents }

        // 3. Liveness, transcript and state for each session.
        var budget = options.transcriptBudgetBytes
        var moreWork = false
        var candidates: [(observation: AgentObservation, alive: Bool, startedAt: Int64, pid: Int32)] = []
        var matchedSessions: Set<String> = []
        var matchedPids: Set<Int32> = []
        for pid in tracked.keys.sorted() {
            guard var entry = tracked[pid], let file = entry.file else { continue }
            matchedPids.insert(pid)
            if let session = file.sessionID { matchedSessions.insert(session) }
            let liveness = ClaudeLiveness.check(file: file, entry: processTable.entry(pid: pid))
            let fromCommand = freshAgents?.byPid[pid] ?? file.sessionID.flatMap { freshAgents?.bySession[$0] }

            if liveness.isDead {
                let deadSince = file.updatedAtMs ?? file.statusUpdatedAtMs ?? entry.stamp?.modifiedMs ?? wall
                if wall - deadSince > options.endedRetentionMs {
                    // A stale file of an old crash. It is not part of the fleet.
                    entry.published = nil
                    tracked[pid] = entry
                    continue
                }
            } else if let session = file.sessionID {
                if step(&entry, session: session, cwd: file.cwd, now: now, budget: &budget) { moreWork = true }
            }

            var observation = observe(entry: entry, file: file, liveness: liveness, fromCommand: fromCommand, wallMs: wall)
            observation.facts.progress = progress(of: &entry, claim: observation.claim, dead: liveness.isDead, wallMs: wall)
            entry.published = observation
            tracked[pid] = entry
            candidates.append((observation, !liveness.isDead, file.startedAtMs ?? 0, pid))
        }

        // 4. Sessions that only the command reports, for example background sessions.
        for entry in freshAgents?.entries ?? [] {
            if let pid = entry.pid, matchedPids.contains(pid) { continue }
            if let session = entry.sessionID, matchedSessions.contains(session) { continue }
            guard let observation = observe(commandOnly: entry, wallMs: wall) else { continue }
            candidates.append((observation, true, entry.startedAtMs ?? 0, entry.pid ?? 0))
        }

        // 5. One observation for each `id`: a resumed session has a new file with the same session ID.
        var best: [String: (observation: AgentObservation, alive: Bool, startedAt: Int64, pid: Int32)] = [:]
        for candidate in candidates {
            guard let other = best[candidate.observation.entityID] else {
                best[candidate.observation.entityID] = candidate
                continue
            }
            let better =
                candidate.alive != other.alive
                ? candidate.alive
                : candidate.startedAt != other.startedAt ? candidate.startedAt > other.startedAt : candidate.pid > other.pid
            if better { best[candidate.observation.entityID] = candidate }
        }
        timelines = [:]
        for (id, candidate) in best where tracked[candidate.pid]?.tail != nil { timelines[id] = candidate.pid }
        for id in best.keys { ended[id] = nil }
        pruneEnded(wallMs: wall)

        // 6. The report.
        var watch = [sessionsFolder]
        for pid in tracked.keys.sorted() {
            watch.append(sessionsFolder + "/\(pid).json")
            if let path = tracked[pid]?.transcriptPath { watch.append(path) }
        }
        let observations = best.keys.sorted().compactMap { best[$0]?.observation } + endedObservations()
        return AdapterReport(observations: observations, health: health(now: now), watchPaths: watch, moreWork: moreWork)
    }

    // MARK: - The timeline

    /// The timeline of one agent, or `nil` when the adapter has no transcript for the `id`.
    /// The owner calls it from the queue of the adapter, after a refresh.
    public func timeline(entityID: String) -> TimelineSnapshot? {
        guard let pid = timelines[entityID], let entry = tracked[pid] else { return nil }
        return TimelineSnapshot(generation: entry.generation, events: entry.transcript.timeline, nextSeq: entry.transcript.nextSeq)
    }

    // MARK: - Parts of the refresh

    /// Reads new transcript bytes of one session. Returns `true` when more bytes wait.
    private func step(_ entry: inout Tracked, session: String, cwd: String?, now: Instant, budget: inout Int) -> Bool {
        if entry.tailSessionID != session {
            // A new session in the same process, for example after `/clear`.
            entry.tail = nil
            entry.tailSessionID = session
            entry.transcript = ClaudeTranscriptState()
            entry.transcript.cwd = cwd
            entry.generation += 1
            entry.caughtUp = false
            entry.transcriptPath = nil
            entry.searchedAt = nil
        }
        if entry.tail == nil {
            guard let path = locateTranscript(&entry, session: session, cwd: cwd, now: now) else { return false }
            entry.tail = TranscriptTail(path: path)
            entry.transcriptPath = path
        }
        guard var tail = entry.tail, budget > 0 else { return entry.tail != nil && !entry.caughtUp }
        var state = entry.transcript
        var restarted = false
        let before = tail.offset
        let result = tail.step(
            maxBytes: budget,
            onRestart: {
                state = ClaudeTranscriptState()
                state.cwd = cwd
                restarted = true
            },
            onLine: { value in state.apply(ClaudeTranscriptParser.parse(value)) })
        budget -= Int(max(0, tail.offset - (restarted ? 0 : before)))
        entry.tail = tail
        entry.transcript = state
        if restarted { entry.generation += 1 }
        switch result {
        case .missing:
            // The file went away. The next refresh looks for it again.
            entry.tail = nil
            entry.transcriptPath = nil
            entry.caughtUp = false
            return false
        case .caughtUp:
            entry.caughtUp = true
            return false
        case .moreToRead:
            entry.caughtUp = false
            return true
        }
    }

    /// Finds the transcript of a session: the path from the slug rule first, then a search in each project folder.
    private func locateTranscript(_ entry: inout Tracked, session: String, cwd: String?, now: Instant) -> String? {
        let fileName = session + ".jsonl"
        if let cwd {
            let direct = projectsFolder + "/" + ClaudeNames.projectSlug(cwd: cwd) + "/" + fileName
            if FileIO.status(direct)?.kind == .file { return direct }
        }
        // The session can have started in another folder. The search is rare, so it has a gap.
        if let searched = entry.searchedAt, now - searched < options.transcriptSearchGapMs { return nil }
        entry.searchedAt = now
        // The cap of 4,096 project folders bounds the search. A miss only means no transcript facts.
        for folder in (FileIO.listDirectory(projectsFolder, limit: 4_096)?.names ?? []).sorted() {
            let path = projectsFolder + "/" + folder + "/" + fileName
            if FileIO.status(path)?.kind == .file { return path }
        }
        return nil
    }

    private func observe(
        entry: Tracked, file: ClaudeSessionFile, liveness: ClaudeLiveness, fromCommand: ClaudeAgentEntry?, wallMs: Int64
    ) -> AgentObservation {
        let summary = entry.transcript.summary
        let hasTranscript = entry.tail != nil
        var input = ClaudeStateInput(
            pid: file.pid, liveness: liveness, fileUpdatedAtMs: file.updatedAtMs ?? entry.stamp?.modifiedMs,
            backgroundState: fromCommand?.state, transcript: hasTranscript && entry.caughtUp ? summary : nil, wallMs: wallMs)
        if let status = file.status {
            input.status = status
            input.statusSource = .sessionFile
            input.waitingFor = file.waitingFor
            input.statusUpdatedAtMs = file.statusUpdatedAtMs
        } else if let status = fromCommand?.status {
            input.status = status
            input.statusSource = .agentsCommand
            input.waitingFor = fromCommand?.waitingFor
        }
        let result = ClaudeStateRules.derive(input)

        let cwd = file.cwd ?? fromCommand?.cwd
        let title = file.name ?? fromCommand?.name ?? summary.title ?? cwd.map(TextRules.lastPathComponent) ?? "claude \(file.pid)"
        let dead = liveness.isDead
        let facts = AgentFacts(
            title: title, harness: "claude-code", harnessVersion: file.version ?? summary.version,
            entrypoint: Self.entrypoint(file.entrypoint), model: summary.model, effort: summary.effort, cwd: cwd,
            activity: dead ? nil : entry.transcript.activityLine, turnStartedMs: summary.turnStartedMs,
            turnEndedMs: result.turnEndedMs, tokens: summary.tokens, pid: dead ? nil : file.pid,
            capabilities: hasTranscript && !dead ? [.timeline, .tokens] : [], lastEventMs: summary.lastEventMs)
        let nativeID = file.sessionID ?? "pid-\(file.pid)-\(file.startedAtMs ?? 0)"
        return AgentObservation(
            ref: AgentRef(
                adapter: name, nativeID: nativeID, sessionID: file.sessionID, pids: dead ? [] : [file.pid], cwd: cwd,
                agent: "claude"),
            entityID: Self.idPrefix + nativeID, identity: .firstParty, facts: facts, claim: result.claim)
    }

    /// The progress of one session from its transcript. A permission wait shows as the step and adds one milestone.
    /// A dead session has no step. A session with no transcript gives `nil`.
    private func progress(of entry: inout Tracked, claim: StateClaim, dead: Bool, wallMs: Int64) -> AgentProgress? {
        guard entry.tail != nil else { return nil }
        if !dead && claim.state == .needsInput && (claim.substate == .permission || claim.substate == nil) {
            let tool = entry.transcript.summary.openTools.last?.name
            entry.transcript.noteApproval(tool: tool, atMs: claim.sinceMs ?? wallMs)
        } else if claim.state != .needsInput {
            entry.transcript.clearApproval()
        }
        var progress = entry.transcript.progress
        if dead || claim.state == .ended { progress.step = nil }
        if claim.state == .working && claim.substate == .background && progress.step == nil {
            // The turn ended, but a shell or a subagent that the turn started still runs.
            progress.step = AgentProgress.Step(text: Self.backgroundStep, sinceMs: claim.sinceMs)
        }
        return progress.isEmpty ? nil : progress
    }

    private func observe(commandOnly entry: ClaudeAgentEntry, wallMs: Int64) -> AgentObservation? {
        guard let nativeID = entry.sessionID ?? entry.backgroundID else { return nil }
        // A background session has no local process. The command is the first-party proof that it exists.
        var liveness = ClaudeLiveness.alive
        if let pid = entry.pid {
            let file = ClaudeSessionFile(pid: pid, startedAtMs: entry.startedAtMs)
            liveness = ClaudeLiveness.check(file: file, entry: processTable.entry(pid: pid))
        } else if entry.status != nil {
            // The command gives `status` only while the process lives, and it gives the pid with it.
            liveness = .dead
        }
        let dead = liveness.isDead
        let result = ClaudeStateRules.derive(
            ClaudeStateInput(
                pid: entry.pid, liveness: liveness, status: entry.status, statusSource: .agentsCommand,
                waitingFor: entry.waitingFor, backgroundState: entry.state, wallMs: wallMs))
        let title = entry.name ?? entry.cwd.map(TextRules.lastPathComponent) ?? "claude"
        let facts = AgentFacts(
            title: title, harness: "claude-code", cwd: entry.cwd, turnEndedMs: result.turnEndedMs, pid: dead ? nil : entry.pid)
        return AgentObservation(
            ref: AgentRef(
                adapter: name, nativeID: nativeID, sessionID: entry.sessionID, pids: dead ? [] : entry.pid.map { [$0] } ?? [],
                cwd: entry.cwd, agent: "claude"),
            entityID: Self.idPrefix + nativeID, identity: .firstParty, facts: facts, claim: result.claim)
    }

    /// Maps `entrypoint` of a session file. `claude-desktop` is a session of the desktop app.
    static func entrypoint(_ raw: String?) -> Entrypoint? {
        guard let raw else { return nil }
        switch raw {
        case "cli": return .cli
        case "claude-desktop": return .desktop
        default: return Entrypoint(wireValue: raw)
        }
    }

    /// Moves a session whose file went away to the ended list.
    private func retire(_ pid: Int32, wallMs: Int64) {
        guard let entry = tracked.removeValue(forKey: pid) else { return }
        guard var observation = entry.published else { return }
        let result = ClaudeStateRules.derive(ClaudeStateInput(pid: pid, fileGone: true, wallMs: wallMs))
        if observation.claim.state != .ended {
            observation.claim = result.claim
            observation.claim.sinceMs = wallMs
        }
        observation.ref.pids = []
        observation.facts.pid = nil
        observation.facts.activity = nil
        observation.facts.capabilities = []
        observation.facts.progress?.step = nil
        ended[observation.entityID] = Ended(observation: observation, endedAtMs: wallMs)
    }

    private func pruneEnded(wallMs: Int64) {
        ended = ended.filter { wallMs - $0.value.endedAtMs <= options.endedRetentionMs }
        if ended.count > options.maxEnded {
            let oldestFirst = ended.sorted { ($0.value.endedAtMs, $0.key) < ($1.value.endedAtMs, $1.key) }
            for (id, _) in oldestFirst.prefix(ended.count - options.maxEnded) { ended[id] = nil }
        }
    }

    private func endedObservations() -> [AgentObservation] {
        ended.keys.sorted().compactMap { ended[$0]?.observation }
    }

    // MARK: - The command

    /// The first path of the list that is an executable file.
    private func executable() -> String? {
        options.executables.first { FileIO.status($0)?.kind == .file && access($0, X_OK) == 0 }
    }

    private func runAgentsCommandIfDue(now: Instant) {
        guard let path = executable() else {
            agents = nil
            agentsFailure = nil
            return
        }
        let needsStatus = tracked.values.contains { entry in
            entry.failingSince != nil || (entry.file != nil && entry.file?.status == nil)
        }
        if let last = lastAgentsRun {
            let elapsed = now - last
            let due = elapsed >= options.agentsCommandIntervalMs || (needsStatus && elapsed >= options.agentsCommandMinGapMs)
            if !due { return }
        }
        lastAgentsRun = now
        let result = runner.run(
            ProcessRequest(
                executable: path, arguments: ["agents", "--json"], environment: options.environment,
                timeoutMs: options.agentsCommandTimeoutMs, maxOutputBytes: ClaudeAgentsParser.maxBytes))
        switch result {
        case .exited(0, let stdout, _):
            switch ClaudeAgentsParser.parse(stdout) {
            case .success(let list):
                var fresh = AgentsResult(fetchedAt: now)
                fresh.entries = list.entries
                for entry in list.entries {
                    if let pid = entry.pid { fresh.byPid[pid] = entry }
                    if let session = entry.sessionID { fresh.bySession[session] = entry }
                }
                agents = fresh
                agentsFailure = list.skipped > 0 ? "\(list.skipped) entries have an unknown shape" : nil
            case .failure(let failure):
                agentsFailure = "the output does not parse (\(failure))"
            }
        case .exited(let code, _, _):
            agentsFailure = "exit code \(code)"
        case .signaled(let signal):
            agentsFailure = "ended by signal \(signal)"
        case .timedOut:
            agentsFailure = "no result in \(options.agentsCommandTimeoutMs / 1_000) s"
        case .outputTooLarge:
            agentsFailure = "the output is too large"
        case .failedToStart(let reason):
            agentsFailure = "did not start (\(reason))"
        case .unknownExit(let reason):
            agentsFailure = "the end is not known (\(reason))"
        }
    }

    private func health(now: Instant) -> AdapterStatus {
        let failing = tracked.values.filter { entry in
            guard let since = entry.failingSince else { return false }
            return now - since >= options.parseFailureGraceMs
        }.count
        var problems: [String] = []
        if failing > 0 { problems.append("\(failing) session files do not parse") }
        if let agentsFailure { problems.append("claude agents --json: \(agentsFailure)") }
        if listingTruncated {
            problems.append("~/.claude/sessions has more than \(options.maxSessions * 4) entries; the daemon read only a part")
        }
        if skippedSessionFiles > 0 {
            problems.append("\(skippedSessionFiles) session files over the limit of \(options.maxSessions) are not shown")
        }
        if !problems.isEmpty {
            return AdapterStatus(name: name, health: .degraded, detail: problems.joined(separator: "; "))
        }
        if executable() == nil {
            return AdapterStatus(name: name, health: .ok, detail: "session files only: no claude binary")
        }
        return AdapterStatus(name: name, health: .ok, detail: nil)
    }
}

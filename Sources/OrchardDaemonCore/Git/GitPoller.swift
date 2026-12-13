import OrchCore

/// The settings of the git poller. Each timing or size value has its reason at its declaration.
public struct GitPollerOptions: Sendable, Equatable {
    /// The path of the git binary.
    public var gitPath: String
    /// The environment of each git child process.
    public var environment: [String: String]

    /// The longest run of one git command.
    public var timeoutMs: Int64 = 5_000
    /// The largest output of one git command. A repo with 50,000 changed paths gives about 4 MiB.
    public var maxOutputBytes = 8 * 1_048_576
    /// The poll interval of a worktree with no working agent.
    public var idleIntervalMs: Int64 = 60_000
    /// The poll interval of a worktree with a working agent.
    public var activeIntervalMs: Int64 = 10_000
    /// The wait after an agent event before the poll.
    public var eventDelayMs: Int64 = 1_000
    /// The shortest time between two polls of one worktree.
    public var minGapMs: Int64 = 2_000
    /// How long the poller keeps the worktree of a folder before it asks git again.
    /// Reason: a folder rarely moves to another repo, and the question costs 7 ms.
    public var locateIntervalMs: Int64 = 300_000
    /// The largest count of worktrees that the poller tracks. Reason: each one costs a poll; 64 covers 3 big repos.
    public var maxWorktrees = 64

    /// Creates the settings.
    public init(gitPath: String = "/usr/bin/git", environment: [String: String] = [:]) {
        self.gitPath = gitPath
        self.environment = environment
    }
}

/// Polls git for each worktree that holds an agent, and keeps one `worktree` record for each.
///
/// Guarantees:
/// - Each git command runs with `--no-optional-locks`, a timeout and an output limit, so it never takes
///   `index.lock` from an agent and never hangs the daemon.
/// - One call of `poll` runs at most `maxRuns` git commands, one after the other. One repo at a time.
/// - The agents of one worktree share one result.
/// - A folder that is not in a repo, a deleted folder, a bare repo and a detached head give a correct result,
///   and never a crash.
///
/// The owner calls each method from one serial queue.
public final class GitPoller {
    private struct Located {
        /// `nil` when the folder is not in a worktree.
        var location: GitLocation?
        var at: Instant
    }

    private struct Tracked {
        var repoRoot: String
        var record: WorktreeRecord?
        var oid: String?
        var due: Instant
        var lastPoll: Instant?
        var failure: String?
    }

    private let options: GitPollerOptions
    private let runner: any ProcessRunner
    private let clock: any DaemonClock
    private var cwds: Set<String> = []
    private var activeCwds: Set<String> = []
    private var located: [String: Located] = [:]
    private var tracked: [String: Tracked] = [:]
    private var pendingEvents: [String: Instant] = [:]

    /// Creates the poller. Each input comes through an injected part.
    public init(options: GitPollerOptions, runner: any ProcessRunner, clock: any DaemonClock) {
        self.options = options
        self.runner = runner
        self.clock = clock
    }

    // MARK: - Input

    /// Sets the folders of the agents now. `active` names the folders of the agents that work now.
    /// A worktree that no folder names any more goes away.
    public func setFolders(_ folders: Set<String>, active: Set<String>) {
        cwds = folders
        activeCwds = active.intersection(folders)
        located = located.filter { folders.contains($0.key) }
        pendingEvents = pendingEvents.filter { folders.contains($0.key) }
        dropUnusedWorktrees()
    }

    /// Asks for a poll soon, because an agent in the folder did something.
    public func noteEvent(cwd: String) {
        guard cwds.contains(cwd) else { return }
        let at = clock.now() + options.eventDelayMs
        pendingEvents[cwd] = min(pendingEvents[cwd] ?? at, at)
    }

    // MARK: - Output

    /// Each `worktree` record by its `id`, the root path of the worktree.
    public var worktrees: [String: WorktreeRecord] {
        tracked.compactMapValues(\.record)
    }

    /// The `id` of the worktree of a folder, or `nil` when the folder is not in a worktree or not located yet.
    public func worktreeID(cwd: String) -> String? {
        guard let worktree = located[cwd]?.location?.worktree, tracked[worktree]?.record != nil else { return nil }
        return worktree
    }

    /// The health of the poller for the `machine` entity.
    public var health: AdapterStatus {
        let failures = tracked.keys.sorted().compactMap { tracked[$0]?.failure }
        if let first = failures.first {
            let more = failures.count > 1 ? " (and \(failures.count - 1) more)" : ""
            return AdapterStatus(name: "git", health: .degraded, detail: first + more)
        }
        return AdapterStatus(name: "git", health: .ok, detail: nil)
    }

    /// The time of the next work, or `nil` when no folder is known.
    public func nextDue() -> Instant? {
        var next: Instant?
        func consider(_ time: Instant) { next = min(next ?? time, time) }
        for cwd in cwds {
            guard let entry = located[cwd] else {
                consider(clock.now())
                continue
            }
            consider(entry.at + options.locateIntervalMs)
        }
        for value in tracked.values { consider(value.due) }
        for (cwd, time) in pendingEvents {
            guard let worktree = located[cwd]?.location?.worktree, let value = tracked[worktree] else { continue }
            consider(max(time, (value.lastPoll ?? time) + options.minGapMs))
        }
        return next
    }

    // MARK: - Work

    /// Runs the due work: first the location of new folders, then the most overdue worktree.
    /// Returns `true` when a `worktree` record or the folder map changed.
    @discardableResult
    public func poll(maxRuns: Int = 4) -> Bool {
        let now = clock.now()
        var runs = 0
        var changed = false

        // 1. Locate each folder that is new or whose location is old.
        for cwd in cwds.sorted() where runs < maxRuns {
            if let entry = located[cwd], now - entry.at < options.locateIntervalMs { continue }
            let before = located[cwd]?.location
            let location = locate(cwd, runs: &runs)
            located[cwd] = Located(location: location, at: now)
            if before != location { changed = true }
            if let location, tracked[location.worktree] == nil, tracked.count < options.maxWorktrees {
                tracked[location.worktree] = Tracked(repoRoot: location.repoRoot, due: now)
            }
        }
        if dropUnusedWorktrees() { changed = true }

        // 2. Move the due time of a worktree forward for each agent event.
        for (cwd, time) in pendingEvents {
            guard let worktree = located[cwd]?.location?.worktree, var value = tracked[worktree] else { continue }
            let at = max(time, (value.lastPoll ?? time) + options.minGapMs)
            value.due = min(value.due, at)
            tracked[worktree] = value
        }
        pendingEvents = [:]

        // 3. Poll the due worktrees, the most overdue first.
        let due = tracked.filter { $0.value.due <= now }.sorted { ($0.value.due, $0.key) < ($1.value.due, $1.key) }
        for (worktree, _) in due where runs < maxRuns {
            if pollWorktree(worktree, now: now, runs: &runs) { changed = true }
        }
        return changed
    }

    private func locate(_ cwd: String, runs: inout Int) -> GitLocation? {
        // A deleted folder or a file is not in a worktree. No git run is necessary.
        guard FileIO.status(cwd)?.kind == .directory else { return nil }
        runs += 1
        let result = git(["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir"], in: cwd)
        // Exit code 128: not a repo, or a bare repo with no work tree.
        guard let output = result.successOutput else { return nil }
        return GitLocationParser.parse(output)
    }

    private func pollWorktree(_ worktree: String, now: Instant, runs: inout Int) -> Bool {
        guard var value = tracked[worktree] else { return false }
        let active = cwds.contains { activeCwds.contains($0) && located[$0]?.location?.worktree == worktree }
        value.lastPoll = now
        value.due = now + (active ? options.activeIntervalMs : options.idleIntervalMs)
        let before = value.record
        guard FileIO.status(worktree)?.kind == .directory else {
            // The worktree folder went away. Each folder in it needs a new location.
            tracked[worktree] = nil
            for (cwd, entry) in located where entry.location?.worktree == worktree { located[cwd] = nil }
            return before != nil
        }
        runs += 1
        let result = git(["status", "--porcelain=v2", "--branch"], in: worktree)
        guard let output = result.successOutput else {
            value.failure = "git status failed in a worktree: " + Self.describe(result)
            tracked[worktree] = value
            return false
        }
        let status = GitStatusParser.parse(output)
        var lastCommit = value.record?.lastCommit
        if status.oid != value.oid {
            lastCommit = nil
            if status.oid != nil {
                // The head commit changed, so the last commit changed. Source: decision 10 of the progress file.
                runs += 1
                lastCommit = git(["log", "-1", "--format=%H%x1f%ct%x1f%s"], in: worktree).successOutput.flatMap(GitCommitParser.parse)
            }
            value.oid = status.oid
        }
        value.failure = nil
        value.record = WorktreeRecord(
            repoRoot: value.repoRoot, branch: status.branch, upstream: status.upstream, ahead: status.ahead, behind: status.behind,
            staged: status.staged, unstaged: status.unstaged, untracked: status.untracked, lastCommit: lastCommit)
        tracked[worktree] = value
        return value.record != before
    }

    @discardableResult
    private func dropUnusedWorktrees() -> Bool {
        let used = Set(cwds.compactMap { located[$0]?.location?.worktree })
        let before = tracked.count
        tracked = tracked.filter { used.contains($0.key) }
        return tracked.count != before
    }

    private func git(_ arguments: [String], in folder: String) -> ProcessResult {
        var environment = options.environment
        // Belt and braces with the flag: no optional lock, no prompt for a password, no pager.
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_PAGER"] = "cat"
        return runner.run(
            ProcessRequest(
                executable: options.gitPath, arguments: ["--no-optional-locks", "-C", folder] + arguments,
                workingDirectory: nil, environment: environment, timeoutMs: options.timeoutMs,
                maxOutputBytes: options.maxOutputBytes))
    }

    private static func describe(_ result: ProcessResult) -> String {
        switch result {
        case .exited(let code, _, _): return "exit code \(code)"
        case .signaled(let signal): return "ended by signal \(signal)"
        case .timedOut: return "no result in time"
        case .outputTooLarge: return "the output is too large"
        case .failedToStart(let reason): return "did not start (\(reason))"
        case .unknownExit(let reason): return "the end is not known (\(reason))"
        }
    }
}

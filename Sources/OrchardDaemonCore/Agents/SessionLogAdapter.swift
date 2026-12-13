import OrchCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// One session file that a format found.
public struct SessionFileCandidate: Sendable, Equatable {
    /// The path of the JSON Lines file.
    public var path: String
    /// The `id` of the session inside the adapter, usually the session ID from the file name.
    public var nativeID: String
    /// The working directory from the folder name or a side file, when known before the read.
    public var cwd: String?
    /// The process ID from a side file of the harness, when it names one.
    public var pid: Int32?
    /// The time at which the side file says the process opened the session. It guards against pid reuse.
    public var openedMs: Int64?
    /// The time of the last change of the file.
    public var modifiedMs: Int64
    /// The size of the file.
    public var size: Int64
    /// Facts from a side store of the harness, for example a title. The fold takes them at each discovery.
    public var hints: [SessionFact]

    /// Creates the value.
    public init(
        path: String, nativeID: String, cwd: String? = nil, pid: Int32? = nil, openedMs: Int64? = nil, modifiedMs: Int64, size: Int64,
        hints: [SessionFact] = []
    ) {
        self.hints = hints
        self.path = path
        self.nativeID = nativeID
        self.cwd = cwd
        self.pid = pid
        self.openedMs = openedMs
        self.modifiedMs = modifiedMs
        self.size = size
    }
}

/// The parser of the lines of one session file. It can keep state between lines, for example open tool calls.
public protocol SessionLineParser: Sendable {
    /// The facts of one line. A line with no fact that the daemon uses gives `nil`.
    mutating func parse(_ line: JSONValue) -> SessionLine?
}

/// How far the format of a harness was checked against a source.
public enum FormatCheck: Sendable, Equatable {
    /// No installed program or source was available to check the format. It comes from public documents or from binary strings.
    case experimental
    /// The source of an installed program confirms the format. The value names the program and its version, for example `omp 18.8.9`.
    case installedSource(String)
}

/// The rules of one harness whose sessions are JSON Lines files.
public protocol SessionLogFormat: Sendable {
    associatedtype Parser: SessionLineParser
    /// The adapter name, for example `pi`.
    var adapterName: String { get }
    /// The agent name in the process table, from `AgentProcessRules.agents`.
    var agent: String { get }
    /// The prefix of the `id` of an `agent` entity, for example `pi:`.
    var idPrefix: String { get }
    /// The folder whose absence means that the harness is not installed. A missing folder costs one `stat`.
    var root: String { get }
    /// The root as the health line shows it, with `~` for the home folder.
    var rootLabel: String { get }
    /// The words of the evidence line, for example `pi session file`.
    var source: String { get }
    /// How far the format was checked. The health line shows the result.
    var formatCheck: FormatCheck { get }
    /// `true` when the format records the end of each turn.
    var turnEndKnown: Bool { get }
    /// What the source can give.
    var capabilities: AdapterCapabilities { get }
    /// Finds the session files that changed since `sinceMs`. `limit` caps the count of listed entries.
    func discover(sinceMs: Int64, limit: Int) -> (candidates: [SessionFileCandidate], truncated: Bool)
    /// A new parser for one file.
    func parser(for candidate: SessionFileCandidate) -> Parser
}

/// The limits of a `SessionLogAdapter`.
public struct SessionLogLimits: Sendable, Equatable {
    /// The shortest time between two discovery scans. Reason: a scan lists folders, and a new session
    /// shows within this time; a known file is read at each refresh.
    public var discoverIntervalMs: Int64 = 5_000
    /// The most sessions that the adapter follows. The newest win.
    public var maxSessions = 32
    /// The most folder entries that one discovery scan reads.
    public var maxListedEntries = 20_000
    /// The bytes that one refresh reads over all files. Reason: it bounds the time of one tick; a file
    /// that is behind reads on at the next tick, and the report asks for that tick at once.
    public var budgetBytes = 4 * 1_048_576
    /// The size above which the adapter reads only the head and the last `tailBytes` of a file.
    /// Reason: a very long session holds old turns that no progress field needs.
    public var largeFileBytes: Int64 = 32 * 1_048_576
    /// The bytes of the end of a large file that the adapter reads.
    public var tailBytes: Int64 = 8 * 1_048_576
    /// The bytes of the start of a large file that the adapter reads, for the session header and the first prompt.
    public var headBytes = 262_144

    /// Creates the default limits.
    public init() {}
}

/// An adapter for a harness whose sessions are JSON Lines files that it appends to.
///
/// Guarantees:
/// - It only reads. It opens each file read-only and never locks it.
/// - With no root folder, a refresh costs one `stat` and the health is `absent`.
/// - One refresh reads at most `budgetBytes`. A file above `largeFileBytes` costs at most `headBytes` and `tailBytes`.
/// - A damaged line is skipped. A damaged file never stops the adapter.
public final class SessionLogAdapter<Format: SessionLogFormat>: AgentAdapter {
    public var name: String { format.adapterName }
    public var capabilities: AdapterCapabilities { format.capabilities }

    private struct Tracked {
        var candidate: SessionFileCandidate
        var tail: TranscriptTail
        var parser: Format.Parser
        var fold: SessionFold
        var caughtUp = false
        var damaged = 0
    }

    private let format: Format
    private let census: AgentProcessCensus?
    private let clock: any DaemonClock
    private let limits: SessionLogLimits
    private var tracked: [String: Tracked] = [:]
    private var lastDiscovery: Instant?
    private var truncated = false

    /// Creates the adapter. With no census, the adapter cannot see processes, and the liveness is unknown.
    public init(format: Format, census: AgentProcessCensus?, clock: any DaemonClock, limits: SessionLogLimits = SessionLogLimits()) {
        self.format = format
        self.census = census
        self.clock = clock
        self.limits = limits
    }

    public func refresh() -> AdapterReport {
        guard FileIO.status(format.root)?.kind == .directory else {
            tracked = [:]
            lastDiscovery = nil
            return AdapterReport(observations: [], health: AgentHealth.absent(name, format.rootLabel))
        }
        let now = clock.now()
        let wall = clock.wallMs()
        if lastDiscovery.map({ now - $0 >= limits.discoverIntervalMs }) ?? true {
            lastDiscovery = now
            discover(wallMs: wall)
        }

        var budget = limits.budgetBytes
        var moreWork = false
        for path in tracked.keys.sorted() {
            guard var entry = tracked[path] else { continue }
            if read(&entry, budget: &budget) { moreWork = true }
            tracked[path] = entry
        }

        let snapshot = census?.snapshot()
        let processes = snapshot?.processes(of: format.agent) ?? []
        let paths = tracked.keys.sorted()
        var storePids: [String: AgentProcess] = [:]
        var unpaired: [String] = []
        for path in paths {
            guard let entry = tracked[path] else { continue }
            if let pid = entry.fold.pid ?? entry.candidate.pid {
                if let process = snapshot?.process(pid: pid, startedBeforeMs: entry.candidate.openedMs ?? entry.fold.firstMs),
                    process.agent == format.agent
                {
                    storePids[path] = process
                }
            } else {
                unpaired.append(path)
            }
        }
        let used = Set(storePids.values.map(\.pid))
        let free = processes.filter { !used.contains($0.pid) }
        let pairs = SessionRules.pairByFolder(
            sessions: unpaired.map { path in
                let entry = tracked[path]
                return (entry?.fold.cwd ?? entry?.candidate.cwd, max(entry?.candidate.modifiedMs ?? 0, entry?.fold.lastMs ?? 0))
            }, processes: free)

        var observations: [AgentObservation] = []
        for path in paths {
            guard let entry = tracked[path] else { continue }
            let process = storePids[path] ?? unpaired.firstIndex(of: path).flatMap { pairs[$0] }
            let liveness: SessionRules.Liveness =
                process.map { .alive($0) } ?? (snapshot?.complete == true ? .noProcess : .unknown)
            let claim = SessionRules.claim(
                fold: entry.fold, updatedMs: entry.candidate.modifiedMs, liveness: liveness, turnEndKnown: format.turnEndKnown,
                tier: .transcript, source: format.source, wallMs: wall)
            observations.append(
                SessionRules.observation(
                    adapter: name, idPrefix: format.idPrefix, agent: format.agent, nativeID: entry.candidate.nativeID, fold: entry.fold,
                    claim: claim, process: process, processKnown: snapshot?.complete == true, wallMs: wall))
        }
        return AdapterReport(
            observations: observations, health: health(), watchPaths: [format.root] + paths, moreWork: moreWork)
    }

    private func discover(wallMs: Int64) {
        let found = format.discover(sinceMs: wallMs - SessionRules.listWindowMs, limit: limits.maxListedEntries)
        truncated = found.truncated
        let newest = found.candidates.sorted { ($0.modifiedMs, $0.path) > ($1.modifiedMs, $1.path) }.prefix(limits.maxSessions)
        var next: [String: Tracked] = [:]
        for candidate in newest {
            if var entry = tracked[candidate.path] {
                entry.candidate = candidate
                if !candidate.hints.isEmpty { entry.fold.apply(SessionLine(atMs: nil, candidate.hints)) }
                next[candidate.path] = entry
            } else {
                next[candidate.path] = start(candidate)
            }
        }
        tracked = next
    }

    private func start(_ candidate: SessionFileCandidate) -> Tracked {
        var parser = format.parser(for: candidate)
        var fold = SessionFold(cwd: candidate.cwd)
        if !candidate.hints.isEmpty { fold.apply(SessionLine(atMs: nil, candidate.hints)) }
        guard candidate.size > limits.largeFileBytes else {
            return Tracked(candidate: candidate, tail: TranscriptTail(path: candidate.path), parser: parser, fold: fold)
        }
        // A large file: the head gives the header and the first prompt, then the tail reads the end.
        for value in SessionFiles.headLines(candidate.path, maxBytes: limits.headBytes) {
            if let line = parser.parse(value) { fold.apply(line) }
        }
        let start = max(0, candidate.size - limits.tailBytes)
        return Tracked(candidate: candidate, tail: TranscriptTail(path: candidate.path, startingAt: start), parser: parser, fold: fold)
    }

    /// Reads new bytes of one file. Returns `true` when more bytes wait.
    private func read(_ entry: inout Tracked, budget: inout Int) -> Bool {
        guard budget > 0 else { return !entry.caughtUp }
        var parser = entry.parser
        var fold = entry.fold
        var tail = entry.tail
        let before = tail.offset
        var restarted = false
        let candidate = entry.candidate
        let result = tail.step(
            maxBytes: budget,
            onRestart: {
                parser = self.format.parser(for: candidate)
                fold = SessionFold(cwd: candidate.cwd)
                if !candidate.hints.isEmpty { fold.apply(SessionLine(atMs: nil, candidate.hints)) }
                restarted = true
            },
            onLine: { value in
                if let line = parser.parse(value) { fold.apply(line) }
            })
        budget -= Int(max(0, tail.offset - (restarted ? 0 : before)))
        entry.parser = parser
        entry.fold = fold
        entry.tail = tail
        entry.damaged = tail.stats.damaged + tail.stats.dropped
        switch result {
        case .missing:
            entry.caughtUp = true
            return false
        case .caughtUp:
            entry.caughtUp = true
            return false
        case .moreToRead:
            entry.caughtUp = false
            return true
        }
    }

    private func health() -> AdapterStatus {
        var notes: [String] = []
        switch format.formatCheck {
        case .experimental: notes.append(AgentHealth.experimentalNote)
        case .installedSource(let program): notes.append(AgentHealth.verifiedNote(program))
        }
        if truncated { notes.append("\(format.rootLabel) has more than \(limits.maxListedEntries) entries; the daemon read a part") }
        let damaged = tracked.values.reduce(0) { $0 + $1.damaged }
        if damaged > 0 { notes.append("\(damaged) damaged lines skipped") }
        let degraded = truncated
        return AdapterStatus(name: name, health: degraded ? .degraded : .ok, detail: notes.isEmpty ? nil : notes.joined(separator: "; "))
    }
}

/// The health lines that each agent adapter shares.
public enum AgentHealth {
    /// The health of an adapter whose harness is not installed. `AdapterHealth` has no case for it in this version,
    /// so the value travels as an unrecognized string that each client shows as it is.
    public static let absentValue = AdapterHealth(wireValue: "absent")
    /// The note of an adapter whose format comes from public source or binary strings, with no real session file to check.
    public static let experimentalNote = "experimental: format not checked against a real session file"

    /// The note of an adapter whose format the source of an installed program confirms. The note names the program.
    /// - Parameter program: the program and its version, for example `omp 18.8.9`.
    public static func verifiedNote(_ program: String) -> String {
        "format verified against the installed source of \(program)"
    }

    /// The status of an adapter whose root folder does not exist.
    public static func absent(_ name: String, _ rootLabel: String) -> AdapterStatus {
        AdapterStatus(name: name, health: absentValue, detail: rootLabel + " does not exist")
    }
}

/// Small file helpers of the agent adapters.
public enum SessionFiles {
    /// The complete JSON lines in the first `maxBytes` of a file. A line cut by the limit is dropped.
    public static func headLines(_ path: String, maxBytes: Int) -> [JSONValue] {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: max(0, maxBytes))
        let count = bytes.withUnsafeMutableBytes { FileIO.preadRetry(fd, $0.baseAddress, $0.count, 0) }
        guard count > 0 else { return [] }
        var result: [JSONValue] = []
        var cutter = BoundedJSONLines()
        bytes.withUnsafeBytes { raw in
            cutter.feed(
                UnsafeRawBufferPointer(rebasing: raw[0..<count]),
                onLine: { line, _ in
                    if let value = try? JSONValue.parse(line, maxDepth: 32) { result.append(value) }
                }, onDropped: { _ in })
        }
        return result
    }

    /// Lists the entries of a folder, each with its status. `nil` when the folder cannot be read.
    public static func entries(_ folder: String, limit: Int) -> (entries: [(name: String, status: FileStatus)], truncated: Bool)? {
        guard let listing = FileIO.listDirectory(folder, limit: limit) else { return nil }
        var result: [(String, FileStatus)] = []
        for name in listing.names.sorted() {
            guard let status = FileIO.status(folder + "/" + name) else { continue }
            result.append((name, status))
        }
        return (result, listing.truncated)
    }

    /// The time in milliseconds of an ISO 8601 text.
    public static func isoMs(_ value: JSONValue?) -> Int64? {
        value?.stringValue.flatMap(CivilTime.parseISO8601)
    }

    /// A string field as one line with a length limit.
    public static func line(_ value: JSONValue?, max: Int = 256) -> String? {
        guard let raw = value?.stringValue else { return nil }
        let text = TextRules.singleLine(raw, maxLength: max)
        return text.isEmpty ? nil : text
    }

    /// A path field: no control character and at most `TextRules.maxPathBytes`.
    public static func path(_ value: JSONValue?) -> String? {
        UntrustedObject(.object(["p": value ?? .null]))?.path("p")
    }
}

/// An adapter that knows the transcript file of its agents, for the timeline stream.
public protocol TranscriptLocating {
    /// The transcript of the agent with this entity `id`, or `nil` when the adapter does not track it.
    /// The owner calls it from the queue of the adapter.
    func transcriptLocation(entityID: String) -> TranscriptLocation?
}

extension SessionLogAdapter: TranscriptLocating where Format == PiSessionFormat {
    /// The session file of a pi or omp agent. Its format is `TimelineTranscriptFormat.pi`, the first format of the
    /// timeline source of the runtime.
    public func transcriptLocation(entityID: String) -> TranscriptLocation? {
        sessionPath(entityID: entityID).map { TranscriptLocation(path: $0, formatIndex: 0) }
    }
}

extension SessionLogAdapter {
    /// The path of the session file of the agent with this entity `id`, or `nil` when the adapter does not track it.
    public func sessionPath(entityID: String) -> String? {
        tracked.keys.sorted().first { path in tracked[path].map { format.idPrefix + $0.candidate.nativeID == entityID } ?? false }
    }
}

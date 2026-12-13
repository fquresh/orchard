import Foundation
import OrchCore

#if canImport(Darwin)
import Darwin
#endif

/// One process of a coding agent, as the process scan sees it.
public struct AgentProcess: Sendable, Equatable {
    /// The process ID.
    public var pid: Int32
    /// The process ID of the parent.
    public var parent: Int32
    /// The start time in milliseconds since the Unix epoch, from the kernel. With `pid` it names the process.
    public var startMs: Int64
    /// The agent name from `AgentProcessRules.agents`, for example `grok`.
    public var agent: String
    /// The working directory, when the daemon can read it.
    public var cwd: String?
    /// The CPU time of the process in milliseconds, user and system, when the daemon can read it.
    public var cpuMs: Int64?

    /// Creates the value.
    public init(pid: Int32, parent: Int32 = 1, startMs: Int64, agent: String, cwd: String? = nil, cpuMs: Int64? = nil) {
        self.pid = pid
        self.parent = parent
        self.startMs = startMs
        self.agent = agent
        self.cwd = cwd
        self.cpuMs = cpuMs
    }
}

/// The agent processes at one time.
public struct AgentProcessSnapshot: Sendable, Equatable {
    /// Each agent process. A helper process whose parent chain holds a process of the same agent is not in the list.
    public var processes: [AgentProcess]
    /// `true` when the scan read the whole process table. `false` means that a missing process proves nothing.
    public var complete: Bool
    /// The wall time of the scan.
    public var atMs: Int64

    /// Creates the value.
    public init(processes: [AgentProcess], complete: Bool, atMs: Int64) {
        self.processes = processes
        self.complete = complete
        self.atMs = atMs
    }

    /// The processes of one agent.
    public func processes(of agent: String) -> [AgentProcess] {
        processes.filter { $0.agent == agent }
    }

    /// The process with a pid, when it is an agent process and its start time fits.
    /// `startedBeforeMs` guards against pid reuse: a process that started after the given time is another process.
    public func process(pid: Int32, startedBeforeMs: Int64? = nil) -> AgentProcess? {
        guard let match = processes.first(where: { $0.pid == pid }) else { return nil }
        if let limit = startedBeforeMs, match.startMs > limit + AgentProcessRules.startSlackMs { return nil }
        return match
    }
}

/// The rules that find coding agents in the process table.
///
/// Guarantees: pure and total. A process matches only by the name of its program or by a known script path.
/// No rule reads the environment or the memory of a process.
public enum AgentProcessRules {
    /// The program names of the agents that the daemon looks for.
    public static let agents = [
        "claude", "hermes", "omp", "pi", "agy", "grok", "gemini", "codex", "opencode", "aider", "cursor-agent", "amp", "droid", "goose",
    ]

    /// The harness name in an agent record for each agent name. A name with no entry is its own harness name.
    public static let harnessNames = ["claude": "claude-code", "agy": "antigravity", "gemini": "gemini-cli"]

    /// The time that a recorded start time can differ from the start time of the kernel.
    /// Reason: an agent writes its start time some milliseconds after the exec, and some stores keep whole seconds.
    public static let startSlackMs: Int64 = 5_000

    /// The parts of a script path that name an agent, for an agent that runs in an interpreter.
    static let scriptMarkers: [(marker: String, agent: String)] = [
        ("hermes-agent", "hermes"), ("@google/gemini-cli", "gemini"), ("gemini-cli/", "gemini"), ("@openai/codex", "codex"),
        ("@anthropic-ai/claude-code", "claude"), ("opencode-ai", "opencode"), ("@sourcegraph/amp", "amp"),
        ("@mariozechner/pi-coding-agent", "pi"), ("oh-my-pi", "omp"),
    ]

    /// The interpreters that can run an agent.
    static func isInterpreter(_ program: String) -> Bool {
        ["node", "bun", "deno", "ruby"].contains(program) || program.hasPrefix("python")
    }

    /// The harness name for an agent name.
    public static func harness(of agent: String) -> String {
        harnessNames[agent] ?? agent
    }

    /// The agent name of a process, or `nil` when the process is not a coding agent.
    /// - Parameters:
    ///   - arguments: the arguments of the process; the first is the program path. They can be empty.
    ///   - name: the short name of the program from the kernel.
    public static func agent(arguments: [String], name: String) -> String? {
        let program = TextRules.lastPathComponent(arguments.first ?? name)
        if agents.contains(program) { return program }
        if agents.contains(name) { return name }
        if program.hasPrefix("grok-macos") || program.hasPrefix("grok-linux") || name.hasPrefix("grok-macos") { return "grok" }
        // Claude Code runs a binary whose name is its version, below `.../claude/versions/`.
        if let first = arguments.first, first.contains("/claude/versions/") { return "claude" }
        guard isInterpreter(program) || isInterpreter(name) else { return nil }
        // The script of an interpreter comes in the first arguments. The cap keeps the cost fixed.
        for argument in arguments.dropFirst().prefix(12) {
            for (marker, agent) in scriptMarkers where argument.contains(marker) { return agent }
            if argument.hasPrefix("-") { continue }
            let base = TextRules.lastPathComponent(argument)
            if agents.contains(base) { return base }
        }
        if let dash = arguments.firstIndex(of: "-m"), dash + 1 < arguments.count, arguments[dash + 1] == "aider" { return "aider" }
        return nil
    }
}

/// A reader of the process table for the agent scan. The system reader uses `libproc`; a test gives a fake.
public protocol ProcessLister: Sendable {
    /// Each process ID, or `nil` when the table cannot be read.
    func allPids() -> [Int32]?
    /// The entry of a live process.
    func entry(pid: Int32) -> ProcessEntry?
    /// The arguments of a process, the program path first, or `nil` when the daemon cannot read them.
    func arguments(pid: Int32) -> [String]?
    /// The working directory of a process.
    func cwd(pid: Int32) -> String?
    /// The CPU time of a process in milliseconds.
    func cpuMs(pid: Int32) -> Int64?
}

/// The agent processes of the machine, from one scan that each adapter shares.
///
/// Guarantees:
/// - One scan serves each call within `minIntervalMs`. The scan reads one short entry for each process,
///   and the arguments of a process only once in its life.
/// - The memory has a fixed limit: `maxTrackedProcesses` cached argument results and `maxAgentProcesses` results.
/// - It never signals, never attaches to and never writes to a process.
public final class AgentProcessCensus: @unchecked Sendable {
    /// The shortest time between two scans. Reason: the engine can tick each 50 ms, and a process appears
    /// in a list a few seconds late with no harm. A scan of 1,000 processes costs about 2 ms.
    public static let minIntervalMs: Int64 = 3_000
    /// The most agent processes in one snapshot. Reason: far above a real fleet, and it bounds the work.
    public static let maxAgentProcesses = 256
    /// The most processes whose agent match the census remembers.
    public static let maxTrackedProcesses = 8_192
    /// The deepest parent chain that the census follows to find a helper of an agent.
    public static let maxParentDepth = 6

    private struct Key: Hashable {
        var pid: Int32
        var startMs: Int64
    }

    private let lister: any ProcessLister
    private let clock: any DaemonClock
    private let minIntervalMs: Int64
    private let lock = NSLock()
    private var cached: (snapshot: AgentProcessSnapshot, at: Instant)?
    private var matches: [Key: String?] = [:]

    /// Creates the census.
    public init(lister: any ProcessLister, clock: any DaemonClock, minIntervalMs: Int64 = AgentProcessCensus.minIntervalMs) {
        self.lister = lister
        self.clock = clock
        self.minIntervalMs = minIntervalMs
    }

    /// The agent processes now, from the cache when the last scan is recent.
    public func snapshot() -> AgentProcessSnapshot {
        lock.withLock {
            let now = clock.now()
            if let cached, now - cached.at < minIntervalMs { return cached.snapshot }
            let snapshot = scan()
            cached = (snapshot, now)
            return snapshot
        }
    }

    private func scan() -> AgentProcessSnapshot {
        let wall = clock.wallMs()
        guard let pids = lister.allPids() else { return AgentProcessSnapshot(processes: [], complete: false, atMs: wall) }
        var entries: [Int32: ProcessEntry] = [:]
        var found: [(entry: ProcessEntry, agent: String)] = []
        var live: Set<Key> = []
        for pid in pids where pid > 0 {
            guard let entry = lister.entry(pid: pid) else { continue }
            entries[pid] = entry
            let key = Key(pid: pid, startMs: entry.startMs)
            live.insert(key)
            let agent: String?
            if let known = matches[key] {
                agent = known
            } else {
                agent = AgentProcessRules.agent(arguments: lister.arguments(pid: pid) ?? [], name: entry.name)
                if matches.count < Self.maxTrackedProcesses { matches[key] = agent }
            }
            if let agent { found.append((entry, agent)) }
        }
        matches = matches.filter { live.contains($0.key) }

        let agentOf = Dictionary(found.map { ($0.entry.pid, $0.agent) }, uniquingKeysWith: { first, _ in first })
        var processes: [AgentProcess] = []
        for (entry, agent) in found.sorted(by: { $0.entry.pid < $1.entry.pid }) {
            // A helper of an agent, for example a child of the same program, is part of its parent.
            var parent = entry.parent
            var helper = false
            for _ in 0..<Self.maxParentDepth {
                guard parent > 1 else { break }
                if agentOf[parent] == agent {
                    helper = true
                    break
                }
                guard let next = entries[parent]?.parent, next != parent else { break }
                parent = next
            }
            if helper { continue }
            processes.append(
                AgentProcess(
                    pid: entry.pid, parent: entry.parent, startMs: entry.startMs, agent: agent, cwd: lister.cwd(pid: entry.pid),
                    cpuMs: lister.cpuMs(pid: entry.pid)))
            if processes.count >= Self.maxAgentProcesses { break }
        }
        return AgentProcessSnapshot(processes: processes, complete: true, atMs: wall)
    }
}

#if canImport(Darwin)
/// The process table of macOS for the agent scan, read through `libproc` and `sysctl`.
public struct SystemProcessLister: ProcessLister {
    /// The most process IDs that one scan reads. Reason: far above the process limit of a normal Mac.
    public static let maxPids = 16_384
    /// The largest argument block that the lister reads. Reason: the program and the first arguments
    /// sit at the start; a longer block holds only more arguments.
    public static let maxArgumentBytes = 65_536
    /// The most arguments that the lister keeps.
    public static let maxArguments = 32

    private let table = SystemProcessTable()

    /// Creates the reader.
    public init() {}

    public func allPids() -> [Int32]? {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return nil }
        // Room for processes that start between the two calls.
        let capacity = min(Int(count) + 64, Self.maxPids)
        var pids = [Int32](repeating: 0, count: capacity)
        let filled = pids.withUnsafeMutableBytes { raw in
            proc_listallpids(raw.baseAddress, Int32(raw.count))
        }
        guard filled > 0 else { return nil }
        return Array(pids.prefix(Int(filled)))
    }

    public func entry(pid: Int32) -> ProcessEntry? {
        table.entry(pid: pid)
    }

    public func arguments(pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        size = min(size, Self.maxArgumentBytes)
        var buffer = [UInt8](repeating: 0, count: size)
        let result = buffer.withUnsafeMutableBytes { raw in sysctl(&mib, 3, raw.baseAddress, &size, nil, 0) }
        guard result == 0 else { return nil }
        return Self.parseArguments(Array(buffer.prefix(size)), maxArguments: Self.maxArguments)
    }

    /// Parses a `KERN_PROCARGS2` block: the argument count, the exec path, padding, then the arguments.
    /// A damaged block gives the arguments that it holds, or `nil`.
    static func parseArguments(_ bytes: [UInt8], maxArguments: Int) -> [String]? {
        guard bytes.count > 4 else { return nil }
        let argc = Int(bytes[0]) | Int(bytes[1]) << 8 | Int(bytes[2]) << 16 | Int(bytes[3]) << 24
        guard argc > 0 else { return nil }
        var index = 4
        // Skip the exec path and the padding.
        while index < bytes.count && bytes[index] != 0 { index += 1 }
        while index < bytes.count && bytes[index] == 0 { index += 1 }
        var result: [String] = []
        while index < bytes.count && result.count < min(argc, maxArguments) {
            let start = index
            while index < bytes.count && bytes[index] != 0 { index += 1 }
            result.append(String(decoding: bytes[start..<index], as: UTF8.self))
            index += 1
        }
        return result.isEmpty ? nil : result
    }

    public func cwd(pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return path.isEmpty ? nil : path
    }

    public func cpuMs(pid: Int32) -> Int64? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return nil }
        // The task times are in Mach absolute time units. On Apple silicon one unit is not one nanosecond.
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        guard timebase.denom > 0 else { return nil }
        let units = info.pti_total_user &+ info.pti_total_system
        let nanos = units.multipliedReportingOverflow(by: UInt64(timebase.numer))
        guard !nanos.overflow else { return nil }
        return Int64(clamping: nanos.partialValue / UInt64(timebase.denom) / 1_000_000)
    }
}
#endif

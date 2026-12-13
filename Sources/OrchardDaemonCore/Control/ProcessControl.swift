import Foundation
import OrchCore

#if canImport(Darwin)
import Darwin
#endif

/// Sends a signal to a process. A test replaces it, so no test signals a real process.
public protocol ProcessSignaler: Sendable {
    /// Sends `signal` to `pid`. Returns `false` when the call failed, for example for a process that is gone.
    func send(_ signal: Int32, to pid: Int32) -> Bool
}

/// Waits for a time. A test replaces it, so no test sleeps.
public protocol ControlTimer: Sendable {
    /// Returns after `ms` milliseconds, or at once when the task is cancelled.
    func sleep(ms: Int64) async
}

#if canImport(Darwin)
/// The signals of the operating system.
public struct SystemSignaler: ProcessSignaler {
    /// Creates the signaler.
    public init() {}

    public func send(_ signal: Int32, to pid: Int32) -> Bool {
        kill(pid, signal) == 0
    }
}
#endif

/// The timer of the operating system.
public struct SystemControlTimer: ControlTimer {
    /// Creates the timer.
    public init() {}

    public func sleep(ms: Int64) async {
        try? await Task.sleep(nanoseconds: UInt64(max(0, ms)) * 1_000_000)
    }
}

/// Ends the session of an agent: `/exit` through herdr, then `SIGTERM`, then `SIGKILL` after 5 s.
///
/// Guarantees:
/// - The daemon signals a process only when it is the process that the agent record named at the start: the start time from
///   the process table must stay the same. A reused PID never gets a signal.
/// - The daemon never signals PID 0, PID 1 or its own PID.
/// - The whole run takes at most `exitGraceMs + termGraceMs + killGraceMs`, which is below the action timeout of 25 s.
struct Terminator {
    /// The wait for the agent to end after `/exit`. Reason: Claude Code ends its session hooks in about 1.5 s.
    static let exitGraceMs: Int64 = 3_000
    /// The wait after `SIGTERM` before `SIGKILL`.
    static let termGraceMs: Int64 = 5_000
    /// The wait after `SIGKILL` before the daemon reports that the process is still there. Reason: the kernel ends it at once.
    static let killGraceMs: Int64 = 1_000
    /// The time between two looks at the process table.
    static let pollMs: Int64 = 100

    /// How the run ended.
    enum Result: Equatable {
        /// The process ended after `/exit`.
        case exited
        /// The process ended after `SIGTERM`.
        case terminated
        /// The process ended after `SIGKILL`.
        case killed
        /// The `/exit` line went to the pane, and the daemon has no PID to watch.
        case exitSent
        /// No process with this PID and start time runs.
        case notRunning
        /// The agent has no pane and no PID.
        case noPath
        /// The process still runs after `SIGKILL`, or a call failed. The text says why.
        case failed(String)
    }

    let herdr: (any HerdrControl)?
    let table: any ProcessTable
    let signals: any ProcessSignaler
    let timer: any ControlTimer

    func run(pid: Int32?, pane: PaneAddress?) async -> Result {
        var identity: ProcessEntry?
        if let pid {
            guard pid > 1, pid != ProcessInfo.processInfo.processIdentifier else { return .failed("this PID is not allowed") }
            guard let entry = table.entry(pid: pid) else { return .notRunning }
            identity = entry
        }
        guard identity != nil || pane != nil else { return .noPath }

        var exitSent = false
        if let pane, let herdr {
            exitSent = await herdr.run(line: "/exit", in: pane) == .done
        }
        guard let identity else { return exitSent ? .exitSent : .noPath }

        if exitSent, await waitForEnd(identity, ms: Self.exitGraceMs) { return .exited }
        guard sameProcess(identity) else { return .exited }
        guard signals.send(SIGTERM, to: identity.pid) else { return .failed("SIGTERM failed") }
        if await waitForEnd(identity, ms: Self.termGraceMs) { return .terminated }
        guard sameProcess(identity) else { return .terminated }
        guard signals.send(SIGKILL, to: identity.pid) else { return .failed("SIGKILL failed") }
        if await waitForEnd(identity, ms: Self.killGraceMs) { return .killed }
        return .failed("the process still runs after SIGKILL")
    }

    /// `true` when the process of `identity` still runs.
    private func sameProcess(_ identity: ProcessEntry) -> Bool {
        guard let now = table.entry(pid: identity.pid) else { return false }
        return now.startMs == identity.startMs
    }

    /// Looks at the table each `pollMs` until the process is gone or `ms` passed. Returns `true` when it is gone.
    private func waitForEnd(_ identity: ProcessEntry, ms: Int64) async -> Bool {
        var waited: Int64 = 0
        while waited < ms {
            if !sameProcess(identity) { return true }
            await timer.sleep(ms: Self.pollMs)
            waited += Self.pollMs
        }
        return !sameProcess(identity)
    }
}

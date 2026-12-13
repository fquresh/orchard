import Foundation
import OrchCore

/// The decision of the user for one held `PermissionRequest`.
public enum PermissionDecision: Sendable, Equatable {
    /// Allow the tool call. `updatedInput` replaces the tool input: it carries the answers of a question.
    case allow(updatedInput: JSONValue?)
    /// Deny the tool call. `message` goes back to the model. `interrupt` also stops the turn.
    case deny(message: String, interrupt: Bool)
}

/// How a held request ended.
public enum PermissionOutcome: Sendable, Equatable {
    /// The user decided.
    case decided(PermissionDecision)
    /// No decision came in time. `orch-hook` prints nothing, so Claude Code asks in the terminal.
    case timedOut
    /// The client went away, for example because the user answered in the terminal.
    case cancelled
}

/// A value that one task waits for and another task sets, one time.
final class OneShot<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?
    private var waiter: CheckedContinuation<Value, Never>?

    /// Sets the value. A second call changes nothing. Returns `true` for the first call.
    @discardableResult
    func fulfill(_ newValue: Value) -> Bool {
        let (first, resume): (Bool, CheckedContinuation<Value, Never>?) = lock.withLock {
            guard value == nil else { return (false, nil) }
            value = newValue
            let current = waiter
            waiter = nil
            return (true, current)
        }
        resume?.resume(returning: newValue)
        return first
    }

    /// Waits for the value. It returns at once when the value is set.
    func wait() async -> Value {
        await withCheckedContinuation { continuation in
            let ready: Value? = lock.withLock {
                if let value { return value }
                waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// The table of `PermissionRequest` hooks that wait for the user.
///
/// Guarantees:
/// - One request has one outcome: the first of `resolve`, `cancel` and `expire` wins, and later calls change nothing.
/// - A request that no one decides ends as `timedOut` after `timeoutMs`, driven by `expire` and the injected clock.
/// - The table holds at most `maxOpen` requests. A request above the limit gets no hold: `hold` returns `nil`.
/// - Each method is safe from each thread.
public final class PermissionBroker: @unchecked Sendable {
    /// The time that the daemon holds a request.
    public static let defaultTimeoutMs: Int64 = 600_000
    /// The most requests that wait at one time. Reason: a person decides a few at a time; 64 cover a large fleet in one burst.
    public static let defaultMaxOpen = 64

    /// What kind of dialog the request stands for.
    public enum Kind: Sendable, Equatable {
        /// A tool call that needs approval.
        case permission
        /// A question of the agent (`AskUserQuestion`).
        case question
        /// A plan approval (`ExitPlanMode`).
        case plan
    }

    /// One request that waits.
    public struct Request: Sendable, Equatable {
        /// The request ID. It is new for each hold.
        public var id: String
        /// The Claude Code session.
        public var sessionID: String
        /// The `id` of the `agent` entity.
        public var agentID: String
        /// The kind of dialog.
        public var kind: Kind
        /// The tool name.
        public var toolName: String
        /// The tool input. It is untrusted data.
        public var toolInput: JSONValue
        /// The working directory of the session.
        public var cwd: String?
        /// The monotonic time at which the hold started.
        public var openedAt: Instant
        /// The wall time at which the hold started.
        public var openedWallMs: Int64

        /// The text of each string in the detail is cut at this many characters. Reason: a command or a path is short;
        /// a file body of a `Write` call must not fill an entity.
        public static let maxDetailString = 1_024
        /// The most elements of an array and the most members of an object in the detail.
        public static let maxDetailItems = 32
        /// The deepest nesting in the detail.
        public static let maxDetailDepth = 6

        /// The request as the app shows it in an attention item: its ID, kind, tool, and a bounded copy of the tool input.
        /// `truncated` is `true` when the copy lost data. The decision never uses this copy: it uses the held input.
        public var detail: JSONValue {
            var lost = false
            let input = Self.clip(toolInput, depth: 0, lost: &lost)
            let kindName: String
            switch kind {
            case .permission: kindName = "permission"
            case .question: kindName = "question"
            case .plan: kindName = "plan"
            }
            return [
                "id": .string(id), "kind": .string(kindName), "tool": .string(toolName), "input": input, "truncated": .bool(lost),
            ]
        }

        private static func clip(_ value: JSONValue, depth: Int, lost: inout Bool) -> JSONValue {
            switch value {
            case .string(let text):
                guard text.count > maxDetailString else { return value }
                lost = true
                return .string(String(text.prefix(maxDetailString)))
            case .array(let items):
                guard depth < maxDetailDepth else {
                    lost = true
                    return .null
                }
                if items.count > maxDetailItems { lost = true }
                return .array(items.prefix(maxDetailItems).map { clip($0, depth: depth + 1, lost: &lost) })
            case .object(let members):
                guard depth < maxDetailDepth else {
                    lost = true
                    return .null
                }
                if members.count > maxDetailItems { lost = true }
                var out: [String: JSONValue] = [:]
                for key in members.keys.sorted().prefix(maxDetailItems) {
                    guard let item = members[key] else { continue }
                    out[String(key.prefix(maxDetailString))] = clip(item, depth: depth + 1, lost: &lost)
                }
                return .object(out)
            default:
                return value
            }
        }
    }

    /// The handle of one hold: its ID, and the wait for its outcome.
    public struct Ticket: Sendable {
        /// The request ID.
        public let id: String
        fileprivate let slot: OneShot<PermissionOutcome>

        /// Waits for the outcome. It returns at once when the outcome is known.
        public func outcome() async -> PermissionOutcome {
            await slot.wait()
        }
    }

    private struct Entry {
        var request: Request
        var slot: OneShot<PermissionOutcome>
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var decided: [String: Instant] = [:]
    // Sequence numbers alone repeat after daemon restart.
    private let instanceID = UUID().uuidString
    private var counter = 0
    private let clock: any DaemonClock
    private let timeoutMs: Int64
    private let maxOpen: Int
    private let onChange: @Sendable () -> Void

    /// Creates an empty table.
    /// - Parameter onChange: runs after each change of the open set, from the thread of the caller. The daemon uses it to start a tick.
    public init(
        clock: any DaemonClock, timeoutMs: Int64 = PermissionBroker.defaultTimeoutMs, maxOpen: Int = PermissionBroker.defaultMaxOpen,
        onChange: @escaping @Sendable () -> Void = {}
    ) {
        self.clock = clock
        self.timeoutMs = timeoutMs
        self.maxOpen = max(1, maxOpen)
        self.onChange = onChange
    }

    /// The open requests, oldest first.
    public var open: [Request] {
        lock.withLock { entries.values.map(\.request) }.sorted { ($0.openedAt, $0.id) < ($1.openedAt, $1.id) }
    }

    /// The open request with this ID.
    public func request(id: String) -> Request? {
        lock.withLock { entries[id]?.request }
    }

    /// The open requests of one agent, oldest first.
    public func requests(agentID: String) -> [Request] {
        open.filter { $0.agentID == agentID }
    }

    /// Starts to hold a `PermissionRequest`. Returns `nil` when the table is full: the caller then answers with no decision.
    public func hold(_ event: HookEvent) -> Ticket? {
        let ticket: Ticket? = lock.withLock {
            guard entries.count < maxOpen else { return nil }
            counter += 1
            let id = "hr-\(instanceID)-\(counter)"
            let tool = event.toolName ?? "unknown"
            let kind: Kind
            switch tool {
            case "AskUserQuestion": kind = .question
            case "ExitPlanMode": kind = .plan
            default: kind = .permission
            }
            let request = Request(
                id: id, sessionID: event.sessionID, agentID: event.agentID, kind: kind, toolName: tool,
                toolInput: event.toolInput ?? .object([:]), cwd: event.cwd, openedAt: clock.now(), openedWallMs: clock.wallMs())
            let slot = OneShot<PermissionOutcome>()
            entries[id] = Entry(request: request, slot: slot)
            return Ticket(id: id, slot: slot)
        }
        if ticket != nil { onChange() }
        return ticket
    }

    /// The result of `resolve`.
    public enum Resolution: Sendable, Equatable {
        /// The decision went to the waiting hook.
        case delivered(Request)
        /// No such request is open: it ended before, or the ID is wrong.
        case unknown
    }

    /// Gives a decision to a held request. The first decision wins.
    public func resolve(id: String, decision: PermissionDecision) -> Resolution {
        finish(id: id, outcome: .decided(decision)).map(Resolution.delivered) ?? .unknown
    }

    /// Ends a request because its client went away.
    public func cancel(id: String) {
        _ = finish(id: id, outcome: .cancelled)
    }

    /// Ends each request that is older than the timeout. Returns them.
    @discardableResult
    public func expire() -> [Request] {
        let now = clock.now()
        let due = open.filter { now - $0.openedAt >= timeoutMs }
        return due.compactMap { finish(id: $0.id, outcome: .timedOut) }
    }

    /// The time that the table remembers a decision, in milliseconds. Reason: it covers a double click and the lag of the next tick.
    public static let decisionMemoryMs: Int64 = 10_000

    /// `true` when a decision for this agent went out in the last `withinMs` milliseconds.
    /// The router uses it to refuse a key press for a dialog that the decision already closed.
    public func decidedRecently(agentID: String, withinMs: Int64) -> Bool {
        let now = clock.now()
        return lock.withLock { decided[agentID].map { now - $0 <= withinMs } ?? false }
    }

    /// The time of the next expiry, or `nil` when no request is open.
    public var nextExpiry: Instant? {
        open.first.map { $0.openedAt + timeoutMs }
    }

    private func finish(id: String, outcome: PermissionOutcome) -> Request? {
        let now = clock.now()
        let entry: Entry? = lock.withLock {
            let removed = entries.removeValue(forKey: id)
            if let removed, case .decided = outcome {
                decided = decided.filter { now - $0.value <= Self.decisionMemoryMs }
                decided[removed.request.agentID] = now
            }
            return removed
        }
        guard let entry else { return nil }
        entry.slot.fulfill(outcome)
        onChange()
        return entry.request
    }
}

/// The command table of a daemon: it makes sure that an action runs at most one time for one command `id`.
///
/// It is a value type with no I/O and no clock. One ledger serves each client of the daemon,
/// because a retry arrives on a new connection.
/// The table lives in memory only. A daemon restart gives a new epoch, and the epoch check covers that case.
public struct CommandLedger: Sendable {
    /// What the daemon does with a received `cmd`.
    public enum Decision: Sendable, Equatable {
        /// Send these messages to the sender. Nothing runs.
        case reply([ControlMessage])
        /// Send `ack` to the sender, then run the action. The caller must call `finish` with the result.
        case run(ack: ControlMessage)
    }

    /// A result that must go to a client.
    public struct Routed: Sendable, Equatable {
        /// The identity of the client that sent the command last, as `receive` got it.
        /// `ServerHub` gives the peer and the `client.instance` together, so the result never goes to another peer.
        public var instance: String
        /// The `cmd.result` message.
        public var result: CmdResult

        /// Creates the value.
        public init(instance: String, result: CmdResult) {
            self.instance = instance
            self.result = result
        }
    }

    private enum Phase: Sendable, Equatable {
        case running(deadline: Instant)
        case done(CmdResult, expires: Instant)
    }

    private struct Entry: Sendable {
        var instance: String
        var receivedAt: Instant
        var phase: Phase
    }

    private var entries: [String: Entry] = [:]
    /// A time at or before the earliest deadline of an entry. `nil` when the table is empty.
    private var nextCheck: Instant?
    private let maxEntries: Int
    private let maxRunning: Int
    private let maxRunningPerClient: Int
    private let timing: Timing
    private let actions: Set<String>?

    /// The largest byte count of a command `id`. Reason: a UUID has 36 bytes; the bound keeps the table small.
    public static let maxIDLength = 128

    /// Creates an empty ledger.
    /// - Parameter actions: the action names that can run. Each other name gets `rejected` / `unknown_action`.
    ///   `nil` lets each name run.
    public init(limits: Limits = .standard, timing: Timing = .standard, actions: Set<String>? = nil) {
        self.maxEntries = max(1, limits.dedupEntries)
        self.maxRunning = max(1, limits.maxRunningCommands)
        self.maxRunningPerClient = max(1, limits.maxRunningCommandsPerClient)
        self.timing = timing
        self.actions = actions
    }

    /// The count of entries in the table.
    public var count: Int { entries.count }

    /// The count of commands whose action runs now.
    public var runningCount: Int {
        entries.values.reduce(0) { count, entry in
            if case .running = entry.phase { return count + 1 }
            return count
        }
    }

    /// The next time at which `expire` has work, or `nil`.
    public var nextDeadline: Instant? { nextCheck }

    /// Handles one `cmd` (specification, section "Commands", the daemon algorithm).
    ///
    /// An unknown action, and a command above the running limits, get `rejected` and leave no entry,
    /// so a later delivery of the same `id` is checked again.
    /// - Parameters:
    ///   - cmd: the message.
    ///   - instance: the identity of the sender, for example its `client.instance`. `ServerHub` adds the peer to it.
    ///   - store: the store of the daemon. The ledger reads the epoch and checks the precondition.
    ///   - now: the current time.
    public mutating func receive(_ cmd: Cmd, from instance: String, store: EntityStore, now: Instant) -> Decision {
        guard !cmd.id.isEmpty, cmd.id.utf8.count <= CommandLedger.maxIDLength, !cmd.action.isEmpty else {
            return .reply([
                .error(ErrorMessage(code: .badMessage, msg: "cmd: bad id or action", ref: ["id": .string(String(cmd.id.prefix(64)))]))
            ])
        }
        // 1. A command of another daemon run never runs.
        guard cmd.epoch == store.epoch else {
            return .reply([.cmdResult(CmdResult(id: cmd.id, status: .rejected, code: CommandCode.staleEpoch))])
        }
        // 2. A second delivery finds the entry. Nothing runs again.
        if var entry = entries[cmd.id] {
            entry.instance = instance
            entries[cmd.id] = entry
            var messages: [ControlMessage] = [.cmdAck(CmdAck(id: cmd.id, dup: true))]
            if case .done(let result, _) = entry.phase { messages.append(.cmdResult(result)) }
            return .reply(messages)
        }
        // An action that this daemon does not run never reaches the handler.
        if let actions, !actions.contains(cmd.action) {
            return .reply([.cmdResult(CmdResult(id: cmd.id, status: .rejected, code: CommandCode.unknownAction))])
        }
        // The table needs room for the entry, also for a rejected one.
        guard makeRoom(now: now) else {
            return .reply([.cmdResult(CmdResult(id: cmd.id, status: .rejected, code: CommandCode.busy))])
        }
        // 3. An old click is stale.
        if cmd.ageMs > timing.commandMaxAge {
            let result = CmdResult(id: cmd.id, status: .rejected, code: CommandCode.expired)
            remember(result, instance: instance, receivedAt: now, now: now)
            return .reply([.cmdResult(result)])
        }
        // 4. and 5. The entry exists before any side effect.
        let ack = ControlMessage.cmdAck(CmdAck(id: cmd.id, dup: false))
        // 6. The precondition.
        if let pre = cmd.pre, !store.holds(pre) {
            var detail: [String: JSONValue] = ["rev": .null]
            if let rev = store.rev(of: pre.key) { detail["rev"] = .int(Int64(clamping: rev)) }
            let result = CmdResult(
                id: cmd.id, status: .rejected, code: CommandCode.preconditionFailed, detail: .object(detail))
            remember(result, instance: instance, receivedAt: now, now: now)
            return .reply([ack, .cmdResult(result)])
        }
        // One client, or all clients together, cannot start more actions than the limits.
        guard runningCount < maxRunning, running(of: instance) < maxRunningPerClient else {
            return .reply([.cmdResult(CmdResult(id: cmd.id, status: .rejected, code: CommandCode.tooManyRunning))])
        }
        // 7. The caller runs the action.
        let deadline = now + timing.actionTimeout
        entries[cmd.id] = Entry(instance: instance, receivedAt: now, phase: .running(deadline: deadline))
        note(deadline: deadline)
        return .run(ack: ack)
    }

    /// Stores the result of an action and says where the `cmd.result` goes.
    ///
    /// Returns `nil` when the command is not running any more, for example after its timeout. The late result is dropped.
    /// - Parameter head: the `head` of the store after the effect. It becomes `at_seq` for `ok`.
    public mutating func finish(id: String, reply: CommandReply, head: UInt64, now: Instant) -> Routed? {
        guard let entry = entries[id], case .running = entry.phase else { return nil }
        // Only `ok`, `failed` and `rejected` are results of a daemon.
        var status = reply.status
        var code = reply.code
        if status != .ok, status != .failed, status != .rejected {
            status = .failed
            code = code ?? "bad_handler_status"
        }
        let result = CmdResult(id: id, status: status, code: code, detail: reply.detail, atSeq: status == .ok ? head : nil)
        remember(result, instance: entry.instance, receivedAt: entry.receivedAt, now: now)
        return Routed(instance: entry.instance, result: result)
    }

    /// Ends each action that is past its timeout with `failed` and `timeout`, and drops each entry that is past its life.
    /// Returns the results that must go to a client.
    public mutating func expire(now: Instant) -> [Routed] {
        guard let check = nextCheck, check <= now else { return [] }
        var routed: [Routed] = []
        var next: Instant?
        for (id, entry) in entries {
            switch entry.phase {
            case .running(let deadline):
                if deadline <= now {
                    let result = CmdResult(id: id, status: .failed, code: CommandCode.timeout)
                    let expires = now + timing.dedupLife
                    entries[id] = Entry(
                        instance: entry.instance, receivedAt: entry.receivedAt, phase: .done(result, expires: expires))
                    routed.append(Routed(instance: entry.instance, result: result))
                    next = min(next ?? expires, expires)
                } else {
                    next = min(next ?? deadline, deadline)
                }
            case .done(_, let expires):
                if expires <= now {
                    entries[id] = nil
                } else {
                    next = min(next ?? expires, expires)
                }
            }
        }
        nextCheck = next
        // The table is a dictionary, so the order of the results is made stable here.
        return routed.sorted { $0.result.id < $1.result.id }
    }

    /// The count of commands of one client whose action runs now.
    private func running(of instance: String) -> Int {
        entries.values.reduce(0) { count, entry in
            if case .running = entry.phase, entry.instance == instance { return count + 1 }
            return count
        }
    }

    private mutating func remember(_ result: CmdResult, instance: String, receivedAt: Instant, now: Instant) {
        let expires = now + timing.dedupLife
        entries[result.id] = Entry(instance: instance, receivedAt: receivedAt, phase: .done(result, expires: expires))
        note(deadline: expires)
    }

    private mutating func note(deadline: Instant) {
        nextCheck = min(nextCheck ?? deadline, deadline)
    }

    /// Makes room for one entry. Returns `false` when the table is full of entries that must stay.
    ///
    /// An entry must stay while its action runs, and while a second delivery of its command can still pass the age check.
    private mutating func makeRoom(now: Instant) -> Bool {
        guard entries.count >= maxEntries else { return true }
        var oldest: (id: String, receivedAt: Instant)?
        for (id, entry) in entries {
            guard case .done(_, let expires) = entry.phase else { continue }
            if expires <= now {
                entries[id] = nil
                continue
            }
            guard now - entry.receivedAt > timing.commandMaxAge else { continue }
            if let current = oldest, current.receivedAt <= entry.receivedAt { continue }
            oldest = (id, entry.receivedAt)
        }
        if entries.count < maxEntries { return true }
        guard let oldest else { return false }
        entries[oldest.id] = nil
        return true
    }
}

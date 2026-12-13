/// The command table of a client: each command stays here until it has a final state.
///
/// It is a value type with no I/O and no clock.
/// Each path ends in a final state in bounded time, so a command is never lost without notice.
/// The tracker never makes a new `id` for an old user action, so a retry cannot run the action a second time.
public struct CommandTracker: Sendable {
    /// What the owner must do after a call.
    public struct Actions: Sendable, Equatable {
        /// `cmd` messages to send now. Each one has the old `id` and a new `age_ms`.
        public var send: [Cmd] = []
        /// Commands that reached a final state.
        public var outcomes: [CommandOutcome] = []
        /// `true` when a command got no `cmd.ack` in time. The owner runs a suspect check of the link.
        public var suspect = false

        /// `true` when the owner has nothing to do.
        public var isEmpty: Bool { send.isEmpty && outcomes.isEmpty && !suspect }
    }

    private enum Phase: Sendable, Equatable {
        /// Sent on the current link. No `cmd.ack` yet.
        case sent(ackDeadline: Instant?)
        /// The daemon has it.
        case acked
        /// The link dropped before the result.
        case unsure
    }

    private struct Pending: Sendable {
        var cmd: Cmd
        var createdAt: Instant
        var phase: Phase
        /// The time of the one query after the result wait, or `nil`.
        var queriedAt: Instant?
    }

    private var pending: [String: Pending] = [:]
    /// The order of creation, so each output of the tracker has a stable order.
    private var order: [String] = []
    /// A command that ended as `indeterminate`. The tracker keeps it, so a late result can replace that state.
    private struct Remembered: Sendable {
        var cmd: Cmd
        var createdAt: Instant
        /// The time at which the tracker forgets the command.
        var expires: Instant
        /// `true` when the tracker asked the daemon on the current link.
        var queried = false
    }

    private var indeterminate: [String: Remembered] = [:]
    private var epoch: String?
    private var live = false
    private let timing: Timing
    private let maxPending: Int
    /// The age limit of the daemon. `welcome.limits.cmd_max_age_ms` replaces the default.
    private var maxAge: Int64

    /// The largest count of `indeterminate` commands that the tracker remembers.
    /// Reason: the same count as the default pending limit; each entry holds its command for one more query.
    /// A late result for an older one is dropped.
    private static let maxRemembered = 256

    /// Creates an empty tracker.
    public init(limits: Limits = .standard, timing: Timing = .standard) {
        self.timing = timing
        self.maxPending = max(1, limits.maxPendingCommands)
        self.maxAge = timing.commandMaxAge
    }

    /// The count of commands with no final state.
    public var pendingCount: Int { pending.count }

    /// `true` when a command with this `id` waits for its final state, or ended as `indeterminate` a short time before.
    public func isTracking(id: String) -> Bool {
        pending[id] != nil || indeterminate[id] != nil
    }

    /// `true` when the tracker accepts one more command.
    public var hasRoom: Bool { pending.count < maxPending }

    /// The earliest time at which `tick` has work, or `nil`.
    public var nextDeadline: Instant? {
        var next: Instant?
        func note(_ time: Instant) { next = min(next ?? time, time) }
        for item in pending.values {
            if case .sent(let ackDeadline?) = item.phase { note(ackDeadline) }
            if let queriedAt = item.queriedAt {
                note(queriedAt + timing.resultQueryWait)
            } else if live {
                note(item.createdAt + timing.resultWait)
            } else {
                note(item.createdAt + timing.resultWait + timing.resultQueryWait)
            }
        }
        for item in indeterminate.values { note(item.expires) }
        return next
    }

    /// Stores a new command as "sent" and returns the message to send.
    ///
    /// The owner calls it only in the state `live`, and only when `hasRoom` is `true`.
    /// - Parameters:
    ///   - id: a new UUID for this user action.
    ///   - epoch: the epoch of the current `welcome`.
    public mutating func submit(_ command: Command, id: String, epoch: String, now: Instant) -> Cmd {
        let cmd = Cmd(
            id: id, epoch: epoch, ageMs: 0, target: command.target, action: command.action,
            args: .object(command.args), pre: command.pre)
        pending[id] = Pending(cmd: cmd, createdAt: now, phase: .sent(ackDeadline: now + timing.commandAckTimeout))
        order.append(id)
        return cmd
    }

    /// Handles `cmd.ack`.
    public mutating func ack(_ ack: CmdAck) {
        guard var item = pending[ack.id] else { return }
        if case .sent = item.phase {
            item.phase = .acked
            pending[ack.id] = item
        }
    }

    /// Handles `cmd.result`. The result is final.
    ///
    /// A result for a command that ended as `indeterminate` replaces that state.
    /// A result for an unknown `id` gives `nil`.
    public mutating func result(_ result: CmdResult) -> CommandOutcome? {
        var outcome = CommandOutcome(
            id: result.id, status: result.status, code: result.code, detail: result.detail, atSeq: result.atSeq)
        if pending[result.id] != nil {
            remove(result.id)
            return outcome
        }
        if indeterminate.removeValue(forKey: result.id) != nil {
            outcome.replacesIndeterminate = true
            return outcome
        }
        return nil
    }

    /// The link is gone: each command with no final state is "unsure".
    public mutating func linkLost() {
        live = false
        for id in order {
            guard var item = pending[id] else { continue }
            item.phase = .unsure
            // A query belongs to one link. It can run one more time on the next link.
            item.queriedAt = nil
            pending[id] = item
        }
        for id in indeterminate.keys { indeterminate[id]?.queried = false }
    }

    /// The link is live again after `welcome` and the sync.
    ///
    /// With the same epoch, each unsure command goes out again with the same `id` and its age.
    /// The daemon runs it when it is young enough and did not run before, answers with the stored result, or rejects it as `expired`.
    /// With a new epoch, each command with no final state ends as `indeterminate`.
    ///
    /// A command that ended as `indeterminate` in this epoch goes out one more time on each new link, as a query.
    /// The daemon answers from its table, or it rejects the command as `expired` when it has no record of it.
    /// The answer replaces the `indeterminate` state. The age check of the daemon makes sure that nothing runs late.
    /// - Parameter maxAgeMs: `welcome.limits.cmd_max_age_ms`.
    public mutating func linkLive(epoch newEpoch: String, maxAgeMs: Int64, now: Instant) -> Actions {
        var actions = Actions()
        let sameEpoch = epoch == nil || epoch == newEpoch
        epoch = newEpoch
        maxAge = maxAgeMs
        live = true
        for id in order {
            guard var item = pending[id] else { continue }
            let age = max(0, now - item.createdAt)
            if !sameEpoch || item.cmd.epoch != newEpoch {
                actions.outcomes.append(end(id, code: CommandCode.daemonRestarted, now: now))
            } else {
                item.cmd.ageMs = age
                item.phase = .sent(ackDeadline: now + timing.commandAckTimeout)
                // A command above the age limit cannot run any more: the daemon rejects it by its age.
                // It goes out as a query: the daemon answers with the result when it holds one.
                if age > maxAge { item.queriedAt = now }
                pending[id] = item
                actions.send.append(item.cmd)
            }
        }
        // The daemon holds a result for `dedupLife`. Inside that time, a query gives the real end of the command.
        for id in indeterminate.keys.sorted() {
            guard var item = indeterminate[id] else { continue }
            guard item.cmd.epoch == newEpoch else {
                // The daemon of that epoch is gone, and its results with it.
                indeterminate[id] = nil
                continue
            }
            let age = max(0, now - item.createdAt)
            guard !item.queried, age <= timing.dedupLife - timing.resultWait else { continue }
            item.queried = true
            item.cmd.ageMs = age
            indeterminate[id] = item
            actions.send.append(item.cmd)
        }
        return actions
    }

    /// Handles each deadline that is at or before `now`.
    public mutating func tick(now: Instant) -> Actions {
        var actions = Actions()
        for id in order {
            guard var item = pending[id] else { continue }
            if case .sent(let ackDeadline?) = item.phase, ackDeadline <= now {
                // The check runs one time for one send. It does not fail the command.
                item.phase = .sent(ackDeadline: nil)
                pending[id] = item
                actions.suspect = true
            }
            if let queriedAt = item.queriedAt {
                if queriedAt + timing.resultQueryWait <= now {
                    actions.outcomes.append(end(id, code: CommandCode.noResult, now: now))
                }
            } else if live {
                if item.createdAt + timing.resultWait <= now {
                    // The same command one more time. It acts as a query: the daemon answers from its table,
                    // or it rejects the command as expired.
                    item.queriedAt = now
                    item.cmd.ageMs = max(0, now - item.createdAt)
                    pending[id] = item
                    actions.send.append(item.cmd)
                }
            } else if item.createdAt + timing.resultWait + timing.resultQueryWait <= now {
                actions.outcomes.append(end(id, code: CommandCode.noResult, now: now))
            }
        }
        for (id, item) in indeterminate where item.expires <= now {
            indeterminate[id] = nil
        }
        return actions
    }

    private mutating func remove(_ id: String) {
        pending[id] = nil
        if let index = order.firstIndex(of: id) { order.remove(at: index) }
    }

    private mutating func end(_ id: String, code: String, now: Instant) -> CommandOutcome {
        let item = pending[id]
        remove(id)
        if indeterminate.count >= CommandTracker.maxRemembered,
            let oldest = indeterminate.min(by: { ($0.value.expires, $0.key) < ($1.value.expires, $1.key) })
        {
            indeterminate[oldest.key] = nil
        }
        if let item {
            // A query that got no answer on this link does not run again on this link.
            indeterminate[id] = Remembered(
                cmd: item.cmd, createdAt: item.createdAt, expires: now + timing.dedupLife, queried: live)
        }
        return CommandOutcome(id: id, status: .indeterminate, code: code)
    }
}

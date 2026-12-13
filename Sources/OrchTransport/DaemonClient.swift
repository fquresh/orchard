import OrchCore

/// Why `DaemonClient.send` did not create a command. The daemon got nothing.
public enum CommandSendError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The link is not in the state `live`. The app shows the action as not possible.
    case notLive
    /// Too many commands wait for their result.
    case full
    /// The command is larger than one control frame.
    case invalid(String)

    public var description: String {
        switch self {
        case .notLive: return "the link to the daemon is not live"
        case .full: return "too many commands wait for their result"
        case .invalid(let text): return text
        }
    }
}

/// The replica with the updates that changed it since the batch before.
public struct ReplicaBatch: Sendable {
    /// The replica after the last update of the batch. It is a value: later updates do not change it.
    public var replica: Replica
    /// The updates since the batch before, in order. The first batch of a reader has none.
    public var updates: [ReplicaUpdate]
    /// `true` when the reader was too slow and the list `updates` is not complete. Read the whole `replica` then.
    public var updatesLost: Bool
}

/// The replica batches of a `DaemonClient` as an async sequence.
///
/// The first element is the replica at the time of the call. Each later element holds each update since the element before,
/// so a slow reader gets fewer and larger batches. The sequence ends when its task is cancelled.
public struct ReplicaBatches: AsyncSequence, Sendable {
    public typealias Element = ReplicaBatch

    let client: DaemonClient
    let id: UInt64
    let wake: AsyncStream<Void>

    /// The iterator of `ReplicaBatches`.
    public struct AsyncIterator: AsyncIteratorProtocol {
        let client: DaemonClient
        let id: UInt64
        var wake: AsyncStream<Void>.AsyncIterator

        /// Waits for the next batch. Returns `nil` when the task is cancelled.
        public mutating func next() async -> ReplicaBatch? {
            while true {
                if let batch = await client.takeBatch(id) { return batch }
                guard await wake.next() != nil else { return nil }
            }
        }
    }

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(client: client, id: id, wake: wake.makeAsyncIterator())
    }
}

/// One stream of a `DaemonClient`, for one view. It stays the same stream when the link drops and returns.
public struct ClientStream: Sendable {
    /// The local name of the stream.
    public let handle: StreamHandle
    /// The events of the stream, in order. The sequence ends after `closed`, and after `close()`.
    /// The bytes that wait here have a bound: the credit window of the stream.
    public let events: AsyncStream<StreamEvent>
    let client: DaemonClient

    /// Says that the view took `bytes` bytes of `output` events. The daemon sends more only after this report.
    public func consumed(_ bytes: Int) async {
        await client.streamConsumed(handle, bytes: bytes)
    }

    /// Sends input bytes for a stream with the mode `readWrite`.
    /// Returns `false` and sends nothing when the link is not live, the stream is not open, or too much input waits.
    @discardableResult
    public func sendInput(_ bytes: [UInt8]) async -> Bool {
        await client.sendInput(handle, bytes: bytes)
    }

    /// Asks the daemon for another size. The answer arrives as the event `size`.
    public func resize(cols: Int, rows: Int) async {
        await client.resizeStream(handle, cols: cols, rows: rows)
    }

    /// Closes the stream. The sequence `events` ends.
    public func close() async {
        await client.closeStream(handle)
    }
}

/// Runs a `ClientSession` over links of a `LinkConnector`, with the real clock.
///
/// It dials, keeps the link alive, dials again after a loss, and keeps the replica.
/// Each method is safe from each task. Call `stop()` when the client is not needed any more: an open link keeps it in memory.
public actor DaemonClient {
    /// The updates that one reader of `replicaBatches()` can have behind it. Above it, the batch says `updatesLost`.
    /// It bounds the memory of a reader that stopped. One update is one daemon transaction.
    static let maxPendingUpdates = 1_024
    /// The count of values that a reader of `statusUpdates()`, `lateOutcomes` or `logs` can have behind it.
    /// Older values are dropped: the newest status is the one that counts.
    static let noticeBuffer = 256

    private enum Slot {
        case dialing(Task<Void, Never>)
        case open(OpenLink)
    }

    private struct OpenLink {
        let link: any Link
        /// Wakes the writer task of the link. The end of this stream ends the writer.
        let wake: AsyncStream<Void>.Continuation
    }

    private struct BatchReader {
        var pending: [ReplicaUpdate] = []
        var lost = false
        var first = true
        let wake: AsyncStream<Void>.Continuation
    }

    private let connector: any LinkConnector
    private let clock = MonotonicClock()
    private let closeFlushMs: Int64
    private var session: ClientSession
    private var slots: [UInt64: Slot] = [:]
    private var timer: (deadline: Instant, task: Task<Void, Never>)?
    private var commandWaiters: [String: CheckedContinuation<CommandOutcome, Never>] = [:]
    private var streamSinks: [StreamHandle: AsyncStream<StreamEvent>.Continuation] = [:]
    private var batchReaders: [UInt64: BatchReader] = [:]
    private var statusReaders: [UInt64: AsyncStream<LinkStatus>.Continuation] = [:]
    private var nextReader: UInt64 = 1
    private let lateOutcomeSink: AsyncStream<CommandOutcome>.Continuation
    private let logSink: AsyncStream<String>.Continuation

    /// Each outcome that replaces an earlier `indeterminate` outcome of `send`. One task reads it.
    ///
    /// After a link loss the client asks the daemon again for a command with no result. The answer arrives here.
    public nonisolated let lateOutcomes: AsyncStream<CommandOutcome>
    /// The log lines of the session, for the log of the app. One task reads it.
    public nonisolated let logs: AsyncStream<String>

    /// Creates a client. It does not dial before `start()`.
    /// - Parameters:
    ///   - connector: opens a link to the daemon for each dial.
    ///   - client: the name, the version and the instance id of this app process.
    ///   - features: the protocol features that the app wants.
    ///   - limits: the size limits. A test can set small values.
    ///   - timing: the time values. A test can set small values.
    public init(
        connector: any LinkConnector, client: ClientInfo, features: [String] = OrchProtocol.Feature.all,
        limits: Limits = .standard, timing: Timing = .standard
    ) {
        self.connector = connector
        self.closeFlushMs = timing.closeFlush
        let configuration = ClientSession.Configuration(
            client: client, features: features, limits: limits, timing: timing, seed: SystemRandom.seed())
        self.session = ClientSession(configuration: configuration, now: clock.now)
        (lateOutcomes, lateOutcomeSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(Self.noticeBuffer))
        (logs, logSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(Self.noticeBuffer))
    }

    // MARK: - Link

    /// Enables the link: the client dials now, and again after each loss.
    public func start() {
        perform(session.start(now: clock.now))
    }

    /// Disables the link and closes it. The replica and the streams stay. `start()` dials again.
    public func stop() {
        perform(session.stop(now: clock.now))
    }

    /// An outside event that makes a dial useful now: a wake, a network change, a retry of the user.
    public func trigger(_ trigger: DialTrigger) {
        perform(session.trigger(trigger, now: clock.now))
    }

    /// The machine goes to sleep: the client says `bye` and closes the link. `trigger(.wake)` dials again.
    public func willSleep() {
        perform(session.willSleep(now: clock.now))
    }

    /// Says if the daemon machine is online, from the discovery of the app. An offline peer gets the slow dial cadence.
    public func setPeerOnline(_ online: Bool) {
        perform(session.setPeerOnline(online, now: clock.now))
    }

    /// The link status now.
    public var status: LinkStatus { session.status }

    /// The age of the last `pong` in ms, or `nil` when no `pong` arrived on this link.
    public var pongAgeMs: Int64? { session.status.pongAge(now: clock.now) }

    /// The link status at the time of the call, then each change. A reader that is too slow misses old values, never the newest.
    public func statusUpdates() -> AsyncStream<LinkStatus> {
        let id = nextReader
        nextReader += 1
        let (stream, continuation) = AsyncStream<LinkStatus>.makeStream(bufferingPolicy: .bufferingNewest(Self.noticeBuffer))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeStatusReader(id) }
        }
        statusReaders[id] = continuation
        continuation.yield(session.status)
        return stream
    }

    // MARK: - Replica

    /// The copy of the entities of the daemon, now. It keeps its content while the link is down.
    public var replica: Replica { session.replica }

    /// The replica and its updates as an async sequence of batches. Each call makes an independent reader.
    public func replicaBatches() -> ReplicaBatches {
        let id = nextReader
        nextReader += 1
        // One buffered wake is enough: the reader takes each update that waits in one step.
        let (wake, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeBatchReader(id) }
        }
        batchReaders[id] = BatchReader(wake: continuation)
        return ReplicaBatches(client: self, id: id, wake: wake)
    }

    func takeBatch(_ id: UInt64) -> ReplicaBatch? {
        guard var reader = batchReaders[id], reader.first || !reader.pending.isEmpty || reader.lost else { return nil }
        let batch = ReplicaBatch(replica: session.replica, updates: reader.pending, updatesLost: reader.lost)
        reader.pending = []
        reader.lost = false
        reader.first = false
        batchReaders[id] = reader
        return batch
    }

    private func removeBatchReader(_ id: UInt64) {
        batchReaders[id] = nil
    }

    private func removeStatusReader(_ id: UInt64) {
        statusReaders[id] = nil
    }

    // MARK: - Commands

    /// Sends a command and waits for its final state.
    ///
    /// The daemon runs the action at most one time, also when the link drops and the client sends the command again.
    /// The outcome `indeterminate` says that the client does not know if the action ran: read the replica to see the state.
    /// When the daemon answers later, the new outcome arrives in `lateOutcomes`.
    /// The call throws when the client created no command: the daemon got nothing.
    public func send(_ command: Command) async throws(CommandSendError) -> CommandOutcome {
        let id = SystemRandom.uuid()
        switch session.submit(command, id: id, now: clock.now) {
        case .accepted: break
        case .notLive: throw .notLive
        case .full: throw .full
        case .invalid(let text): throw .invalid(text)
        }
        return await withCheckedContinuation { continuation in
            commandWaiters[id] = continuation
            afterInput()
        }
    }

    // MARK: - Streams

    /// Opens a stream for a view. The client opens it at the daemon when the link is live, and again after each link loss.
    /// Above the stream limit, the only event is `closed` with `limit`.
    public func openStream(_ request: StreamRequest) -> ClientStream {
        let (handle, effects) = session.openStream(request, now: clock.now)
        let (events, continuation) = AsyncStream<StreamEvent>.makeStream()
        continuation.onTermination = { [weak self] termination in
            // The view left and did not call `close()`: the stream closes at the daemon too.
            guard case .cancelled = termination else { return }
            Task { await self?.closeStream(handle) }
        }
        streamSinks[handle] = continuation
        perform(effects)
        return ClientStream(handle: handle, events: events, client: self)
    }

    func streamConsumed(_ handle: StreamHandle, bytes: Int) {
        session.streamConsumed(handle, bytes: bytes)
        afterInput()
    }

    func sendInput(_ handle: StreamHandle, bytes: [UInt8]) -> Bool {
        let accepted = session.sendInput(handle, bytes: bytes)
        afterInput()
        return accepted
    }

    func resizeStream(_ handle: StreamHandle, cols: Int, rows: Int) {
        session.resizeStream(handle, cols: cols, rows: rows)
        afterInput()
    }

    func closeStream(_ handle: StreamHandle) {
        session.closeStream(handle)
        streamSinks.removeValue(forKey: handle)?.finish()
        afterInput()
    }

    // MARK: - Effects of the session

    private func perform(_ effects: [ClientSession.Effect]) {
        for effect in effects {
            switch effect {
            case .connect(let id):
                slots[id] = .dialing(Task { await self.dial(id) })
            case .closeLink(let id, let lastBytes):
                switch slots.removeValue(forKey: id) {
                case .dialing(let task):
                    // The dial ends on its own. Its link is closed when it arrives.
                    task.cancel()
                case .open(let open):
                    open.wake.finish()
                    LinkCloser.finish(open.link, lastBytes: lastBytes, withinMs: closeFlushMs, clock: clock)
                case nil:
                    break
                }
            case .status(let status):
                for reader in statusReaders.values { reader.yield(status) }
            case .replica(let update):
                for id in batchReaders.keys { note(update, reader: id) }
            case .commandOutcome(let outcome):
                if let waiter = commandWaiters.removeValue(forKey: outcome.id) {
                    waiter.resume(returning: outcome)
                } else {
                    lateOutcomeSink.yield(outcome)
                }
            case .stream(let handle, let event):
                streamSinks[handle]?.yield(event)
                if case .closed = event { streamSinks.removeValue(forKey: handle)?.finish() }
            case .log(let text):
                logSink.yield(text)
            }
        }
        afterInput()
    }

    private func note(_ update: ReplicaUpdate, reader id: UInt64) {
        guard var reader = batchReaders[id] else { return }
        if reader.pending.count >= Self.maxPendingUpdates {
            reader.pending = []
            reader.lost = true
        }
        if !reader.lost { reader.pending.append(update) }
        batchReaders[id] = reader
        reader.wake.yield()
    }

    /// After each input: wake the writer when frames wait, and set the timer.
    private func afterInput() {
        if session.hasOutbound {
            for slot in slots.values {
                if case .open(let open) = slot { open.wake.yield() }
            }
        }
        armTimer()
    }

    // MARK: - Link tasks

    private func dial(_ id: UInt64) async {
        let result: Result<any Link, LinkError>
        do throws(LinkError) {
            result = .success(try await connector.connect())
        } catch {
            result = .failure(error)
        }
        guard case .dialing = slots[id] else {
            // The session gave up this dial, for example after the connect time.
            if case .success(let link) = result { await link.close() }
            return
        }
        switch result {
        case .failure(let error):
            slots[id] = nil
            logSink.yield("dial \(id) failed: \(error)")
            perform(session.connectFailed(link: id, refused: error.isRefused, now: clock.now))
        case .success(let link):
            let (wake, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            slots[id] = .open(OpenLink(link: link, wake: continuation))
            // The reader ends when the link closes. The writer ends when `wake` ends.
            Task { await self.read(id, link: link) }
            Task { await self.write(id, link: link, wake: wake) }
            perform(session.connected(link: id, now: clock.now))
        }
    }

    private func isOpen(_ id: UInt64) -> Bool {
        if case .open = slots[id] { return true }
        return false
    }

    private func read(_ id: UInt64, link: any Link) async {
        while let bytes = await link.receive() {
            guard isOpen(id) else { return }
            perform(session.receive(bytes, link: id, now: clock.now))
        }
        linkEnded(id)
    }

    /// Writes one frame at a time. The session selects the next frame after the link took the frame before,
    /// so a control frame waits for one bulk frame at most.
    private func write(_ id: UInt64, link: any Link, wake: AsyncStream<Void>) async {
        for await _ in wake {
            while isOpen(id), let bytes = session.nextOutbound(link: id, now: clock.now) {
                do throws(LinkError) {
                    try await link.send(bytes)
                } catch {
                    linkEnded(id)
                    return
                }
            }
        }
    }

    /// The transport of a link ended, or it failed.
    private func linkEnded(_ id: UInt64) {
        guard case .open(let open) = slots[id] else { return }
        slots[id] = nil
        open.wake.finish()
        LinkCloser.finish(open.link, lastBytes: [], withinMs: closeFlushMs, clock: clock)
        perform(session.linkClosed(link: id, now: clock.now))
    }

    // MARK: - Timer

    private func armTimer() {
        guard let next = session.nextDeadline else { return }
        // A timer that fires too early only finds no work. A timer that fires too late is a fault.
        if let timer, timer.deadline <= next { return }
        timer?.task.cancel()
        let task = Task { [clock] in
            do {
                try await clock.sleep(until: next)
            } catch {
                return
            }
            self.timerFired(next)
        }
        timer = (next, task)
    }

    private func timerFired(_ deadline: Instant) {
        guard timer?.deadline == deadline else { return }
        timer = nil
        perform(session.tick(now: clock.now))
    }
}

/// Ends a link: it writes the last bytes, then it closes. The close comes after a bounded time in each case.
enum LinkCloser {
    /// - Parameter withinMs: the longest time for the write of the last bytes (`Timing.closeFlush`).
    @discardableResult
    static func finish(_ link: any Link, lastBytes: [UInt8], withinMs: Int64, clock: MonotonicClock) -> Task<Void, Never> {
        guard !lastBytes.isEmpty else {
            return Task { await link.close() }
        }
        let deadline = clock.now + withinMs
        let guardTask = Task {
            do {
                try await clock.sleep(until: deadline)
            } catch {
                return
            }
            await link.close()
        }
        return Task {
            do throws(LinkError) {
                try await link.send(lastBytes)
            } catch {
                // The peer is gone. The close below is all that is left.
            }
            await link.close()
            guardTask.cancel()
        }
    }
}

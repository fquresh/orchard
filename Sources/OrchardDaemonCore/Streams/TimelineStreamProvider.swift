import OrchCore
import OrchTransport
import Synchronization

/// The provider of `timeline` streams: one JSON line for each transcript event of an agent.
///
/// Guarantees:
/// - A new stream gets the backfill first: the newest 200 events, as the snapshot (kind `screen`), then the live lines.
/// - A client that falls behind gets the backfill again, as a new snapshot. The server drops the old lines, never the provider.
/// - Each line is one whole event. A damaged line of the transcript gives no line and does not end the stream.
/// - The stream ends with `closed` when the agent ends, and the provider stops all work when the client goes away.
/// - The memory of a stream is the newest 200 lines and one poll.
public actor TimelineStreamProvider {
    /// The count of events in the backfill.
    public static let backfillEvents = 200
    /// The time between two polls of a transcript. Reason: a transcript grows by a few lines each second at most,
    /// and one poll of a file that did not change costs one `fstat`.
    public static let defaultPollInterval: Duration = .milliseconds(500)

    /// The limits of the provider.
    public struct Limits: Sendable, Equatable {
        /// The count of `timeline` streams at one time. Reason: 4 clients with a few agents each.
        public var maxStreams = 16

        /// The standard limits.
        public init() {}
    }

    /// What the provider counted.
    public struct Stats: Sendable, Equatable {
        /// The count of streams that opened.
        public var opened = 0
        /// The count of damaged transcript lines that the cursors skipped.
        public var damagedLines = 0
    }

    private struct Session {
        var worker: TimelineWorker
    }

    private let source: any TimelineSource
    private let isLive: @Sendable (String) async -> Bool
    private let pollInterval: Duration
    /// `nil` waits with `Task.sleep`. A test gives its own clock.
    private let sleep: (@Sendable (Duration) async -> Void)?
    private let limits: Limits
    private let log: @Sendable (String) -> Void
    private var sessions: [String: Session] = [:]
    private var attaching = 0
    /// What the provider counted.
    public private(set) var stats = Stats()

    /// Creates the provider.
    /// - Parameters:
    ///   - source: the transcripts.
    ///   - isLive: `false` when the agent ended. The stream then reads the last events and ends.
    ///   - pollInterval: the time between two polls.
    ///   - sleep: waits for the poll interval. A test gives its own clock. `nil` uses `Task.sleep`.
    ///   - limits: the limits.
    ///   - log: gets one line for each note. The line holds no transcript text.
    public init(
        source: any TimelineSource, isLive: @escaping @Sendable (String) async -> Bool = { _ in true },
        pollInterval: Duration = defaultPollInterval, sleep: (@Sendable (Duration) async -> Void)? = nil,
        limits: Limits = Limits(), log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.source = source
        self.isLive = isLive
        self.pollInterval = pollInterval
        self.sleep = sleep
        self.limits = limits
        self.log = log
    }

    /// The count of streams that run now.
    public var streamCount: Int { sessions.count }

    /// Opens a stream for the target of the request.
    public func openStream(_ request: ServerHub.StreamOpenRequest, output: any StreamOutput) async -> ServerHub.StreamOpenResult {
        guard request.kind == .timeline else { return .refused(.error) }
        guard request.target.kind == "agent" else { return .refused(.targetGone) }
        guard sessions.count + attaching < limits.maxStreams else { return .refused(.limit) }
        attaching += 1
        defer { attaching -= 1 }
        let agent = request.target.id
        guard let cursor = await source.openCursor(entityID: agent) else { return .refused(.targetGone) }
        let backfill = await cursor.poll()
        stats.damagedLines += backfill.damaged
        let name = request.stream
        let worker = TimelineWorker(
            agent: agent, cursor: cursor, output: output, window: backfill.events, isLive: isLive, interval: pollInterval,
            sleep: sleep, log: log,
            onDamaged: { [weak self] count in await self?.noteDamaged(count) },
            onFinish: { [weak self] in await self?.finished(name) })
        sessions[name] = Session(worker: worker)
        stats.opened += 1
        worker.start()
        return .opened(cols: request.cols, rows: request.rows, snapshot: .screen)
    }

    private func noteDamaged(_ count: Int) {
        stats.damagedLines += count
    }

    private func finished(_ name: String) {
        sessions[name] = nil
    }

    /// A timeline stream takes no input.
    public func input(stream: String, bytes: [UInt8]) async {}

    /// A timeline has no size.
    public func resize(stream: String, cols: Int, rows: Int) async {}

    /// The server needs the backfill again, after a drop. The worker gives it in order with the live lines.
    public func snapshot(stream: String) async {
        sessions[stream]?.worker.requestSnapshot()
    }

    /// The stream is not needed any more. The worker stops and no more output call follows.
    public func close(stream: String) async {
        guard let session = sessions.removeValue(forKey: stream) else { return }
        await session.worker.stop()
    }
}

extension TimelineStreamProvider: StreamProvider {
    public func open(_ request: ServerHub.StreamOpenRequest, sink: StreamSink) async -> ServerHub.StreamOpenResult {
        await openStream(request, output: sink)
    }
}

/// The one task of a timeline stream. It polls the cursor, writes the new lines and serves snapshot requests, one at a time,
/// so the order of the output calls equals the order of the events.
final class TimelineWorker: Sendable {
    private struct Flags {
        var snapshotRequested = false
        var stopRequested = false
    }

    private let flags = Mutex(Flags())
    private let wake: AsyncStream<Void>.Continuation
    private let wakes: AsyncStream<Void>
    private let task: Mutex<Task<Void, Never>?> = Mutex(nil)
    private let ticker: Mutex<Task<Void, Never>?> = Mutex(nil)
    private let agent: String
    private let cursor: any TimelineCursor
    private let output: any StreamOutput
    private let isLive: @Sendable (String) async -> Bool
    private let interval: Duration
    /// `nil` waits with `Task.sleep`. A test gives its own clock.
    private let sleep: (@Sendable (Duration) async -> Void)?
    private let log: @Sendable (String) -> Void
    private let onDamaged: @Sendable (Int) async -> Void
    private let onFinish: @Sendable () async -> Void
    /// The newest events. Only the worker task reads and writes it.
    private let window: Mutex<[TimelineEvent]>

    init(
        agent: String, cursor: any TimelineCursor, output: any StreamOutput, window: [TimelineEvent],
        isLive: @escaping @Sendable (String) async -> Bool, interval: Duration, sleep: (@Sendable (Duration) async -> Void)?,
        log: @escaping @Sendable (String) -> Void, onDamaged: @escaping @Sendable (Int) async -> Void,
        onFinish: @escaping @Sendable () async -> Void
    ) {
        self.agent = agent
        self.cursor = cursor
        self.output = output
        self.window = Mutex(Array(window.suffix(TimelineStreamProvider.backfillEvents)))
        self.isLive = isLive
        self.interval = interval
        self.sleep = sleep
        self.log = log
        self.onDamaged = onDamaged
        self.onFinish = onFinish
        (wakes, wake) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func start() {
        let wakes = wakes
        task.withLock {
            $0 = Task { [self] in
                for await _ in wakes {
                    let current = flags.withLock { value -> Flags in
                        let copy = value
                        value.snapshotRequested = false
                        return copy
                    }
                    if current.stopRequested { return }
                    if await step(snapshotRequested: current.snapshotRequested) { break }
                }
                ticker.withLock { $0?.cancel() }
                await onFinish()
            }
        }
        ticker.withLock {
            $0 = Task { [self] in
                while !Task.isCancelled {
                    if let sleep { await sleep(interval) } else { try? await Task.sleep(for: interval) }
                    if Task.isCancelled { return }
                    wake.yield(())
                }
            }
        }
        // The server asks for the first snapshot at once. The first wake serves it with the backfill.
    }

    func requestSnapshot() {
        flags.withLock { $0.snapshotRequested = true }
        wake.yield(())
    }

    func stop() async {
        flags.withLock { $0.stopRequested = true }
        ticker.withLock { $0?.cancel() }
        wake.yield(())
        wake.finish()
        let running = task.withLock { $0 }
        await running?.value
    }

    /// One turn: poll, write, and serve a snapshot. Returns `true` when the stream ended.
    private func step(snapshotRequested: Bool) async -> Bool {
        let live = await isLive(agent)
        let poll = await cursor.poll()
        if flags.withLock({ $0.stopRequested }) { return true }
        if poll.damaged > 0 {
            await onDamaged(poll.damaged)
            log("timeline stream: skipped \(poll.damaged) damaged transcript line(s)")
        }
        var snapshotNeeded = snapshotRequested
        if poll.restarted {
            window.withLock { $0 = Array(poll.events.suffix(TimelineStreamProvider.backfillEvents)) }
            snapshotNeeded = true
        } else if !poll.events.isEmpty {
            window.withLock {
                $0.append(contentsOf: poll.events)
                if $0.count > TimelineStreamProvider.backfillEvents { $0.removeFirst($0.count - TimelineStreamProvider.backfillEvents) }
            }
            // A snapshot of this turn already holds these events. Without one, they go out as live lines.
            if !snapshotNeeded { await output.write(poll.events.flatMap(\.line)) }
        }
        if snapshotNeeded { await output.snapshot(window.withLock { $0 }.flatMap(\.line)) }
        if !live || poll.ended {
            await output.end(.closed)
            return true
        }
        return false
    }
}

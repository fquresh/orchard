import OrchCore
import OrchTransport
import Synchronization

/// The provider of `term` streams: the screen and the keys of one pane for each stream.
///
/// Guarantees:
/// - The first thing that a client gets is a snapshot of the screen. Then it gets the new bytes, in order.
/// - The provider never waits for a client. It forwards each event at once. The server keeps the newest bytes
///   and asks for a new screen snapshot when a client falls behind (snapshot kind `screen`).
/// - The provider holds at most one event of `PaneFeedLimits.maxEventBytes` bytes for each stream.
/// - Input goes to the pane only for a stream with the mode `readWrite`.
/// - A stream ends when the pane ends (`closed`), when the pane is gone (`target_gone`) or when the client goes away.
public actor TerminalStreamProvider {
    /// The limits of the provider.
    public struct Limits: Sendable, Equatable {
        /// The count of `term` streams at one time. Reason: 4 clients with a few panes each. Above it, `open` says `limit`.
        public var maxStreams = 16
        /// The largest input chunk that the provider takes from the server, in bytes. A larger chunk is cut.
        /// Reason: the server holds at most `Limits.maxPendingInput` bytes of input for one stream.
        public var maxInputBytes = 16_384
        /// The time between two checks that the agent still has its pane. Reason: an ended agent needs no live view,
        /// and one check costs one lookup in the store of the daemon.
        public var agentCheckInterval: Duration = .seconds(2)

        /// The standard limits.
        public init() {}
    }

    /// What the provider counted. A test and `orchctl` read it.
    public struct Stats: Sendable, Equatable {
        /// The count of streams that opened.
        public var opened = 0
        /// The bytes that the provider gave to the output.
        public var bytesForwarded = 0
        /// The largest event that the provider held at one time, in bytes.
        public var largestEvent = 0
        /// The count of screens that the provider gave.
        public var screens = 0
        /// The count of resize requests that the source ignored.
        public var resizeIgnored = 0
        /// The count of input chunks of a stream that is not `readWrite`. The provider dropped them.
        public var inputDropped = 0
        /// The count of input bytes that the decoder did not know. The provider dropped them.
        public var inputBytesUnknown = 0
    }

    private struct Session {
        var pane: PaneKey
        var feed: any PaneFeed
        var task: Task<Void, Never>?
        var watch: Task<Void, Never>?
        var mode: StreamMode
        var output: any StreamOutput
        var decoder = TerminalInputDecoder()
        var cols: Int
        var rows: Int
    }

    private let source: any PaneSource
    private let resolve: @Sendable (String) async -> PaneKey?
    private let limits: Limits
    private let log: @Sendable (String) -> Void
    /// `nil` waits with `Task.sleep`. A test gives its own clock.
    private let sleep: (@Sendable (Duration) async -> Void)?
    private var sessions: [String: Session] = [:]
    /// The count of `open` calls that wait for the source. They count against `maxStreams`.
    private var attaching = 0
    /// What the provider counted.
    public private(set) var stats = Stats()

    /// Creates the provider.
    /// - Parameters:
    ///   - source: the panes. Use `HerdrPaneSource` for herdr.
    ///   - resolve: gives the pane of an agent `id`, or `nil` when the agent has no pane.
    ///   - limits: the limits.
    ///   - sleep: waits between two agent checks. A test gives its own clock. `nil` uses `Task.sleep`.
    ///   - log: gets one line for each note, for example a resize that the source ignored. The line holds no pane content.
    public init(
        source: any PaneSource, resolve: @escaping @Sendable (String) async -> PaneKey?, limits: Limits = Limits(),
        sleep: (@Sendable (Duration) async -> Void)? = nil,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.sleep = sleep
        self.source = source
        self.resolve = resolve
        self.limits = limits
        self.log = log
    }

    /// The count of streams that run now.
    public var streamCount: Int { sessions.count }

    /// Opens a stream for the target of the request.
    public func openStream(_ request: ServerHub.StreamOpenRequest, output: any StreamOutput) async -> ServerHub.StreamOpenResult {
        guard request.kind == .term else { return .refused(.error) }
        guard request.target.kind == "agent" else { return .refused(.targetGone) }
        guard sessions.count + attaching < limits.maxStreams else { return .refused(.limit) }
        attaching += 1
        defer { attaching -= 1 }
        guard let pane = await resolve(request.target.id) else { return .refused(.targetGone) }
        let attachment: PaneAttachment
        switch await source.attach(pane: pane, cols: request.cols, rows: request.rows) {
        case .success(let value):
            attachment = value
        case .failure(.notFound):
            return .refused(.targetGone)
        case .failure(.failed(let reason)):
            log("term stream: attach failed: \(reason)")
            return .refused(.error)
        }
        let name = request.stream
        var session = Session(
            pane: pane, feed: attachment.feed, mode: request.mode, output: output, cols: attachment.cols, rows: attachment.rows)
        let feed = attachment.feed
        session.task = Task { [weak self] in
            let code = await Self.pump(feed: feed, output: output) { [weak self] bytes, isScreen in
                await self?.noteForwarded(bytes, isScreen: isScreen)
            }
            await self?.pumpEnded(name, code: code)
        }
        let agent = request.target.id
        let interval = limits.agentCheckInterval
        let resolve = resolve
        let sleep = sleep
        session.watch = Task { [weak self] in
            while !Task.isCancelled {
                if let sleep { await sleep(interval) } else { try? await Task.sleep(for: interval) }
                if Task.isCancelled { return }
                if await resolve(agent) == nil {
                    await self?.agentEnded(name)
                    return
                }
            }
        }
        sessions[name] = session
        stats.opened += 1
        return .opened(cols: attachment.cols, rows: attachment.rows, snapshot: .screen)
    }

    /// Reads the feed in order and gives each event to the output. Returns the code to end the stream with, or `nil`
    /// when the provider ended it (the task is cancelled).
    private static func pump(
        feed: any PaneFeed, output: any StreamOutput, forwarded: @Sendable (Int, Bool) async -> Void
    ) async -> StreamCloseCode? {
        while !Task.isCancelled {
            guard let event = await feed.next() else { return Task.isCancelled ? nil : .error }
            switch event {
            case .bytes(let bytes):
                var start = 0
                while start < bytes.count {
                    if Task.isCancelled { return nil }
                    let end = min(bytes.count, start + PaneFeedLimits.maxEventBytes)
                    await output.write(Array(bytes[start..<end]))
                    start = end
                }
                await forwarded(bytes.count, false)
            case .screen(let bytes):
                await output.snapshot(bytes)
                await forwarded(bytes.count, true)
            case .size(let cols, let rows):
                await output.size(cols: cols, rows: rows)
            case .exited:
                return .closed
            }
        }
        return nil
    }

    private func noteForwarded(_ count: Int, isScreen: Bool) {
        if isScreen {
            stats.screens += 1
        } else {
            stats.bytesForwarded += count
        }
        stats.largestEvent = max(stats.largestEvent, count)
    }

    /// The pump ended by itself: the pane ended or the feed failed.
    private func pumpEnded(_ name: String, code: StreamCloseCode?) async {
        guard let session = sessions.removeValue(forKey: name) else { return }
        session.watch?.cancel()
        await session.feed.close()
        if let code { await session.output.end(code) }
    }

    /// The agent ended or lost its pane. The pump stops first, so no output call follows the end.
    private func agentEnded(_ name: String) async {
        guard let session = sessions.removeValue(forKey: name) else { return }
        session.task?.cancel()
        await session.feed.close()
        await session.task?.value
        await session.output.end(.closed)
    }

    /// Input bytes of the client, in order.
    public func input(stream: String, bytes: [UInt8]) async {
        guard var session = sessions[stream] else { return }
        guard session.mode == .readWrite else {
            stats.inputDropped += 1
            return
        }
        let before = session.decoder.dropped
        let inputs = session.decoder.decode(Array(bytes.prefix(limits.maxInputBytes)))
        stats.inputBytesUnknown += session.decoder.dropped - before
        sessions[stream]?.decoder = session.decoder
        guard !inputs.isEmpty else { return }
        if !(await source.send(pane: session.pane, inputs: inputs)) { log("term stream: the pane did not take the input") }
    }

    /// The client asks for another size. The source decides.
    public func resize(stream: String, cols: Int, rows: Int) async {
        guard let session = sessions[stream] else { return }
        switch await source.resize(pane: session.pane, cols: cols, rows: rows) {
        case .applied(let appliedCols, let appliedRows):
            sessions[stream]?.cols = appliedCols
            sessions[stream]?.rows = appliedRows
            await session.output.size(cols: appliedCols, rows: appliedRows)
        case .ignored(let note):
            stats.resizeIgnored += 1
            log("term stream: resize ignored: \(note)")
        }
    }

    /// The server needs a new screen snapshot. It arrives from the feed, in order with the bytes.
    public func snapshot(stream: String) async {
        guard let feed = sessions[stream]?.feed else { return }
        await feed.requestScreen()
    }

    /// The stream is not needed any more. The pump stops and the feed closes.
    public func close(stream: String) async {
        guard let session = sessions.removeValue(forKey: stream) else { return }
        session.watch?.cancel()
        session.task?.cancel()
        await session.feed.close()
        await session.task?.value
    }
}

extension TerminalStreamProvider: StreamProvider {
    public func open(_ request: ServerHub.StreamOpenRequest, sink: StreamSink) async -> ServerHub.StreamOpenResult {
        await openStream(request, output: sink)
    }
}

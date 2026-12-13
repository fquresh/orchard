import OrchCore

/// The decision of the authorizer for a new peer: who the peer is, and if it can use the daemon.
public struct Authorization: Sendable, Equatable {
    /// The peer as the daemon shows it in `welcome`.
    public var peer: PeerInfo
    /// `allow`, `deny` or `notReady`.
    public var verdict: ServerHub.Verdict

    /// Creates the value.
    public init(peer: PeerInfo, verdict: ServerHub.Verdict) {
        self.peer = peer
        self.verdict = verdict
    }
}

/// The path of one stream instance from its provider to the daemon server.
///
/// The server applies the calls of one sink in the order in which they return.
/// Call a sink from one task, and wait for each call, so the output and the snapshots keep their order.
public struct StreamSink: Sendable {
    /// The name of the stream instance.
    public let stream: String
    let server: DaemonServer

    /// Gives output bytes. The server keeps the newest bytes and never waits for a client.
    public func write(_ bytes: [UInt8]) async {
        await server.sink(stream, .output(bytes))
    }

    /// Gives a snapshot, after a request of the server.
    /// It must show the state after each byte that `write` got before this call, and no later byte.
    public func snapshot(_ bytes: [UInt8]) async {
        await server.sink(stream, .snapshot(bytes))
    }

    /// Says that the size in effect changed.
    public func size(cols: Int, rows: Int) async {
        await server.sink(stream, .size(cols: cols, rows: rows))
    }

    /// Ends the stream. The client gets the bytes that wait, then `stream.closed` with the code.
    public func end(_ code: StreamCloseCode = .closed) async {
        await server.sink(stream, .end(code))
    }
}

/// The part of the daemon that owns the streams: terminals and timelines.
///
/// The server calls the methods of one stream instance in order, one at a time. Two instances run independently.
public protocol StreamProvider: Sendable {
    /// Opens a stream instance. The provider keeps the sink and writes its output there.
    /// Output that the provider writes before this call returns is not lost.
    func open(_ request: ServerHub.StreamOpenRequest, sink: StreamSink) async -> ServerHub.StreamOpenResult

    /// Input bytes of the client, in order.
    func input(stream: String, bytes: [UInt8]) async

    /// The client asks for another size. The provider applies it and calls `sink.size` with the size in effect.
    func resize(stream: String, cols: Int, rows: Int) async

    /// The server needs a new snapshot of a stream with the snapshot kind `screen`. The provider calls `sink.snapshot`.
    func snapshot(stream: String) async

    /// The stream instance is not needed any more. No call for this instance follows.
    func close(stream: String) async
}

/// A provider for a daemon with no streams. It refuses each open.
public struct NoStreams: StreamProvider {
    /// Creates the provider.
    public init() {}

    public func open(_ request: ServerHub.StreamOpenRequest, sink: StreamSink) async -> ServerHub.StreamOpenResult {
        .refused(.error)
    }

    public func input(stream: String, bytes: [UInt8]) async {}
    public func resize(stream: String, cols: Int, rows: Int) async {}
    public func snapshot(stream: String) async {}
    public func close(stream: String) async {}
}

/// Runs one `ServerHub` over the links of its listeners, with the real clock.
///
/// It accepts links, serves up to 4 clients, runs commands through the handler and streams through the provider.
/// A slow client never blocks `publish`, a stream or another client. Each method is safe from each task.
public actor DaemonServer {
    /// The three parts that the daemon gives to the server.
    public struct Handlers: Sendable {
        /// Decides about each new peer, before its `hello`.
        public var authorize: @Sendable (LinkPeer) async -> Authorization
        /// Runs one command and returns its result. The server calls it at most one time for each command id.
        /// A call that takes longer than the action timeout (25 s) ends as `failed` with `timeout`; its late result is dropped.
        public var command: @Sendable (ServerHub.CommandRequest) async -> CommandReply
        /// Owns the streams.
        public var streams: any StreamProvider
        /// Gets each log line of the server.
        public var log: @Sendable (String) -> Void

        /// Creates the value.
        public init(
            authorize: @escaping @Sendable (LinkPeer) async -> Authorization = Handlers.unixSocketOnly,
            command: @escaping @Sendable (ServerHub.CommandRequest) async -> CommandReply,
            streams: any StreamProvider = NoStreams(),
            log: @escaping @Sendable (String) -> Void = { _ in }
        ) {
            self.authorize = authorize
            self.command = command
            self.streams = streams
            self.log = log
        }

        /// The authorizer: a peer on the unix socket is the user of the daemon. Each TCP peer is refused.
        public static let unixSocketOnly: @Sendable (LinkPeer) async -> Authorization = { peer in
            switch peer {
            case .unix:
                return Authorization(peer: .unix, verdict: .allow)
            case .tcp(let address, _):
                let peer = PeerInfo(node: "", via: .tailnet)
                return Authorization(peer: peer, verdict: .deny(node: "", msg: "the daemon accepts no TCP peer: \(address)"))
            }
        }

        /// An authorizer that allows each peer. Use it only in a test on loopback.
        public static let allowAll: @Sendable (LinkPeer) async -> Authorization = { peer in
            switch peer {
            case .unix: return Authorization(peer: .unix, verdict: .allow)
            case .tcp: return Authorization(peer: PeerInfo(node: "", via: .tailnet), verdict: .allow)
            }
        }
    }

    /// One call of a `StreamSink`.
    enum SinkCall: Sendable {
        case output([UInt8])
        case snapshot([UInt8])
        case size(cols: Int, rows: Int)
        case end(StreamCloseCode)

        var byteCount: Int {
            switch self {
            case .output(let bytes), .snapshot(let bytes): return bytes.count
            case .size, .end: return 0
            }
        }
    }

    /// One call for the provider of a stream instance.
    private enum ProviderCall: Sendable {
        case open(ServerHub.StreamOpenRequest)
        case input([UInt8])
        case resize(cols: Int, rows: Int)
        case snapshot
        case close
    }

    private struct Connection {
        let link: any Link
        /// Wakes the writer task of the connection. The end of this stream ends the writer.
        let wake: AsyncStream<Void>.Continuation
    }

    private struct StreamPump {
        let calls: AsyncStream<ProviderCall>.Continuation
        let task: Task<Void, Never>
        /// The input bytes that wait for the provider.
        var waitingInput = 0
        /// `true` until the provider answered `open`. The sink calls wait in `early`.
        var opening = true
        var early: [SinkCall] = []
        var earlyBytes = 0
    }

    private let handlers: Handlers
    private let clock = MonotonicClock()
    private let closeFlushMs: Int64
    /// The input bytes that can wait for the provider of one stream. Above it, the provider is too slow and the stream ends with `error`.
    /// It is 4 times the input that a correct client holds (`Limits.maxPendingInput`).
    private let maxWaitingInput: Int
    /// The bytes of sink calls that can wait while a stream opens. It is the size of the output ring: older output is dropped there too.
    private let maxEarlyBytes: Int
    /// The count of new peers that the authorizer checks at one time. More peers are closed at once.
    private let maxAuthorizations: Int
    private var hub: ServerHub
    private var connections: [ConnectionID: Connection] = [:]
    private var pumps: [String: StreamPump] = [:]
    private var listeners: [any LinkListener] = []
    private var acceptTasks: [Task<Void, Never>] = []
    private var closing: [Task<Void, Never>] = []
    private var authorizations = 0
    private var timer: (deadline: Instant, task: Task<Void, Never>)?
    private var isShutDown = false

    /// Creates a server with an empty store. It accepts no link before `serve`.
    public init(configuration: ServerHub.Configuration, handlers: Handlers) {
        self.handlers = handlers
        self.hub = ServerHub(configuration: configuration)
        self.closeFlushMs = configuration.timing.closeFlush
        self.maxWaitingInput = 4 * configuration.limits.maxPendingInput
        self.maxEarlyBytes = configuration.limits.streamRing
        self.maxAuthorizations = configuration.limits.maxPendingHandshakes
    }

    // MARK: - API of the daemon

    /// Accepts the links of a listener until `shutdown`. A daemon can serve several listeners: a unix socket and a TCP port.
    public func serve(_ listener: any LinkListener) {
        guard !isShutDown else {
            Task { await listener.close() }
            return
        }
        listeners.append(listener)
        let connections = listener.connections
        acceptTasks.append(
            Task {
                for await accepted in connections { self.accepted(accepted) }
            })
    }

    /// Applies a batch of changes as one transaction and sends it to each client. It never waits for a client.
    @discardableResult
    public func publish(_ changes: [Change]) -> AppliedBatch {
        let (batch, effects) = hub.publish(changes, now: clock.now)
        perform(effects)
        return batch
    }

    /// The entity store, now.
    public var store: EntityStore { hub.store }

    /// The count of clients after `welcome`.
    public var clientCount: Int { hub.clientCount }

    /// The count of stream instances, with the ones that wait for a resume.
    public var streamCount: Int { hub.streamCount }

    /// Ends each client with `bye`, closes each stream and each listener, and waits until each link is closed.
    public func shutdown(code: ByeCode = .shutdown) async {
        guard !isShutDown else { return }
        isShutDown = true
        for listener in listeners { await listener.close() }
        listeners = []
        for task in acceptTasks { await task.value }
        acceptTasks = []
        perform(hub.shutdown(code: code, now: clock.now))
        timer?.task.cancel()
        timer = nil
        // A stream that still opens has no sender in the hub, so the hub named no close for it.
        for name in pumps.keys.sorted() { endPump(name) }
        // Each link close and each provider close ends before the call returns.
        while let task = closing.first {
            await task.value
            closing.removeAll { $0 == task }
        }
    }

    // MARK: - Connections

    private func accepted(_ accepted: AcceptedLink) {
        guard !isShutDown, authorizations < maxAuthorizations else {
            closing.append(Task { await accepted.link.close() })
            return
        }
        authorizations += 1
        Task {
            let authorization = await self.handlers.authorize(accepted.peer)
            self.admit(accepted.link, authorization)
        }
    }

    private func admit(_ link: any Link, _ authorization: Authorization) {
        authorizations -= 1
        guard !isShutDown, let id = hub.accept(peer: authorization.peer, verdict: authorization.verdict, now: clock.now) else {
            closing.append(Task { await link.close() })
            return
        }
        let (wake, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        connections[id] = Connection(link: link, wake: continuation)
        // The reader ends when the link closes. The writer ends when `wake` ends.
        Task { await self.read(id, link: link) }
        Task { await self.write(id, link: link, wake: wake) }
        afterInput()
    }

    private func read(_ id: ConnectionID, link: any Link) async {
        while let bytes = await link.receive() {
            guard connections[id] != nil else { return }
            perform(hub.receive(bytes, from: id, now: clock.now))
        }
        connectionEnded(id)
    }

    /// Writes one frame at a time. The hub selects the next frame after the link took the frame before,
    /// so a control frame waits for one bulk frame at most, and a slow client holds only its own task.
    private func write(_ id: ConnectionID, link: any Link, wake: AsyncStream<Void>) async {
        for await _ in wake {
            while connections[id] != nil {
                let (bytes, effects) = hub.nextOutbound(id)
                perform(effects)
                guard let bytes else { break }
                do throws(LinkError) {
                    try await link.send(bytes)
                } catch {
                    connectionEnded(id)
                    return
                }
            }
        }
    }

    /// The transport of a connection ended, or it failed.
    private func connectionEnded(_ id: ConnectionID) {
        guard let connection = connections.removeValue(forKey: id) else { return }
        connection.wake.finish()
        track(LinkCloser.finish(connection.link, lastBytes: [], withinMs: closeFlushMs, clock: clock))
        perform(hub.connectionClosed(id, now: clock.now))
    }

    private func track(_ task: Task<Void, Never>) {
        closing.append(task)
        // The list holds only the closes that still run, so it stays small.
        Task {
            await task.value
            self.closing.removeAll { $0 == task }
        }
    }

    // MARK: - Effects of the hub

    private func perform(_ effects: [ServerHub.Effect]) {
        for effect in effects {
            switch effect {
            case .close(let id, let lastBytes):
                guard let connection = connections.removeValue(forKey: id) else { continue }
                connection.wake.finish()
                track(LinkCloser.finish(connection.link, lastBytes: lastBytes, withinMs: closeFlushMs, clock: clock))
            case .runCommand(let request):
                Task {
                    let reply = await self.handlers.command(request)
                    self.perform(self.hub.finishCommand(id: request.id, reply: reply, now: self.clock.now))
                }
            case .openStream(let request):
                startPump(request)
            case .streamInput(let stream, let bytes):
                giveInput(stream, bytes)
            case .resizeStream(let stream, let cols, let rows):
                pumps[stream]?.calls.yield(.resize(cols: cols, rows: rows))
            case .snapshotStream(let stream):
                pumps[stream]?.calls.yield(.snapshot)
            case .closeStream(let stream):
                endPump(stream)
            case .log(let text):
                handlers.log(text)
            }
        }
        afterInput()
    }

    /// After each input: wake each writer that has frames, and set the timer.
    private func afterInput() {
        for (id, connection) in connections where hub.hasOutbound(id) { connection.wake.yield() }
        armTimer()
    }

    // MARK: - Streams

    /// Starts the task that calls the provider for one stream instance, one call at a time.
    private func startPump(_ request: ServerHub.StreamOpenRequest) {
        let name = request.stream
        let (calls, continuation) = AsyncStream<ProviderCall>.makeStream()
        let provider = handlers.streams
        let sink = StreamSink(stream: name, server: self)
        let task = Task {
            for await call in calls {
                switch call {
                case .open(let request):
                    let result = await provider.open(request, sink: sink)
                    self.opened(name, result)
                case .input(let bytes):
                    await provider.input(stream: name, bytes: bytes)
                    self.inputTaken(name, count: bytes.count)
                case .resize(let cols, let rows):
                    await provider.resize(stream: name, cols: cols, rows: rows)
                case .snapshot:
                    await provider.snapshot(stream: name)
                case .close:
                    await provider.close(stream: name)
                }
            }
        }
        pumps[name] = StreamPump(calls: continuation, task: task)
        continuation.yield(.open(request))
    }

    /// Ends the provider calls of one stream instance. The last call is `close`.
    private func endPump(_ name: String, tellProvider: Bool = true) {
        guard let pump = pumps.removeValue(forKey: name) else { return }
        if tellProvider { pump.calls.yield(.close) }
        pump.calls.finish()
        track(pump.task)
    }

    private func opened(_ name: String, _ result: ServerHub.StreamOpenResult) {
        let early = pumps[name]?.early ?? []
        pumps[name]?.opening = false
        pumps[name]?.early = []
        pumps[name]?.earlyBytes = 0
        var effects = hub.streamOpenResult(stream: name, result: result, now: clock.now)
        if case .refused = result {
            // The provider holds nothing for a stream that it refused.
            endPump(name, tellProvider: false)
        } else {
            for call in early { effects.append(contentsOf: apply(call, to: name)) }
        }
        perform(effects)
    }

    private func giveInput(_ name: String, _ bytes: [UInt8]) {
        guard var pump = pumps[name] else { return }
        guard pump.waitingInput + bytes.count <= maxWaitingInput else {
            handlers.log("stream \(name): \(pump.waitingInput) input bytes wait for the provider; the stream ends")
            endPump(name)
            perform(hub.streamEnded(stream: name, code: .error, now: clock.now))
            return
        }
        pump.waitingInput += bytes.count
        pumps[name] = pump
        pump.calls.yield(.input(bytes))
    }

    private func inputTaken(_ name: String, count: Int) {
        pumps[name]?.waitingInput -= count
    }

    /// One call of a sink arrives.
    func sink(_ name: String, _ call: SinkCall) {
        guard var pump = pumps[name] else { return }
        if pump.opening {
            pump.early.append(call)
            pump.earlyBytes += call.byteCount
            // The same rule as the output ring: the oldest bytes go first.
            while pump.earlyBytes > maxEarlyBytes, let index = pump.early.firstIndex(where: { $0.byteCount > 0 }) {
                pump.earlyBytes -= pump.early[index].byteCount
                pump.early.remove(at: index)
            }
            pumps[name] = pump
            return
        }
        perform(apply(call, to: name))
    }

    private func apply(_ call: SinkCall, to name: String) -> [ServerHub.Effect] {
        switch call {
        case .output(let bytes):
            return hub.streamOutput(stream: name, bytes: bytes)
        case .snapshot(let bytes):
            return hub.streamSnapshot(stream: name, bytes: bytes)
        case .size(let cols, let rows):
            return hub.streamSize(stream: name, cols: cols, rows: rows, now: clock.now)
        case .end(let code):
            endPump(name)
            return hub.streamEnded(stream: name, code: code, now: clock.now)
        }
    }

    // MARK: - Timer

    private func armTimer() {
        guard !isShutDown, let next = hub.nextDeadline else { return }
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
        perform(hub.tick(now: clock.now))
    }
}

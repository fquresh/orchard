/// The daemon side of orch protocol 1 as one state machine: the entity store, the command ledger, the stream
/// instances, and one `ServerSession` for each connection.
///
/// It does no I/O and reads no clock. The owner gives each input with the time `now` and gets a list of effects.
/// The owner pulls outbound bytes for each connection with `nextOutbound`, one frame at a time.
///
/// Guarantees:
/// - A change of the store never waits for a client. Each client has a bounded queue; a client that reads too slowly
///   gets `bye` with `slow_consumer` and resumes with its cursor on the next link.
/// - A command handler runs at most one time for one command `id` in one epoch.
/// - A command handler gets only the actions of `Configuration.actions`, and at most `Limits.maxRunningCommands`
///   commands run at one time, `Limits.maxRunningCommandsPerClient` of them for one client.
/// - Output of a stream never waits for a client. A slow client gets a new snapshot.
/// - Bytes of a peer never stop the daemon.
public struct ServerHub: Sendable {
    /// The fixed values of one daemon run.
    public struct Configuration: Sendable, Equatable {
        /// The daemon for `welcome`. `epoch` is one new UUID for each daemon start.
        public var daemon: DaemonInfo
        /// The feature flags that the daemon supports.
        public var features: [String]
        /// The size limits.
        public var limits: Limits
        /// The time values.
        public var timing: Timing
        /// The action names that reach the command handler. Each other name gets `rejected` / `unknown_action`.
        public var actions: Set<String>

        /// Creates a configuration.
        public init(
            daemon: DaemonInfo, features: [String] = OrchProtocol.Feature.all, limits: Limits = .standard,
            timing: Timing = .standard, actions: Set<String> = CommandAction.all
        ) {
            self.daemon = daemon
            self.features = features
            self.limits = limits
            self.timing = timing
            self.actions = actions
        }
    }

    /// The decision of the authorizer for a new peer.
    public enum Verdict: Sendable, Equatable {
        /// The peer can connect.
        case allow
        /// The peer gets `reject` with `forbidden`. `node` is the identity of the peer for its own diagnosis.
        case deny(node: String, msg: String)
        /// The daemon starts. The peer gets `reject` with `not_ready`.
        case notReady(msg: String)
    }

    /// A command that the handler must run now. The owner reports the end with `finishCommand`.
    public struct CommandRequest: Sendable, Equatable {
        /// The `id` of the command.
        public var id: String
        /// The client that sent it.
        public var client: ClientInfo
        /// Who the daemon thinks the client is.
        public var peer: PeerInfo
        /// The entity that the command changes, or `nil`.
        public var target: EntityKey?
        /// The name of the action.
        public var action: String
        /// The arguments of the action. They come from a peer: check them.
        public var args: JSONValue
    }

    /// A stream that the provider must open. The owner reports the result with `streamOpenResult`.
    public struct StreamOpenRequest: Sendable, Equatable {
        /// The name of the stream instance. Each later call for this stream uses it.
        public var stream: String
        /// The kind of the stream.
        public var kind: StreamKind
        /// The entity that the stream shows.
        public var target: EntityKey
        /// The width that the client asks for.
        public var cols: Int
        /// The height that the client asks for.
        public var rows: Int
        /// `readWrite` when the client can send input.
        public var mode: StreamMode
        /// The client that opens it.
        public var client: ClientInfo
        /// Who the daemon thinks the client is.
        public var peer: PeerInfo
    }

    /// The answer of the provider to a `StreamOpenRequest`.
    public enum StreamOpenResult: Sendable, Equatable {
        /// The stream is open, with the size in effect and the snapshot kind that the provider can give.
        case opened(cols: Int, rows: Int, snapshot: SnapshotKind)
        /// The provider refused. The client gets `stream.closed` with the code.
        case refused(StreamCloseCode)
    }

    /// What the owner must do after an input.
    public enum Effect: Sendable, Equatable {
        /// Write `lastBytes`, then close the connection. The hub does not know the connection any more.
        case close(ConnectionID, lastBytes: [UInt8])
        /// Run a command.
        case runCommand(CommandRequest)
        /// Open a stream at the provider.
        case openStream(StreamOpenRequest)
        /// Write input bytes of the client to the stream.
        case streamInput(stream: String, bytes: [UInt8])
        /// The client asks for another size. The provider decides, and reports the size in effect with `streamSize`.
        case resizeStream(stream: String, cols: Int, rows: Int)
        /// Give a snapshot of the current screen with `streamSnapshot`.
        case snapshotStream(stream: String)
        /// Close the stream at the provider. The hub does not know the stream any more.
        case closeStream(stream: String)
        /// A text for the log of the daemon.
        case log(String)
    }

    private struct Client: Sendable {
        var session: ServerSession
        var peer: PeerInfo
        var verdict: Verdict
        /// The client of `hello`, after `welcome`.
        var info: ClientInfo?
        /// The owner of the commands and the streams of the client: its peer and its `client.instance`. Set at `welcome`.
        var owner: String?
        var features: [String] = []
        var sids: [UInt32: String] = [:]
        var lastSid: UInt32 = 0
    }

    private enum Attachment: Sendable, Equatable {
        /// The provider did not answer yet.
        case opening(ConnectionID, sid: UInt32, window: Int)
        /// A client reads the stream.
        case attached(ConnectionID, sid: UInt32)
        /// The client is gone. The instance stays for a resume.
        case lingering(until: Instant)

        var isLingering: Bool {
            if case .lingering = self { return true }
            return false
        }
    }

    private struct Instance: Sendable {
        /// The owner (peer and `client.instance`) of the client that opened the stream. Only this owner can resume it.
        let owner: String
        let kind: StreamKind
        let target: EntityKey
        var mode: StreamMode
        var cols: Int
        var rows: Int
        var attachment: Attachment
        var sender: StreamSender?
        /// The count of input bytes of the current attach.
        var inputOffset: UInt64 = 0
        /// The provider ended the stream. `stream.closed` goes out after the last byte.
        var ending: StreamCloseCode?
    }

    private let config: Configuration
    private var ledger: CommandLedger
    private var clients: [ConnectionID: Client] = [:]
    private var streams: [String: Instance] = [:]
    private var nextConnection: UInt64 = 1
    private var nextStream: UInt64 = 1
    private var isShutDown = false

    /// The entity store. Change it only with `publish`.
    public private(set) var store: EntityStore

    /// Creates the hub of one daemon run, with an empty store of the epoch `configuration.daemon.epoch`.
    public init(configuration: Configuration) {
        self.config = configuration
        self.store = EntityStore(epoch: configuration.daemon.epoch, limits: configuration.limits)
        self.ledger = CommandLedger(limits: configuration.limits, timing: configuration.timing, actions: configuration.actions)
    }

    // MARK: - State for the owner

    /// The count of clients after `welcome`.
    public var clientCount: Int { clients.values.reduce(0) { $0 + ($1.info == nil ? 0 : 1) } }

    /// The count of connections with no `welcome` yet.
    public var pendingHandshakeCount: Int { clients.count - clientCount }

    /// The count of stream instances, with the ones that wait for a resume.
    public var streamCount: Int { streams.count }

    /// The count of commands that run now.
    public var runningCommandCount: Int { ledger.runningCount }

    /// `true` when `nextOutbound` can have bytes for the connection.
    public func hasOutbound(_ id: ConnectionID) -> Bool {
        clients[id]?.session.hasOutbound ?? false
    }

    /// The byte count of the control frames that wait for a connection, without the frames of its sync.
    public func queuedControlBytes(_ id: ConnectionID) -> Int {
        clients[id]?.session.queuedControlBytes ?? 0
    }

    /// The earliest time at which `tick` has work, or `nil`.
    public var nextDeadline: Instant? {
        var next = ledger.nextDeadline
        func note(_ time: Instant?) {
            if let time { next = min(next ?? time, time) }
        }
        for client in clients.values { note(client.session.deadline) }
        for instance in streams.values {
            if case .lingering(let until) = instance.attachment { note(until) }
        }
        return next
    }

    // MARK: - Connections

    /// Registers a connection that the listener accepted and the authorizer checked.
    ///
    /// Returns `nil` when too many connections wait for their handshake, or after `shutdown`. The owner then closes the socket.
    /// A denied peer waits in its own pool (`Limits.maxDeniedHandshakes`) with the short `Timing.deniedHandshakeTimeout`,
    /// so denied peers never take the handshake slot of an allowed peer.
    public mutating func accept(peer: PeerInfo, verdict: Verdict = .allow, now: Instant) -> ConnectionID? {
        guard !isShutDown else { return nil }
        let denied = Self.isDenied(verdict)
        var timing = config.timing
        if denied {
            guard deniedHandshakeCount < config.limits.maxDeniedHandshakes else { return nil }
            timing.handshakeTimeout = min(timing.handshakeTimeout, timing.deniedHandshakeTimeout)
        } else {
            guard pendingHandshakeCount - deniedHandshakeCount < config.limits.maxPendingHandshakes else { return nil }
        }
        let id = ConnectionID(rawValue: nextConnection)
        nextConnection += 1
        let session = ServerSession(limits: config.limits, timing: timing, now: now)
        clients[id] = Client(session: session, peer: peer, verdict: verdict)
        return id
    }

    /// The count of connections of denied peers. A denied peer never gets `welcome`, so each one waits for its handshake.
    private var deniedHandshakeCount: Int { clients.values.reduce(0) { $0 + (Self.isDenied($1.verdict) ? 1 : 0) } }

    /// The owner key of a client: its peer and its `client.instance`. The ledger routes results by it, and a stream
    /// resumes only for it. The node has a length prefix, so two different pairs never give the same key.
    private static func owner(instance: String, peer: PeerInfo) -> String {
        "\(peer.via.wireValue) \(peer.node.utf8.count):\(peer.node) \(instance)"
    }

    private static func isDenied(_ verdict: Verdict) -> Bool {
        if case .deny = verdict { return true }
        return false
    }

    /// Handles bytes of a connection. They can end at any place.
    public mutating func receive(_ bytes: [UInt8], from id: ConnectionID, now: Instant) -> [Effect] {
        var effects: [Effect] = []
        var input = bytes
        var again = true
        while again, clients[id] != nil {
            again = false
            let events = clients[id]?.session.receive(input, now: now) ?? []
            input = []
            for event in events {
                guard clients[id] != nil else { break }
                // After `welcome`, the session reads the frames that waited behind `hello`.
                if handle(event, from: id, now: now, into: &effects) { again = true }
            }
        }
        checkQueue(id, now: now, into: &effects)
        return effects
    }

    /// The transport of a connection closed. The streams of the client stay for a resume.
    public mutating func connectionClosed(_ id: ConnectionID, now: Instant) -> [Effect] {
        var effects: [Effect] = []
        guard var client = clients.removeValue(forKey: id) else { return effects }
        _ = client.session.close(final: nil)
        detachStreams(of: client, now: now, into: &effects)
        return effects
    }

    /// Returns the next bytes for the socket of a connection, or `nil`, and the effects of the step.
    /// Control frames go first. The owner calls it again when the socket took the bytes before.
    public mutating func nextOutbound(_ id: ConnectionID) -> (bytes: [UInt8]?, effects: [Effect]) {
        // The client leaves the table for the call, so the closure can change the streams.
        guard var client = clients.removeValue(forKey: id) else { return (nil, []) }
        let sids = client.sids
        var finished: [(sid: UInt32, name: String, code: StreamCloseCode)] = []
        var effects: [Effect] = []
        let bytes = client.session.nextOutbound { sid in
            guard let name = sids[sid], let frame = self.streams[name]?.sender?.nextFrame(sid: sid) else { return nil }
            if let code = self.streams[name]?.ending {
                if self.streams[name]?.sender?.hasNothingMore ?? true { finished.append((sid, name, code)) }
            } else if self.streams[name]?.sender?.takeSnapshotRequest() == true {
                effects.append(.snapshotStream(stream: name))
            }
            return frame.encoded()
        }
        // The provider ended the stream before, and its last byte is on its way now.
        for item in finished {
            streams[item.name] = nil
            client.sids[item.sid] = nil
            client.session.removeStream(item.sid)
            client.session.send(.streamClosed(StreamClosed(sid: item.sid, code: item.code)))
        }
        clients[id] = client
        return (bytes, effects)
    }

    /// Ends each connection with `bye` and closes each stream. The hub accepts no connection after it.
    public mutating func shutdown(code: ByeCode = .shutdown, now: Instant) -> [Effect] {
        var effects: [Effect] = []
        isShutDown = true
        for id in clients.keys.sorted() {
            let open = clients[id]?.info != nil
            close(id, final: open ? .bye(Bye(code: code)) : nil, now: now, into: &effects)
        }
        for name in streams.keys.sorted() { effects.append(.closeStream(stream: name)) }
        streams = [:]
        return effects
    }

    /// Handles each timer that is at or before `now`. The owner calls it at `nextDeadline`.
    public mutating func tick(now: Instant) -> [Effect] {
        var effects: [Effect] = []
        for id in clients.keys.sorted() {
            guard let client = clients[id], client.session.isExpired(now: now) else { continue }
            if client.info != nil {
                effects.append(.log("\(id): no frame for the dead time"))
                close(id, final: .bye(Bye(code: .heartbeatTimeout)), now: now, into: &effects)
            } else {
                effects.append(.log("\(id): no hello in the handshake time"))
                close(id, final: nil, now: now, into: &effects)
            }
        }
        for routed in ledger.expire(now: now) { route(routed, now: now, into: &effects) }
        for name in streams.keys.sorted() {
            if case .lingering(let until)? = streams[name]?.attachment, now >= until {
                streams[name] = nil
                effects.append(.closeStream(stream: name))
            }
        }
        return effects
    }

    // MARK: - Entities

    /// Applies a batch of changes as one transaction and sends it to each client. Each client applies it as one transaction.
    /// It never waits for a client.
    public mutating func publish(_ changes: [Change], now: Instant) -> (batch: AppliedBatch, effects: [Effect]) {
        let batch = store.apply(changes)
        var effects: [Effect] = []
        for key in batch.oversized { effects.append(.log("the entity \(key) is larger than one control frame and was not stored")) }
        guard !batch.ops.isEmpty else { return (batch, effects) }
        let frames = deltaFrames(batch.ops)
        for id in clients.keys.sorted() where clients[id]?.info != nil {
            for frame in frames { clients[id]?.session.sendEncoded(frame) }
            checkQueue(id, now: now, into: &effects)
        }
        return (batch, effects)
    }

    // MARK: - Commands

    /// Reports the end of a command of `runCommand`. The result goes to the current connection of the client that sent it.
    /// A second call for one `id`, and a call after the action timeout, change nothing.
    public mutating func finishCommand(id: String, reply: CommandReply, now: Instant) -> [Effect] {
        var effects: [Effect] = []
        if let routed = ledger.finish(id: id, reply: reply, head: store.head, now: now) {
            route(routed, now: now, into: &effects)
        }
        return effects
    }

    // MARK: - Streams (inputs of the provider)

    /// The answer of the provider to `openStream`.
    public mutating func streamOpenResult(stream name: String, result: StreamOpenResult, now: Instant) -> [Effect] {
        var effects: [Effect] = []
        guard let instance = streams[name], case .opening(let id, let sid, let window) = instance.attachment else {
            // The client left while the provider opened the stream.
            if case .opened = result, streams[name] == nil { effects.append(.closeStream(stream: name)) }
            return effects
        }
        switch result {
        case .refused(let code):
            streams[name] = nil
            clients[id]?.sids[sid] = nil
            clients[id]?.session.send(.streamClosed(StreamClosed(sid: sid, code: code)))
        case .opened(let cols, let rows, let snapshot):
            streams[name]?.sender = StreamSender(window: window, snapshotKind: snapshot, limits: config.limits)
            streams[name]?.cols = cols
            streams[name]?.rows = rows
            streams[name]?.attachment = .attached(id, sid: sid)
            clients[id]?.session.send(
                .streamOpened(
                    StreamOpened(
                        sid: sid, stream: name, resumed: false, offset: 0, cols: cols, rows: rows, snapshot: snapshot)))
            clients[id]?.session.markStreamReady(sid)
            requestSnapshot(name, into: &effects)
        }
        checkQueue(id, now: now, into: &effects)
        return effects
    }

    /// Output bytes of a stream. The hub keeps the newest bytes, also when no client reads.
    public mutating func streamOutput(stream name: String, bytes: [UInt8]) -> [Effect] {
        var effects: [Effect] = []
        guard streams[name]?.sender != nil, streams[name]?.ending == nil else { return effects }
        streams[name]?.sender?.append(bytes)
        if case .attached(let id, let sid)? = streams[name]?.attachment { clients[id]?.session.markStreamReady(sid) }
        requestSnapshot(name, into: &effects)
        return effects
    }

    /// A snapshot of the stream. It shows the state after each byte that `streamOutput` got before this call.
    public mutating func streamSnapshot(stream name: String, bytes: [UInt8]) -> [Effect] {
        guard streams[name]?.sender != nil, streams[name]?.ending == nil else { return [] }
        streams[name]?.sender?.setSnapshot(bytes)
        if case .attached(let id, let sid)? = streams[name]?.attachment { clients[id]?.session.markStreamReady(sid) }
        return []
    }

    /// The size in effect of a stream changed.
    public mutating func streamSize(stream name: String, cols: Int, rows: Int, now: Instant) -> [Effect] {
        var effects: [Effect] = []
        guard streams[name] != nil else { return effects }
        streams[name]?.cols = cols
        streams[name]?.rows = rows
        if case .attached(let id, let sid)? = streams[name]?.attachment {
            clients[id]?.session.send(.streamSize(StreamDimensions(sid: sid, cols: cols, rows: rows)))
            checkQueue(id, now: now, into: &effects)
        }
        return effects
    }

    /// The provider ended a stream. The client gets the bytes that wait, then `stream.closed` with the code.
    public mutating func streamEnded(stream name: String, code: StreamCloseCode, now: Instant) -> [Effect] {
        var effects: [Effect] = []
        guard let instance = streams[name] else { return effects }
        switch instance.attachment {
        case .lingering:
            streams[name] = nil
        case .opening(let id, let sid, _):
            finishStream(name, on: id, sid: sid, code: code)
            checkQueue(id, now: now, into: &effects)
        case .attached(let id, let sid):
            // A stream that waits for a snapshot of the provider has nothing more to send: the provider is gone.
            if instance.sender?.hasNothingMore ?? true {
                finishStream(name, on: id, sid: sid, code: code)
                checkQueue(id, now: now, into: &effects)
            } else {
                streams[name]?.ending = code
            }
        }
        return effects
    }

    // MARK: - Internals: connections

    private mutating func close(_ id: ConnectionID, final: ControlMessage?, now: Instant, into effects: inout [Effect]) {
        guard var client = clients.removeValue(forKey: id) else { return }
        effects.append(.close(id, lastBytes: client.session.close(final: final)))
        detachStreams(of: client, now: now, into: &effects)
    }

    /// A client that reads too slowly loses its connection. Its next link resumes with the cursor.
    private mutating func checkQueue(_ id: ConnectionID, now: Instant, into effects: inout [Effect]) {
        guard let client = clients[id], client.session.isOverLimit else { return }
        effects.append(.log("\(id): \(client.session.queuedControlBytes) control bytes wait; the client reads too slowly"))
        close(id, final: .bye(Bye(code: .slowConsumer)), now: now, into: &effects)
    }

    private mutating func sendError(_ id: ConnectionID, _ code: ErrorCode, _ text: String, sid: UInt32? = nil) {
        let ref: JSONValue? = sid.map { ["sid": .int(Int64($0))] }
        clients[id]?.session.send(.error(ErrorMessage(code: code, msg: text, ref: ref)))
    }

    /// Returns `true` when the session got `welcome` and must read again.
    private mutating func handle(_ event: ServerSession.Event, from id: ConnectionID, now: Instant, into effects: inout [Effect])
        -> Bool
    {
        switch event {
        case .hello(let hello):
            return handleHello(hello, from: id, now: now, into: &effects)
        case .control(let message):
            handleControl(message, from: id, now: now, into: &effects)
        case .input(let frame):
            handleInput(frame, from: id, now: now, into: &effects)
        case .unknownType(let type):
            effects.append(.log("\(id): ignored a control message with the unknown type '\(PeerText.log(type))'"))
        case .violation(let text):
            effects.append(.log("\(id): protocol error: \(text)"))
            close(id, final: .bye(Bye(code: .protocolError, msg: text)), now: now, into: &effects)
        case .notOrch:
            effects.append(.log("\(id): the peer sent a wrong preface"))
            close(id, final: nil, now: now, into: &effects)
        }
        return false
    }

    private mutating func handleHello(_ hello: Hello, from id: ConnectionID, now: Instant, into effects: inout [Effect]) -> Bool {
        guard let client = clients[id] else { return false }
        switch client.verdict {
        case .deny(let node, let msg):
            close(id, final: .reject(Reject(code: .forbidden, msg: msg, node: node)), now: now, into: &effects)
            return false
        case .notReady(let msg):
            close(id, final: .reject(Reject(code: .notReady, msg: msg)), now: now, into: &effects)
            return false
        case .allow:
            break
        }
        // welcome.proto = min(client.max, daemon.max). It must be at least both min values.
        let proto = min(hello.proto.max, OrchProtocol.version)
        guard hello.proto.min <= hello.proto.max, proto >= hello.proto.min, proto >= OrchProtocol.minVersion else {
            let text = "this daemon speaks the protocols \(OrchProtocol.minVersion) to \(OrchProtocol.version)"
            close(id, final: .reject(Reject(code: .version, msg: text, proto: .current)), now: now, into: &effects)
            return false
        }
        let instance = hello.client.instance
        guard !instance.isEmpty, instance.utf8.count <= CommandLedger.maxIDLength else {
            let text = "client.instance must have 1 to \(CommandLedger.maxIDLength) bytes"
            close(id, final: .bye(Bye(code: .protocolError, msg: text)), now: now, into: &effects)
            return false
        }
        // A new connection of the same peer with the same client instance replaces the old one at once:
        // it is the same client after a link loss that the daemon did not see yet.
        // Another peer cannot claim the instance of a live client. It gets no result and no stream of that client.
        if let old = clients.first(where: { $0.key != id && $0.value.info?.instance == instance }) {
            guard old.value.peer == client.peer else {
                effects.append(.log("\(id): rejected; \(old.key) of another peer uses the same client instance"))
                let text = "the client instance is in use by another peer"
                close(id, final: .reject(Reject(code: .forbidden, msg: text)), now: now, into: &effects)
                return false
            }
            effects.append(.log("\(old.key): replaced by \(id) of the same client instance"))
            close(old.key, final: .bye(Bye(code: .replaced)), now: now, into: &effects)
        }
        guard clientCount < config.limits.maxClients else {
            let text = "the daemon already has \(config.limits.maxClients) clients"
            close(id, final: .reject(Reject(code: .busy, msg: text)), now: now, into: &effects)
            return false
        }
        var features: [String] = []
        for feature in hello.features where config.features.contains(feature) && !features.contains(feature) {
            features.append(feature)
        }
        let welcome = Welcome(
            proto: proto, features: features, daemon: config.daemon, peer: client.peer,
            limits: WelcomeLimits(limits: config.limits, timing: config.timing))
        let plan = store.plan(resume: hello.resume, deltaSupported: features.contains(OrchProtocol.Feature.syncDelta))
        clients[id]?.info = hello.client
        clients[id]?.owner = Self.owner(instance: instance, peer: client.peer)
        clients[id]?.features = features
        clients[id]?.session.welcome(welcome, sync: plan.messages(maxItemsPayload: config.limits.maxSyncItems))
        return true
    }

    private mutating func handleControl(
        _ message: ControlMessage, from id: ConnectionID, now: Instant, into effects: inout [Effect]
    ) {
        guard let client = clients[id] else { return }
        switch message {
        case .ping(let n):
            clients[id]?.session.send(.pong(n: n, head: store.head))
        case .cmd(let cmd):
            guard let info = client.info, let owner = client.owner else { return }
            switch ledger.receive(cmd, from: owner, store: store, now: now) {
            case .reply(let messages):
                for message in messages { clients[id]?.session.send(message) }
            case .run(let ack):
                clients[id]?.session.send(ack)
                effects.append(
                    .runCommand(
                        CommandRequest(
                            id: cmd.id, client: info, peer: client.peer, target: cmd.target, action: cmd.action, args: cmd.args)))
            }
        case .streamOpen(let open):
            handleStreamOpen(open, from: id, now: now, into: &effects)
        case .streamCredit(let credit):
            guard let name = client.sids[credit.sid], streams[name]?.sender != nil else {
                sendError(id, .unknownStream, "stream.credit for an unknown stream", sid: credit.sid)
                return
            }
            if credit.bytes <= 0 || streams[name]?.sender?.grant(credit.bytes) != true {
                sendError(id, .limit, "stream.credit above the window", sid: credit.sid)
            }
            clients[id]?.session.markStreamReady(credit.sid)
            requestSnapshot(name, into: &effects)
        case .streamResize(let size):
            guard let name = client.sids[size.sid], streams[name]?.sender != nil else {
                sendError(id, .unknownStream, "stream.resize for an unknown stream", sid: size.sid)
                return
            }
            effects.append(.resizeStream(stream: name, cols: size.cols, rows: size.rows))
        case .streamClose(let sid):
            guard let name = client.sids[sid], let instance = streams[name] else {
                sendError(id, .unknownStream, "stream.close for an unknown stream", sid: sid)
                return
            }
            // A stream that the provider still opens gets its close when the answer arrives.
            if instance.sender != nil, instance.ending == nil { effects.append(.closeStream(stream: name)) }
            finishStream(name, on: id, sid: sid, code: .closed)
        case .bye(let bye):
            effects.append(.log("\(id): the client closed with '\(PeerText.log(bye.code.wireValue))'"))
            close(id, final: nil, now: now, into: &effects)
        default:
            // The session gives only the messages above.
            break
        }
    }

    private mutating func route(_ routed: CommandLedger.Routed, now: Instant, into effects: inout [Effect]) {
        guard let id = clients.first(where: { $0.value.owner == routed.instance })?.key else { return }
        clients[id]?.session.send(.cmdResult(routed.result))
        checkQueue(id, now: now, into: &effects)
    }

    /// Encodes a batch as one `delta` frame.
    ///
    /// A batch above the control limit goes out as a sync of the mode `delta`: `sync.begin`, `sync.items`, `sync.end`.
    /// The client applies it at `sync.end`, so the batch stays one transaction.
    private func deltaFrames(_ ops: [Op]) -> [[UInt8]] {
        let whole = ControlMessage.delta(ops).encodedFrame()
        guard whole.count - OrchProtocol.frameHeaderSize > config.limits.maxControl, let first = ops.first, let last = ops.last
        else { return [whole] }
        let plan = SyncPlan(mode: .delta, epoch: store.epoch, from: first.seq - 1, head: last.seq, ops: ops, eventsLost: false)
        return plan.messages(maxItemsPayload: config.limits.maxSyncItems).map { $0.encodedFrame() }
    }

    // MARK: - Internals: streams

    private func supports(_ kind: StreamKind, features: [String]) -> Bool {
        switch kind {
        case .term: return features.contains(OrchProtocol.Feature.streamTerm)
        case .timeline: return features.contains(OrchProtocol.Feature.streamTimeline)
        case .unrecognized: return false
        }
    }

    private mutating func handleStreamOpen(_ open: StreamOpen, from id: ConnectionID, now: Instant, into effects: inout [Effect]) {
        guard let client = clients[id], let info = client.info, let owner = client.owner else { return }
        // A sid must be above each earlier sid of the connection, so the hub needs no table of closed streams.
        guard open.sid > client.lastSid else {
            sendError(id, .badMessage, "stream.open with a sid that is not above each earlier sid", sid: open.sid)
            return
        }
        clients[id]?.lastSid = open.sid
        func refuse(_ code: StreamCloseCode) {
            clients[id]?.session.send(.streamClosed(StreamClosed(sid: open.sid, code: code)))
        }
        guard supports(open.kind, features: client.features) else { return refuse(.error) }
        guard client.sids.count < config.limits.maxStreams else { return refuse(.limit) }
        // The lower bound keeps the drop rule alive: the client grants after it took half a window.
        guard open.window >= 2 * config.limits.maxChunk, open.window <= config.limits.window else { return refuse(.limit) }
        let mode: StreamMode = open.mode == .readWrite ? .readWrite : .readOnly

        if let resume = open.resume, client.features.contains(OrchProtocol.Feature.streamResume),
            let instance = streams[resume.stream], instance.owner == owner, instance.kind == open.kind,
            instance.target == open.target, instance.sender != nil, case .lingering = instance.attachment
        {
            let name = resume.stream
            let resumed = streams[name]?.sender?.resume(at: resume.offset, window: open.window) ?? false
            if !resumed { streams[name]?.sender?.restart(window: open.window) }
            streams[name]?.attachment = .attached(id, sid: open.sid)
            streams[name]?.mode = mode
            streams[name]?.inputOffset = 0
            clients[id]?.sids[open.sid] = name
            let offset = streams[name]?.sender?.sendOffset ?? 0
            let snapshot = streams[name]?.sender?.snapshotKind ?? .none
            clients[id]?.session.send(
                .streamOpened(
                    StreamOpened(
                        sid: open.sid, stream: name, resumed: resumed, offset: offset, cols: instance.cols,
                        rows: instance.rows, snapshot: snapshot)))
            clients[id]?.session.markStreamReady(open.sid)
            if open.cols != instance.cols || open.rows != instance.rows {
                effects.append(.resizeStream(stream: name, cols: open.cols, rows: open.rows))
            }
            requestSnapshot(name, into: &effects)
            return
        }

        // One client holds `maxStreams` instances at most. An instance that waits for a resume gives its place.
        while streams.values.reduce(0, { $0 + ($1.owner == owner ? 1 : 0) }) >= config.limits.maxStreams {
            guard evictLingering(owner: owner, into: &effects) else { return refuse(.limit) }
        }
        let name = "s-\(config.daemon.epoch.prefix(8))-\(nextStream)"
        nextStream += 1
        streams[name] = Instance(
            owner: owner, kind: open.kind, target: open.target, mode: mode, cols: open.cols, rows: open.rows,
            attachment: .opening(id, sid: open.sid, window: open.window))
        clients[id]?.sids[open.sid] = name
        effects.append(
            .openStream(
                StreamOpenRequest(
                    stream: name, kind: open.kind, target: open.target, cols: open.cols, rows: open.rows, mode: mode,
                    client: info, peer: client.peer)))
    }

    private mutating func handleInput(_ frame: StreamFrame, from id: ConnectionID, now: Instant, into effects: inout [Effect]) {
        let sid = frame.header.sid
        guard let name = clients[id]?.sids[sid], let instance = streams[name], instance.sender != nil else {
            sendError(id, .unknownStream, "input for an unknown stream", sid: sid)
            return
        }
        // The daemon drops input for a stream with the mode `ro`, and for a stream that ended.
        guard instance.mode == .readWrite, instance.ending == nil else { return }
        guard frame.header.offset == instance.inputOffset else {
            // Input bytes are missing or came two times. The stream cannot continue.
            effects.append(.log("\(id): input offset \(frame.header.offset), expected \(instance.inputOffset)"))
            effects.append(.closeStream(stream: name))
            finishStream(name, on: id, sid: sid, code: .error)
            return
        }
        guard !frame.bytes.isEmpty else { return }
        streams[name]?.inputOffset += UInt64(frame.bytes.count)
        effects.append(.streamInput(stream: name, bytes: frame.bytes))
    }

    /// Removes a stream and tells the client.
    private mutating func finishStream(_ name: String, on id: ConnectionID, sid: UInt32, code: StreamCloseCode) {
        streams[name] = nil
        clients[id]?.sids[sid] = nil
        clients[id]?.session.removeStream(sid)
        clients[id]?.session.send(.streamClosed(StreamClosed(sid: sid, code: code)))
    }

    private mutating func requestSnapshot(_ name: String, into effects: inout [Effect]) {
        guard case .attached? = streams[name]?.attachment, streams[name]?.ending == nil else { return }
        if streams[name]?.sender?.takeSnapshotRequest() == true { effects.append(.snapshotStream(stream: name)) }
    }

    /// The streams of a client that left stay for a resume. A stream that still opens is dropped.
    private mutating func detachStreams(of client: Client, now: Instant, into effects: inout [Effect]) {
        for name in client.sids.values.sorted() {
            guard let instance = streams[name] else { continue }
            switch instance.attachment {
            case .opening:
                // `streamOpenResult` closes it at the provider when the answer arrives.
                streams[name] = nil
            case .attached:
                if instance.ending != nil {
                    streams[name] = nil
                } else {
                    streams[name]?.attachment = .lingering(until: now + config.timing.streamLinger)
                }
            case .lingering:
                break
            }
        }
        // The count of instances that wait has a bound, also when clients come and go fast.
        let cap = config.limits.maxClients * config.limits.maxStreams
        while streams.values.reduce(0, { $0 + ($1.attachment.isLingering ? 1 : 0) }) > cap {
            guard evictLingering(owner: nil, into: &effects) else { break }
        }
    }

    /// Closes the instance that waits for a resume and ends first. Returns `false` when none waits.
    private mutating func evictLingering(owner: String?, into effects: inout [Effect]) -> Bool {
        var oldest: (name: String, until: Instant)?
        for (name, instance) in streams {
            guard case .lingering(let until) = instance.attachment, owner == nil || instance.owner == owner else { continue }
            if let current = oldest, (current.until, current.name) <= (until, name) { continue }
            oldest = (name, until)
        }
        guard let oldest else { return false }
        streams[oldest.name] = nil
        effects.append(.closeStream(stream: oldest.name))
        return true
    }
}

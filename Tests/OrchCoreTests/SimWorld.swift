import OrchCore
import Testing

/// The byte of a fake terminal at an absolute offset. A view can check each byte that it gets.
func terminalByte(at offset: UInt64) -> UInt8 {
    UInt8(truncatingIfNeeded: (offset &* 31) &+ (offset >> 8) &+ 7)
}

/// The output of a fake terminal from `offset`, `count` bytes.
func terminalBytes(from offset: UInt64, count: Int) -> [UInt8] {
    (0..<UInt64(count)).map { terminalByte(at: offset + $0) }
}

/// One hub, some client sessions, simulated wires between them and a virtual clock.
///
/// Nothing here sleeps or reads a real clock. `run` moves the time to the next timer or the next arrival.
final class SimWorld {
    enum ServerMode {
        /// The daemon accepts connections.
        case up
        /// No daemon listens: each dial is refused.
        case down
        /// The dial gets no answer.
        case silent
        /// The dial fails for another reason than "no daemon listens", for example no route.
        case unreachable
    }

    /// What a view of a client did with one stream.
    struct View {
        var events: [StreamEvent] = []
        var resets = 0
        var snapshots = 0
        var inSnapshot = false
        var snapshotText: [UInt8] = []
        /// The offset of the next output byte, after the first complete snapshot.
        var position: UInt64?
        var bytesSeen = 0
        var unconsumed = 0
        var contentFaults = 0
        var closed: StreamCloseCode?
        var info: StreamInfo?
    }

    struct ClientPort {
        var session: ClientSession
        var statuses: [LinkStatus] = []
        var updates: [ReplicaUpdate] = []
        var outcomes: [CommandOutcome] = []
        var views: [StreamHandle: View] = [:]
        var logs: [String] = []
        var connects = 0
        /// A slow client: it does not read its socket.
        var paused = false
        /// A half-open link: no byte moves in any direction, and no close arrives.
        var frozen = false
        /// The view takes each output byte at once.
        var autoConsume = true
        var verdict: ServerHub.Verdict = .allow
        var state: LinkState { session.status.state }
    }

    private struct Pipe {
        let client: Int
        let link: UInt64
        var conn: ConnectionID?
        var up: SimWire
        var down: SimWire
        var clientGone = false
        var serverGone = false
    }

    struct FakeTerminal {
        var total: UInt64 = 0
        var input: [UInt8] = []
        var cols = 0
        var rows = 0
        var snapshotsAsked = 0
    }

    var now = Instant.zero
    var hub: ServerHub
    var clients: [ClientPort] = []
    var serverMode = ServerMode.up
    var random: SeededRandom
    let seed: UInt64
    let limits: Limits
    let timing: Timing
    /// The fault plans of a new link: client to daemon, daemon to client.
    var plans: (inout SeededRandom) -> (up: FaultPlan, down: FaultPlan) = { _ in (.none, .none) }
    /// The socket buffer of one direction. A writer stops above it.
    var wireCapacity = 65_536

    // The daemon side.
    var commandRuns: [String: Int] = [:]
    var runningCommands: [String] = []
    /// The reply of the handler, or `nil` to leave the command running.
    var commandPolicy: (ServerHub.CommandRequest) -> CommandReply? = { _ in .ok }
    var openPolicy: (ServerHub.StreamOpenRequest) -> ServerHub.StreamOpenResult? = { .opened(cols: $0.cols, rows: $0.rows, snapshot: .screen) }
    var terminals: [String: FakeTerminal] = [:]
    var pendingOpens: [ServerHub.StreamOpenRequest] = []
    var closedStreams: [String] = []
    var hubLogs: [String] = []
    var hubCloses: [ConnectionID] = []
    /// The entities of the store at each cursor, for the check "the replica equals the store at its cursor".
    var history: [SyncCursor: [Entity]] = [:]
    var checkHistory = true
    var epochCounter = 1

    private var pipes: [Pipe] = []

    init(seed: UInt64 = 1, clients count: Int = 1, limits: Limits = .standard, timing: Timing = .standard) {
        self.seed = seed
        self.limits = limits
        self.timing = timing
        self.random = SeededRandom(seed: seed)
        self.hub = ServerHub(configuration: SimWorld.hubConfiguration(epoch: "epoch-1", limits: limits, timing: timing))
        for index in 0..<count { addClient(instance: "app-\(index)") }
        history[SyncCursor(epoch: hub.store.epoch, seq: 0)] = []
    }

    static func hubConfiguration(epoch: String, limits: Limits, timing: Timing) -> ServerHub.Configuration {
        ServerHub.Configuration(
            daemon: DaemonInfo(version: "0.1.0", machineID: "machine-1", epoch: epoch, os: "macOS", startedMs: 1_765_400_000_000),
            limits: limits, timing: timing)
    }

    @discardableResult
    func addClient(instance: String, features: [String] = OrchProtocol.Feature.all) -> Int {
        let config = ClientSession.Configuration(
            client: ClientInfo(name: "test-app", version: "0.1.0", instance: instance), features: features,
            limits: limits, timing: timing, seed: random.next())
        clients.append(ClientPort(session: ClientSession(configuration: config, now: now)))
        return clients.count - 1
    }

    // MARK: - Actions of a test

    func start(_ index: Int = 0) {
        handle(clients[index].session.start(now: now), client: index)
    }

    func startAll() {
        for index in clients.indices { start(index) }
    }

    func trigger(_ trigger: DialTrigger, _ index: Int = 0) {
        handle(clients[index].session.trigger(trigger, now: now), client: index)
    }

    func willSleep(_ index: Int = 0) {
        handle(clients[index].session.willSleep(now: now), client: index)
    }

    func setPeerOnline(_ online: Bool, _ index: Int = 0) {
        handle(clients[index].session.setPeerOnline(online, now: now), client: index)
    }

    /// The daemon ends with `bye`.
    func shutdownServer(code: ByeCode = .shutdown) {
        handle(hub.shutdown(code: code, now: now))
    }

    /// The last status with the state `backoff`.
    func lastBackoff(_ index: Int = 0) -> LinkStatus? {
        clients[index].statuses.last { $0.state == .backoff }
    }

    func stop(_ index: Int = 0) {
        handle(clients[index].session.stop(now: now), client: index)
    }

    @discardableResult
    func publish(_ changes: [Change]) -> AppliedBatch {
        let result = hub.publish(changes, now: now)
        history[SyncCursor(epoch: hub.store.epoch, seq: hub.store.head)] = hub.store.allEntities
        handle(result.effects)
        return result.batch
    }

    @discardableResult
    func submit(_ command: Command, id: String, _ index: Int = 0) -> ClientSession.SubmitResult {
        clients[index].session.submit(command, id: id, now: now)
    }

    func finishCommand(_ id: String, reply: CommandReply = .ok) {
        runningCommands.removeAll { $0 == id }
        handle(hub.finishCommand(id: id, reply: reply, now: now))
    }

    @discardableResult
    func openStream(_ request: StreamRequest, _ index: Int = 0) -> StreamHandle {
        let result = clients[index].session.openStream(request, now: now)
        clients[index].views[result.handle] = View()
        handle(result.effects, client: index)
        return result.handle
    }

    /// The fake terminal writes `count` more bytes.
    func emit(_ name: String, count: Int) {
        guard var terminal = terminals[name] else { return }
        let bytes = terminalBytes(from: terminal.total, count: count)
        terminal.total += UInt64(count)
        terminals[name] = terminal
        handle(hub.streamOutput(stream: name, bytes: bytes))
    }

    /// The name of the stream instance that a view reads now.
    func streamName(_ handle: StreamHandle, _ index: Int = 0) -> String? {
        clients[index].views[handle]?.info?.stream
    }

    /// The fake terminal of a view writes `count` more bytes.
    func emit(to handle: StreamHandle, count: Int, _ index: Int = 0) {
        if let name = streamName(handle, index) { emit(name, count: count) }
    }

    /// The provider ends a stream.
    func endStream(_ name: String, code: StreamCloseCode = .closed) {
        terminals[name] = nil
        handle(hub.streamEnded(stream: name, code: code, now: now))
    }

    @discardableResult
    func sendInput(_ handle: StreamHandle, _ bytes: [UInt8], _ index: Int = 0) -> Bool {
        clients[index].session.sendInput(handle, bytes: bytes)
    }

    /// The view takes each byte that waited.
    func consumeAll(_ index: Int = 0) {
        for handle in clients[index].views.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            consume(handle, clients[index].views[handle]?.unconsumed ?? 0, index)
        }
    }

    /// The view takes bytes that waited.
    func consume(_ handle: StreamHandle, _ count: Int, _ index: Int = 0) {
        let taken = min(count, clients[index].views[handle]?.unconsumed ?? 0)
        clients[index].views[handle]?.unconsumed -= taken
        clients[index].session.streamConsumed(handle, bytes: taken)
    }

    /// The daemon process ends and a new one starts, with a new epoch and an empty store.
    func restartServer() {
        for index in pipes.indices where !pipes[index].serverGone {
            pipes[index].serverGone = true
            pipes[index].down.close(now: now)
        }
        epochCounter += 1
        hub = ServerHub(configuration: SimWorld.hubConfiguration(epoch: "epoch-\(epochCounter)", limits: limits, timing: timing))
        history[SyncCursor(epoch: hub.store.epoch, seq: 0)] = []
        runningCommands = []
        terminals = [:]
        pendingOpens = []
    }

    /// The transport of the current link of a client fails at once, on both sides.
    func cutLink(_ index: Int = 0) {
        for pipe in pipes.indices where pipes[pipe].client == index {
            pipes[pipe].up.close(now: now)
            pipes[pipe].down.close(now: now)
        }
    }

    func answerOpen(_ result: ServerHub.StreamOpenResult) {
        guard !pendingOpens.isEmpty else { return }
        let request = pendingOpens.removeFirst()
        answer(request, result)
    }

    // MARK: - Time

    /// Does each step that is possible at the current time.
    func settle() {
        var rounds = 0
        while step() {
            rounds += 1
            if rounds > 200_000 {
                Issue.record("seed \(seed): the world does not settle at \(now)")
                return
            }
        }
    }

    /// Moves the time forward by `milliseconds`, and stops at each timer and each arrival on the way.
    func run(for milliseconds: Int64) {
        let end = now + milliseconds
        settle()
        while let next = nextTime(), next <= end {
            now = next
            settle()
        }
        now = end
        settle()
    }

    /// Moves the time forward until `condition` holds. Returns `false` when `limit` ms passed first.
    @discardableResult
    func run(until condition: () -> Bool, limit: Int64 = 600_000) -> Bool {
        let end = now + limit
        settle()
        while !condition() {
            guard let next = nextTime(), next <= end else { return false }
            now = next
            settle()
        }
        return true
    }

    /// The earliest timer or arrival after the current time.
    private func nextTime() -> Instant? {
        var next: Instant?
        func note(_ time: Instant?) {
            if let time, time > now { next = min(next ?? time, time) }
        }
        for client in clients { note(client.session.nextDeadline) }
        note(hub.nextDeadline)
        for pipe in pipes where !clients[pipe.client].frozen {
            note(pipe.up.nextEventAt)
            if !clients[pipe.client].paused { note(pipe.down.nextEventAt) }
        }
        return next
    }

    private func step() -> Bool {
        var progress = false
        var index = 0
        while index < pipes.count {
            if pumpPipe(index) { progress = true }
            index += 1
        }
        pipes.removeAll { $0.clientGone && $0.serverGone }
        for client in clients.indices {
            if let deadline = clients[client].session.nextDeadline, deadline <= now {
                handle(clients[client].session.tick(now: now), client: client)
                progress = true
            }
        }
        if let deadline = hub.nextDeadline, deadline <= now {
            handle(hub.tick(now: now))
            progress = true
        }
        return progress
    }

    private func pumpPipe(_ index: Int) -> Bool {
        var progress = false
        let client = pipes[index].client
        let link = pipes[index].link
        if clients[client].frozen { return false }
        // The client writes while its socket buffer has room.
        while !pipes[index].clientGone, pipes[index].up.isOpen, pipes[index].up.inFlightBytes < wireCapacity,
            let bytes = clients[client].session.nextOutbound(link: link, now: now)
        {
            pipes[index].up.write(bytes, now: now)
            progress = true
        }
        // The daemon writes while its socket buffer has room.
        while !pipes[index].serverGone, let conn = pipes[index].conn, pipes[index].down.isOpen,
            pipes[index].down.inFlightBytes < wireCapacity
        {
            let out = hub.nextOutbound(conn)
            handle(out.effects)
            guard let bytes = out.bytes else { break }
            pipes[index].down.write(bytes, now: now)
            progress = true
        }
        // The daemon reads.
        while let event = pipes[index].up.read(now: now) {
            progress = true
            switch event {
            case .bytes(let bytes):
                if !pipes[index].serverGone, let conn = pipes[index].conn { handle(hub.receive(bytes, from: conn, now: now)) }
            case .closed:
                if !pipes[index].serverGone, let conn = pipes[index].conn { handle(hub.connectionClosed(conn, now: now)) }
                pipes[index].serverGone = true
                pipes[index].down.close(now: now)
            }
        }
        // The client reads, when it is not a slow one.
        while !clients[client].paused, let event = pipes[index].down.read(now: now) {
            progress = true
            switch event {
            case .bytes(let bytes):
                if !pipes[index].clientGone { handle(clients[client].session.receive(bytes, link: link, now: now), client: client) }
            case .closed:
                if !pipes[index].clientGone { handle(clients[client].session.linkClosed(link: link, now: now), client: client) }
                pipes[index].clientGone = true
                pipes[index].up.close(now: now)
            }
        }
        return progress
    }

    // MARK: - Effects

    private func handle(_ effects: [ClientSession.Effect], client index: Int) {
        // One read can hold several frames. The replica is then at the cursor of the last update of the call.
        let lastUpdate = effects.lastIndex { effect in
            if case .replica = effect { return true }
            return false
        }
        for (position, effect) in effects.enumerated() {
            switch effect {
            case .connect(let link):
                clients[index].connects += 1
                connect(client: index, link: link)
            case .closeLink(let link, let lastBytes):
                guard let pipe = pipes.firstIndex(where: { $0.client == index && $0.link == link }) else { continue }
                pipes[pipe].up.write(lastBytes, now: now)
                pipes[pipe].up.close(now: now)
                pipes[pipe].clientGone = true
            case .status(let status):
                clients[index].statuses.append(status)
            case .replica(let update):
                clients[index].updates.append(update)
                if checkHistory {
                    let expected = history[update.cursor]
                    if expected == nil {
                        Issue.record("seed \(seed): client \(index) at \(update.cursor): the store never had that cursor")
                    } else if position == lastUpdate, expected != clients[index].session.replica.allEntities {
                        Issue.record("seed \(seed): client \(index) at \(update.cursor): the replica differs from the store at that cursor")
                    }
                }
            case .commandOutcome(let outcome):
                clients[index].outcomes.append(outcome)
            case .stream(let handle, let event):
                view(event, handle: handle, client: index)
            case .log(let text):
                clients[index].logs.append(text)
            }
        }
    }

    private func connect(client index: Int, link: UInt64) {
        switch serverMode {
        case .silent:
            return
        case .down:
            handle(clients[index].session.connectFailed(link: link, refused: true, now: now), client: index)
        case .unreachable:
            handle(clients[index].session.connectFailed(link: link, refused: false, now: now), client: index)
        case .up:
            guard let conn = hub.accept(peer: .unix, verdict: clients[index].verdict, now: now) else {
                handle(clients[index].session.connectFailed(link: link, refused: false, now: now), client: index)
                return
            }
            let pair = plans(&random)
            pipes.append(Pipe(client: index, link: link, conn: conn, up: SimWire(plan: pair.up), down: SimWire(plan: pair.down)))
            handle(clients[index].session.connected(link: link, now: now), client: index)
        }
    }

    private func view(_ event: StreamEvent, handle: StreamHandle, client index: Int) {
        var view = clients[index].views[handle] ?? View()
        view.events.append(event)
        switch event {
        case .opened(let info):
            view.info = info
        case .reset:
            view.resets += 1
            view.inSnapshot = true
            view.snapshotText = []
            view.position = nil
        case .output(let bytes):
            view.bytesSeen += bytes.count
            if view.inSnapshot {
                view.snapshotText.append(contentsOf: bytes)
            } else if var position = view.position {
                for byte in bytes {
                    if byte != terminalByte(at: position) { view.contentFaults += 1 }
                    position += 1
                }
                view.position = position
            }
            if clients[index].autoConsume {
                clients[index].session.streamConsumed(handle, bytes: bytes.count)
            } else {
                view.unconsumed += bytes.count
            }
        case .snapshotComplete:
            view.inSnapshot = false
            view.snapshots += 1
            // The fake snapshot is the text "SNAP@<offset>;" and some filler.
            let text = String(decoding: view.snapshotText, as: UTF8.self)
            if let start = text.range(of: "SNAP@"), let end = text.range(of: ";") {
                view.position = UInt64(text[start.upperBound..<end.lowerBound])
            }
        case .size, .interrupted:
            break
        case .closed(let code):
            view.closed = code
        }
        clients[index].views[handle] = view
    }

    private func handle(_ effects: [ServerHub.Effect]) {
        for effect in effects {
            switch effect {
            case .close(let conn, let lastBytes):
                hubCloses.append(conn)
                guard let pipe = pipes.firstIndex(where: { $0.conn == conn }) else { continue }
                pipes[pipe].down.write(lastBytes, now: now)
                pipes[pipe].down.close(now: now)
                pipes[pipe].serverGone = true
            case .runCommand(let request):
                commandRuns[request.id, default: 0] += 1
                if let reply = commandPolicy(request) {
                    handle(hub.finishCommand(id: request.id, reply: reply, now: now))
                } else {
                    runningCommands.append(request.id)
                }
            case .openStream(let request):
                if let result = openPolicy(request) {
                    answer(request, result)
                } else {
                    pendingOpens.append(request)
                }
            case .streamInput(let name, let bytes):
                terminals[name]?.input.append(contentsOf: bytes)
            case .resizeStream(let name, let cols, let rows):
                terminals[name]?.cols = cols
                terminals[name]?.rows = rows
                handle(hub.streamSize(stream: name, cols: cols, rows: rows, now: now))
            case .snapshotStream(let name):
                guard var terminal = terminals[name] else { continue }
                terminal.snapshotsAsked += 1
                terminals[name] = terminal
                handle(hub.streamSnapshot(stream: name, bytes: snapshotBytes(offset: terminal.total)))
            case .closeStream(let name):
                terminals[name] = nil
                closedStreams.append(name)
            case .log(let text):
                hubLogs.append(text)
            }
        }
    }

    private func answer(_ request: ServerHub.StreamOpenRequest, _ result: ServerHub.StreamOpenResult) {
        if case .opened(let cols, let rows, _) = result {
            terminals[request.stream] = FakeTerminal(cols: cols, rows: rows)
        }
        handle(hub.streamOpenResult(stream: request.stream, result: result, now: now))
    }

    /// The snapshot of the fake terminal: its offset as text, and filler up to 300 bytes.
    func snapshotBytes(offset: UInt64) -> [UInt8] {
        var bytes = Array("SNAP@\(offset);".utf8)
        bytes.append(contentsOf: [UInt8](repeating: 0x2E, count: 300 - bytes.count))
        return bytes
    }

    // MARK: - Checks

    /// The control bytes that wait in the hub for the current connection of a client.
    func hubQueue(_ index: Int) -> Int {
        pipes.last { $0.client == index && !$0.serverGone }?.conn.map { hub.queuedControlBytes($0) } ?? 0
    }

    /// `true` when the replica of a client equals the store and its cursor is at the head.
    func isCurrent(_ index: Int = 0) -> Bool {
        let replica = clients[index].session.replica
        return replica.cursor == SyncCursor(epoch: hub.store.epoch, seq: hub.store.head)
            && replica.allEntities == hub.store.allEntities
    }
}

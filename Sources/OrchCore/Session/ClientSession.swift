/// The client side of orch protocol 1 as one state machine.
///
/// It composes the frame codec, the link states with their timers, the replica, the command tracker and the streams.
/// It does no I/O, reads no clock and makes no random number of its own: the owner gives each input with the time `now`,
/// and gets a list of effects. The owner pulls outbound bytes with `nextOutbound`, one frame at a time.
///
/// Guarantees:
/// - The replica equals the store of the daemon at the cursor, or the session closes the link and takes a snapshot.
/// - Each command that `submit` accepted gets one final `commandOutcome`, also when the link never returns.
/// - Input for a stream never goes out again after a link loss.
/// - The memory has a bound for each input of the daemon.
public struct ClientSession: Sendable {
    /// The fixed values of one session.
    public struct Configuration: Sendable, Equatable {
        /// Who the client is. `instance` is one new UUID for each start of the app process.
        public var client: ClientInfo
        /// The feature flags that the client supports.
        public var features: [String]
        /// The size limits.
        public var limits: Limits
        /// The time values.
        public var timing: Timing
        /// The seed of the jitter of the backoff.
        public var seed: UInt64

        /// Creates a configuration.
        public init(
            client: ClientInfo, features: [String] = OrchProtocol.Feature.all, limits: Limits = .standard,
            timing: Timing = .standard, seed: UInt64
        ) {
            self.client = client
            self.features = features
            self.limits = limits
            self.timing = timing
            self.seed = seed
        }
    }

    /// What the owner must do after an input.
    public enum Effect: Sendable, Equatable {
        /// Open a transport. Report the result with `connected` or `connectFailed` and the same `link` number.
        case connect(link: UInt64)
        /// Write `lastBytes`, then close the transport. The session does not use this link again.
        case closeLink(link: UInt64, lastBytes: [UInt8])
        /// The link status changed.
        case status(LinkStatus)
        /// The replica changed. `ClientSession.replica` already holds the new state.
        case replica(ReplicaUpdate)
        /// A command reached its final state.
        case commandOutcome(CommandOutcome)
        /// An event of one stream.
        case stream(StreamHandle, StreamEvent)
        /// A text for the log of the app.
        case log(String)
    }

    /// The answer of `submit`.
    public enum SubmitResult: Sendable, Equatable {
        /// The command is on its way. A `commandOutcome` follows.
        case accepted
        /// The link is not in the state `live`. The command does not exist.
        case notLive
        /// Too many commands wait for their result. The command does not exist.
        case full
        /// The `id` is not usable, or the command is larger than one control frame. The command does not exist.
        case invalid(String)
    }

    private struct ClientStream: Sendable {
        var request: StreamRequest
        /// The `sid` of the current attach, from `stream.open` to the end of the attach.
        var sid: UInt32?
        /// The receiver of the current attach, from `stream.opened`.
        var receiver: StreamReceiver?
        var window = 0
        var sentCols = 0
        var sentRows = 0
        /// The name of the instance at the daemon, for a resume.
        var name: String?
        var resumeOffset: UInt64?
        var askedResume: UInt64?
        /// The byte totals, for the bytes that the view did not take at the end of an attach.
        var received: UInt64 = 0
        var consumed: UInt64 = 0
        var input: [UInt8] = []
        var inputSent: UInt64 = 0
        var lastInputAt: Instant?
        var faults = 0
    }

    private enum Next { case backoff, disabled, suspended }

    private let config: Configuration
    private var random: SeededRandom
    private var tracker: CommandTracker
    private var decoder = FrameDecoder()
    private var scheduler = SendScheduler()
    private var linkCounter: UInt64 = 0
    private var link: UInt64?
    private var greetingSent = false
    /// The end of the connect timeout, the handshake timeout or the backoff.
    private var deadline: Instant?
    private var welcome: Welcome?
    private var pingMs: Int64
    private var deadMs: Int64
    private var maxChunkOut: Int
    private var nextPingAt: Instant?
    private var pingCounter: UInt64 = 0
    private var lastPing: (n: UInt64, at: Instant)?
    private var suspectDeadline: Instant?
    private var liveSince: Instant?
    private var refusedSince: Instant?
    private var lastTriggeredDial: Instant?
    private var peerOnline = true
    private var streams: [StreamHandle: ClientStream] = [:]
    private var sidToHandle: [UInt32: StreamHandle] = [:]
    private var nextSid: UInt32 = 1
    private var nextHandle: UInt64 = 1
    private var loggedTypes: Set<String> = []
    /// The UTF-8 bytes of the names in `loggedTypes`.
    private var loggedTypeBytes = 0

    /// The copy of the entities of the daemon. It keeps its content while the link is down.
    public private(set) var replica = Replica()
    /// The link status.
    public private(set) var status: LinkStatus

    /// Creates a session in the state `disabled`. Call `start` to dial.
    public init(configuration: Configuration, now: Instant) {
        self.config = configuration
        self.random = SeededRandom(seed: configuration.seed)
        self.tracker = CommandTracker(limits: configuration.limits, timing: configuration.timing)
        self.status = LinkStatus(state: .disabled, since: now)
        self.pingMs = configuration.timing.pingInterval
        self.deadMs = configuration.timing.deadAfter
        self.maxChunkOut = configuration.limits.maxChunk
    }

    // MARK: - Link inputs

    /// Enables the link: the first dial starts at once.
    public mutating func start(now: Instant) -> [Effect] {
        guard status.state == .disabled else { return [] }
        var effects: [Effect] = []
        status.attempt = 0
        dial(now: now, into: &effects)
        return effects
    }

    /// Disables the link. The replica and the stream list stay.
    public mutating func stop(now: Instant) -> [Effect] {
        guard status.state != .disabled else { return [] }
        var effects: [Effect] = []
        endLink(.stopped, bye: nil, next: .disabled, now: now, into: &effects)
        return effects
    }

    /// The transport of `connect(link:)` is ready. The session sends the preface and `hello`.
    public mutating func connected(link id: UInt64, now: Instant) -> [Effect] {
        guard id == link, status.state == .connecting else { return [] }
        var effects: [Effect] = []
        refusedSince = nil
        decoder = FrameDecoder(
            expectPreface: true, maxControlPayload: config.limits.maxControlBeforeWelcome, maxStreamPayload: 0)
        scheduler = SendScheduler()
        greetingSent = false
        var greeting = OrchProtocol.preface
        let hello = Hello(proto: .current, features: config.features, client: config.client, resume: replica.cursor)
        greeting.append(contentsOf: ControlMessage.hello(hello).encodedFrame())
        scheduler.enqueueControl(greeting, counted: false)
        deadline = now + config.timing.handshakeTimeout
        enter(.handshaking, now: now, into: &effects)
        return effects
    }

    /// The dial of `connect(link:)` failed.
    /// - Parameter refused: `true` when no daemon listens: connection refused, or no socket file.
    public mutating func connectFailed(link id: UInt64, refused: Bool, now: Instant) -> [Effect] {
        guard id == link, status.state == .connecting else { return [] }
        var effects: [Effect] = []
        if refused {
            refusedSince = refusedSince ?? now
        } else {
            refusedSince = nil
        }
        endLink(.connectFailed(refused: refused), bye: nil, next: .backoff, linkOpen: false, now: now, into: &effects)
        return effects
    }

    /// The transport closed, or it failed.
    public mutating func linkClosed(link id: UInt64, now: Instant) -> [Effect] {
        guard id == link else { return [] }
        var effects: [Effect] = []
        let reason: LinkEndReason = status.state == .connecting ? .connectFailed(refused: false) : .closedByPeer
        if status.state == .connecting { refusedSince = nil }
        endLink(reason, bye: nil, next: .backoff, linkOpen: false, now: now, into: &effects)
        return effects
    }

    /// Bytes arrived on the transport. They can end at any place.
    public mutating func receive(_ bytes: [UInt8], link id: UInt64, now: Instant) -> [Effect] {
        guard id == link, isConnected else { return [] }
        var effects: [Effect] = []
        decoder.append(bytes)
        while link == id {
            let frame: Frame
            do {
                guard let next = try decoder.next() else { break }
                frame = next
            } catch {
                let text = error == .badPreface ? "the peer is not an orch daemon" : "frame error: \(error)"
                protocolFailure(text, dropCursor: false, now: now, into: &effects)
                break
            }
            noteFrame(now: now, into: &effects)
            switch frame.kind {
            case .control: handleControl(frame.payload, now: now, into: &effects)
            case .stream: handleStreamFrame(frame.payload, now: now, into: &effects)
            }
        }
        return effects
    }

    /// Handles each timer that is at or before `now`. The owner calls it at `nextDeadline`.
    public mutating func tick(now: Instant) -> [Effect] {
        var effects: [Effect] = []
        switch status.state {
        case .connecting:
            if let deadline, now >= deadline {
                refusedSince = nil
                endLink(.connectTimeout, bye: nil, next: .backoff, now: now, into: &effects)
            }
        case .handshaking:
            if let deadline, now >= deadline {
                endLink(.handshakeTimeout, bye: nil, next: .backoff, now: now, into: &effects)
            }
        case .syncing, .live, .stale:
            let last = status.lastFrameAt ?? status.since
            if now - last >= deadMs {
                endLink(.heartbeatTimeout, bye: .heartbeatTimeout, next: .backoff, now: now, into: &effects)
            } else if let suspectDeadline, now >= suspectDeadline {
                endLink(.suspectTimeout, bye: .heartbeatTimeout, next: .backoff, now: now, into: &effects)
            } else {
                if status.state == .live, now - last >= staleAfter { enter(.stale, now: now, into: &effects) }
                if let nextPingAt, now >= nextPingAt { sendPing(now: now) }
            }
        case .backoff:
            if let deadline, now >= deadline { dial(now: now, into: &effects) }
        case .disabled, .suspended:
            break
        }
        apply(tracker.tick(now: now), now: now, into: &effects)
        return effects
    }

    /// The earliest time at which `tick` has work, or `nil` when no timer runs.
    public var nextDeadline: Instant? {
        var next = tracker.nextDeadline
        func note(_ time: Instant?) {
            if let time { next = min(next ?? time, time) }
        }
        switch status.state {
        case .connecting, .handshaking, .backoff:
            note(deadline)
        case .syncing, .live, .stale:
            let last = status.lastFrameAt ?? status.since
            note(last + deadMs)
            if status.state == .live { note(last + staleAfter) }
            note(nextPingAt)
            note(suspectDeadline)
        case .disabled, .suspended:
            break
        }
        return next
    }

    /// An outside event that makes a dial useful now.
    ///
    /// In `backoff` it dials at once and sets the attempt counter to 0. One triggered dial runs in each debounce time.
    /// In `suspended`, `wake` and `userRetry` dial at once. On an open link, `wake` starts a suspect check.
    public mutating func trigger(_ trigger: DialTrigger, now: Instant) -> [Effect] {
        var effects: [Effect] = []
        switch status.state {
        case .backoff:
            status.attempt = 0
            if let last = lastTriggeredDial, now - last < config.timing.triggerDebounce {
                // The trigger is not lost: the dial runs when the debounce time ends.
                let allowed = last + config.timing.triggerDebounce
                if let current = deadline, allowed < current {
                    deadline = allowed
                    status.nextDialAt = allowed
                    // The moved dial is the triggered dial of the next debounce time.
                    lastTriggeredDial = allowed
                }
                effects.append(.status(status))
            } else {
                lastTriggeredDial = now
                dial(now: now, into: &effects)
            }
        case .suspended:
            if trigger == .wake || trigger == .userRetry {
                status.attempt = 0
                lastTriggeredDial = now
                dial(now: now, into: &effects)
            }
        case .connecting, .handshaking:
            status.attempt = 0
        case .syncing, .live, .stale:
            if trigger == .wake { startSuspectCheck(now: now) }
        case .disabled:
            break
        }
        return effects
    }

    /// The machine of the app goes to sleep: the session sends `bye` with `sleep`, closes and stops each link timer.
    /// `trigger(.wake)` starts the next dial.
    public mutating func willSleep(now: Instant) -> [Effect] {
        guard status.state != .disabled, status.state != .suspended else { return [] }
        var effects: [Effect] = []
        endLink(.sleep, bye: .sleep, next: .suspended, now: now, into: &effects)
        return effects
    }

    /// Says if the peer is online, from the discovery of the app. An offline peer gets the slow dial cadence.
    /// A change to online is a dial trigger.
    public mutating func setPeerOnline(_ online: Bool, now: Instant) -> [Effect] {
        let was = peerOnline
        peerOnline = online
        return online && !was ? trigger(.peerOnline, now: now) : []
    }

    // MARK: - Outbound

    /// `true` when `nextOutbound` can have bytes for the current link.
    public var hasOutbound: Bool { link != nil && isConnected && scheduler.hasWork }

    /// Returns the next bytes for the transport of `link`, or `nil`. Control frames go first.
    /// The owner calls it again when the transport took the bytes before.
    public mutating func nextOutbound(link id: UInt64, now: Instant) -> [UInt8]? {
        guard id == link, isConnected else { return nil }
        // The scheduler leaves `self` for the call, so the closure can change the streams.
        var active = scheduler
        scheduler = SendScheduler()
        let bytes = active.next { sid in self.inputFrame(sid: sid, now: now) }
        scheduler = active
        if bytes != nil { greetingSent = true }
        return bytes
    }

    // MARK: - Commands

    /// Creates a command. It is possible only in the state `live`.
    /// - Parameter id: a new UUID for this user action. The owner makes it from the system random source.
    public mutating func submit(_ command: Command, id: String, now: Instant) -> SubmitResult {
        guard status.state == .live, let welcome else { return .notLive }
        guard tracker.hasRoom else { return .full }
        guard !id.isEmpty, id.utf8.count <= CommandLedger.maxIDLength else { return .invalid("the id must have 1 to 128 bytes") }
        guard !tracker.isTracking(id: id) else { return .invalid("the id is in use") }
        let probe = Cmd(
            id: id, epoch: welcome.daemon.epoch, ageMs: 0, target: command.target, action: command.action,
            args: .object(command.args), pre: command.pre)
        guard ControlMessage.cmd(probe).payload().count <= welcome.limits.maxControl else {
            return .invalid("the command is larger than one control frame")
        }
        let cmd = tracker.submit(command, id: id, epoch: welcome.daemon.epoch, now: now)
        send(.cmd(cmd))
        return .accepted
    }

    /// The count of commands with no final state.
    public var pendingCommandCount: Int { tracker.pendingCount }

    // MARK: - Streams

    /// The count of streams that the session holds.
    public var streamCount: Int { streams.count }

    /// Registers a stream. The session opens it when the link is `live`, and again after each link loss.
    /// The events of the stream arrive as `Effect.stream` with the handle.
    /// Above the stream limit, the only event is `closed` with `limit`.
    public mutating func openStream(_ request: StreamRequest, now: Instant) -> (handle: StreamHandle, effects: [Effect]) {
        let handle = StreamHandle(rawValue: nextHandle)
        nextHandle += 1
        guard streams.count < config.limits.maxStreams else {
            return (handle, [.stream(handle, .closed(.limit))])
        }
        streams[handle] = ClientStream(request: request)
        if status.state == .live || status.state == .stale { sendOpen(handle) }
        return (handle, [])
    }

    /// Says that the view took `bytes` bytes of `output` events. The session grants credit from it.
    public mutating func streamConsumed(_ handle: StreamHandle, bytes: Int) {
        guard var stream = streams[handle], bytes > 0 else { return }
        stream.consumed = min(stream.received, stream.consumed + UInt64(bytes))
        if var receiver = stream.receiver, let sid = stream.sid {
            let grant = receiver.consumed(bytes)
            stream.receiver = receiver
            if let grant, isOpen { send(.streamCredit(StreamCredit(sid: sid, bytes: grant))) }
        }
        streams[handle] = stream
    }

    /// Queues input bytes for a stream with the mode `readWrite`.
    ///
    /// Returns `false` and queues nothing when the link is not `live`, the stream is not open, or more than
    /// `maxPendingInput` bytes would wait. Text that must arrive goes through a command.
    public mutating func sendInput(_ handle: StreamHandle, bytes: [UInt8]) -> Bool {
        guard status.state == .live, var stream = streams[handle], let sid = stream.sid, stream.receiver != nil,
            stream.request.mode == .readWrite
        else { return false }
        guard !bytes.isEmpty else { return true }
        guard stream.input.count + bytes.count <= config.limits.maxPendingInput else { return false }
        stream.input.append(contentsOf: bytes)
        streams[handle] = stream
        scheduler.markReady(sid)
        return true
    }

    /// Asks the daemon for another size. The answer arrives as the stream event `size`.
    public mutating func resizeStream(_ handle: StreamHandle, cols: Int, rows: Int) {
        guard var stream = streams[handle] else { return }
        stream.request.cols = cols
        stream.request.rows = rows
        if let sid = stream.sid, stream.receiver != nil, isOpen, stream.sentCols != cols || stream.sentRows != rows {
            stream.sentCols = cols
            stream.sentRows = rows
            send(.streamResize(StreamDimensions(sid: sid, cols: cols, rows: rows)))
        }
        streams[handle] = stream
    }

    /// Closes a stream. No event follows. The handle is not valid any more.
    public mutating func closeStream(_ handle: StreamHandle) {
        guard let stream = streams.removeValue(forKey: handle), let sid = stream.sid else { return }
        sidToHandle[sid] = nil
        scheduler.remove(sid)
        if isOpen { send(.streamClose(sid: sid)) }
    }

    // MARK: - Link internals

    private var isConnected: Bool {
        switch status.state {
        case .handshaking, .syncing, .live, .stale: return true
        case .disabled, .connecting, .backoff, .suspended: return false
        }
    }

    /// `true` after `welcome`: the session can send control frames.
    private var isOpen: Bool {
        switch status.state {
        case .syncing, .live, .stale: return true
        case .disabled, .connecting, .handshaking, .backoff, .suspended: return false
        }
    }

    /// The stale time. It is never above the dead time of the daemon.
    private var staleAfter: Int64 { min(config.timing.staleAfter, deadMs) }

    private mutating func send(_ message: ControlMessage) {
        scheduler.enqueueControl(message.encodedFrame())
    }

    private mutating func enter(_ state: LinkState, now: Instant, into effects: inout [Effect]) {
        if status.state != state {
            status.state = state
            status.since = now
        }
        if state != .backoff { status.nextDialAt = nil }
        effects.append(.status(status))
    }

    private mutating func dial(now: Instant, into effects: inout [Effect]) {
        linkCounter += 1
        link = linkCounter
        deadline = now + config.timing.connectTimeout
        enter(.connecting, now: now, into: &effects)
        effects.append(.connect(link: linkCounter))
    }

    /// Leaves the current link and enters `backoff`, `disabled` or `suspended`.
    /// - Parameters:
    ///   - bye: the code of the last frame, when the session says why it closes.
    ///   - linkOpen: `false` when the transport is closed already.
    private mutating func endLink(
        _ reason: LinkEndReason, bye: ByeCode?, next: Next, linkOpen: Bool = true, now: Instant,
        into effects: inout [Effect]
    ) {
        let wasLive = status.state == .live || status.state == .stale
        if let id = link, linkOpen {
            var last: [UInt8] = []
            // A `bye` has a use only after the preface and `hello` went out.
            if let bye, greetingSent { last = ControlMessage.bye(Bye(code: bye)).encodedFrame() }
            effects.append(.closeLink(link: id, lastBytes: last))
        }
        link = nil
        scheduler = SendScheduler()
        welcome = nil
        nextPingAt = nil
        suspectDeadline = nil
        lastPing = nil
        status.lastFrameAt = nil
        status.lastEnd = reason
        if replica.isSyncing { replica.abortSync() }
        tracker.linkLost()
        interruptStreams(now: now, into: &effects)
        switch next {
        case .disabled:
            deadline = nil
            enter(.disabled, now: now, into: &effects)
        case .suspended:
            deadline = nil
            enter(.suspended, now: now, into: &effects)
        case .backoff:
            let dialAt = now + backoffDelay(after: reason, wasLive: wasLive, now: now)
            deadline = dialAt
            status.nextDialAt = dialAt
            enter(.backoff, now: now, into: &effects)
        }
    }

    /// The wait before the next dial: full jitter below a ceiling that doubles, or the slow cadence.
    private mutating func backoffDelay(after reason: LinkEndReason, wasLive: Bool, now: Instant) -> Int64 {
        let timing = config.timing
        // A daemon that accepts and then drops must not cause a fast loop: the counter resets only after a long live time.
        let livedLong = wasLive && (liveSince.map { now - $0 >= timing.liveReset } ?? false)
        if livedLong { status.attempt = 0 }
        switch reason {
        case .rejected:
            return timing.slowCadence
        case .bye(let bye) where bye.code == .replaced:
            // Another process uses the same client instance. A fast dial starts a fight for the slot.
            return timing.slowCadence
        case .bye(let bye) where bye.code == .shutdown && livedLong:
            // A daemon update: dial at once, then with backoff.
            return 0
        default:
            break
        }
        if !peerOnline { return timing.slowCadence }
        if let refusedSince, now - refusedSince >= timing.refusalWindow { return timing.slowCadence }
        // 2^20 times the base is far above each cap. The limit only stops an overflow of the shift.
        let ceiling = min(timing.backoffCap, timing.backoffBase << Int64(min(status.attempt, 20)))
        status.attempt += 1
        return Int64(random.next(in: 0...Int(max(0, ceiling))))
    }

    private mutating func protocolFailure(_ text: String, dropCursor: Bool, now: Instant, into effects: inout [Effect]) {
        if dropCursor { replica.dropCursor() }
        effects.append(.log(text))
        endLink(.protocolError(text), bye: .protocolError, next: .backoff, now: now, into: &effects)
    }

    private mutating func noteFrame(now: Instant, into effects: inout [Effect]) {
        status.lastFrameAt = now
        suspectDeadline = nil
        if status.state == .stale { enter(.live, now: now, into: &effects) }
    }

    private mutating func sendPing(now: Instant) {
        pingCounter += 1
        lastPing = (pingCounter, now)
        nextPingAt = now + pingMs
        send(.ping(n: pingCounter))
    }

    /// One ping, and a close when no frame arrives in the suspect time.
    private mutating func startSuspectCheck(now: Instant) {
        guard isOpen, suspectDeadline == nil else { return }
        sendPing(now: now)
        suspectDeadline = now + config.timing.suspectTimeout
    }

    private mutating func apply(_ actions: CommandTracker.Actions, now: Instant, into effects: inout [Effect]) {
        if isOpen {
            for cmd in actions.send { send(.cmd(cmd)) }
        }
        for outcome in actions.outcomes { effects.append(.commandOutcome(outcome)) }
        if actions.suspect { startSuspectCheck(now: now) }
    }

    private mutating func logOnce(type: String, into effects: inout [Effect]) {
        // The set has a bound of names and of bytes, so a peer cannot fill the memory with type names.
        let name = PeerText.cut(type)
        guard loggedTypes.count < ServerSession.maxLoggedTypes,
            loggedTypeBytes + name.utf8.count <= ServerSession.maxLoggedTypeBytes, loggedTypes.insert(name).inserted
        else { return }
        loggedTypeBytes += name.utf8.count
        effects.append(.log("ignored a control message with the unknown type '\(PeerText.log(name))'"))
    }

    // MARK: - Inbound control

    private mutating func handleControl(_ payload: [UInt8], now: Instant, into effects: inout [Effect]) {
        let message: ControlMessage
        do {
            message = try ControlMessage.decode(payload: payload)
        } catch {
            protocolFailure("bad control message: \(error)", dropCursor: false, now: now, into: &effects)
            return
        }
        if status.state == .handshaking {
            switch message {
            case .welcome(let welcome): handleWelcome(welcome, now: now, into: &effects)
            case .reject(let reject): endLink(.rejected(reject), bye: nil, next: .backoff, now: now, into: &effects)
            case .bye(let bye): endLink(.bye(bye), bye: nil, next: .backoff, now: now, into: &effects)
            case .unrecognized(let type, _): logOnce(type: type, into: &effects)
            default: protocolFailure("'\(PeerText.log(message.type))' before welcome", dropCursor: false, now: now, into: &effects)
            }
            return
        }
        do {
            try handleOpen(message, now: now, into: &effects)
        } catch {
            // A gap or a wrong sync: the cursor is not usable. The next link takes a snapshot.
            protocolFailure("sync fault: \(error)", dropCursor: true, now: now, into: &effects)
        }
    }

    private mutating func handleWelcome(_ message: Welcome, now: Instant, into effects: inout [Effect]) {
        guard message.proto >= OrchProtocol.minVersion, message.proto <= OrchProtocol.version else {
            protocolFailure("welcome with the protocol \(message.proto)", dropCursor: false, now: now, into: &effects)
            return
        }
        let limits = config.limits
        welcome = message
        pingMs = max(config.timing.minPingInterval, message.limits.pingMs)
        // The dead time leaves room for one lost ping at least.
        deadMs = max(message.limits.deadMs, 2 * pingMs)
        decoder.maxControlPayload = min(max(message.limits.maxControl, limits.maxControlBeforeWelcome), limits.maxFrameCeiling)
        decoder.maxStreamPayload = StreamFrameHeader.size + min(max(message.limits.maxChunk, 1), limits.maxFrameCeiling)
        maxChunkOut = max(1, min(limits.maxChunk, message.limits.maxChunk))
        status.daemon = message.daemon
        status.features = message.features
        nextPingAt = now + pingMs
        deadline = nil
        nextSid = 1
        enter(.syncing, now: now, into: &effects)
    }

    private mutating func handleOpen(_ message: ControlMessage, now: Instant, into effects: inout [Effect]) throws(SyncError) {
        switch message {
        case .syncBegin(let begin):
            try replica.begin(begin)
        case .syncItems(let ops):
            try replica.items(ops)
        case .syncEnd(let end):
            effects.append(.replica(try replica.end(end)))
            if status.state == .syncing { becomeLive(now: now, into: &effects) }
        case .delta(let ops):
            effects.append(.replica(try replica.delta(ops)))
        case .pong(let n, let head):
            status.lastPongAt = now
            if let lastPing, lastPing.n == n { status.roundTripMs = max(0, now - lastPing.at) }
            if status.state == .live, !replica.isSyncing { try replica.check(pongHead: head) }
            effects.append(.status(status))
        case .cmdAck(let ack):
            tracker.ack(ack)
        case .cmdResult(let result):
            if let outcome = tracker.result(result) { effects.append(.commandOutcome(outcome)) }
        case .streamOpened(let opened):
            handleStreamOpened(opened, into: &effects)
        case .streamSize(let size):
            if let handle = sidToHandle[size.sid] { effects.append(.stream(handle, .size(cols: size.cols, rows: size.rows))) }
        case .streamClosed(let closed):
            guard let handle = sidToHandle[closed.sid] else { break }
            sidToHandle[closed.sid] = nil
            scheduler.remove(closed.sid)
            streams[handle] = nil
            effects.append(.stream(handle, .closed(closed.code)))
        case .error(let error):
            effects.append(
                .log(
                    "the daemon reported the error '\(PeerText.log(error.code.wireValue))': "
                        + PeerText.log(error.msg, maxBytes: PeerText.maxSentenceBytes)))
        case .bye(let bye):
            endLink(.bye(bye), bye: nil, next: .backoff, now: now, into: &effects)
        case .unrecognized(let type, _):
            logOnce(type: type, into: &effects)
        case .hello, .welcome, .reject, .cmd, .streamOpen, .streamCredit, .streamResize, .streamClose, .ping:
            protocolFailure("'\(message.type)' is not legal from a daemon", dropCursor: false, now: now, into: &effects)
        }
    }

    private mutating func becomeLive(now: Instant, into effects: inout [Effect]) {
        guard let welcome else { return }
        liveSince = now
        enter(.live, now: now, into: &effects)
        let actions = tracker.linkLive(epoch: welcome.daemon.epoch, maxAgeMs: welcome.limits.cmdMaxAgeMs, now: now)
        apply(actions, now: now, into: &effects)
        for handle in streams.keys.sorted(by: { $0.rawValue < $1.rawValue }) { sendOpen(handle) }
    }

    // MARK: - Stream internals

    private mutating func sendOpen(_ handle: StreamHandle) {
        guard var stream = streams[handle], let welcome, nextSid < UInt32.max else { return }
        let sid = nextSid
        nextSid += 1
        var resume: StreamResume?
        if welcome.features.contains(OrchProtocol.Feature.streamResume), let name = stream.name, let offset = stream.resumeOffset {
            resume = StreamResume(stream: name, offset: offset)
        }
        stream.sid = sid
        stream.receiver = nil
        stream.window = max(1, min(stream.request.window, welcome.limits.window))
        stream.sentCols = stream.request.cols
        stream.sentRows = stream.request.rows
        stream.askedResume = resume?.offset
        stream.input = []
        stream.inputSent = 0
        stream.lastInputAt = nil
        streams[handle] = stream
        sidToHandle[sid] = handle
        send(
            .streamOpen(
                StreamOpen(
                    sid: sid, kind: stream.request.kind, target: stream.request.target, cols: stream.request.cols,
                    rows: stream.request.rows, window: stream.window, mode: stream.request.mode, resume: resume)))
    }

    private mutating func handleStreamOpened(_ opened: StreamOpened, into effects: inout [Effect]) {
        // An answer for an unknown or closed `sid` has no use.
        guard let handle = sidToHandle[opened.sid], var stream = streams[handle], stream.sid == opened.sid,
            stream.receiver == nil
        else { return }
        if opened.resumed, stream.askedResume != opened.offset {
            streamFault(handle, text: "the daemon resumed at another offset than the asked one", into: &effects)
            return
        }
        let waiting = stream.received - stream.consumed
        stream.receiver = StreamReceiver(
            window: stream.window, offset: opened.offset, expectsSnapshot: !opened.resumed && opened.snapshot != .none,
            carried: Int(clamping: waiting))
        stream.name = opened.stream
        let resize = stream.sentCols != stream.request.cols || stream.sentRows != stream.request.rows
        stream.sentCols = stream.request.cols
        stream.sentRows = stream.request.rows
        streams[handle] = stream
        effects.append(
            .stream(
                handle,
                .opened(
                    StreamInfo(
                        stream: opened.stream, resumed: opened.resumed, cols: opened.cols, rows: opened.rows,
                        snapshot: opened.snapshot))))
        // The view changed its size while the open was on its way.
        if resize {
            send(.streamResize(StreamDimensions(sid: opened.sid, cols: stream.request.cols, rows: stream.request.rows)))
        }
    }

    private mutating func handleStreamFrame(_ payload: [UInt8], now: Instant, into effects: inout [Effect]) {
        guard let frame = StreamFrame(payload: payload) else {
            protocolFailure("a stream frame with a bad header", dropCursor: false, now: now, into: &effects)
            return
        }
        // The client ignores a stream frame with an unknown or closed `sid`.
        guard let handle = sidToHandle[frame.header.sid], var stream = streams[handle], var receiver = stream.receiver
        else { return }
        let outputs: [StreamReceiver.Output]
        do {
            outputs = try receiver.receive(frame)
        } catch {
            streamFault(handle, text: "\(error)", into: &effects)
            return
        }
        stream.receiver = receiver
        stream.received += UInt64(frame.bytes.count)
        streams[handle] = stream
        for output in outputs {
            switch output {
            case .reset: effects.append(.stream(handle, .reset))
            case .bytes(let bytes): effects.append(.stream(handle, .output(bytes)))
            case .snapshotComplete: effects.append(.stream(handle, .snapshotComplete))
            }
        }
    }

    /// A fault of the daemon on one stream: close it and open it again with no resume. After too many faults it ends.
    private mutating func streamFault(_ handle: StreamHandle, text: String, into effects: inout [Effect]) {
        guard var stream = streams[handle], let sid = stream.sid else { return }
        effects.append(.log("stream fault on \(handle): \(text)"))
        send(.streamClose(sid: sid))
        scheduler.remove(sid)
        sidToHandle[sid] = nil
        let inputWaited = !stream.input.isEmpty
        stream.sid = nil
        stream.receiver = nil
        stream.name = nil
        stream.resumeOffset = nil
        stream.input = []
        stream.faults += 1
        guard stream.faults <= config.limits.maxStreamFaults else {
            streams[handle] = nil
            effects.append(.stream(handle, .closed(.error)))
            return
        }
        streams[handle] = stream
        effects.append(.stream(handle, .interrupted(inputMayBeLost: inputWaited)))
        sendOpen(handle)
    }

    /// The link is gone: each attach ends. The session keeps what a resume needs. Input that waits is dropped.
    private mutating func interruptStreams(now: Instant, into effects: inout [Effect]) {
        for handle in streams.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard var stream = streams[handle], stream.sid != nil else { continue }
            let recent = stream.lastInputAt.map { now - $0 < config.timing.suspectTimeout } ?? false
            let mayBeLost = !stream.input.isEmpty || recent
            if let receiver = stream.receiver { stream.resumeOffset = receiver.resumeOffset }
            stream.sid = nil
            stream.receiver = nil
            stream.input = []
            stream.lastInputAt = nil
            streams[handle] = stream
            effects.append(.stream(handle, .interrupted(inputMayBeLost: mayBeLost)))
        }
        sidToHandle = [:]
    }

    /// Makes the next `INPUT` frame of a stream, for the scheduler.
    private mutating func inputFrame(sid: UInt32, now: Instant) -> [UInt8]? {
        guard let handle = sidToHandle[sid], var stream = streams[handle], !stream.input.isEmpty else { return nil }
        let count = min(maxChunkOut, stream.input.count)
        let frame = StreamFrame(
            header: StreamFrameHeader(type: .input, sid: sid, offset: stream.inputSent), bytes: Array(stream.input.prefix(count)))
        stream.input.removeFirst(count)
        stream.inputSent += UInt64(count)
        stream.lastInputAt = now
        streams[handle] = stream
        return frame.encoded()
    }
}

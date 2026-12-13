import OrchCore

/// One direction of a simulated link on the real clock. It wraps a `SimWire` with its `FaultPlan`.
actor SimDuct {
    private var wire: SimWire
    private let clock: MonotonicClock
    private let capacity: Int
    private var readerLeft = false
    private var readerWaiter: CheckedContinuation<Void, Never>?
    private var readerTimer: Task<Void, Never>?
    private var writerWaiters: [CheckedContinuation<Void, Never>] = []

    init(plan: FaultPlan, capacity: Int, clock: MonotonicClock) {
        self.wire = SimWire(plan: plan)
        self.capacity = capacity
        self.clock = clock
    }

    /// `false` after a close of the writer, or after the plan closed the wire.
    var isOpen: Bool { wire.isOpen }

    /// Writes bytes. It waits while `capacity` bytes or more are on their way.
    func write(_ bytes: [UInt8]) async throws(LinkError) {
        while true {
            guard wire.isOpen else { throw .closed }
            // A stalled wire hides the end of the reader, as a half-open link does.
            if readerLeft, !wire.isStalled { throw .closed }
            if wire.inFlightBytes < capacity { break }
            await withCheckedContinuation { writerWaiters.append($0) }
        }
        wire.write(bytes, now: clock.now)
        wakeReader()
    }

    /// Returns the next bytes when their time arrived, or `nil` at the end.
    func read() async -> [UInt8]? {
        while !readerLeft {
            switch wire.read(now: clock.now) {
            case .bytes(let bytes):
                wakeWriters()
                return bytes
            case .closed:
                readerLeft = true
                wakeWriters()
                return nil
            case nil:
                await waitForChange(until: wire.nextEventAt)
            }
        }
        return nil
    }

    /// The writer closes its end. The reader gets the bytes that are on their way, then the end.
    func closeWriter() {
        wire.close(now: clock.now)
        wakeWriters()
        wakeReader()
    }

    /// The reader closes its end. A `read` that waits returns `nil`.
    func closeReader() {
        readerLeft = true
        wakeReader()
        wakeWriters()
    }

    private func waitForChange(until deadline: Instant?) async {
        await withCheckedContinuation { continuation in
            readerWaiter = continuation
            guard let deadline else { return }
            readerTimer = Task { [clock] in
                do {
                    try await clock.sleep(until: deadline)
                } catch {
                    return
                }
                self.wakeReader()
            }
        }
    }

    private func wakeReader() {
        readerTimer?.cancel()
        readerTimer = nil
        readerWaiter?.resume()
        readerWaiter = nil
    }

    private func wakeWriters() {
        let waiters = writerWaiters
        writerWaiters = []
        for waiter in waiters { waiter.resume() }
    }
}

/// One end of a link pair in one process, for tests. Each direction has a `FaultPlan` with a seed:
/// delay, stall (a half-open link), close at a chosen byte, slow reader, split of the byte stream at any place.
///
/// The faults run on the real clock. The pure tests of the state machines use `SimWire` with a virtual clock.
public final class SimLink: Link {
    /// The bytes on their way in one direction before a `send` waits. It stands for the socket buffers.
    public static let defaultCapacity = 65_536

    private let outgoing: SimDuct
    private let incoming: SimDuct

    private init(outgoing: SimDuct, incoming: SimDuct) {
        self.outgoing = outgoing
        self.incoming = incoming
    }

    /// Creates the two ends of one link.
    /// - Parameters:
    ///   - aToB: the faults of the bytes that `a` sends.
    ///   - bToA: the faults of the bytes that `b` sends.
    ///   - capacity: the bytes on their way in one direction before a `send` waits.
    public static func pair(
        aToB: FaultPlan = .none, bToA: FaultPlan = .none, capacity: Int = SimLink.defaultCapacity
    ) -> (a: SimLink, b: SimLink) {
        let clock = MonotonicClock()
        let forward = SimDuct(plan: aToB, capacity: capacity, clock: clock)
        let backward = SimDuct(plan: bToA, capacity: capacity, clock: clock)
        return (SimLink(outgoing: forward, incoming: backward), SimLink(outgoing: backward, incoming: forward))
    }

    public func send(_ bytes: [UInt8]) async throws(LinkError) {
        do throws(LinkError) {
            try await outgoing.write(bytes)
        } catch {
            await close()
            throw error
        }
        // The plan closed the link at this byte: this end is closed too, as after a reset.
        if await !outgoing.isOpen { await close() }
    }

    public func receive() async -> [UInt8]? {
        await incoming.read()
    }

    public func close() async {
        await outgoing.closeWriter()
        await incoming.closeReader()
    }
}

/// A listener and a connector in one process, for tests of the drivers. Each dial makes a `SimLink` pair.
public final class SimNetwork: Sendable {
    /// The plans of one connection: the faults of each direction.
    public typealias Plans = @Sendable (_ connection: Int) -> (toServer: FaultPlan, toClient: FaultPlan)

    private let state: SimNetworkState
    private let stream: AsyncStream<AcceptedLink>

    /// Creates a network with one listener.
    /// - Parameter plans: gives the fault plans of the connection with the given number, from 0.
    public init(plans: @escaping Plans = { _ in (.none, .none) }) {
        let (stream, continuation) = AsyncStream<AcceptedLink>.makeStream()
        self.stream = stream
        self.state = SimNetworkState(plans: plans, continuation: continuation)
    }

    /// The listener of the network. Give it to `DaemonServer.serve`.
    public var listener: any LinkListener { SimNetworkListener(state: state, connections: stream) }

    /// A connector to the listener. Give it to `DaemonClient`.
    public var connector: any LinkConnector { SimNetworkConnector(state: state) }

    /// With `false`, each dial fails as refused: no daemon listens.
    public func setListening(_ listening: Bool) async {
        await state.setListening(listening)
    }

    /// Sets the plans of the next connections.
    public func setPlans(_ plans: @escaping Plans) async {
        await state.setPlans(plans)
    }

    /// Closes each link that the network made, at the end of the client.
    public func cutLinks() async {
        await state.cutLinks()
    }

    /// The count of dials that got a link.
    public var connectionCount: Int {
        get async { await state.connectionCount }
    }
}

actor SimNetworkState {
    private var plans: SimNetwork.Plans
    private let continuation: AsyncStream<AcceptedLink>.Continuation
    private var listening = true
    private var links: [SimLink] = []
    private(set) var connectionCount = 0

    init(plans: @escaping SimNetwork.Plans, continuation: AsyncStream<AcceptedLink>.Continuation) {
        self.plans = plans
        self.continuation = continuation
    }

    func setListening(_ listening: Bool) {
        self.listening = listening
    }

    func setPlans(_ plans: @escaping SimNetwork.Plans) {
        self.plans = plans
    }

    func connect() throws(LinkError) -> SimLink {
        guard listening else { throw .refused("the simulated network has no listener") }
        let (toServer, toClient) = plans(connectionCount)
        connectionCount += 1
        let pair = SimLink.pair(aToB: toServer, bToA: toClient)
        links.append(pair.a)
        continuation.yield(AcceptedLink(link: pair.b, peer: .unix))
        return pair.a
    }

    func cutLinks() async {
        let current = links
        links = []
        for link in current { await link.close() }
    }

    func stopListening() {
        listening = false
        continuation.finish()
    }
}

struct SimNetworkListener: LinkListener {
    let state: SimNetworkState
    let connections: AsyncStream<AcceptedLink>

    func close() async {
        await state.stopListening()
    }
}

struct SimNetworkConnector: LinkConnector {
    let state: SimNetworkState

    func connect() async throws(LinkError) -> any Link {
        try await state.connect()
    }
}

// The link of the store to one daemon: a DaemonClient that runs off the main actor.
// Its batches are decoded and cleaned off the main actor, and reach the store once for each display frame.
import Foundation
import OrchCore
import OrchTransport
import Synchronization

/// Drives one `DaemonClient` and gives its effects to one link of a `FleetStore`.
///
/// Guarantees:
/// - The client, the reads of its streams, the decode and the text cleaning run off the main actor.
/// - The first batch, and each batch after lost updates, carries the whole replica. So the store never misses a change.
/// - Each replica batch carries the link status of the same moment. So the store knows the machine before its agents.
/// - The effects of a burst merge into one batch: at most one store update for each display frame.
/// - `stop()` ends the reads and the client. A link that stopped does not start again.
public final class DaemonLink: FleetLinkDriver {
    /// The link of the store that this driver fills.
    public let id: DaemonID
    /// The client of the daemon.
    public nonisolated let client: DaemonClient
    private weak var store: FleetStore?
    private var tasks: [Task<Void, Never>] = []
    private var coalescer: BatchCoalescer?
    private weak var frames: FleetFrameDriver?
    private let calls: AsyncStream<ClientCall>
    private let callSink: AsyncStream<ClientCall>.Continuation
    private var started = false
    private var stopped = false

    /// The name of the app in `hello`.
    public static let clientName = "OrchardApp"

    /// Creates a driver for an existing client. It does nothing before `start()`.
    public init(id: DaemonID, client: DaemonClient, store: FleetStore) {
        self.id = id
        self.client = client
        self.store = store
        // The bound only stops a runaway caller. Reason: a wake, a path change and a retry give 3 calls at most.
        (calls, callSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(DaemonLink.maxQueuedCalls))
    }

    /// The largest count of client calls that wait. Older calls are dropped: the newest calls count.
    static let maxQueuedCalls = 64

    /// Creates a driver with a client for a unix socket or a TCP address.
    /// - Parameters:
    ///   - target: the address of the daemon.
    ///   - version: the version of the app.
    ///   - instance: the id of this link of this app process. Each link uses its own, so 2 links to one daemon
    ///     never replace each other.
    public convenience init(id: DaemonID, target: NIOConnector.Target, version: String, instance: String, store: FleetStore) {
        let client = DaemonClient(
            connector: NIOConnector(target),
            client: ClientInfo(name: DaemonLink.clientName, version: version, instance: instance))
        self.init(id: id, client: client, store: store)
    }

    /// Creates a driver with a client for a unix socket.
    /// - Parameters:
    ///   - socketPath: the path of the socket of the daemon.
    ///   - version: the version of the app.
    ///   - instance: the id of this app process. Each process uses a new one.
    public convenience init(id: DaemonID, socketPath: String, version: String, instance: String, store: FleetStore) {
        let client = DaemonClient(
            connector: NIOConnector(.unixSocket(path: socketPath)),
            client: ClientInfo(name: DaemonLink.clientName, version: version, instance: instance))
        self.init(id: id, client: client, store: store)
    }

    /// One call to the client. The calls run in order on one task, so 2 quick calls never swap.
    private enum ClientCall: Sendable {
        case trigger(DialTrigger)
        case willSleep
        case peerOnline(Bool)
    }

    /// Starts the client and the reads of its streams. A second call changes nothing.
    public func start() {
        guard !started, !stopped else { return }
        started = true
        let client = self.client
        let id = self.id
        guard let frames = store?.frames else { return }
        let coalescer = frames.makeCoalescer(for: id)
        self.coalescer = coalescer
        self.frames = frames
        let calls = self.calls
        // Each task is detached, so no part of the link runs on the main actor.
        // The call task is not cancelled: the end of the call stream ends it, after the calls before `stop()`.
        // So the client starts, takes each call, and stops, in this order.
        Task.detached {
            await client.start()
            for await call in calls {
                switch call {
                case .trigger(let trigger): await client.trigger(trigger)
                case .willSleep: await client.willSleep()
                case .peerOnline(let online): await client.setPeerOnline(online)
                }
            }
            await client.stop()
        }
        tasks.append(
            Task.detached {
                var isFirst = true
                for await batch in await client.replicaBatches() {
                    if isFirst { FleetTrace.mark("link.firstReplica") }
                    let status = await client.status
                    coalescer.submit(
                        DaemonLink.batch(
                            replica: batch.replica, updates: batch.updates, updatesLost: batch.updatesLost, status: status,
                            isFirst: isFirst))
                    isFirst = false
                }
            })
        tasks.append(
            Task.detached {
                for await status in await client.statusUpdates() {
                    coalescer.submit(DaemonBatch(status: status))
                }
            })
    }

    /// An outside event that makes a dial useful now: a wake, a network change, a retry of the user.
    /// A call before `start()` runs after the start.
    public func trigger(_ trigger: DialTrigger) {
        callSink.yield(.trigger(trigger))
    }

    /// The Mac goes to sleep: the client says `bye` and closes the link.
    public func willSleep() {
        callSink.yield(.willSleep)
    }

    /// Says if the peer is online. An offline peer gets the slow dial cadence. A change to online dials at once.
    public func setPeerOnline(_ online: Bool) {
        callSink.yield(.peerOnline(online))
    }

    /// Stops the reads and the client. The store keeps the data. Its link state does not change.
    public func stop() {
        guard !stopped else { return }
        stopped = true
        if let coalescer { frames?.remove(coalescer) }
        // The call task stops the client when it reaches the end of the stream.
        callSink.finish()
        for task in tasks { task.cancel() }
        tasks = []
    }

    /// Asks the client to dial now.
    public func retryNow() {
        trigger(.userRetry)
    }

    /// The batch for the store from one batch of the client.
    ///
    /// The first batch and a batch with lost updates carry the whole replica: the updates alone do not
    /// give the state. Each other batch carries its updates.
    nonisolated static func batch(
        replica: Replica, updates: [ReplicaUpdate], updatesLost: Bool, status: LinkStatus, isFirst: Bool
    ) -> DaemonBatch {
        if isFirst || updatesLost {
            return DaemonBatch(status: status, content: replica.allEntities)
        }
        return DaemonBatch(status: status, updates: updates)
    }

}

/// What the session needs from one link. `DaemonLink` is the real one. A test gives a fake one.
public protocol FleetLinkDriver: AnyObject {
    /// Starts the link. A second call changes nothing.
    func start()
    /// Stops the link for good.
    func stop()
    /// An outside event that makes a dial useful now. In backoff it dials at once and resets the attempt counter.
    func trigger(_ trigger: DialTrigger)
    /// The Mac goes to sleep.
    func willSleep()
    /// Says if the peer is online, from the discovery.
    func setPeerOnline(_ online: Bool)
}

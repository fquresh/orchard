// A daemon in memory for tests, pictures and the fixture server: an EntityStore with a Replica as its client.
// It gives the same ReplicaUpdate values that a real link gives, with no socket and no clock.
import Foundation
import OrchCore

/// One synthetic daemon with one client.
///
/// `publish` changes the state of the daemon. While the client is connected, each change gives a live update.
/// `disconnect` and `sync` model a link loss and a resync. `restart` models a new daemon run (a new epoch).
public nonisolated struct FixtureDaemon: Sendable {
    /// The install UUID that the daemon sends in `welcome`.
    public let machineID: String
    /// The state store of the daemon.
    public private(set) var store: EntityStore
    private var replica = Replica()
    /// `true` while the client gets live updates.
    public private(set) var isConnected = false
    private var run = 1

    /// The version text of each synthetic daemon.
    public static let version = "0.1.0"
    /// The largest payload of one `sync.items` message of a synthetic sync.
    /// Reason: small, so a sync of 20 agents has several messages, like a large real sync.
    static let maxItemsPayload = 4_096

    /// Creates a daemon with no entity. The client is not connected.
    public init(machineID: String) {
        self.machineID = machineID
        self.store = EntityStore(epoch: "\(machineID)-run-1")
    }

    /// Changes the state of the daemon.
    /// - Returns: the live update of the client, or `nil` while the client is not connected.
    @discardableResult
    public mutating func publish(_ changes: [Change]) throws -> ReplicaUpdate? {
        let batch = store.apply(changes)
        guard isConnected, !batch.isEmpty else { return nil }
        return try replica.delta(batch.ops)
    }

    /// Connects the client and runs one sync: a snapshot the first time and after `restart`, a delta sync later.
    public mutating func sync() throws -> ReplicaUpdate {
        let plan = store.plan(resume: replica.cursor, deltaSupported: true)
        var update: ReplicaUpdate?
        for message in plan.messages(maxItemsPayload: FixtureDaemon.maxItemsPayload) {
            switch message {
            case .syncBegin(let begin): try replica.begin(begin)
            case .syncItems(let ops): try replica.items(ops)
            case .syncEnd(let end): update = try replica.end(end)
            default: break
            }
        }
        isConnected = true
        guard let update else { throw SyncError.unexpected("a sync plan with no sync.end") }
        return update
    }

    /// Drops the link. The daemon keeps its state and the client keeps its cursor.
    public mutating func disconnect() {
        replica.abortSync()
        isConnected = false
    }

    /// Starts the daemon again: a new epoch and an empty store. The next `sync` is a snapshot.
    public mutating func restart() {
        run += 1
        store = EntityStore(epoch: "\(machineID)-run-\(run)")
        isConnected = false
    }

    /// The identity that the daemon sends in `welcome`.
    public var info: DaemonInfo {
        DaemonInfo(
            version: FixtureDaemon.version, machineID: machineID, epoch: store.epoch, os: "macOS 26.5",
            startedMs: FleetFixtures.nowMs - 3 * 3_600_000)
    }

    /// A link status for this daemon.
    /// - Parameters:
    ///   - state: the state of the link.
    ///   - at: the monotonic time of the status.
    ///   - silentMs: the time since the last frame.
    ///   - lastEnd: why the last link ended.
    public func status(_ state: LinkState, at: Int64 = 60_000, silentMs: Int64 = 0, lastEnd: LinkEndReason? = nil) -> LinkStatus {
        let known = state != .connecting || replica.cursor != nil
        return LinkStatus(
            state: state, since: Instant(milliseconds: at), lastFrameAt: known ? Instant(milliseconds: at - silentMs) : nil,
            daemon: known ? info : nil, lastEnd: lastEnd)
    }
}

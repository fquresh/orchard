// The value types of the fleet model: keys, the link state for the UI, and the batch that a link gives to the store.
import Foundation
import OrchCore

/// The local name of one daemon link in the app. The store gives it when a link is added.
/// It is not the machine `id`: the app knows the machine `id` only after the first `welcome`.
public nonisolated struct DaemonID: Hashable, Sendable, CustomStringConvertible {
    /// The text of the name, for example `local`.
    public let rawValue: String

    /// Creates a name.
    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    /// The link to the daemon on this Mac.
    public static let local = DaemonID("local")

    public var description: String { rawValue }
}

/// The key of one agent in the fleet: the machine `id` and the agent `id`.
/// Two machines can have an agent with the same `id`. The keys are then different.
public nonisolated struct AgentKey: Hashable, Sendable, Comparable, CustomStringConvertible {
    /// The install UUID of the daemon that owns the agent.
    public let machine: String
    /// The agent `id` in that daemon, for example `cc:<sessionId>`.
    public let id: String

    /// Creates a key.
    public init(machine: String, id: String) {
        self.machine = machine
        self.id = id
    }

    /// Orders by machine, then by `id`. The order is stable, so a sort with this tie-break never flips two rows.
    public static func < (lhs: AgentKey, rhs: AgentKey) -> Bool {
        lhs.machine != rhs.machine ? lhs.machine < rhs.machine : lhs.id < rhs.id
    }

    public var description: String { "\(machine)/\(id)" }
}

/// The link status of one daemon, as the UI shows it.
public nonisolated enum FleetLinkState: String, Sendable, Equatable, CaseIterable {
    /// The first dial runs. The app has no data of this daemon yet.
    case connecting
    /// The replica is current.
    case live
    /// No frame arrived for the stale time. The data is old.
    case stale
    /// The link is down after it worked, or a dial failed for another reason than the ones below. The app dials again.
    case reconnecting
    /// No daemon listens at the address: the dial was refused.
    case noDaemon
    /// A daemon answered and refused this app: `reject` with `forbidden` or `version`.
    case notAllowed
    /// The link never worked, and the last dial or handshake got no answer in its time limit.
    case unreachable

    /// The link state for the UI from the status of a session.
    ///
    /// The state of a failed dial holds through each later dial and backoff round, until a dial ends in another way.
    /// So a device with no daemon or with no permission keeps one word, with no flip in each round.
    ///
    /// - Parameters:
    ///   - status: the status of the `ClientSession`.
    ///   - wasLive: `true` when this link reached `live` one time or more in this run of the app.
    public init(status: LinkStatus, wasLive: Bool) {
        let failure = FleetLinkState.failure(of: status.lastEnd, wasLive: wasLive)
        switch status.state {
        case .live:
            self = .live
        case .stale:
            self = .stale
        case .disabled:
            self = .noDaemon
        case .connecting, .handshaking, .backoff, .suspended:
            self = failure ?? (wasLive || status.state == .backoff || status.state == .suspended ? .reconnecting : .connecting)
        case .syncing:
            // `welcome` arrived: the daemon accepts this app now.
            self = wasLive ? .reconnecting : .connecting
        }
    }

    /// The state that the end of the last link gives, or `nil` when the end says nothing stable.
    private static func failure(of end: LinkEndReason?, wasLive: Bool) -> FleetLinkState? {
        switch end {
        case .connectFailed(refused: true):
            return .noDaemon
        case .rejected(let reject) where reject.code == .forbidden || reject.code == .version:
            return .notAllowed
        case .connectTimeout, .handshakeTimeout:
            return wasLive ? nil : .unreachable
        default:
            return nil
        }
    }

    /// `true` only for `live`. In each other state a card shows its data as old.
    public var isLive: Bool { self == .live }

    /// `true` for a state that says the device has no daemon for this app. Such a device gives no banner.
    public var isNoService: Bool { self == .noDaemon || self == .notAllowed || self == .unreachable }

    /// The word of the state for the UI.
    public var label: String {
        switch self {
        case .connecting: return "Connecting"
        case .live: return "Live"
        case .stale: return "Stale"
        case .reconnecting: return "Reconnecting"
        case .noDaemon: return "No daemon"
        case .notAllowed: return "Not allowed"
        case .unreachable: return "Unreachable"
        }
    }

    /// The SF Symbol of the state in the device list.
    public var symbol: String {
        switch self {
        case .connecting: return "dot.radiowaves.left.and.right"
        case .live: return "checkmark.circle"
        case .stale: return "clock.badge.exclamationmark"
        case .reconnecting: return "arrow.triangle.2.circlepath"
        case .noDaemon: return "powerplug"
        case .notAllowed: return "lock"
        case .unreachable: return "wifi.slash"
        }
    }

    /// One sentence on the cause, for the help text of the device row and the settings.
    ///
    /// - Parameters:
    ///   - end: why the last link ended.
    ///   - port: the port that the app dials, or `nil` for the unix socket.
    public func detail(end: LinkEndReason?, port: Int?) -> String {
        switch self {
        case .connecting: return "The first dial runs."
        case .live: return "The data is current."
        case .stale: return "No frame arrived for 10 s. The data is old."
        case .reconnecting: return "The link dropped. The app dials again with backoff."
        case .noDaemon:
            return port.map { "No daemon listens on port \($0)." } ?? "No daemon listens on the socket."
        case .notAllowed:
            if case .rejected(let reject) = end, reject.code == .version {
                return "The daemon speaks another protocol version. Update the app or the daemon."
            }
            return "The daemon refused this Mac. Add this Mac to allowed_nodes of that daemon."
        case .unreachable: return "The device does not answer. It can be asleep, or a firewall drops the dial."
        }
    }
}

/// What one link gives to the store in one hop to the main actor.
///
/// The link code runs off the main actor. It collects the effects of its session and sends one batch.
public nonisolated struct DaemonBatch: Sendable, Equatable {
    /// The newest link status, when it changed.
    public var status: LinkStatus?
    /// The whole content of the replica, or `nil`. When set, the store makes the entities of the link equal to it
    /// before it applies `updates`. The link sends it first, and when the client lost updates.
    public var content: [Entity]?
    /// The replica transactions since the last batch, in order.
    public var updates: [ReplicaUpdate]

    /// Creates a batch.
    public init(status: LinkStatus? = nil, content: [Entity]? = nil, updates: [ReplicaUpdate] = []) {
        self.status = status
        self.content = content
        self.updates = updates
    }

    /// `true` when the batch holds nothing.
    public var isEmpty: Bool { status == nil && content == nil && updates.isEmpty }

    /// Adds a later batch to this one. The newer status wins. A later content replaces each earlier change.
    public mutating func merge(_ later: DaemonBatch) {
        if let status = later.status { self.status = status }
        if let content = later.content {
            self.content = content
            updates = later.updates
        } else {
            updates.append(contentsOf: later.updates)
        }
    }
}

/// How the fleet content shows its agents.
public nonisolated enum FleetViewMode: String, Sendable, CaseIterable {
    /// Cards in sections.
    case cards
    /// One table with the same sections and the same sort.
    case table

    /// The word of the mode for the UI.
    public var label: String { self == .cards ? "Cards" : "Table" }
    /// The SF Symbol of the mode.
    public var symbol: String { self == .cards ? "square.grid.2x2" : "tablecells" }
}

import OrchCore

/// A fault of a link, of a dial or of a listener.
public enum LinkError: Error, Equatable, Sendable, CustomStringConvertible {
    /// No listener is at the address: the system refused the connection, or the socket file does not exist.
    case refused(String)
    /// The dial got no answer in the connect time.
    case timeout
    /// The link is closed.
    case closed
    /// A live listener owns the address.
    case addressInUse(String)
    /// Another fault of the system, with its text.
    case io(String)

    public var description: String {
        switch self {
        case .refused(let text): return "refused: \(text)"
        case .timeout: return "the dial got no answer in time"
        case .closed: return "the link is closed"
        case .addressInUse(let text): return "the address is in use: \(text)"
        case .io(let text): return text
        }
    }

    /// `true` when no daemon listens. The client then uses the slow dial cadence after 30 s.
    public var isRefused: Bool {
        if case .refused = self { return true }
        return false
    }
}

/// A byte link between two peers: an ordered byte stream in each direction.
///
/// A link guarantees the order of the bytes, and nothing else. A session of `OrchCore` gives the bytes a meaning.
/// One task reads and one task writes at a time. `close` is safe from each task.
public protocol Link: Sendable {
    /// Writes the bytes after each earlier write.
    ///
    /// The call returns when the transport took the bytes. It waits while the peer reads too slowly: this is the back pressure.
    /// It throws when the link is closed.
    func send(_ bytes: [UInt8]) async throws(LinkError)

    /// Returns the next bytes that arrived, or `nil` at the end of the link.
    ///
    /// The transport reads from the peer only when this call waits, so a slow reader slows the writer.
    /// The size of one result has no meaning: a frame can arrive in parts.
    func receive() async -> [UInt8]?

    /// Closes the link now. A `send` that waits throws, and a `receive` that waits returns `nil`.
    /// A second call does nothing.
    func close() async
}

extension Link {
    /// The received bytes as an async sequence. It ends at the end of the link.
    public var inbound: LinkInbound { LinkInbound(link: self) }
}

/// The received bytes of a link as an async sequence.
public struct LinkInbound: AsyncSequence, Sendable {
    public typealias Element = [UInt8]

    let link: any Link

    /// The iterator of `LinkInbound`. Each step is one `Link.receive`.
    public struct AsyncIterator: AsyncIteratorProtocol {
        let link: any Link

        /// Returns the next bytes, or `nil` at the end of the link.
        public mutating func next() async -> [UInt8]? {
            await link.receive()
        }
    }

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(link: link)
    }
}

/// The part that opens a link to one daemon. `DaemonClient` calls it for each dial.
public protocol LinkConnector: Sendable {
    /// Opens a new link. It throws `LinkError.refused` when no daemon listens, and `LinkError.timeout` after the connect time.
    func connect() async throws(LinkError) -> any Link
}

/// What the transport knows about the peer of an accepted link.
public enum LinkPeer: Sendable, Equatable {
    /// A peer on the unix socket. The file mode `0600` lets only the user of the daemon connect.
    case unix
    /// A peer on TCP, with its IP address and its port.
    case tcp(address: String, port: Int)
}

/// A link that a listener accepted.
public struct AcceptedLink: Sendable {
    /// The link to the peer.
    public var link: any Link
    /// What the transport knows about the peer.
    public var peer: LinkPeer

    /// Creates the value.
    public init(link: any Link, peer: LinkPeer) {
        self.link = link
        self.peer = peer
    }
}

/// The part that accepts links. `DaemonServer` reads `connections` in one task.
public protocol LinkListener: Sendable {
    /// Each accepted link, in the order of the accepts. The sequence ends after `close`. One task reads it.
    var connections: AsyncStream<AcceptedLink> { get }

    /// Stops the listener. The links that it accepted before stay open.
    func close() async
}

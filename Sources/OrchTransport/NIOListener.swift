import NIOCore
import NIOPosix
import OrchCore

/// Accepts links on a unix socket or on a TCP port with SwiftNIO.
///
/// Unix socket rules: the directory of the socket gets the mode `0700` and the socket file gets the mode `0600`.
/// A socket file with no listener is stale: the listener replaces it. A socket file with a live listener is a fault.
/// A file at the path that is not a socket is a fault: the listener never removes it.
public final class NIOListener: LinkListener {
    /// Where the listener accepts links.
    public enum Address: Sendable, Equatable {
        /// A unix socket file.
        case unixSocket(path: String)
        /// An IP address and a TCP port. Port 0 lets the system select a port: read it from `port`.
        case tcp(host: String, port: Int)
    }

    /// The count of connections that wait for an accept. It is the count of handshakes that `ServerHub` holds at one time.
    static let acceptBacklog: CInt = 16
    /// The longest time of the check for a live listener at a socket file, in ms. The peer is local, so the answer is fast.
    static let liveCheckTimeoutMs: Int64 = 1_000

    public let connections: AsyncStream<AcceptedLink>
    private let continuation: AsyncStream<AcceptedLink>.Continuation
    private let channel: any Channel
    private let socketPath: String?
    private let socketIdentity: UnixSocketPath.Identity?

    private init(
        connections: AsyncStream<AcceptedLink>, continuation: AsyncStream<AcceptedLink>.Continuation, channel: any Channel,
        socketPath: String?, socketIdentity: UnixSocketPath.Identity?
    ) {
        self.connections = connections
        self.continuation = continuation
        self.channel = channel
        self.socketPath = socketPath
        self.socketIdentity = socketIdentity
    }

    /// The TCP port of the listener, or `nil` for a unix socket.
    public var port: Int? {
        socketPath == nil ? channel.localAddress?.port : nil
    }

    /// Binds the address and starts to accept links.
    ///
    /// It throws `LinkError.addressInUse` when a live listener owns the address.
    /// Two listeners that start at the same time for one stale socket file can both pass the check.
    /// The daemon must hold one lock for its home directory to prevent that.
    public static func bind(_ address: Address, tcp: TCPSettings = .standard) async throws(LinkError) -> NIOListener {
        let (connections, continuation) = AsyncStream<AcceptedLink>.makeStream()
        let isUnix: Bool
        if case .unixSocket = address { isUnix = true } else { isUnix = false }
        let options = isUnix ? [] : tcp.socketOptions
        var bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.backlog, value: acceptBacklog)
            .childChannelOption(ChannelOptions.autoRead, value: false)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let (link, handler) = try NIOLink.install(on: channel)
                    let peer: LinkPeer
                    if isUnix {
                        peer = .unix
                    } else {
                        peer = .tcp(address: channel.remoteAddress?.ipAddress ?? "", port: channel.remoteAddress?.port ?? 0)
                    }
                    // The owner gets the link when the channel is active. Before that, a read has no effect.
                    handler.onActive = { continuation.yield(AcceptedLink(link: link, peer: peer)) }
                }
            }
        for (option, value) in options { bootstrap = bootstrap.childChannelOption(option, value: value) }

        switch address {
        case .tcp(let host, let port):
            // A new daemon can bind the port while connections of the old daemon still end.
            bootstrap = bootstrap.serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            do {
                let channel = try await bootstrap.bind(host: host, port: port).get()
                return NIOListener(
                    connections: connections, continuation: continuation, channel: channel, socketPath: nil, socketIdentity: nil)
            } catch {
                continuation.finish()
                throw NIOFaults.linkError(error, during: "bind \(host):\(port)")
            }
        case .unixSocket(let path):
            do throws(LinkError) {
                let channel = try await bindSocketFile(bootstrap, path: path)
                return NIOListener(
                    connections: connections, continuation: continuation, channel: channel, socketPath: path,
                    socketIdentity: UnixSocketPath.identity(of: path))
            } catch {
                continuation.finish()
                throw error
            }
        }
    }

    /// Applies the file rules of the unix socket and binds it.
    private static func bindSocketFile(_ bootstrap: ServerBootstrap, path: String) async throws(LinkError) -> any Channel {
        try UnixSocketPath.prepareDirectory(UnixSocketPath.directory(of: path))
        try await removeStaleSocket(at: path)
        let channel: any Channel
        do {
            channel = try await bootstrap.bind(unixDomainSocketPath: path).get()
        } catch {
            throw NIOFaults.linkError(error, during: "bind \(path)")
        }
        // The directory has the mode 0700, so no other user can reach the file before this call.
        do throws(LinkError) {
            try UnixSocketPath.protect(path)
        } catch {
            try? await channel.close().get()
            UnixSocketPath.remove(path)
            throw error
        }
        return channel
    }

    /// The stale socket rule: a socket file with no listener goes away, and a live listener is a fault.
    private static func removeStaleSocket(at path: String) async throws(LinkError) {
        switch try UnixSocketPath.existing(at: path) {
        case .nothing:
            return
        case .other:
            throw .io("\(path) exists and is not a socket")
        case .socket:
            var settings = TCPSettings.standard
            settings.connectTimeoutMs = liveCheckTimeoutMs
            do {
                let probe = try await NIOConnector(.unixSocket(path: path), tcp: settings).connect()
                await probe.close()
            } catch {
                guard error.isRefused else { throw .io("the check of the socket \(path) failed: \(error)") }
                UnixSocketPath.remove(path)
                return
            }
            throw .addressInUse("a live listener owns \(path)")
        }
    }

    public func close() async {
        do {
            try await channel.close().get()
        } catch {
            // The channel was closed before.
        }
        if let socketPath { UnixSocketPath.remove(socketPath, onlyIf: socketIdentity) }
        continuation.finish()
    }
}

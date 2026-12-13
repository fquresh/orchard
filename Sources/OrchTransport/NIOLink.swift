import NIOCore
import NIOPosix
import OrchCore

/// Holds the inbound bytes of one channel and gives them to one reader on request.
///
/// The channel has `autoRead` off. The handler asks the socket for bytes only while a reader waits,
/// so the bytes that it holds have a bound: one read cycle of the channel.
/// Each method runs on the event loop of the channel.
final class LinkChannelHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private var held: [UInt8] = []
    private var waiter: EventLoopPromise<[UInt8]?>?
    private var ended = false
    private var readRequested = false
    private var context: ChannelHandlerContext?
    /// Runs one time, when the channel is active.
    var onActive: (() -> Void)?

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        onActive = nil
        ended = true
        deliver()
    }

    func channelActive(context: ChannelHandlerContext) {
        let action = onActive
        onActive = nil
        action?()
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        if let bytes = buffer.readBytes(length: buffer.readableBytes) { held.append(contentsOf: bytes) }
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        readRequested = false
        deliver()
        requestReadIfNeeded()
        context.fireChannelReadComplete()
    }

    func channelInactive(context: ChannelHandlerContext) {
        ended = true
        deliver()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        // A fault of the socket ends the link. The reader gets the bytes that arrived, then the end.
        context.close(promise: nil)
    }

    /// The reader asks for the next bytes. The promise gets `nil` at the end of the link.
    func next(_ promise: EventLoopPromise<[UInt8]?>) {
        guard waiter == nil else {
            // A link has one reader. A second reader gets the end.
            promise.succeed(nil)
            return
        }
        waiter = promise
        deliver()
        requestReadIfNeeded()
    }

    private func deliver() {
        guard let promise = waiter else { return }
        if !held.isEmpty {
            waiter = nil
            let bytes = held
            held = []
            promise.succeed(bytes)
        } else if ended {
            waiter = nil
            promise.succeed(nil)
        }
    }

    private func requestReadIfNeeded() {
        guard waiter != nil, !ended, !readRequested, let context else { return }
        readRequested = true
        context.read()
    }
}

/// A `Link` on a SwiftNIO channel: a TCP connection or a unix socket connection.
///
/// `send` returns when the socket took the bytes. `receive` reads from the socket only while it waits.
public final class NIOLink: Link {
    /// The channel of the link.
    let channel: any Channel
    private let handler: NIOLoopBound<LinkChannelHandler>

    init(channel: any Channel, handler: NIOLoopBound<LinkChannelHandler>) {
        self.channel = channel
        self.handler = handler
    }

    /// Adds the link handler to a channel. It must run on the event loop of the channel.
    static func install(on channel: any Channel) throws -> (link: NIOLink, handler: LinkChannelHandler) {
        let handler = LinkChannelHandler()
        try channel.pipeline.syncOperations.addHandler(handler)
        return (NIOLink(channel: channel, handler: NIOLoopBound(handler, eventLoop: channel.eventLoop)), handler)
    }

    public func send(_ bytes: [UInt8]) async throws(LinkError) {
        do {
            try await channel.writeAndFlush(ByteBuffer(bytes: bytes)).get()
        } catch {
            throw NIOFaults.linkError(error, during: "write")
        }
    }

    public func receive() async -> [UInt8]? {
        let promise = channel.eventLoop.makePromise(of: [UInt8]?.self)
        let handler = self.handler
        channel.eventLoop.execute { handler.value.next(promise) }
        do {
            return try await promise.futureResult.get()
        } catch {
            return nil
        }
    }

    public func close() async {
        do {
            try await channel.close().get()
        } catch {
            // The channel was closed before. That is the state that the caller wants.
        }
    }
}

/// Maps the faults of SwiftNIO and of the system to `LinkError`.
enum NIOFaults {
    static func linkError(_ error: any Error, during step: String) -> LinkError {
        if let error = error as? LinkError { return error }
        if let error = error as? IOError { return linkError(errno: error.errnoCode, text: "\(step): \(error)") }
        if let error = error as? NIOConnectionError {
            let faults = error.connectionErrors.map { linkError($0.error, during: step) }
            if !faults.isEmpty, faults.allSatisfy(\.isRefused) { return .refused("\(step): no listener at \(error.host):\(error.port)") }
            if faults.contains(.timeout) { return .timeout }
            return .io("\(step): no connection to \(error.host):\(error.port): \(error)")
        }
        if let error = error as? ChannelError {
            switch error {
            case .connectTimeout: return .timeout
            case .ioOnClosedChannel, .alreadyClosed, .eof, .outputClosed, .inputClosed: return .closed
            default: return .io("\(step): \(error)")
            }
        }
        return .io("\(step): \(error)")
    }

    static func linkError(errno code: CInt, text: String) -> LinkError {
        switch code {
        case ECONNREFUSED, ENOENT: return .refused(text)
        case ETIMEDOUT: return .timeout
        case EADDRINUSE: return .addressInUse(text)
        case EPIPE, ECONNRESET, ENOTCONN: return .closed
        default: return .io(text)
        }
    }
}

extension TCPSettings {
    /// The socket options of one TCP connection, as pairs of option and value.
    var socketOptions: [(option: ChannelOptions.Types.SocketOption, value: CInt)] {
        var options: [(option: ChannelOptions.Types.SocketOption, value: CInt)] = []
        options.append((ChannelOptions.tcpOption(.tcp_nodelay), noDelay ? 1 : 0))
        options.append((ChannelOptions.socketOption(.so_keepalive), keepalive ? 1 : 0))
        if keepalive {
            options.append((ChannelOptions.tcpOption(.init(rawValue: TCP_KEEPALIVE)), CInt(keepaliveIdleSeconds)))
            options.append((ChannelOptions.tcpOption(.init(rawValue: TCP_KEEPINTVL)), CInt(keepaliveIntervalSeconds)))
            options.append((ChannelOptions.tcpOption(.init(rawValue: TCP_KEEPCNT)), CInt(keepaliveCount)))
        }
        options.append((ChannelOptions.tcpOption(.init(rawValue: TCP_RXT_CONNDROPTIME)), CInt(connectionDropSeconds)))
        return options
    }
}

/// Opens links to one address with SwiftNIO.
public struct NIOConnector: LinkConnector {
    /// Where the daemon listens.
    public enum Target: Sendable, Equatable {
        /// A unix socket file.
        case unixSocket(path: String)
        /// A host name or an IP address, and a TCP port.
        case tcp(host: String, port: Int)
    }

    /// The address of the daemon.
    public let target: Target
    /// The TCP settings. The unix socket uses only the connect time.
    public let tcp: TCPSettings

    /// Creates a connector. It opens no link.
    public init(_ target: Target, tcp: TCPSettings = .standard) {
        self.target = target
        self.tcp = tcp
    }

    public func connect() async throws(LinkError) -> any Link {
        var bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelOption(ChannelOptions.autoRead, value: false)
            .connectTimeout(.milliseconds(tcp.connectTimeoutMs))
        let channel: EventLoopFuture<any Channel>
        switch target {
        case .unixSocket(let path):
            channel = bootstrap.connect(unixDomainSocketPath: path)
        case .tcp(let host, let port):
            for (option, value) in tcp.socketOptions { bootstrap = bootstrap.channelOption(option, value: value) }
            channel = bootstrap.connect(host: host, port: port)
        }
        do {
            return try await channel.flatMap { channel in
                channel.eventLoop.submit { try NIOLink.install(on: channel).link }
            }.get()
        } catch {
            throw NIOFaults.linkError(error, during: "connect")
        }
    }
}

import Foundation
import OrchCore
import OrchTransport

/// The server of the hook socket: it takes the payload of each hook of Claude Code and holds each `PermissionRequest`.
///
/// Guarantees:
/// - Only a `PermissionRequest` waits. Each other event gets an empty reply at once, so a telemetry hook never delays Claude Code.
/// - A request that the daemon cannot hold (bad payload, full table) gets an empty reply: Claude Code asks the user.
/// - When the client closes the connection while its request waits, the request ends as `cancelled`.
/// - A bad or slow client never stops the daemon: each connection has a size limit and a time limit for its request.
public final class HookServer: @unchecked Sendable {
    private let broker: PermissionBroker
    private let onEvent: @Sendable (HookEvent) -> Void
    private let log: @Sendable (String) -> Void
    private let lock = NSLock()
    private var listener: NIOListener?
    private var acceptTask: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    private var connections: Set<Int> = []
    private var nextConnection = 0

    /// The most connections at one time. Reason: the table of held requests has 64 entries; the rest wait for their request to finish.
    static let maxConnections = 96
    /// The time between two checks for expired requests, in milliseconds. Reason: a timeout of 10 minutes needs no finer check.
    static let expiryPeriodMs: UInt64 = 1_000

    /// Creates the server. It listens after `start`.
    /// - Parameter onEvent: gets each parsed event, for telemetry. It runs on a task of the server.
    public init(
        broker: PermissionBroker, onEvent: @escaping @Sendable (HookEvent) -> Void = { _ in },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.broker = broker
        self.onEvent = onEvent
        self.log = log
    }

    /// Binds the socket and starts to accept. Throws `LinkError.addressInUse` when a live listener owns the path.
    public func start(socketPath: String) async throws(LinkError) {
        let bound = try await NIOListener.bind(.unixSocket(path: socketPath))
        let accept = Task { [weak self] in
            for await accepted in bound.connections {
                guard let self else { return }
                self.handleAccepted(accepted.link)
            }
        }
        let expiry = Task { [broker] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.expiryPeriodMs * 1_000_000)
                broker.expire()
            }
        }
        lock.withLock {
            listener = bound
            acceptTask = accept
            expiryTask = expiry
        }
    }

    /// Stops the listener. A held request ends as `cancelled` when its client closes.
    public func stop() async {
        let (bound, accept, expiry) = lock.withLock { () -> (NIOListener?, Task<Void, Never>?, Task<Void, Never>?) in
            let result = (listener, acceptTask, expiryTask)
            listener = nil
            acceptTask = nil
            expiryTask = nil
            return result
        }
        expiry?.cancel()
        accept?.cancel()
        await bound?.close()
        for request in broker.open { broker.cancel(id: request.id) }
    }

    private func handleAccepted(_ link: any Link) {
        let slot: Int? = lock.withLock {
            guard connections.count < Self.maxConnections else { return nil }
            nextConnection += 1
            connections.insert(nextConnection)
            return nextConnection
        }
        guard let slot else {
            Task { await link.close() }
            return
        }
        Task { [weak self] in
            await self?.serve(link)
            self?.lock.withLock { _ = self?.connections.remove(slot) }
        }
    }

    /// Serves one connection: read the request, run it, write the reply, close.
    func serve(_ link: any Link) async {
        defer { Task { await link.close() } }
        guard let payload = await readRequest(link) else { return }
        let event: HookEvent
        switch HookEvent.parse(payload) {
        case .success(let parsed): event = parsed
        case .failure(let error):
            log("hook: a payload was not usable (\(error))")
            return
        }
        onEvent(event)
        guard event.name == HookEvent.Name.permissionRequest else { return }
        guard let ticket = broker.hold(event) else {
            log("hook: the table of held requests is full; the request goes to the terminal")
            return
        }
        // The client sends nothing more. The end of the link means that the hook process is gone.
        // The `defer` above closes the link after the reply, which ends this watcher too.
        let broker = self.broker
        Task {
            while await link.receive() != nil {}
            broker.cancel(id: ticket.id)
        }
        let outcome = await ticket.outcome()
        switch outcome {
        case .decided(let decision):
            try? await link.send(HookReply.bytes(for: decision))
        case .timedOut:
            log("hook: request \(ticket.id) timed out; the terminal asks the user")
        case .cancelled:
            break
        }
    }

    /// Reads one request, with the size limit and the time limit. Returns `nil` for a bad or slow client.
    private func readRequest(_ link: any Link) async -> [UInt8]? {
        // A client that is too slow loses its link: the closed link ends the read below.
        let timer = Task {
            do { try await Task.sleep(nanoseconds: UInt64(HookWire.requestTimeoutMs) * 1_000_000) } catch { return }
            await link.close()
        }
        defer { timer.cancel() }
        var reader = HookWire.RequestReader()
        while let bytes = await link.receive() {
            switch reader.append(bytes) {
            case .needMore: continue
            case .complete(let payload): return payload
            case .invalid: return nil
            }
        }
        return nil
    }
}

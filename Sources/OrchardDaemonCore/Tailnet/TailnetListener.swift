import OrchCore
import OrchTransport

/// The tailnet part of the machine health: what the `machine` entity shows.
public struct TailnetReport: Sendable, Equatable {
    /// The state of Tailscale, or `nil` when the config turns the tailnet listener off.
    public var state: TailnetState?
    /// The `tailnet` entry of the machine health, or `nil` when the listener is off by config.
    public var health: AdapterStatus?
    /// The address and port of the listener, for example `100.64.0.7:23947`, or `nil` when it is closed.
    public var listening: String?

    /// Creates the value.
    public init(state: TailnetState? = nil, health: AdapterStatus? = nil, listening: String? = nil) {
        self.state = state
        self.health = health
        self.listening = listening
    }

    /// The name of the health entry.
    public static let healthName = "tailnet"
}

/// Opens and closes the TCP listener on the tailnet IPv4 address.
///
/// Guarantees:
/// - The listener binds only the IPv4 address of the own node in `100.64.0.0/10`, never a wildcard or another address.
/// - Each `poll` reads the config and the Tailscale state again. When the config turns the listener off, when Tailscale
///   is not `Running`, when the node has a tag, or when the address is absent, the listener is closed and the report says why.
/// - When the address changes, the old listener closes before the new one binds.
/// - A failed bind leaves no listener. The next poll tries again.
/// - The authorizer gets the policy of each poll, and `nil` whenever the listener is closed.
public actor TailnetListener {
    /// The tailnet port of the daemon. The IANA registry lists it as unassigned.
    public static let defaultPort = 23947
    /// The time between two polls and section 3.7: it equals the dead threshold of a link,
    /// and one CLI call costs about 80 ms.
    public static let pollMs: Int64 = 15_000

    /// Binds a TCP listener. Tests bind loopback in place of the tailnet address.
    public typealias Bind = @Sendable (_ host: String, _ port: Int) async throws(LinkError) -> NIOListener

    private let port: Int
    private let status: @Sendable () -> Result<TailscaleStatus, TailscaleError>
    private let settings: @Sendable () -> Result<DaemonConfig, ConfigError>
    private let authorizer: TailnetAuthorizer
    private let bind: Bind
    private let serve: @Sendable (NIOListener) async -> Void
    private let log: @Sendable (String) -> Void
    private var listener: (address: String, listener: NIOListener)?
    private var lastReport = TailnetReport()

    /// Creates the controller. It binds nothing before the first `poll`.
    /// - Parameters:
    ///   - status: runs `tailscale status --json --peers=false`. The call can block; the controller runs it off the pool.
    ///   - settings: reads `config.json` now.
    ///   - serve: gives a new listener to the server.
    public init(
        port: Int = TailnetListener.defaultPort, status: @escaping @Sendable () -> Result<TailscaleStatus, TailscaleError>,
        settings: @escaping @Sendable () -> Result<DaemonConfig, ConfigError>, authorizer: TailnetAuthorizer,
        bind: @escaping Bind = { host, port throws(LinkError) in try await NIOListener.bind(.tcp(host: host, port: port)) },
        serve: @escaping @Sendable (NIOListener) async -> Void, log: @escaping @Sendable (String) -> Void
    ) {
        self.port = port
        self.status = status
        self.settings = settings
        self.authorizer = authorizer
        self.bind = bind
        self.serve = serve
        self.log = log
    }

    /// The report of the last poll.
    public var report: TailnetReport { lastReport }

    /// The local port of the open listener, or `nil`. With port 0 the system picks the port.
    public var boundPort: Int? { listener?.listener.port }

    /// Reads the config and the Tailscale state, then opens, keeps or closes the listener. Returns the new report.
    @discardableResult
    public func poll() async -> TailnetReport {
        let report = await step()
        if report != lastReport { log("tailnet: " + Self.describe(report)) }
        lastReport = report
        return report
    }

    /// Closes the listener. The next `poll` can open it again.
    public func close() async {
        authorizer.update(policy: nil)
        await closeListener()
    }

    private func step() async -> TailnetReport {
        let config: DaemonConfig
        switch settings() {
        case .success(let value): config = value
        case .failure(let error):
            await close()
            return TailnetReport(health: AdapterStatus(name: TailnetReport.healthName, health: .down, detail: "config.json: \(error)"))
        }
        guard config.tailnet else {
            await close()
            return TailnetReport()
        }
        let status = self.status
        let answer = await offloaded { status() }
        let me: TailscaleStatus
        switch answer {
        case .success(let value): me = value
        case .failure(let error): return await down(.absent, "\(error)")
        }
        guard me.isRunning else {
            return await down(Self.state(me.backendState), "Tailscale is \(TextRules.singleLine(me.backendState, maxLength: 32))")
        }
        guard let node = me.selfNode, let userID = node.userID else {
            return await down(.running, "the Tailscale status has no own node or user")
        }
        guard !node.tagged else { return await down(.running, "this node has a tag, so it has no owner to serve") }
        guard let address = node.ipv4 else { return await down(.running, "this node has no tailnet IPv4 address") }

        authorizer.update(policy: TailnetPolicy(ownUserID: userID, allowedNodes: Set(config.allowedNodes)))
        if listener?.address != address {
            await closeListener()
            do throws(LinkError) {
                let opened = try await bind(address, port)
                listener = (address, opened)
                await serve(opened)
            } catch {
                authorizer.update(policy: nil)
                return TailnetReport(
                    state: .running,
                    health: AdapterStatus(name: TailnetReport.healthName, health: .down, detail: "cannot listen on \(address):\(port): \(error)"))
            }
        }
        let endpoint = "\(address):\(port)"
        if config.allowedNodes.isEmpty {
            return TailnetReport(
                state: .running,
                health: AdapterStatus(
                    name: TailnetReport.healthName, health: .degraded, detail: "listening on \(endpoint); allowed_nodes is empty, so each peer is denied"),
                listening: endpoint)
        }
        return TailnetReport(
            state: .running,
            health: AdapterStatus(
                name: TailnetReport.healthName, health: .ok, detail: "listening on \(endpoint); \(config.allowedNodes.count) allowed nodes"),
            listening: endpoint)
    }

    private func down(_ state: TailnetState, _ reason: String) async -> TailnetReport {
        await close()
        return TailnetReport(
            state: state, health: AdapterStatus(name: TailnetReport.healthName, health: .down, detail: reason + "; the daemon serves the unix socket only"))
    }

    private func closeListener() async {
        guard let open = listener else { return }
        listener = nil
        await open.listener.close()
    }

    /// The machine state for a `BackendState`. lists the values.
    static func state(_ backendState: String) -> TailnetState {
        switch backendState {
        case "Running": return .running
        case "NeedsLogin", "NeedsMachineAuth": return .needsLogin
        default: return .stopped
        }
    }

    static func describe(_ report: TailnetReport) -> String {
        guard let health = report.health else { return "off by config" }
        return health.health.wireValue + (health.detail.map { " - " + $0 } ?? "")
    }
}

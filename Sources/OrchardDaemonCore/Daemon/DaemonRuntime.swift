import Dispatch
import Foundation
import OrchCore
import OrchTransport

#if canImport(Darwin)
import Darwin
#endif

/// The parts of a daemon run that a test replaces.
public struct DaemonParts: Sendable {
    /// Runs `claude` and `git`.
    public var runner: any ProcessRunner
    /// Reads the process table.
    public var processTable: any ProcessTable
    /// The clock.
    public var clock: any DaemonClock

    /// Creates the value.
    public init(runner: any ProcessRunner, processTable: any ProcessTable, clock: any DaemonClock) {
        self.runner = runner
        self.processTable = processTable
        self.clock = clock
    }

    #if canImport(Darwin)
    /// The parts of the operating system.
    public static var system: DaemonParts {
        DaemonParts(runner: SystemProcessRunner(), processTable: SystemProcessTable(), clock: SystemClock())
    }
    #endif
}

/// The settings of the tailnet listener. The keys `tailnet` and `allowed_nodes` come from `config.json` at each poll.
public struct TailnetOptions: Sendable {
    /// The TCP port. Tests give 0, so the system picks a free port.
    public var port = TailnetListener.defaultPort
    /// The time between two polls of the Tailscale state.
    public var pollMs = TailnetListener.pollMs
    /// The Tailscale CLI, or `nil` to look for it at each poll with the runner of the daemon.
    public var cli: TailscaleCLI?
    /// Maps the tailnet address to the address that the listener binds, or `nil` for the tailnet address itself.
    /// Only a loopback test sets it.
    public var bindHost: (@Sendable (String) -> String)?

    /// Creates the defaults.
    public init() {}
}

/// The settings of one daemon run.
public struct RuntimeOptions: Sendable {
    /// The home folder. The socket lives in it.
    public var home: DaemonHome
    /// The config.
    public var config: DaemonConfig
    /// The `id`, host and OS of the `machine` entity.
    public var machine: DaemonEngine.MachineFacts
    /// The environment of child processes.
    public var childEnvironment: [String: String]
    /// The protocol timing of the server. Tests give short values.
    public var timing: Timing
    /// The longest time between two ticks with no event. Reason: a missed file event or a process exit
    /// with no file change shows within this time. One tick of 12 sessions costs well below 1 ms.
    public var backstopMs: Int64 = 5_000
    /// The shortest time between two ticks. Reason: a busy transcript writes many lines for each second.
    /// The pause merges their events into one tick, and it keeps the update below the 500 ms target.
    public var minTickGapMs: Int64 = 50
    /// The most paths with a file watch. Each watch holds one file descriptor. The backstop covers the rest.
    public var maxWatches = 256
    /// The tailnet listener.
    public var tailnet = TailnetOptions()

    /// Creates the options.
    public init(
        home: DaemonHome, config: DaemonConfig, machine: DaemonEngine.MachineFacts, childEnvironment: [String: String],
        timing: Timing = .standard
    ) {
        self.home = home
        self.config = config
        self.machine = machine
        self.childEnvironment = childEnvironment
        self.timing = timing
    }
}

/// A running daemon: the engine, the file watches, the timer and the `DaemonServer` on the unix socket.
///
/// Guarantees:
/// - One serial queue runs each engine tick, so the engine needs no lock. A tick never runs on the
///   cooperative thread pool, so a slow `git` or `claude` child cannot block the server.
/// - A change of a watched file starts a tick after at most `minTickGapMs`.
/// - With no event, a tick runs at the time that a timer rule needs, and at least each `backstopMs`.
/// - The tailnet listener opens only when `config.json` turns it on and Tailscale gives an address (`TailnetListener`).
///   Each TCP peer passes `TailnetAuthorizer`. The unix socket works in each case.
/// - `stop` ends the server, closes the listeners, removes the socket file and stops each watch and timer.
public final class DaemonRuntime: @unchecked Sendable {
    /// The server. Tests read its store.
    public let server: DaemonServer
    /// The epoch of this run.
    public let epoch: String
    /// The held `PermissionRequest` hooks. The attention engine reads `open` and `Request.detail` to fill an attention item.
    public let permissions: PermissionBroker

    private let options: RuntimeOptions
    private let engine: DaemonEngine
    private let log: DaemonLog
    private let clock: any DaemonClock
    private let queue: DispatchQueue
    private let listener: NIOListener
    private let trigger: AsyncStream<Void>.Continuation
    private let tailnet: TailnetListener
    private let hookServer: HookServer?
    private var loop: Task<Void, Never>?
    private var tailnetLoop: Task<Void, Never>?
    // The fields below belong to `queue`.
    private var watches: [String: Watch] = [:]
    private var timer: DispatchSourceTimer?
    private var lastSummary = ""
    private var stopped = false

    private final class Watch {
        let source: DispatchSourceFileSystemObject
        let inode: UInt64

        init(source: DispatchSourceFileSystemObject, inode: UInt64) {
            self.source = source
            self.inode = inode
        }
    }

    private init(
        options: RuntimeOptions, engine: DaemonEngine, queue: DispatchQueue, log: DaemonLog, clock: any DaemonClock,
        server: DaemonServer, epoch: String, listener: NIOListener, trigger: AsyncStream<Void>.Continuation, tailnet: TailnetListener,
        hookServer: HookServer?, permissions: PermissionBroker
    ) {
        self.options = options
        self.queue = queue
        self.engine = engine
        self.log = log
        self.clock = clock
        self.server = server
        self.epoch = epoch
        self.listener = listener
        self.trigger = trigger
        self.tailnet = tailnet
        self.hookServer = hookServer
        self.permissions = permissions
    }

    /// Builds the engine, binds the socket, and starts the loop. The first tick runs at once.
    /// Throws `LinkError.addressInUse` when a live daemon owns the socket.
    public static func start(options: RuntimeOptions, parts: DaemonParts, log: DaemonLog) async throws(LinkError) -> DaemonRuntime {
        var claudeOptions = ClaudeCodeOptions(
            claudeHome: options.config.claudeHome, executables: options.config.claudeAgentsCommand ? options.config.claudeBinaries : [],
            environment: options.childEnvironment)
        claudeOptions.maxSessions = 512
        let claude = ClaudeCodeAdapter(options: claudeOptions, runner: parts.runner, processTable: parts.processTable, clock: parts.clock)
        let git = GitPoller(
            options: GitPollerOptions(gitPath: options.config.gitPath, environment: options.childEnvironment), runner: parts.runner,
            clock: parts.clock)
        let agents = StandardAgents.adapters(
            environment: options.childEnvironment, lister: StandardAgents.systemLister, clock: parts.clock)
        let queueTrigger = TriggerBox()
        // The hook path: the broker holds each PermissionRequest, the adapter shows it as Needs you, the server owns the socket.
        let broker = PermissionBroker(clock: parts.clock, onChange: { queueTrigger.yield() })
        let hookServer = HookServer(
            broker: broker, onEvent: { _ in queueTrigger.yield() }, log: { line in log.debug(line) })
        var hookFault: String?
        do {
            try await hookServer.start(socketPath: options.home.hookSocketPath)
        } catch {
            // The daemon still works with no hooks: it shows "limited state detection". The machine entity says why.
            hookFault = "the hook socket did not open: \(error)"
            log.error(hookFault ?? "")
        }
        let hookAdapter = HookAdapter(broker: broker, startupFault: hookFault)
        let engine = DaemonEngine(
            machine: options.machine, adapters: [claude] + agents + [hookAdapter], git: git, clock: parts.clock,
            heldRequests: { broker.open })

        let epoch = UUID().uuidString.lowercased()
        let queue = DispatchQueue(label: "orchard.engine")
        let box = EngineBox(engine: engine, queue: queue)
        let lookup = ServerEntityLookup()
        let herdr = HerdrCLI.locate(environment: options.childEnvironment).map {
            HerdrCLI(executable: $0, runner: parts.runner, environment: options.childEnvironment)
        }
        let audit = AuditLog(path: options.home.auditPath)
        let router = CommandRouter(
            broker: broker, lookup: lookup, herdr: herdr, processTable: parts.processTable, signals: SystemSignaler(),
            timer: SystemControlTimer(),
            diff: WorktreeDiff(gitPath: options.config.gitPath, environment: options.childEnvironment, runner: parts.runner),
            audit: audit, clock: parts.clock,
            handlers: AttentionCommands.handlers(box: box, audit: audit, clock: parts.clock, trigger: { queueTrigger.yield() }),
            maxControl: Limits.standard.maxControl, log: { line in log.info(line) })
        let cli: @Sendable () -> TailscaleCLI? = { [tailnet = options.tailnet, runner = parts.runner, environment = options.childEnvironment] in
            tailnet.cli ?? TailscaleCLI.locate(environment: environment, runner: runner)
        }
        let authorizer = TailnetAuthorizer(
            whois: { address, port in cli().map { $0.whois(address: address, port: port) } ?? .failure(.notFound) },
            clock: parts.clock, log: { line in log.info(line) })
        let server = DaemonServer(
            configuration: ServerHub.Configuration(
                daemon: DaemonInfo(
                    version: OrchardDaemonInfo.version, machineID: options.machine.id, epoch: epoch, os: options.machine.os,
                    startedMs: parts.clock.wallMs()),
                timing: options.timing),
            handlers: DaemonServer.Handlers(
                authorize: { peer in await authorizer.authorize(peer) },
                command: { request in await router.handle(request) },
                streams: makeStreams(options: options, runner: parts.runner, box: box, log: log),
                log: { line in log.debug("server: " + line) }))
        lookup.bind(server)
        let listener: NIOListener
        do {
            listener = try await NIOListener.bind(.unixSocket(path: options.home.socketPath))
        } catch {
            await hookServer.stop()
            throw error
        }
        await server.serve(listener)

        // Only the tailnet keys of the file matter here, so the user home of the child environment is enough.
        let userHome = options.childEnvironment["HOME"] ?? NSHomeDirectory()
        let bindHost = options.tailnet.bindHost
        let tailnet = TailnetListener(
            port: options.tailnet.port,
            status: { cli().map { $0.selfStatus() } ?? .failure(.notFound) },
            settings: { [home = options.home] in home.loadConfig(userHome: userHome) }, authorizer: authorizer,
            bind: { host, port throws(LinkError) in try await NIOListener.bind(.tcp(host: bindHost?(host) ?? host, port: port)) },
            serve: { opened in await server.serve(opened) }, log: { line in log.info(line) })

        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        queueTrigger.set(continuation)
        let runtime = DaemonRuntime(
            options: options, engine: engine, queue: queue, log: log, clock: parts.clock, server: server, epoch: epoch,
            listener: listener, trigger: continuation, tailnet: tailnet, hookServer: hookFault == nil ? hookServer : nil, permissions: broker)
        runtime.loop = Task { await runtime.run(stream) }
        runtime.tailnetLoop = Task { await runtime.runTailnet() }
        continuation.yield()
        log.info("orchard \(OrchardDaemonInfo.version) listens on the unix socket; epoch \(epoch)")
        if hookFault == nil { log.info("hook socket: \(options.home.hookSocketPath)") }
        return runtime
    }

    /// The streams of the daemon: `term` through herdr when herdr is installed, and `timeline` from the adapters.
    private static func makeStreams(
        options: RuntimeOptions, runner: any ProcessRunner, box: EngineBox, log: DaemonLog
    ) -> StreamRouter {
        let term = HerdrCLI.locate(environment: options.childEnvironment).map { herdrPath in
            TerminalStreamProvider(
                source: HerdrPaneSource(executable: herdrPath, runner: runner, environment: options.childEnvironment),
                resolve: { id in await box.read { $0.pane(ofAgent: id) } },
                log: { line in log.debug("term: " + line) })
        }
        let timeline = TimelineStreamProvider(
            source: CompositeTimelineSource([
                SnapshotTimelineSource { id in await box.read { $0.claudeTimeline(entityID: id) } },
                TranscriptTimelineSource(formats: [.pi]) { id in await box.read { $0.transcriptLocation(entityID: id) } },
            ]),
            isLive: { id in await box.read { $0.isLive(agentID: id) } },
            log: { line in log.debug("timeline: " + line) })
        return StreamRouter(term: term, timeline: timeline)
    }

    /// Polls the tailnet state now and returns the report. The loop also polls each `TailnetOptions.pollMs`.
    @discardableResult
    public func pollTailnet() async -> TailnetReport {
        let report = await tailnet.poll()
        queue.async { self.engine.setTailnet(report) }
        trigger.yield()
        return report
    }

    /// The local port of the tailnet listener, or `nil` when it is closed.
    public func tailnetPort() async -> Int? {
        await tailnet.boundPort
    }

    /// Asks for a tick now.
    public func poke() {
        trigger.yield()
    }

    /// Stops the daemon run. A second call does nothing.
    public func stop() async {
        let first: Bool = queue.sync {
            if stopped { return false }
            stopped = true
            timer?.cancel()
            timer = nil
            for watch in watches.values { watch.source.cancel() }
            watches = [:]
            return true
        }
        guard first else { return }
        trigger.finish()
        tailnetLoop?.cancel()
        await tailnetLoop?.value
        await tailnet.close()
        loop?.cancel()
        await loop?.value
        await hookServer?.stop()
        await server.shutdown()
        await listener.close()
        log.info("orchard stopped")
    }

    // MARK: - The loop

    private func runTailnet() async {
        while !Task.isCancelled {
            await pollTailnet()
            try? await Task.sleep(nanoseconds: UInt64(max(1, options.tailnet.pollMs)) * 1_000_000)
        }
    }

    private func run(_ stream: AsyncStream<Void>) async {
        for await _ in stream {
            if Task.isCancelled { break }
            let result: (tick: EngineTick, summary: String?)? = await withCheckedContinuation { continuation in
                queue.async {
                    guard !self.stopped else { return continuation.resume(returning: nil) }
                    let tick = self.engine.tick()
                    let summary = self.engine.summary(of: tick)
                    // The log gets a line only when a count or a health value changed.
                    let changed = summary != self.lastSummary
                    self.lastSummary = summary
                    continuation.resume(returning: (tick, changed ? summary : nil))
                }
            }
            guard let result else { break }
            let tick = result.tick
            await server.publish(tick.changes)
            if let summary = result.summary { log.info(summary) }
            queue.async { self.arm(tick) }
            if tick.moreWork { trigger.yield() }
            try? await Task.sleep(nanoseconds: UInt64(options.minTickGapMs) * 1_000_000)
        }
    }

    /// Sets the file watches and the timer for the next tick. Runs on `queue`.
    private func arm(_ tick: EngineTick) {
        guard !stopped else { return }
        updateWatches(tick.watchPaths)
        var delay = options.backstopMs
        if let wake = tick.wakeAt { delay = min(delay, max(0, wake - clock.now())) }
        if timer == nil {
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.setEventHandler { [weak self] in self?.trigger.yield() }
            source.resume()
            timer = source
        }
        // A leeway of 10% lets the system merge wakeups, which saves energy on a laptop.
        timer?.schedule(
            deadline: .now() + .milliseconds(Int(delay)), repeating: .never, leeway: .milliseconds(Int(max(1, delay / 10))))
    }

    /// Opens a watch for each new path and for each path whose file changed its inode, and closes the rest.
    private func updateWatches(_ paths: [String]) {
        var wanted: [String: UInt64] = [:]
        for path in paths where wanted.count < options.maxWatches {
            if let status = FileIO.status(path) { wanted[path] = status.inode }
        }
        for (path, watch) in watches where wanted[path] != watch.inode {
            watch.source.cancel()
            watches[path] = nil
        }
        for (path, inode) in wanted where watches[path] == nil {
            let fd = open(path, O_EVTONLY | O_CLOEXEC)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .link, .revoke], queue: queue)
            source.setEventHandler { [weak self] in self?.trigger.yield() }
            source.setCancelHandler { close(fd) }
            source.resume()
            watches[path] = Watch(source: source, inode: inode)
        }
    }
}

/// The engine and its queue, for the command handlers and the stream closures that run on other tasks.
/// Each call goes through the queue, so the engine stays on one thread.
final class EngineBox: @unchecked Sendable {
    private let engine: DaemonEngine
    private let queue: DispatchQueue

    init(engine: DaemonEngine, queue: DispatchQueue) {
        self.engine = engine
        self.queue = queue
    }

    func markSeen(agentID: String) {
        queue.async { self.engine.markSeen(agentID: agentID) }
    }

    /// Runs `body` on the engine queue and returns its value.
    func read<T: Sendable>(_ body: @escaping @Sendable (DaemonEngine) -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: body(self.engine)) }
        }
    }
}

/// The trigger of the loop, set after the server exists.
private final class TriggerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<Void>.Continuation?

    func set(_ value: AsyncStream<Void>.Continuation) {
        lock.withLock { continuation = value }
    }

    func yield() {
        _ = lock.withLock { continuation }?.yield()
    }
}

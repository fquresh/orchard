// The session of the app: the store, the clock and the daemon links. The app target creates one and shows its views.
import Foundation
import OrchCore
import OrchTransport
import Synchronization

/// The running state of the app: one store, one clock that ticks, one link for each daemon, the discovery of the
/// tailnet, and the monitor of sleep, wake and the network path.
public final class FleetSession {
    /// The store of the fleet.
    public let store: FleetStore
    /// The link to the daemon on this Mac.
    public let localLink: DaemonLink
    /// The links to each daemon.
    public let connections: FleetConnections
    /// The commands and the streams of the fleet.
    public let actions: FleetActions
    /// The runner of the card buttons and the card menu. The app sets it on the fleet window.
    public let cardActions: FleetCardActions
    private let discovery: TailnetDiscovery
    private let monitor: FleetSystemMonitor
    private let defaults: UserDefaults
    private let reportURL: URL
    private var lastReportedEventCount = -1
    private var lastReport: TimeInterval = -100
    private var timer: Timer?
    private var deferredStarted = false
    private var attention: AttentionSurfaces?

    /// The app version that `hello` names when the bundle gives none (a binary run outside the bundle).
    static let fallbackVersion = "0.2.0"

    /// The time between 2 ticks of the UI clock. Reason: one second is the smallest unit of an age text.
    static let clockTickSeconds: TimeInterval = 1
    /// The tolerance of the clock timer. Reason: the system can then join the tick with other timers.
    static let clockToleranceSeconds: TimeInterval = 0.1

    /// Creates the session and its store. Call `start` to connect.
    /// - Parameters:
    ///   - environment: the environment of the process. `ORCHARD_SOCKET` replaces the socket path.
    ///   - home: the home directory.
    ///   - defaults: the user defaults that hold the view mode at launch and the manual hosts.
    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment, home: String = NSHomeDirectory(),
        defaults: UserDefaults = .standard
    ) {
        FleetTrace.mark("session.init")
        let store = FleetStore(clock: FleetClock(nowMs: FleetSession.wallClockMs()))
        self.store = store
        let historyURL = ChangeHistoryPersistence.fileURL(environment: environment, home: home)
        let historyQueue = DispatchQueue(label: "dev.orchard.history", qos: .utility)
        historyQueue.async { [weak store] in
            let saved = ChangeHistoryPersistence.load(from: historyURL)
            DispatchQueue.main.async { [weak store] in
                guard let store else { return }
                let pending = !store.changeHistory.events.isEmpty || store.changeHistory.reviewedAtMs != nil
                if let saved { store.loadHistory(from: saved) }
                store.historyPersistHandler = { snapshot in
                    historyQueue.async {
                        do { try ChangeHistoryPersistence.save(snapshot, to: historyURL) }
                        catch { NSLog("Orchard could not save change history.") }
                    }
                }
                if pending { store.historyPersistHandler?(store.changeHistory.snapshot) }
            }
        }
        self.defaults = defaults
        reportURL = LocalReport.fileURL(environment: environment, home: home)
        store.viewMode = FleetPreferences.viewMode(in: defaults)
        let path = DaemonEndpoint.localSocketPath(environment: environment, home: home)
        store.addDaemon(id: .local, endpoint: Format.tildePath(path, home: home), fallbackName: "This Mac")
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? FleetSession.fallbackVersion
        // Each link has its own instance, so 2 links to one daemon never replace each other (core API, "Daemon side").
        localLink = DaemonLink(id: .local, socketPath: path, version: version, instance: UUID().uuidString, store: store)
        let connections = FleetConnections(store: store) { spec in
            DaemonLink(
                id: spec.id, target: .tcp(host: spec.host, port: spec.port), version: version, instance: UUID().uuidString,
                store: store)
        }
        self.connections = connections
        let localClient = localLink.client
        let actions = FleetActions(store: store) { [weak connections] id in
            id == .local ? localClient : (connections?.driver(id) as? DaemonLink)?.client
        }
        self.actions = actions
        cardActions = FleetCardActions(store: store, actions: actions)
        store.actions = actions
        store.timelineSource = actions.timelineSource
        // Discovery delivers each result before starting the next scan.
        let selfName = Mutex<String?>(nil)
        discovery = TailnetDiscovery(
            read: {
                let info = await TailscaleCLI.readSelfInfo(environment: environment)
                selfName.withLock { $0 = info.selfName }
                return info.scan
            },
            deliver: { [weak connections, weak store] state in
                store?.tailnetSelfName = selfName.withLock { $0 }
                store?.tailnetSummary = state.summary
                connections?.apply(tailnet: state)
            })
        monitor = FleetSystemMonitor { [weak connections, weak store] event in
            switch event {
            case .willSleep, .screenLocked: store?.noteAwayStarted(atMs: FleetSession.wallClockMs())
            case .didWake, .screenUnlocked: store?.noteReturned(atMs: FleetSession.wallClockMs())
            case .pathChanged: break
            }
            connections?.handle(event)
        }
        connections.refreshDiscovery = { [weak discovery] in discovery?.refresh() }
        store.retryHandler = { [weak connections] in connections?.retryAll() }
        store.manualHosts = FleetPreferences.manualHosts(in: defaults)
        store.manualHostsHandler = { [weak connections, defaults] hosts in
            FleetPreferences.setManualHosts(hosts, in: defaults)
            connections?.setManualHosts(hosts)
        }
    }

    /// Starts the clock, the links, the discovery and the monitor. A second call changes nothing.
    public func start() {
        startLink()
        startDeferred()
    }

    /// Starts the clock and the link to the daemon of this Mac. The app calls it before its first view, so the first
    /// replica arrives while the window builds. A second call changes nothing.
    public func startLink() {
        guard timer == nil else { return }
        FleetTrace.mark("session.start")
        connections.addLocal(id: .local, driver: localLink)
        let timer = Timer(timeInterval: FleetSession.clockTickSeconds, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.store.frames.tick(nowMs: FleetSession.wallClockMs())
                let time = ProcessInfo.processInfo.systemUptime
                let elapsed = time - self.lastReport
                if self.defaults.bool(forKey: LocalReport.key),
                   elapsed >= 15 || (elapsed >= 2 && self.store.changeHistory.events.count != self.lastReportedEventCount) {
                    self.publishReport(at: time)
                }
            }
        }
        timer.tolerance = FleetSession.clockToleranceSeconds
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Waits for the first replica of the local link and applies it, for at most `limit` seconds.
    /// The app calls it after `startLink()` and before its first view, so the first frame of the window shows the fleet.
    /// The main thread blocks during the wait. Reason: AppKit builds the window in one long run loop turn, so a replica
    /// that arrives during the build waits for the next turn and costs a second full layout.
    /// - Returns: `true` when the store settled: it has agents, or the link is live or says that no daemon runs.
    @discardableResult
    public func waitForFirstReplica(limit: TimeInterval = FleetSession.firstReplicaWait) -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + limit
        while true {
            store.frames.flush()
            if store.launch.isSettled() { break }
            guard ProcessInfo.processInfo.systemUptime < end else { return false }
            Thread.sleep(forTimeInterval: FleetSession.firstReplicaPoll)
        }
        FleetTrace.mark("session.firstReplicaApplied")
        return true
    }

    /// The longest wait for the first replica before the first view. Reason: a local daemon answers in about 50 ms;
    /// a longer wait would delay the window more than a second layout costs.
    public static let firstReplicaWait: TimeInterval = 0.25
    /// The time between 2 checks of the wait. Reason: short against the wait, long enough to leave the CPU to the link.
    static let firstReplicaPoll: TimeInterval = 0.002

    /// Starts the remote links, the tailnet discovery and the monitor of sleep and network. The app calls it after
    /// the first fleet frame (`FleetLaunchGate`). A second call changes nothing.
    public func startDeferred() {
        guard !deferredStarted else { return }
        deferredStarted = true
        FleetTrace.mark("session.startDeferred")
        connections.setManualHosts(store.manualHosts)
        discovery.start()
        monitor.start()
        if defaults.bool(forKey: LocalReport.key) {
            publishReport(at: ProcessInfo.processInfo.systemUptime)
        }
    }

    private func publishReport(at time: TimeInterval) {
        lastReport = time
        lastReportedEventCount = store.changeHistory.events.count
        LocalReport.publish(store.localReport(), to: reportURL)
    }

    /// Stops the clock, the discovery, the monitor and each link.
    public func stop() {
        attention?.stop()
        attention = nil
        timer?.invalidate()
        timer = nil
        discovery.stop()
        monitor.stop()
        connections.stopAll()
        LocalReport.removeSync(at: reportURL)
    }

    /// Starts the menu bar item, the notifications and the Dock badge. A second call changes nothing.
    /// - Parameter showFleetWindow: brings the fleet window to the front. The popover and a notification call it.
    public func startAttention(showFleetWindow: @escaping () -> Void) {
        guard attention == nil else { return }
        let source = FleetStoreAttentionSource(store: store, actions: actions)
        source.showFleetWindow = showFleetWindow
        let surfaces = AttentionSurfaces(source: source, openFleet: showFleetWindow)
        surfaces.start()
        attention = surfaces
    }

    static func wallClockMs() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1_000).rounded())
    }
}

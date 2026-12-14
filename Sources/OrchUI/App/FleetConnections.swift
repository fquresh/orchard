// The links of the app to each daemon: this Mac, the peers of the tailnet, and the manual hosts.
// FleetConnections owns the links and makes them follow the plan. TailnetDiscovery runs the CLI.
// FleetSystemMonitor turns sleep, wake and network changes into events.
import AppKit
import Foundation
import Network
import OrchCore
import Synchronization

/// An event of the Mac that changes what the links must do.
public nonisolated enum FleetSystemEvent: Sendable, Equatable {
    /// The Mac goes to sleep (`NSWorkspace.willSleepNotification`).
    case willSleep
    /// The Mac woke up (`NSWorkspace.didWakeNotification`).
    case didWake
    case screenLocked, screenUnlocked
    /// The network path changed. `satisfied` is `true` when a path to the network exists now.
    case pathChanged(satisfied: Bool)
}

/// The links of the app to the daemons.
///
/// Guarantees:
/// - Each remote link of the plan (`RemoteLinkPlan.make`) has one driver and one link of the store. No other link exists.
/// - A link that leaves the plan stops, and its device leaves the store. A link whose address changes is made again.
/// - A wake or a path change to `satisfied` skips the backoff of each link one time, and runs the discovery again.
/// - Each call runs on the main actor and returns at once. The drivers do the work off the main actor.
public final class FleetConnections {
    /// The store that shows the links.
    public let store: FleetStore
    /// The remote links in the order of the plan.
    public private(set) var specs: [RemoteLinkSpec] = []
    /// The last tailnet state, or `nil` before the first run of the discovery.
    public private(set) var tailnet: TailnetScan?
    /// The hosts of the settings.
    public private(set) var manualHosts: [ManualHost] = []
    /// Runs the discovery again now. The session sets it.
    public var refreshDiscovery: (() -> Void)?

    private let makeLink: (RemoteLinkSpec) -> any FleetLinkDriver
    private var local: (id: DaemonID, driver: any FleetLinkDriver)?
    private var drivers: [DaemonID: any FleetLinkDriver] = [:]

    /// Creates the connections. They make no link before an input arrives.
    /// - Parameter makeLink: makes the driver of a new remote link. The driver does not start before `start()`.
    public init(store: FleetStore, makeLink: @escaping (RemoteLinkSpec) -> any FleetLinkDriver) {
        self.store = store
        self.makeLink = makeLink
    }

    /// Adds the link to the daemon of this Mac and starts it. The store must have the link `id`.
    public func addLocal(id: DaemonID, driver: any FleetLinkDriver) {
        guard local == nil else { return }
        local = (id, driver)
        driver.start()
    }

    /// The driver of a remote link, or `nil`.
    public func driver(_ id: DaemonID) -> (any FleetLinkDriver)? {
        drivers[id]
    }

    /// Takes a new tailnet state and makes the links follow the plan.
    public func apply(tailnet state: TailnetScan) {
        tailnet = state
        reconcile()
    }

    /// Takes the hosts of the settings and makes the links follow the plan.
    public func setManualHosts(_ hosts: [ManualHost]) {
        guard hosts != manualHosts else { return }
        manualHosts = hosts
        reconcile()
    }

    /// Reacts to an event of the Mac.
    public func handle(_ event: FleetSystemEvent) {
        switch event {
        case .screenLocked, .screenUnlocked:
            break
        case .willSleep:
            for driver in allDrivers { driver.willSleep() }
        case .didWake:
            for driver in allDrivers { driver.trigger(.wake) }
            refreshDiscovery?()
        case .pathChanged(let satisfied):
            guard satisfied else { return }
            for driver in allDrivers { driver.trigger(.pathSatisfied) }
            refreshDiscovery?()
        }
    }

    /// Asks each link to dial now, and runs the discovery again.
    public func retryAll() {
        for driver in allDrivers { driver.trigger(.userRetry) }
        refreshDiscovery?()
    }

    /// Stops each link. The store keeps the data.
    public func stopAll() {
        for driver in allDrivers { driver.stop() }
    }

    private var allDrivers: [any FleetLinkDriver] {
        (local.map { [$0.driver] } ?? []) + specs.compactMap { drivers[$0.id] }
    }

    private func reconcile() {
        let next = RemoteLinkPlan.make(tailnet: tailnet, manual: manualHosts, current: specs)
        let nextByID = Dictionary(next.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for old in specs {
            let kept = nextByID[old.id].map { !old.needsNewLink(for: $0) } ?? false
            if !kept {
                drivers.removeValue(forKey: old.id)?.stop()
                store.removeDaemon(id: old.id)
            }
        }
        let previous = Dictionary(specs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for spec in next {
            if let driver = drivers[spec.id] {
                if previous[spec.id]?.isOnline != spec.isOnline { driver.setPeerOnline(spec.isOnline) }
                continue
            }
            store.addDaemon(id: spec.id, endpoint: spec.endpoint, fallbackName: spec.name, port: spec.port)
            let driver = makeLink(spec)
            drivers[spec.id] = driver
            if !spec.isOnline { driver.setPeerOnline(false) }
            driver.start()
        }
        specs = next
        store.discoveryNote = discoveryNote
    }

    /// The note for the UI when Tailscale does not run and a device of the tailnet has a link.
    private var discoveryNote: String? {
        guard let tailnet, tailnet.peers == nil else { return nil }
        guard specs.contains(where: { $0.source != .manual }) else { return nil }
        return tailnet.summary
    }
}

/// Runs `tailscale status --json` at start, each `interval`, and on request.
///
/// Guarantees: one run at a time. A request during a run gives one more run after it, not one for each request.
/// The CLI and the parser run off the main actor. Only the result hops to the main actor.
public final class TailnetDiscovery {
    /// The time between 2 runs.
    public static let interval: Duration = .seconds(60)

    private let read: @Sendable () async -> TailnetScan
    private let deliver: (TailnetScan) -> Void
    private var isRunning = false
    private var isPending = false
    private var timer: Task<Void, Never>?

    /// Creates the discovery.
    /// - Parameters:
    ///   - read: reads the tailnet state. It runs off the main actor.
    ///   - deliver: takes each result on the main actor.
    public init(read: @escaping @Sendable () async -> TailnetScan, deliver: @escaping (TailnetScan) -> Void) {
        self.read = read
        self.deliver = deliver
    }

    /// Runs now, then each `interval`. A second call changes nothing.
    public func start() {
        guard timer == nil else { return }
        refresh()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: TailnetDiscovery.interval)
                guard !Task.isCancelled else { return }
                self?.refresh()
            }
        }
    }

    /// Stops the timer. A run that started still delivers its result.
    public func stop() {
        timer?.cancel()
        timer = nil
    }

    /// Runs the discovery now, or one time after the run that is in progress.
    public func refresh() {
        guard !isRunning else {
            isPending = true
            return
        }
        isRunning = true
        let read = self.read
        Task.detached { [weak self] in
            let state = await read()
            await self?.finish(state)
        }
    }

    private func finish(_ state: TailnetScan) {
        isRunning = false
        deliver(state)
        if isPending {
            isPending = false
            refresh()
        }
    }
}

/// Watches sleep, wake and the network path, and gives each change as one `FleetSystemEvent` on the main actor.
///
/// `NWPathMonitor` is a hint only. The first path value is the state at start, not a change,
/// so it gives no event. Each later value with another status or other interfaces gives one event.
public final class FleetSystemMonitor {
    private let handler: (FleetSystemEvent) -> Void
    private var screenObservers: [NSObjectProtocol] = []
    private var observers: [NSObjectProtocol] = []
    private var pathMonitor: NWPathMonitor?
    private let queue = DispatchQueue(label: "dev.orchard.app.path")

    /// Creates the monitor. It watches nothing before `start()`.
    public init(handler: @escaping (FleetSystemEvent) -> Void) {
        self.handler = handler
    }

    /// Starts to watch. A second call changes nothing.
    public func start() {
        guard pathMonitor == nil else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handler(.willSleep) }
            })
        observers.append(
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handler(.didWake) }
            })
        let distributed = DistributedNotificationCenter.default()
        let notifications: [(String, FleetSystemEvent)] = [
            ("com.apple.screenIsLocked", .screenLocked), ("com.apple.screenIsUnlocked", .screenUnlocked),
        ]
        for (name, event) in notifications {
            screenObservers.append(
                distributed.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handler(event) }
                })
        }
        let monitor = NWPathMonitor()
        let last = Mutex<String?>(nil)
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = FleetSystemMonitor.signature(of: path)
            let changed = last.withLock { value -> Bool in
                defer { value = signature }
                return value != nil && value != signature
            }
            guard changed else { return }
            let satisfied = path.status == .satisfied
            Task { @MainActor in self?.handler(.pathChanged(satisfied: satisfied)) }
        }
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    /// Stops to watch.
    public func stop() {
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observers = []
        for observer in screenObservers { DistributedNotificationCenter.default().removeObserver(observer) }
        screenObservers = []
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    /// The parts of a path that make a change: the status and the kinds of the interfaces.
    nonisolated static func signature(of path: NWPath) -> String {
        let kinds = path.availableInterfaces.map { "\($0.type)" }.sorted().joined(separator: ",")
        return "\(path.status)|\(kinds)"
    }
}

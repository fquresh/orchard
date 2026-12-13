// Posts a notification for each new attention item, within the rules of `NotificationPolicy`.
import Foundation

/// Reads an `AttentionSource` and posts notifications.
///
/// The notifier asks for permission only when the first notification is due, never at launch.
/// A response of the user (Approve, Deny, Open) runs a command on the source.
@MainActor
public final class AttentionNotifier {
    /// Starts a timer for the rate limit and returns a function that stops it. A test replaces it.
    public typealias WakeScheduler = @MainActor (_ delay: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> @MainActor () -> Void

    private let source: any AttentionSource
    private let client: any AttentionNotificationClient
    private let defaults: UserDefaults
    private let clock: @MainActor () -> Date
    private let scheduleWake: WakeScheduler

    private var policy = NotificationPolicy()
    private var loop: ObservationLoop<[AttentionEntry]>?
    private var cancelWake: (@MainActor () -> Void)?
    private var deliveryChain: Task<Void, Never>?
    private var lastItems: [AttentionEntry] = []

    /// The default timer: one sleep on the main actor, with the cancel function that ends it.
    public static let systemWakeScheduler: WakeScheduler = { delay, fire in
        let task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(max(0, delay)))
            if !Task.isCancelled { fire() }
        }
        return { task.cancel() }
    }

    /// Creates the notifier. The defaults hold the preference `AttentionPreferences.notificationsKey`.
    public init(
        source: any AttentionSource, client: any AttentionNotificationClient, defaults: UserDefaults = .standard,
        clock: @escaping @MainActor () -> Date = { Date() }, scheduleWake: @escaping WakeScheduler = AttentionNotifier.systemWakeScheduler
    ) {
        self.source = source
        self.client = client
        self.defaults = defaults
        self.clock = clock
        self.scheduleWake = scheduleWake
    }

    /// Registers the actions and starts to follow the source. It does not ask for permission.
    public func start() {
        guard loop == nil else { return }
        client.activate { [weak self] itemID, command in self?.respond(itemID: itemID, command: command) }
        let source = self.source
        loop = ObservationLoop(read: { source.items }, apply: { [weak self] items in self?.process(items) })
    }

    /// Stops. A notification in the center stays.
    public func stop() {
        loop?.cancel()
        loop = nil
        cancelWake?()
        cancelWake = nil
    }

    /// Waits until each delivery that started has ended. A test uses it.
    public func flush() async {
        await deliveryChain?.value
    }

    /// Looks at the items again. The wake timer calls it.
    func wake() {
        cancelWake = nil
        process(lastItems)
    }

    private func process(_ items: [AttentionEntry]) {
        lastItems = items
        let plan = policy.evaluate(
            items: items, now: clock(), enabled: AttentionPreferences.notificationsEnabled(in: defaults))
        client.withdraw(ids: plan.withdraw)
        cancelWake?()
        cancelWake = nil
        if let wakeAt = plan.wakeAt {
            cancelWake = scheduleWake(max(0, wakeAt.timeIntervalSince(clock()))) { [weak self] in self?.wake() }
        }
        guard !plan.post.isEmpty else { return }
        let requests = plan.post.map(AttentionNotificationRequest.init)
        let previous = deliveryChain
        let client = self.client
        let source = self.source
        deliveryChain = Task { @MainActor in
            await previous?.value
            await Self.deliver(requests, with: client) { id in source.items.contains { $0.id == id } }
        }
    }

    /// Asks for permission once, when the state is not decided, and then posts.
    /// The permission prompt can wait for the user for a long time. So the delivery posts only the items
    /// that are still open when it can post. A notification of a resolved item would stay in the center.
    private static func deliver(
        _ requests: [AttentionNotificationRequest], with client: any AttentionNotificationClient,
        isOpen: @MainActor (String) -> Bool
    ) async {
        var state = await client.authorization()
        if state == .notDetermined {
            state = await client.requestAuthorization() ? .allowed : .denied
        }
        guard state == .allowed else { return }
        for request in requests where isOpen(request.id) { await client.post(request) }
    }

    private func respond(itemID: String, command: AttentionCommand) {
        let source = self.source
        Task { _ = await source.perform(command, on: itemID) }
    }
}

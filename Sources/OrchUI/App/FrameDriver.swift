// One store update for each display frame.
// Each link prepares its batches off the main actor and puts them in its `BatchCoalescer`.
// The `FleetFrameDriver` drains each coalescer once in a display-link callback and calls `FleetStore.applyFrame` once.
import AppKit
import OrchCore
import os
import Synchronization

/// The signposts of the fleet path: `link.batch`, `store.apply`, `layout.rebuild`, `frame.update`.
/// Read them with `log stream --level debug --predicate 'subsystem == "dev.orchard.app" AND category == "fleet"'`.
public nonisolated enum FleetSignposts {
    /// The signposter of the fleet path.
    public static let signposter = OSSignposter(subsystem: "dev.orchard.app", category: "fleet")
}

/// Asks the main actor for one frame. Any thread can call `request`; the main actor gets one wake for each
/// run of requests until the frame clears it.
nonisolated final class FrameRequest: Sendable {
    private let requested = Mutex(false)
    private let wake: @MainActor @Sendable () -> Void

    init(wake: @escaping @MainActor @Sendable () -> Void) {
        self.wake = wake
    }

    /// Asks for a frame. A second call before the frame does nothing.
    func request() {
        let first = requested.withLock { value -> Bool in
            defer { value = true }
            return !value
        }
        guard first else { return }
        let wake = self.wake
        DispatchQueue.main.async { MainActor.assumeIsolated { wake() } }
    }

    /// The frame starts: a later `request` wakes the main actor again.
    func clear() {
        requested.withLock { $0 = false }
    }
}

/// The fields of an agent that decide its section, its order and its groups. A change of one of them is urgent.
nonisolated struct AgentOrderKey: Equatable, Sendable {
    var state: AgentState
    var substate: AgentSubstate?
    var confidence: Confidence?
    var sinceMs: Int64?
    var harness: String
    var worktree: String?

    init(_ record: AgentRecord) {
        state = record.state
        substate = record.substate
        confidence = record.confidence
        sinceMs = record.sinceMs
        harness = record.harness
        worktree = record.worktree
    }
}

/// The fields of a link status that the user sees at once: the state, its start, the dials, the daemon and the end.
/// The frame times, the `pong` time and the round trip change with each frame, so they are not urgent.
nonisolated struct LinkStatusKey: Equatable, Sendable {
    var state: LinkState
    var since: Instant
    var attempt: Int
    var daemon: DaemonInfo?
    var features: [String]
    var lastEnd: LinkEndReason?
    var nextDialAt: Instant?

    init(_ status: LinkStatus) {
        state = status.state
        since = status.since
        attempt = status.attempt
        daemon = status.daemon
        features = status.features
        lastEnd = status.lastEnd
        nextDialAt = status.nextDialAt
    }
}

/// Merges the prepared batches of one link until the frame that applies them.
///
/// Guarantees:
/// - `submit` decodes and cleans the batch on the calling thread, never on the main actor.
/// - The order of the batches stays, and no batch is lost before `cancel()`.
/// - A batch is urgent when it brings a new link status, the content, an attention item, a worktree, a machine,
///   a removal, or an order field of an agent. Each other batch changes display fields only.
/// - After `cancel()` on the main actor, no batch reaches the store.
nonisolated final class BatchCoalescer: Sendable {
    private struct State {
        var pending: PreparedBatch?
        var isUrgent = false
        var isCancelled = false
        /// The order fields of each agent that this link sent, to tell an urgent change from a display change.
        var orders: [String: AgentOrderKey] = [:]
        /// The last link status. Each replica batch repeats the status, so only a new status is urgent.
        var status: LinkStatusKey?
    }

    /// The link of the batches.
    let id: DaemonID
    private let state = Mutex(State())
    private let frame: FrameRequest
    /// The clean texts of the last record of each agent of the link.
    private let digests = DigestCache()

    init(id: DaemonID, frame: FrameRequest) {
        self.id = id
        self.frame = frame
    }

    /// Prepares a batch and adds it. It asks for a frame for the first batch since the last frame,
    /// and for the first urgent batch. A later display batch waits for the frame that the driver set.
    func submit(_ batch: DaemonBatch) {
        let interval = FleetSignposts.signposter.beginInterval("link.batch")
        let prepared = PreparedBatch(batch, cache: digests)
        FleetSignposts.signposter.endInterval("link.batch", interval)
        let ask = state.withLock { state -> Bool in
            guard !state.isCancelled else { return false }
            let urgent = BatchCoalescer.isUrgent(prepared, orders: &state.orders, status: &state.status)
            let ask = state.pending == nil || (urgent && !state.isUrgent)
            state.isUrgent = state.isUrgent || urgent
            if state.pending == nil {
                state.pending = prepared
            } else {
                state.pending?.merge(prepared)
            }
            return ask
        }
        if ask { frame.request() }
    }

    /// `true` when a pending batch is urgent.
    var hasUrgent: Bool {
        state.withLock { !$0.isCancelled && $0.pending != nil && $0.isUrgent }
    }

    /// `true` when a batch waits.
    var hasPending: Bool {
        state.withLock { !$0.isCancelled && $0.pending != nil }
    }

    /// Takes the merged batch, or `nil`.
    func take() -> PreparedBatch? {
        state.withLock { state in
            defer {
                state.pending = nil
                state.isUrgent = false
            }
            return state.isCancelled ? nil : state.pending
        }
    }

    /// Ends each later delivery. Call it on the main actor, so no batch applies after it.
    @MainActor
    func cancel() {
        state.withLock {
            $0.isCancelled = true
            $0.pending = nil
        }
    }

    /// Tells if a batch is urgent, and notes the status and the order fields of each agent in it.
    static func isUrgent(
        _ batch: PreparedBatch, orders: inout [String: AgentOrderKey], status: inout LinkStatusKey?
    ) -> Bool {
        var urgent = false
        if let next = batch.status.map(LinkStatusKey.init), next != status {
            status = next
            urgent = true
        }
        if batch.content != nil {
            urgent = true
            orders.removeAll(keepingCapacity: true)
        }
        for change in batch.changes {
            switch change {
            case .put(.agent(let id, _, let record, _)):
                let key = AgentOrderKey(record)
                if orders.updateValue(key, forKey: id) != key { urgent = true }
            case .removed(let key):
                if key.kind == AgentRecord.kind { orders[key.id] = nil }
                urgent = true
            case .put:
                urgent = true
            }
        }
        return urgent
    }
}

/// Paces the store updates of each link to the display.
///
/// Guarantees:
/// - At most one `FleetStore.applyFrame` call for each frame, with each batch that arrived before it.
/// - An urgent batch applies on the next frame.
/// - Display batches are throttled, not debounced: at most one apply each `displayInterval`, from the last apply.
///   Leading edge: the first display batch after a quiet interval applies on the next frame.
///   Trailing edge: a display batch inside the interval applies when the interval ends, so constant updates
///   reach the views 4 times each second and never starve.
/// - With a window, the frames follow the display link of the window. With no window (a test, a picture),
///   a timer runs the frame `fallbackInterval` after the request.
/// - With no pending batch the display link pauses, so an idle fleet costs no frame work.
/// - A clock tick while a batch waits joins the apply of that batch: one SwiftUI transaction, not 2.
public final class FleetFrameDriver {
    /// The store that each frame updates. The store sets it.
    weak var store: FleetStore?
    private var coalescers: [ObjectIdentifier: BatchCoalescer] = [:]
    private var order: [ObjectIdentifier] = []
    private var displayLink: CADisplayLink?
    private var target: DisplayLinkTarget?
    private var fallbackDeadline: TimeInterval?
    /// The time of the last update, in seconds of `ProcessInfo.systemUptime`.
    private var lastApply: TimeInterval = -.infinity
    /// The count of frames that applied batches. The tests read it.
    public private(set) var frameCount = 0
    /// A clock time that waits for the next apply, in ms since the Unix epoch.
    private var pendingTickMs: Int64?

    /// The wait of a frame with no display link. Reason: one frame at 120 Hz, the display of the reference Mac.
    static let fallbackInterval: TimeInterval = 1.0 / 120.0
    /// The shortest time between 2 applies of display fields only.
    /// Reason: 4 changes of a short text each second is the most a person reads, and each apply costs a
    /// SwiftUI layout pass of the visible cards. State changes skip it, so budget B9 (100 ms) holds for them.
    static let displayInterval: TimeInterval = 0.25

    /// The frame request that the coalescers of this driver share.
    nonisolated let request: FrameRequest

    init() {
        let box = WeakDriver()
        request = FrameRequest { box.driver?.wake() }
        box.driver = self
    }

    /// Makes the coalescer of one link.
    func makeCoalescer(for id: DaemonID) -> BatchCoalescer {
        let coalescer = BatchCoalescer(id: id, frame: request)
        let key = ObjectIdentifier(coalescer)
        coalescers[key] = coalescer
        order.append(key)
        return coalescer
    }

    /// Removes the coalescer of a link that stopped.
    func remove(_ coalescer: BatchCoalescer) {
        let key = ObjectIdentifier(coalescer)
        coalescer.cancel()
        coalescers[key] = nil
        order.removeAll { $0 == key }
    }

    /// Paces the frames with the display link of a view in a window. A second call moves the link to the new view.
    public func attach(to view: NSView) {
        detach()
        let target = DisplayLinkTarget { [weak self] in self?.frame() }
        let link = view.displayLink(target: target, selector: #selector(DisplayLinkTarget.tick(_:)))
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        self.target = target
        displayLink = link
        wake()
    }

    /// Stops the display link. The frames then use the fallback interval.
    public func detach() {
        displayLink?.invalidate()
        displayLink = nil
        target = nil
    }

    /// `true` while a display link paces the frames.
    public var isAttached: Bool { displayLink != nil }

    private func wake() {
        if let displayLink {
            if displayLink.isPaused { displayLink.isPaused = false }
            return
        }
        scheduleTimer(after: FleetFrameDriver.fallbackInterval)
    }

    /// Wakes the frames after a delay: it resumes the display link, or with no display link it runs a frame.
    /// An earlier timer that is still set wins.
    private func scheduleTimer(after delay: TimeInterval) {
        let deadline = ProcessInfo.processInfo.systemUptime + delay
        if let fallbackDeadline, fallbackDeadline <= deadline { return }
        fallbackDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let wanted = self.fallbackDeadline, wanted <= ProcessInfo.processInfo.systemUptime else { return }
                self.fallbackDeadline = nil
                if let displayLink = self.displayLink {
                    displayLink.isPaused = false
                } else {
                    self.frame()
                }
            }
        }
    }

    /// Sets the clock of the store. When a batch waits for its frame, the time waits too and joins that apply.
    /// Reason: each SwiftUI transaction of the window costs about 8 ms before its first changed view.
    /// The wait is at most `displayInterval`, so an age text is late by 0.25 s at most.
    public func tick(nowMs: Int64) {
        if order.contains(where: { coalescers[$0]?.hasPending == true }) {
            pendingTickMs = nowMs
        } else {
            pendingTickMs = nil
            store?.tick(nowMs: nowMs)
        }
    }

    /// One frame: applies the pending batches when one is urgent or the display interval passed.
    func frame(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        request.clear()
        let live = order.compactMap { coalescers[$0] }
        guard live.contains(where: \.hasPending) else {
            displayLink?.isPaused = true
            applyPendingTick()
            return
        }
        let wait = lastApply + FleetFrameDriver.displayInterval - now
        if wait > 0, !live.contains(where: \.hasUrgent) {
            // No frame work until the interval ends: the display link pauses and one timer wakes it.
            // An urgent batch asks for a frame and wakes it at once.
            displayLink?.isPaused = true
            scheduleTimer(after: wait)
            return
        }
        flush(now: now)
    }

    /// Applies each pending batch now, in one store update. The tests call it to apply with no wait.
    func flush(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        var batches: [(id: DaemonID, batch: PreparedBatch)] = []
        for key in order {
            guard let coalescer = coalescers[key], let batch = coalescer.take() else { continue }
            batches.append((coalescer.id, batch))
        }
        guard !batches.isEmpty else {
            applyPendingTick()
            return
        }
        let interval = FleetSignposts.signposter.beginInterval("frame.update")
        frameCount += 1
        lastApply = now
        applyPendingTick()
        GridTrace.step("frame.apply") { store?.applyFrame(batches) }
        FleetSignposts.signposter.endInterval("frame.update", interval)
    }

    private func applyPendingTick() {
        guard let nowMs = pendingTickMs else { return }
        pendingTickMs = nil
        store?.tick(nowMs: nowMs)
    }
}

/// A weak reference for the wake closure, made before `self` is complete.
private nonisolated final class WeakDriver: @unchecked Sendable {
    /// Read and written on the main actor only: `FrameRequest` calls the wake closure there.
    weak var driver: FleetFrameDriver?
}

/// The target object of the display link. It calls the frame closure on each callback.
private final class DisplayLinkTarget: NSObject {
    private let action: () -> Void

    init(action: @escaping () -> Void) {
        self.action = action
    }

    @objc func tick(_ link: CADisplayLink) {
        action()
    }
}

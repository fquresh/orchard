// The launch order of the app: the work that waits until the first fleet frame is on screen.
import CoreFoundation
import Foundation

/// Holds work until the run loop turn that committed the first fleet frame has ended.
///
/// The first fleet frame is the first frame after the store settled: it has agents, or its local link is live or
/// says that no daemon runs. The menu bar item, the notifications, the tailnet discovery and the inspector of the launch
/// rule wait here, so the first frame pays only for the fleet.
///
/// Guarantees:
/// - Each work item runs once, in the order of the calls, on the main thread.
/// - A call after the gate opened runs its work at once.
/// - The gate opens after `timeout` at the latest, so a link that never settles delays nothing for long.
@MainActor
public final class FleetLaunchGate {
    /// The longest wait for the first fleet frame. Reason: a local link settles in about 0.1 s; a remote-only
    /// fleet or a hung dial must not hold the menu bar item for longer than a launch.
    public static let timeout: TimeInterval = 2

    /// `true` once the store settled. The store sets it.
    var isSettled: () -> Bool = { true }
    private var work: [() -> Void] = []
    /// `true` once the first fleet frame is past and the waiting work ran.
    public private(set) var isOpen = false
    private var observer: CFRunLoopObserver?
    private var timer: Timer?

    /// Creates a closed gate.
    public init() {}

    /// Runs `body` after the first fleet frame, or at once when that frame is past.
    public func afterFirstFleetFrame(_ body: @escaping () -> Void) {
        if isOpen {
            body()
            return
        }
        work.append(body)
        watch()
    }

    private func watch() {
        guard observer == nil else { return }
        // Order `CFIndex.max`: the observer runs after the Core Animation commit of the same turn.
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) {
            [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, self.isSettled() else { return }
                // The commit of this turn holds the first fleet frame. The work runs in a later turn.
                DispatchQueue.main.async { self.open() }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
        let timer = Timer(timeInterval: FleetLaunchGate.timeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.open() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Opens the gate and runs the work that waits.
    func open() {
        guard !isOpen else { return }
        isOpen = true
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
        timer?.invalidate()
        timer = nil
        FleetTrace.mark("launch.gateOpen")
        let pending = work
        work = []
        for body in pending { body() }
    }
}

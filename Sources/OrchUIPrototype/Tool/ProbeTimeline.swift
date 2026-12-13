// The timeline of the probe: for each scripted key action, each run loop phase,
// each window layout and display pass, and each display-link frame, with its wall time and the CPU time
// of the main thread since the action started. It shows where the time between the key and its frame goes.
//
// Turn it on with `PROBE_TIMELINE=<file>`. Each event is also an `OSSignposter` interval or event in the
// category "probe" of the subsystem "dev.orchard.app", so `log stream` can show the same phases.
import AppKit
import Darwin
import OrchUI
import os
import QuartzCore

/// The timeline of the scripted actions of the probe.
@MainActor
final class ProbeTimeline {
    /// The signposter of the probe phases.
    static let signposter = OSSignposter(subsystem: "dev.orchard.app", category: "probe")

    /// One event of a trial: its name, its wall time and its main-thread CPU time since the start of the trial, in ms.
    struct Event: Codable {
        var name: String
        var wallMs: Double
        var cpuMs: Double
        /// The length of a pass (layout, display, send), in ms. 0 for a point event.
        var durationMs: Double = 0
    }

    /// One trial: the action and its events, until the frame after the frame that shows the action.
    struct Trial: Codable {
        var action: String
        var latencyMs: Double?
        var events: [Event]
        /// The SwiftUI bodies that ran from the start of the trial to its end, by name (`FleetTrace`).
        var bodies: [String: Int] = [:]
    }

    /// The orders of the run loop observers of the timeline. Reason: they bracket the observers of AppKit,
    /// SwiftUI and Core Animation, whose orders the start of the timeline file lists.
    static let observerOrders: [CFIndex] = [CFIndex.min, 0, 1_000_000, 1_999_000, 1_999_999, 2_000_001, 2_100_000, CFIndex.max - 1]

    /// The largest count of events in one trial. Reason: a stuck trial must not grow the list without a limit.
    /// 20,000 events hold the 10 s stress recording (about 1,500 run loop turns with their phases and passes).
    static let maxEvents = 20_000

    static var shared: ProbeTimeline?

    private var trials: [Trial] = []
    private var current: Trial?
    private var wallStart = 0.0
    private var cpuStart = 0.0
    private var framesAfterLatency = 0
    private var observers: [CFRunLoopObserver] = []
    let output: String

    init(output: String) {
        self.output = output
    }

    /// Adds the run loop observers and the window hooks.
    func install() {
        for order in ProbeTimeline.observerOrders {
            let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
                | CFRunLoopActivity.beforeTimers.rawValue | CFRunLoopActivity.beforeSources.rawValue
            let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, order) { _, activity in
                MainActor.assumeIsolated {
                    ProbeTimeline.shared?.note(ProbeTimeline.name(of: activity, order: order))
                }
            }
            if let observer {
                CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
                observers.append(observer)
            }
        }
    }

    /// The description of the main run loop: each observer with its order and its callout.
    static func runLoopDescription() -> String {
        CFCopyDescription(CFRunLoopGetMain()) as String? ?? ""
    }

    private static func name(of activity: CFRunLoopActivity, order: CFIndex) -> String {
        let phase: String
        switch activity {
        case .afterWaiting: phase = "afterWaiting"
        case .beforeWaiting: phase = "beforeWaiting"
        case .beforeTimers: phase = "beforeTimers"
        case .beforeSources: phase = "beforeSources"
        default: phase = "activity \(activity.rawValue)"
        }
        let label = order == CFIndex.min ? "min" : order == CFIndex.max - 1 ? "max" : "\(order)"
        return "runloop \(phase) @\(label)"
    }

    /// Starts a trial of `action`.
    func begin(_ action: String) {
        finishCurrent()
        wallStart = CACurrentMediaTime()
        cpuStart = ProbeTimeline.threadCPU()
        current = Trial(action: action, latencyMs: nil, events: [])
        FleetTrace.bodyCounts = [:]
        framesAfterLatency = 0
    }

    /// Notes one point event of the current trial.
    func note(_ name: String, durationMs: Double = 0) {
        guard var trial = current, trial.events.count < ProbeTimeline.maxEvents else { return }
        trial.events.append(
            Event(
                name: name, wallMs: (CACurrentMediaTime() - wallStart) * 1_000,
                cpuMs: (ProbeTimeline.threadCPU() - cpuStart) * 1_000, durationMs: durationMs))
        current = trial
    }

    /// Notes a display-link frame. The trial ends one frame after its latency frame.
    func frame(timestamp: Double, target: Double, latency: Double?) {
        guard current != nil else { return }
        note(
            String(
                format: "frame ts %+.1f target %+.1f", (timestamp - wallStart) * 1_000, (target - wallStart) * 1_000))
        if let latency {
            current?.latencyMs = latency * 1_000
            note("latency frame")
        }
        if current?.latencyMs != nil {
            framesAfterLatency += 1
            if framesAfterLatency > 1 { finishCurrent() }
        }
    }

    private func finishCurrent() {
        if var current {
            current.bodies = FleetTrace.bodyCounts ?? [:]
            trials.append(current)
        }
        current = nil
    }

    /// Writes the trials as JSON after the description of the main run loop.
    func write() {
        finishCurrent()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        guard let data = try? encoder.encode(trials) else { return }
        let text = "# main run loop\n" + ProbeTimeline.runLoopDescription() + "\n# trials\n" + String(decoding: data, as: UTF8.self)
        try? text.write(toFile: output, atomically: true, encoding: .utf8)
    }

    /// The CPU time of the current thread, in seconds.
    static func threadCPU() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000_000
    }

    /// Runs `body` as a timed pass of the current trial, with a signpost interval.
    static func pass<T>(_ name: StaticString, _ body: () -> T) -> T {
        let interval = signposter.beginInterval(name)
        let start = CACurrentMediaTime()
        let result = body()
        signposter.endInterval(name, interval)
        let ms = (CACurrentMediaTime() - start) * 1_000
        if "\(name)".hasPrefix("window.") {
            WindowHooks.onPass?(start)
            WindowHooks.onPassDuration?("\(name)", ms)
        }
        shared?.note("\(name)", durationMs: ms)
        return result
    }
}

/// Hooks on `NSWindow` that time each layout pass and each display pass of the window.
/// They exchange the methods once; each hooked method calls the original one.
@MainActor
enum WindowHooks {
    private static var installed = false
    /// Called after each pass with the start time of the pass on the `CACurrentMediaTime` clock.
    static var onPass: ((Double) -> Void)?
    /// Called after each pass with the name of the pass and its wall time in ms.
    static var onPassDuration: ((String, Double) -> Void)?

    static func install() {
        guard !installed else { return }
        installed = true
        exchange(#selector(NSWindow.layoutIfNeeded), #selector(NSWindow.probe_layoutIfNeeded))
        exchange(#selector(NSWindow.displayIfNeeded), #selector(NSWindow.probe_displayIfNeeded))
        exchange(#selector(NSWindow.updateConstraintsIfNeeded), #selector(NSWindow.probe_updateConstraintsIfNeeded))
    }

    private static func exchange(_ original: Selector, _ replacement: Selector) {
        guard let a = class_getInstanceMethod(NSWindow.self, original),
            let b = class_getInstanceMethod(NSWindow.self, replacement)
        else {
            ProbeDriver.log("timeline: no method \(original)")
            return
        }
        method_exchangeImplementations(a, b)
    }
}

extension NSWindow {
    /// The hooked `layoutIfNeeded`: after the exchange, this name calls the original method.
    @objc func probe_layoutIfNeeded() {
        ProbeTimeline.pass("window.layout") { probe_layoutIfNeeded() }
    }

    /// The hooked `displayIfNeeded`.
    @objc func probe_displayIfNeeded() {
        ProbeTimeline.pass("window.display") { probe_displayIfNeeded() }
    }

    /// The hooked `updateConstraintsIfNeeded`.
    @objc func probe_updateConstraintsIfNeeded() {
        ProbeTimeline.pass("window.constraints") { probe_updateConstraintsIfNeeded() }
    }
}

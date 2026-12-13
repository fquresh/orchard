// `OrchProto probe`: the real fleet window of OrchUI (FleetWindowView on a FleetSession and a real DaemonLink),
// with instruments around it: a display link for frame times, a run loop observer for main thread work,
// and scripted user actions for input latency. It writes one JSON file and quits.
//
// The probe measures from the outside of the views, in the same process, and adds the launch marks of
import AppKit
import OrchCore
import OrchUI
import QuartzCore
import SwiftUI

/// The options of the probe, from the environment, because `App.main()` takes no arguments.
struct ProbeOptions {
    /// The file of the result.
    var output = "build/probe.json"
    /// The length of the steady measurement, in seconds.
    var seconds = 20.0
    /// The time between the first frame and the steady measurement. Reason: the first sync and the first layout settle.
    var warmup = 3.0
    /// The count of trials of each user action.
    var trials = 15
    /// The time between two trials. Reason: longer than the slowest frame, so two trials never share a frame.
    var trialGap = 0.25
    /// Only the actions whose name starts with one of these prefixes run. Empty runs each action.
    var actions: [String] = []
    /// The file of the timeline of each trial, or `nil` for no timeline.
    var timeline: String?

    static func from(_ environment: [String: String]) -> ProbeOptions {
        var options = ProbeOptions()
        if let value = environment["PROBE_OUT"] { options.output = value }
        if let value = environment["PROBE_SECONDS"].flatMap(Double.init) { options.seconds = value }
        if let value = environment["PROBE_TRIALS"].flatMap(Int.init) { options.trials = value }
        if let value = environment["PROBE_ACTIONS"] {
            options.actions = value.split(separator: ",").map { String($0) }
        }
        options.timeline = environment["PROBE_TIMELINE"]
        return options
    }
}

/// The app of the probe. It mirrors `OrchardApp`: the same session, the same window view, the same commands.
struct ProbeApp: App {
    @State private var session: FleetSession
    @State private var driver = ProbeDriver(options: ProbeOptions.from(ProcessInfo.processInfo.environment))

    /// The launch order of `OrchardApp`: no window restoration, and the link starts before the first view.
    init() {
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
        // The bodies of the launch, up to the first fleet frame. Reason: they split the cost of the first build.
        FleetTrace.bodyCounts = [:]
        let session = FleetSession()
        session.startLink()
        session.waitForFirstReplica()
        _session = State(initialValue: session)
    }

    var body: some Scene {
        Window("Orchard", id: "fleet") {
            FleetWindowView(store: session.store)
                .onAppear {
                    driver.attach(store: session.store)
                    let session = session
                    // The same deferred work as the app, with no menu bar item: the probe has no status item to show.
                    session.store.launch.afterFirstFleetFrame {
                        ProbeResult.launchBodies = FleetTrace.bodyCounts ?? [:]
                        FleetTrace.bodyCounts = nil
                        session.startDeferred()
                    }
                }
        }
        .defaultSize(Tokens.Size.windowDefault)
        .commands { FleetCommands(store: session.store) }
    }
}

/// The instruments and the script of the probe.
@MainActor
@Observable
final class ProbeDriver: NSObject {
    let options: ProbeOptions
    private var store: FleetStore?
    private var link: CADisplayLink?
    private var observer: CFRunLoopObserver?

    // Launch.
    private let processStart: Double = ProbeDriver.processStartSeconds()
    private var dataAt: Double?
    private var commitAt: Double?
    private var firstFrameAt: Double?

    // Frames and main thread work.
    private var recording = false
    private var lastFrame: Double?
    private var frameIntervals: [Double] = []
    private var nominal: Double = 1.0 / 60
    private var busyStart: Double?
    private var busy: [Double] = []
    /// The total time of each grid step (`GridTrace`) during the recording.
    private var gridSteps: [String: GridStepTotal] = [:]
    private var recordStart = 0.0
    private var recordEnd = 0.0
    private var cpuStart = 0.0
    private var cpuEnd = 0.0

    // Input latency.
    /// One running trial. The naive end is the first frame after the first run loop turn of the action.
    /// The frame end is the frame of the update cycle whose window pass shows the action.
    private struct PendingTrial {
        var name: String
        var start: Double
        var committed: Double?
        var naiveDone = false
        /// The start of the first window pass (layout, display or constraints) after the action.
        var passAt: Double?
        /// The target time of the display-link frame of the cycle that ran that pass, or `nil` outside a cycle.
        var passTarget: Double?
        var frameDone = false
    }
    private var pending: PendingTrial?
    /// The time and the target of the last display-link callback.
    private var lastFrameCall: (at: Double, target: Double)?
    /// Key to the frame whose update cycle ran the first window pass after the action.
    private var latencies: [String: [Double]] = [:]
    private var naiveLatencies: [String: [Double]] = [:]
    private var failures: [String: Int] = [:]

    init(options: ProbeOptions) {
        self.options = options
    }

    /// Starts the instruments on the first window. A second call changes nothing.
    func attach(store: FleetStore) {
        guard self.store == nil else { return }
        self.store = store
        WindowHooks.install()
        WindowHooks.onPass = { [weak self] start in self?.windowPass(at: start) }
        WindowHooks.onPassDuration = { [weak self] name, ms in
            guard let self, self.recording else { return }
            self.gridSteps[name, default: GridStepTotal()].add(ms)
        }
        GridTrace.sink = { [weak self] name, ms in
            ProbeTimeline.shared?.note(name, durationMs: ms)
            guard let self, self.recording else { return }
            self.gridSteps[name, default: GridStepTotal()].add(ms)
        }
        if let path = options.timeline {
            let timeline = ProbeTimeline(output: path)
            ProbeTimeline.shared = timeline
            timeline.install()
        }
        let observer = CFRunLoopObserverCreateWithHandler(
            nil,
            CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
                | CFRunLoopActivity.beforeTimers.rawValue | CFRunLoopActivity.beforeSources.rawValue, true, CFIndex.max
        ) { [weak self] _, activity in
            MainActor.assumeIsolated { self?.runLoop(activity) }
        }
        if let observer { CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes) }
        self.observer = observer
        // The window exists after the first layout pass.
        DispatchQueue.main.async { [weak self] in self?.startDisplayLink() }
    }

    private func startDisplayLink() {
        guard let view = NSApp.windows.first(where: { $0.isVisible })?.contentView else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.startDisplayLink() }
            return
        }
        let link = view.displayLink(target: self, selector: #selector(frame(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        ProbeDriver.log("display link started")
    }

    /// The longest wait for the first frame after the first data, in seconds.
    static let frameTimeout = 10.0

    /// One line on stderr for each phase, so a stalled run shows where it stopped.
    static func log(_ text: String) {
        FileHandle.standardError.write(Data("probe: \(text)\n".utf8))
    }

    /// One turn of the main run loop. `afterWaiting` starts a busy chunk, `beforeWaiting` ends it.
    /// The observer has the highest order, so `beforeWaiting` runs after the Core Animation commit of the turn.
    private func runLoop(_ activity: CFRunLoopActivity) {
        let now = CACurrentMediaTime()
        // The callout of the cycle that ran the window pass has returned, so its commit is done.
        if var trial = pending, !trial.frameDone, trial.passAt != nil {
            let target = trial.passTarget ?? lastFrameCall?.target ?? now
            var shown = target
            while shown < now { shown += nominal }
            latencies[trial.name, default: []].append(shown - trial.start)
            trial.frameDone = true
            pending = trial.naiveDone ? nil : trial
            ProbeTimeline.shared?.note(String(format: "shown frame %+.1f", (shown - trial.start) * 1_000))
        }
        if activity == .beforeTimers || activity == .beforeSources { return }
        if activity == .afterWaiting {
            busyStart = now
            return
        }
        if recording, let start = busyStart { busy.append(now - start) }
        busyStart = nil
        if dataAt == nil, let store, store.layout.counts.total > 0 {
            dataAt = now
            commitAt = now
            ProbeDriver.log("first data: \(store.layout.counts.total) agents")
            // A sleeping display gives no display-link frame. Stop with a clear message, not a hang.
            DispatchQueue.main.asyncAfter(deadline: .now() + ProbeDriver.frameTimeout) { [weak self] in
                guard let self, self.firstFrameAt == nil else { return }
                ProbeDriver.log("no display frame in \(ProbeDriver.frameTimeout) s: the display sleeps. Run under caffeinate -d -u.")
                self.finish()
            }
        }
        if var trial = pending, trial.committed == nil {
            trial.committed = now
            pending = trial
        }
    }

    /// Notes the first window pass after the action, and the frame of its update cycle.
    private func windowPass(at start: Double) {
        guard var trial = pending, trial.passAt == nil, start >= trial.start else { return }
        trial.passAt = start
        if let call = lastFrameCall, call.at >= trial.start, call.at <= start { trial.passTarget = call.target }
        pending = trial
    }

    @objc private func frame(_ link: CADisplayLink) {
        let now = link.timestamp
        nominal = link.duration > 0 ? link.duration : nominal
        if recording, let last = lastFrame { frameIntervals.append(now - last) }
        lastFrame = now
        if firstFrameAt == nil, let commitAt, now >= commitAt {
            firstFrameAt = link.targetTimestamp
            ProbeDriver.log("first frame with data")
            DispatchQueue.main.asyncAfter(deadline: .now() + options.warmup) { [weak self] in self?.startRecording() }
        }
        lastFrameCall = (CACurrentMediaTime(), link.targetTimestamp)
        var latency: Double?
        if var trial = pending, !trial.naiveDone, let committed = trial.committed, now >= committed {
            latency = link.targetTimestamp - trial.start
            naiveLatencies[trial.name, default: []].append(link.targetTimestamp - trial.start)
            trial.naiveDone = true
            pending = trial.frameDone ? nil : trial
        }
        ProbeTimeline.shared?.frame(timestamp: now, target: link.targetTimestamp, latency: latency)
    }

    private func startRecording() {
        frameIntervals = []
        busy = []
        lastFrame = nil
        recordStart = CACurrentMediaTime()
        cpuStart = ProbeDriver.cpuSeconds()
        recording = true
        FleetTrace.bodyCounts = [:]
        ProbeTimeline.shared?.begin("stress recording")
        ProbeDriver.log("recording for \(options.seconds) s")
        DispatchQueue.main.asyncAfter(deadline: .now() + options.seconds) { [weak self] in self?.stopRecording() }
    }

    private func stopRecording() {
        recording = false
        recordEnd = CACurrentMediaTime()
        cpuEnd = ProbeDriver.cpuSeconds()
        ProbeDriver.log("recording done: \(frameIntervals.count) frames, \(busy.count) run loop turns")
        let busyMs = busy.reduce(0, +) * 1000
        ProbeDriver.log("recording busy: \(String(format: "%.0f", busyMs)) ms in run loop turns")
        let bodies = (FleetTrace.bodyCounts ?? [:]).sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }
        ProbeDriver.log("recording bodies: \(bodies.joined(separator: ", "))")
        for (name, total) in gridSteps.sorted(by: { $0.value.ms > $1.value.ms }) {
            ProbeDriver.log("grid step \(name): \(total.count) times, \(String(format: "%.0f", total.ms)) ms")
        }
        let chosen = ProbeDriver.actions.filter { action in
            options.actions.isEmpty || options.actions.contains { action.name.hasPrefix($0) }
        }
        runTrials(actions: chosen, index: 0, trial: 0)
    }

    /// The scripted actions. Each one does what the matching user input does in the real window.
    static let actions: [(name: String, run: @MainActor (FleetStore, NSWindow?) -> Bool)] = [
        ("arrow key: move the selection", { store, window in
            // Down to the last row, then up to the first one, so each trial moves the selection.
            // Before section 2e the probe only moved down, and each trial after the last row changed nothing.
            let before = store.selection
            guard press(arrowDirection, window: window), store.selection != before else {
                arrowDirection = arrowDirection == .down ? .up : .down
                return press(arrowDirection, window: window) && store.selection != before
            }
            return true
        }),
        ("arrow in view: move right or left in the first row", { store, window in
            // The card shows in full, so the grid needs no scroll.
            sideStep.toggle()
            let before = store.selection
            return press(sideStep ? .right : .left, window: window) && store.selection != before
        }),
        ("inspector: open or close", { store, _ in
            store.isInspectorPresented.toggle()
            return true
        }),
        ("filter: type one character", { store, _ in
            store.filterText = store.filterText.isEmpty ? "a" : ""
            return true
        }),
        ("count strip: toggle a state filter", { store, _ in
            store.toggleStateFilter(.working)
            return true
        }),
        ("sidebar: change the scope", { store, _ in
            store.scope = store.scope == .all ? .needsAttention : .all
            return true
        }),
        ("view mode: cards or table", { store, _ in
            store.viewMode = store.viewMode == .cards ? .table : .cards
            return true
        }),
    ]

    /// The direction of the next arrow trial.
    static var arrowDirection = MoveDirection.down
    /// `true` when the last side trial moved right.
    static var sideStep = false

    /// Sends a real key down and key up of an arrow key through `NSWindow.sendEvent`.
    /// - Returns: `false` when there is no window.
    static func press(_ direction: MoveDirection, window: NSWindow?) -> Bool {
        guard let window else { return false }
        let (code, character): (UInt16, Int) =
            switch direction {
            case .up: (126, NSUpArrowFunctionKey)
            case .down: (125, NSDownArrowFunctionKey)
            case .left: (123, NSLeftArrowFunctionKey)
            case .right: (124, NSRightArrowFunctionKey)
            }
        let text = UnicodeScalar(character).map { String(Character($0)) } ?? ""
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [.numericPad, .function],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
            {
                window.sendEvent(event)
            }
        }
        return true
    }

    private func runTrials(actions: [(name: String, run: @MainActor (FleetStore, NSWindow?) -> Bool)], index: Int, trial: Int) {
        guard let store, index < actions.count else {
            finish()
            return
        }
        if trial >= options.trials {
            // Leave the window as it was before the next action.
            store.clearNarrowing()
            store.scope = .all
            store.viewMode = .cards
            store.isInspectorPresented = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.runTrials(actions: actions, index: index + 1, trial: 0)
            }
            return
        }
        let action = actions[index]
        if trial == 0 { ProbeDriver.log("action: \(action.name)") }
        ProbeTimeline.shared?.begin(action.name)
        // A trial whose action changed nothing has no window pass: it ends with its naive frame.
        if let left = pending, left.naiveDone, !left.frameDone { failures[left.name + " (no window pass)", default: 0] += 1 }
        pending = PendingTrial(name: action.name, start: CACurrentMediaTime())
        let window = NSApp.windows.first { $0.isVisible }
        if !ProbeTimeline.pass("probe.action", { action.run(store, window) }) { failures[action.name, default: 0] += 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + options.trialGap) { [weak self] in
            self?.runTrials(actions: actions, index: index, trial: trial + 1)
        }
    }

    private func finish() {
        link?.invalidate()
        ProbeTimeline.shared?.write()
        let result = ProbeResult(
            launch: .init(
                processStartToData: dataAt.map { $0 - processStart }, processStartToFirstFrame: firstFrameAt.map { $0 - processStart },
                phases: Dictionary(
                    FleetTrace.launchMarks.map { ($0.name, $0.seconds - processStart) }, uniquingKeysWith: { first, _ in first }),
                bodies: ProbeResult.launchBodies),
            frames: .init(intervals: frameIntervals, nominal: nominal, seconds: recordEnd - recordStart),
            mainThread: .init(chunks: busy, seconds: recordEnd - recordStart),
            cpuPercent: (cpuEnd - cpuStart) / max(0.001, recordEnd - recordStart) * 100,
            agents: store?.layout.counts.total ?? 0,
            latencies: latencies.mapValues(Stats.init),
            naiveLatencies: naiveLatencies.mapValues(Stats.init),
            failedTrials: failures)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(result) {
            try? data.write(to: URL(fileURLWithPath: options.output))
            print(String(decoding: data, as: UTF8.self))
        }
        NSApp.terminate(nil)
    }

    /// The start time of this process, on the `CACurrentMediaTime` clock.
    static func processStartSeconds() -> Double {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return CACurrentMediaTime() }
        let start = info.kp_proc.p_starttime
        let startWall = Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
        let age = Date().timeIntervalSince1970 - startWall
        return CACurrentMediaTime() - age
    }

    /// The user and system CPU time of this process, in seconds.
    static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
}

/// Percentiles of a list of durations, in milliseconds.
struct Stats: Codable {
    var count: Int
    var p50: Double
    var p95: Double
    var p99: Double
    var max: Double

    init(_ seconds: [Double]) {
        let sorted = seconds.map { $0 * 1_000 }.sorted()
        func at(_ q: Double) -> Double {
            sorted.isEmpty ? 0 : sorted[Swift.min(sorted.count - 1, Int((Double(sorted.count - 1) * q).rounded()))]
        }
        count = sorted.count
        p50 = at(0.5)
        p95 = at(0.95)
        p99 = at(0.99)
        max = sorted.last ?? 0
    }
}

/// The result file of the probe.
struct ProbeResult: Codable {
    struct Launch: Codable {
        var processStartToData: Double?
        var processStartToFirstFrame: Double?
        /// Each launch mark of `FleetTrace` (and the probe's own), in seconds after the process start.
        var phases: [String: Double] = [:]
        /// The count of runs of each traced view body from the process start to the first fleet frame.
        var bodies: [String: Int] = [:]
    }

    /// The body counts of the launch, taken when the launch gate opens.
    @MainActor static var launchBodies: [String: Int] = [:]

    struct Frames: Codable {
        var count: Int
        var nominalMs: Double
        var intervals: Stats
        /// Frames whose interval is more than 1.5 times the nominal interval.
        var hitches: Int
        /// The time lost to hitches, in ms for each second of wall time.
        var hitchMsPerSecond: Double

        init(intervals: [Double], nominal: Double, seconds: Double) {
            count = intervals.count
            nominalMs = nominal * 1_000
            self.intervals = Stats(intervals)
            let late = intervals.filter { $0 > nominal * 1.5 }
            hitches = late.count
            hitchMsPerSecond = late.reduce(0) { $0 + ($1 - nominal) } * 1_000 / Swift.max(0.001, seconds)
        }
    }

    struct MainThread: Codable {
        var chunks: Stats
        var busyPercent: Double
        /// Chunks longer than 8.33 ms, the frame time at 120 Hz.
        var over8ms: Int
        /// Chunks longer than 16.7 ms, the frame time at 60 Hz.
        var over16ms: Int

        init(chunks: [Double], seconds: Double) {
            self.chunks = Stats(chunks)
            busyPercent = chunks.reduce(0, +) / Swift.max(0.001, seconds) * 100
            over8ms = chunks.filter { $0 > 1.0 / 120 }.count
            over16ms = chunks.filter { $0 > 1.0 / 60 }.count
        }
    }

    var launch: Launch
    var frames: Frames
    var mainThread: MainThread
    var cpuPercent: Double
    var agents: Int
    /// Key to the frame of the update cycle that ran the first window pass after the action.
    var latencies: [String: Stats]
    /// Key to the first frame after the first run loop turn of the action.
    var naiveLatencies: [String: Stats]
    var failedTrials: [String: Int]
}

/// The count and the total time of one grid step during the recording of the probe.
struct GridStepTotal {
    private(set) var count = 0
    private(set) var ms = 0.0

    mutating func add(_ duration: Double) {
        count += 1
        ms += duration
    }
}

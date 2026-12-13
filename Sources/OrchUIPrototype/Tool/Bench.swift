// `OrchProto bench`: the real fleet window of OrchUI in one process, with no daemon and no socket.
// It runs each user input and one stress apply many times and prints, for each one, the main-thread CPU time
// of the input and its SwiftUI update, and the count of the traced view bodies that ran (`FleetTrace`).
//
// The probe gives the latency to the frame. The bench gives the cost and the fan-out of one input, so a fix
// can show which bodies it removed. It needs a window, but no display-link frame.
import AppKit
import OrchCore
import OrchUI
import OrchUIPrototype
import SwiftUI

/// The bench of the fleet window.
@MainActor
enum Bench {
    /// The time that each trial pumps the run loop after its input, in seconds.
    /// Reason: longer than the slowest SwiftUI update and its Core Animation commit, so each trial pays its own work.
    static let pumpSeconds = 0.15
    /// The time between the window and the first trial, in seconds. Reason: the first layout and the first fonts settle.
    static let settleSeconds = 1.5
    /// The size of the window. Reason: the default window, where rule I1 opens the inspector.
    static let windowSize = CGSize(width: 1280, height: 800)

    /// One input of the bench.
    struct Action {
        let name: String
        /// Names the result of one trial, for a separate line of each result. `nil` gives one line.
        var split: (@MainActor (FleetStore) -> String)? = nil
        let run: @MainActor (FleetStore, inout StressFleet, inout FixtureDaemon, inout Int) -> Void
    }

    static let actions: [Action] = [
        Action(name: "idle (no input)") { _, _, _, _ in },
        Action(name: "arrow key") { store, _, _, _ in
            // Down to the last card, then up to the first one, so each trial moves the selection.
            FleetTrace.input("arrow") {
                let before = store.selection
                store.move(Bench.arrowDirection)
                if store.selection == before {
                    Bench.arrowDirection = Bench.arrowDirection == .down ? .up : .down
                    store.move(Bench.arrowDirection)
                }
            }
        },
        Action(name: "arrow in view") { store, _, _, _ in
            // Right, then left, in the first row: the card shows in full, so no scroll is needed.
            FleetTrace.input("arrow") {
                Bench.sideStep.toggle()
                store.move(Bench.sideStep ? .right : .left)
            }
        },
        Action(name: "filter key") { store, _, _, _ in
            FleetTrace.input("filter") { store.filterText = store.filterText.isEmpty ? "a" : "" }
        },
        Action(name: "view mode", split: { $0.viewMode == .cards ? "to cards" : "to table" }) { store, _, _, _ in
            FleetTrace.input("view mode") { store.viewMode = store.viewMode == .cards ? .table : .cards }
        },
        Action(name: "inspector") { store, _, _, _ in
            FleetTrace.input("inspector") { store.isInspectorPresented.toggle() }
        },
        Action(
            name: "stress apply (0.25 s of 200 agents)",
            // A move of an agent to another section runs the root view of the window too. Each kind gets a line.
            split: { _ in (FleetTrace.bodyCounts?["FleetWindowView"] ?? 0) > 0 ? "with root" : "cards only" }
        ) { store, fleet, daemon, tick in
            // One throttled apply of the stress fixture: 25 ticks of 100 each second, each agent changes.
            // The app makes the batch on the link task, off the main actor, so the bench leaves that cost out.
            let start = threadCPU()
            var changes: [Change] = []
            for _ in 0..<25 {
                tick += 1
                changes += fleet.updates(tick: tick, nowMs: Bench.startMs + Int64(tick) * 10)
            }
            guard let update = try? daemon.publish(changes) else { return }
            let batch = PreparedBatch(DaemonBatch(updates: [update]))
            Bench.offMainMs += (threadCPU() - start) * 1_000
            store.applyFrame([(DaemonID.local, batch)])
        },
    ]

    static let startMs: Int64 = 1_772_469_120_000
    /// The CPU time of one trial that the app spends off the main actor, in ms. The trial cost leaves it out.
    static var offMainMs = 0.0
    /// `true` when the last side trial moved right.
    static var sideStep = false
    /// The direction of the next arrow trial.
    static var arrowDirection = MoveDirection.down

    /// Runs the bench and prints one line for each input. It never returns.
    static func run(arguments: [String]) -> Never {
        let trials = arguments.firstIndex(of: "--trials").flatMap { Int(arguments[safe: $0 + 1] ?? "") } ?? 20
        let agents = arguments.firstIndex(of: "--agents").flatMap { Int(arguments[safe: $0 + 1] ?? "") } ?? 200
        let only = arguments.firstIndex(of: "--only").flatMap { arguments[safe: $0 + 1] }
        let inspector = !arguments.contains("--no-inspector")
        // `--tab <name>` shows one inspector tab during each input. `--palette` keeps the command palette open.
        // Reason: an agent update must run no body of the terminal, the diff or the palette.
        let tab = arguments.firstIndex(of: "--tab").flatMap { InspectorTab(rawValue: arguments[safe: $0 + 1] ?? "") }
        let palette = arguments.contains("--palette")

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        var fleet = StressFleet.make(
            count: agents, updatesPerAgentPerSecond: 10, ticksPerSecond: 100, movesPerSecond: 2, nowMs: startMs)
        var daemon = FixtureDaemon(machineID: StressFleet.machineID)
        let store = FleetStore(clock: FleetClock(nowMs: startMs))
        store.addDaemon(id: .local, endpoint: "bench", fallbackName: "This Mac")
        let machine = MachineRecord(
            host: StressFleet.host, os: "macOS 26.5", daemonVersion: "0.1.0",
            adapters: [AdapterStatus(name: "claude-code", health: .ok)], hooks: .installed, tailnet: .running)
        do {
            try daemon.publish(fleet.initialChanges(machine: machine))
            store.apply(DaemonBatch(status: daemon.status(.live), updates: [try daemon.sync()]), from: .local)
        } catch {
            print("bench: the fixture did not sync: \(error)")
            exit(1)
        }
        // Rule I1 at 1280 pt: the first card has the selection and the inspector shows.
        store.selection = store.layout.ordered.first
        store.isInspectorPresented = inspector
        // The actions have no daemon: a terminal stream closes at once, and a diff fails. The views still build.
        let fleetActions = FleetActions(store: store) { _ in nil }
        store.actions = fleetActions
        if let tab { store.inspectorTab = tab }

        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: 80, y: 80), size: windowSize),
            styleMask: [.titled, .resizable, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: FleetWindowView(store: store))
        window.orderFrontRegardless()
        pump(settleSeconds)
        // The launch rule I1 of the window opens the inspector at 1280 pt. The option wins after it.
        store.isInspectorPresented = inspector
        store.isPalettePresented = palette
        pump(0.5)
        print(
            "bench: \(store.layout.counts.total) agents, window visible: \(window.isVisible), \(trials) trials, "
                + "tab \(store.inspectorTab.rawValue), palette \(palette ? "open" : "closed")")

        if arguments.contains("--check-filter") { checkFilterField(window: window, store: store) }
        if let index = arguments.firstIndex(of: "--shot"), index + 1 < arguments.count {
            shoot(window: window, to: arguments[index + 1])
        }
        var tick = 0
        for action in actions where only == nil || action.name.hasPrefix(only ?? "") {
            var costs: [String: [Double]] = [:]
            var counts: [String: Int] = [:]
            for _ in 0..<trials {
                FleetTrace.bodyCounts = [:]
                Bench.offMainMs = 0
                let cpu0 = threadCPU()
                action.run(store, &fleet, &daemon, &tick)
                pump(pumpSeconds)
                costs[action.split?(store) ?? "", default: []].append((threadCPU() - cpu0) * 1_000 - Bench.offMainMs)
                for (name, count) in FleetTrace.bodyCounts ?? [:] { counts[name, default: 0] += count }
                FleetTrace.bodyCounts = nil
            }
            // Leave the window as it was before the next input.
            store.filterText = ""
            store.viewMode = .cards
            store.isInspectorPresented = inspector
            pump(0.5)
            let bodies = counts.sorted { $0.value > $1.value }
                .map { "\($0.key) \(String(format: "%.1f", Double($0.value) / Double(trials)))" }
                .joined(separator: ", ")
            for (part, values) in costs.sorted(by: { $0.key < $1.key }) {
                let sorted = values.sorted()
                let p50 = sorted[sorted.count / 2]
                let p90 = sorted[min(sorted.count - 1, sorted.count * 9 / 10)]
                let name = part.isEmpty ? action.name : "\(action.name) \(part)"
                print(String(format: "%@: cpu p50 %.1f ms, p90 %.1f ms | bodies/trial: %@", name, p50, p90, bodies))
            }
        }
        withExtendedLifetime(fleetActions) {}
        exit(0)
    }

    /// Draws the frame of the window, with the toolbar, into a PNG file at `path`.
    static func shoot(window: NSWindow, to path: String) {
        guard let frame = window.contentView?.superview,
            let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)
        else { return }
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return }
        do {
            try data.write(to: URL(fileURLWithPath: path))
            print("shot: \(path)")
        } catch {
            print("shot: \(error)")
        }
    }

    /// Types "ab" into the filter field of the toolbar with key events, then clears it with Escape, and prints
    /// the filter text of the store after each step. It checks the whole path from the key to the store.
    static func checkFilterField(window: NSWindow, store: FleetStore) {
        func fields(in view: NSView) -> [NSSearchField] {
            (view as? NSSearchField).map { [$0] } ?? view.subviews.flatMap(fields(in:))
        }
        let roots = [window.contentView?.superview].compactMap { $0 } + (window.toolbar?.items.compactMap(\.view) ?? [])
        guard let field = roots.flatMap(fields(in:)).first else {
            print("check-filter: no NSSearchField in the window")
            return
        }
        store.focusFilter()
        pump(0.3)
        print("check-filter: focus in the field: \(window.firstResponder === field.currentEditor())")
        for (character, code) in [("a", UInt16(0)), ("b", UInt16(11))] {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: character,
                    charactersIgnoringModifiers: character, isARepeat: false, keyCode: code)
                {
                    window.sendEvent(event)
                }
            }
            pump(0.2)
        }
        print("check-filter: after typing \"ab\": store text \"\(store.filterText)\", visible \(store.layout.visibleCount)")
        store.clearNarrowing()
        pump(0.2)
        print("check-filter: after Clear Filter: field text \"\(field.stringValue)\"")
    }

    /// Runs the main run loop for `seconds`, so SwiftUI updates the views and Core Animation commits.
    static func pump(_ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            RunLoop.main.run(mode: .default, before: min(end, Date().addingTimeInterval(0.005)))
        }
    }

    /// The CPU time of the current thread, in seconds.
    static func threadCPU() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000_000
    }
}

extension Array {
    fileprivate subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

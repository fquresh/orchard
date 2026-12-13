// `OrchProto serve-stress`: a real DaemonServer on a unix socket that serves the stress fleet.
// The app or the probe connects to it with ORCHARD_SOCKET.
import Foundation
import OrchCore
import OrchTransport
import OrchUI
import OrchUIPrototype

/// The options of the stress server.
struct StressOptions {
    /// The count of agents.
    var agents = 200
    /// The updates of each agent in each second.
    var rate = 10.0
    /// The batches of the server in each second. Reason: a daemon that publishes each hook event at once
    /// sends many small batches; 100 a second is the worst case that the app must absorb.
    var ticks = 100
    /// The state moves in each second, so cards move between sections.
    var moves = 2.0
    /// `true`: only live agents change (a real fleet). `false`: each agent changes (the worst case).
    var liveOnly = false

    /// Parses `--agents N --rate R --ticks T --moves M`. Returns `nil` for a bad option.
    static func parse(_ arguments: [String]) -> StressOptions? {
        var options = StressOptions()
        var rest = arguments[...]
        while let flag = rest.popFirst() {
            if flag == "--live-only" {
                options.liveOnly = true
                continue
            }
            guard let value = rest.popFirst() else { return nil }
            switch flag {
            case "--agents": guard let v = Int(value), v >= 0 else { return nil }; options.agents = v
            case "--rate": guard let v = Double(value), v >= 0 else { return nil }; options.rate = v
            case "--ticks": guard let v = Int(value), v > 0 else { return nil }; options.ticks = v
            case "--moves": guard let v = Double(value), v >= 0 else { return nil }; options.moves = v
            default: return nil
            }
        }
        return options
    }
}

enum StressServer {
    static func wallMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1_000).rounded()) }

    /// Serves on the socket until SIGINT or SIGTERM. It never returns.
    @MainActor
    static func run(socket: String, options: StressOptions) -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        let info = DaemonInfo(
            version: "0.1.0", machineID: StressFleet.machineID, epoch: UUID().uuidString, os: "macOS 26.5",
            startedMs: wallMs())
        let server = DaemonServer(
            configuration: ServerHub.Configuration(daemon: info),
            handlers: DaemonServer.Handlers(command: { _ in .rejected(code: "unsupported") }))
        let machine = MachineRecord(
            host: StressFleet.host, os: "macOS 26.5", daemonVersion: "0.1.0",
            adapters: [AdapterStatus(name: "claude-code", health: .ok)], hooks: .installed, tailnet: .running)
        let ticker = Task.detached {
            let listener: NIOListener
            do {
                listener = try await NIOListener.bind(.unixSocket(path: socket))
            } catch {
                FileHandle.standardError.write(Data("OrchProto serve-stress: cannot listen on \(socket): \(error)\n".utf8))
                exit(1)
            }
            Task.detached { await server.serve(listener) }
            var fleet = StressFleet.make(
                count: options.agents, updatesPerAgentPerSecond: options.rate, ticksPerSecond: options.ticks,
                movesPerSecond: options.moves, liveOnly: options.liveOnly, nowMs: wallMs())
            await server.publish(fleet.initialChanges(machine: machine))
            print(
                "OrchProto serve-stress: \(options.agents) agents, \(options.rate) updates/agent/s, "
                    + "\(options.ticks) batches/s, \(options.moves) moves/s, live only: \(options.liveOnly) on \(socket), pid \(getpid())")
            guard options.rate > 0 || options.moves > 0 else {
                // An idle fleet: no update at all, for the idle CPU budget.
                while !Task.isCancelled { try? await Task.sleep(for: .seconds(1)) }
                return
            }
            let interval = Duration.nanoseconds(1_000_000_000 / options.ticks)
            let clock = ContinuousClock()
            var deadline = clock.now
            var tick = 0
            var published = 0
            var lastReport = clock.now
            while !Task.isCancelled {
                deadline += interval
                try? await Task.sleep(until: deadline, clock: clock)
                tick += 1
                let changes = options.rate > 0 ? fleet.updates(tick: tick, nowMs: wallMs()) : []
                published += changes.count
                if !changes.isEmpty { await server.publish(changes) }
                if clock.now - lastReport >= .seconds(10) {
                    print("OrchProto serve-stress: \(published) changes in the last 10 s")
                    published = 0
                    lastReport = clock.now
                }
            }
        }
        var sources: [DispatchSourceSignal] = []
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                ticker.cancel()
                Task.detached {
                    await server.shutdown()
                    try? FileManager.default.removeItem(atPath: socket)
                    print("OrchProto serve-stress: stopped")
                    exit(0)
                }
            }
            source.resume()
            sources.append(source)
        }
        withExtendedLifetime(sources) { dispatchMain() }
    }
}

// The small fixture daemon of the vertical slice: a real DaemonServer on a unix socket that serves
// the 20 synthetic agents as one machine, with a slow change each second. The app connects to it with ORCHARD_SOCKET.
import Foundation
import OrchCore
import OrchTransport
import OrchUI

/// The fixture server. It runs until SIGINT or SIGTERM, then it says `bye` to each client and removes its socket.
enum FixtureServer {
    /// The time between 2 changes.
    static let changeInterval: Duration = .seconds(1)

    /// The changes that publish the machine and each of the 20 agents. Each agent runs on this one machine.
    static func initialChanges() -> [Change] {
        let machine = FleetFixtures.laptop
        return [.put(id: machine.machineID, machine.record)] + FleetFixtures.agents.flatMap(\.changes)
    }

    /// The change of one tick: a new activity line for one working agent, in turn, and more tokens.
    static func change(tick: Int, agents: inout [FixtureAgent]) -> [Change] {
        let working = agents.indices.filter { agents[$0].record.state == .working }
        guard !working.isEmpty else { return [] }
        let index = working[tick % working.count]
        agents[index].record.activity = "Edit Sources/Module\(tick % 17).swift (step \(tick))"
        if var tokens = agents[index].record.tokens {
            tokens.output += 250
            agents[index].record.tokens = tokens
        }
        return [.put(id: agents[index].id, agents[index].record)]
    }

    /// Serves on the socket until a signal arrives. It never returns.
    @MainActor
    static func run(socket: String) -> Never {
        // One line at a time, so a log file shows each line when it happens.
        setvbuf(stdout, nil, _IOLBF, 0)
        let info = DaemonInfo(
            version: FixtureDaemon.version, machineID: FleetFixtures.laptop.machineID, epoch: UUID().uuidString,
            os: "macOS 26.5", startedMs: Int64(Date().timeIntervalSince1970 * 1_000))
        let server = DaemonServer(
            configuration: ServerHub.Configuration(daemon: info),
            handlers: DaemonServer.Handlers(command: { _ in .rejected(code: "unsupported") }))
        let ticker = Task.detached {
            let listener: NIOListener
            do {
                listener = try await NIOListener.bind(.unixSocket(path: socket))
            } catch {
                FileHandle.standardError.write(Data("OrchSnapshot serve: cannot listen on \(socket): \(error)\n".utf8))
                exit(1)
            }
            Task.detached { await server.serve(listener) }
            await server.publish(initialChanges())
            print("OrchSnapshot serve: \(FleetFixtures.agents.count) agents on \(socket), pid \(getpid())")
            var agents = FleetFixtures.agents
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: changeInterval)
                tick += 1
                await server.publish(change(tick: tick, agents: &agents))
            }
        }
        // A clean stop on SIGINT and SIGTERM: the clients get `bye`, and the socket file goes.
        var sources: [DispatchSourceSignal] = []
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                ticker.cancel()
                Task.detached {
                    await server.shutdown()
                    try? FileManager.default.removeItem(atPath: socket)
                    print("OrchSnapshot serve: stopped")
                    exit(0)
                }
            }
            source.resume()
            sources.append(source)
        }
        withExtendedLifetime(sources) { dispatchMain() }
    }
}

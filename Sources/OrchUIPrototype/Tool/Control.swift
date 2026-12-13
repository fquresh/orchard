// `OrchProto decide`: one control command at the moment an agent needs the user. A tool for live checks of the hook path.
import Foundation
import OrchCore
import OrchTransport

/// Waits for an agent in a folder to reach Needs you, sends one command to it, and waits for it to leave Needs you.
///
/// It prints one line for each state change of that agent, the command and its outcome.
/// It prints no field of another agent, so a run on a real daemon shows nothing of other sessions.
enum DecideTool {
    /// The options of one run.
    struct Options {
        var socket = ""
        var cwd = ""
        var action = ""
        var args: [String: JSONValue] = [:]
        var timeout: Duration = .seconds(120)

        /// Parses `<socket> --cwd <path> --action <name> [--args <json object>] [--timeout <s>]`.
        static func parse(_ arguments: [String]) -> Options? {
            guard let socket = arguments.first else { return nil }
            var options = Options(socket: socket)
            var rest = arguments.dropFirst()
            while let flag = rest.popFirst() {
                guard let value = rest.popFirst() else { return nil }
                switch flag {
                case "--cwd": options.cwd = value
                case "--action": options.action = value
                case "--args":
                    guard case .object(let object)? = try? JSONValue.parse(value) else { return nil }
                    options.args = object
                case "--timeout":
                    guard let seconds = Int(value), seconds > 0, seconds <= maxTimeoutSeconds else { return nil }
                    options.timeout = .seconds(seconds)
                default: return nil
                }
            }
            guard !options.cwd.isEmpty, CommandAction.all.contains(options.action) else { return nil }
            return options
        }
    }

    /// The longest wait that a run accepts, in seconds. Reason: a held hook ends after 600 s anyway.
    static let maxTimeoutSeconds = 900
    /// The time between 2 reads of the replica. Reason: short against a hook, light on the CPU.
    static let poll: Duration = .milliseconds(50)
    /// The extra watch after the agent left Needs you. Reason: the next state change of a short turn comes within it.
    static let settle: Duration = .seconds(3)

    /// Runs the tool. Returns the exit status: 0 when the agent left Needs you after an `ok` outcome.
    static func run(_ options: Options) async -> Int32 {
        let client = DaemonClient(
            connector: NIOConnector(.unixSocket(path: options.socket)),
            client: ClientInfo(name: "orchproto-decide", version: "0.1.0", instance: UUID().uuidString))
        await client.start()
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: options.timeout)
        var last: String?
        var target: String?
        var sent = false
        var status: Int32 = 1
        while clock.now < end {
            let replica = await client.replica
            // An ended agent of an earlier run in the same folder is not the target.
            let agent = replica.records(AgentRecord.self).first {
                $0.record.cwd.map(Self.samePath(options.cwd)) == true && ($0.id == target || $0.record.state != .ended)
            }
            if agent == nil, sent {
                log("agent \(target ?? "?"): left the replica")
                status = 0
                break
            }
            if let agent {
                let state = agent.record.state.wireValue + (agent.record.substate.map { "/" + $0.wireValue } ?? "")
                if state != last {
                    log("agent \(agent.id): \(state)")
                    last = state
                }
                if !sent, agent.record.state == .needsInput {
                    target = agent.id
                    sent = true
                    let command = Command(action: options.action, target: EntityKey(kind: EntityKind.agent, id: agent.id), args: options.args)
                    do {
                        let outcome = try await client.send(command)
                        log("sent \(options.action): \(outcome.status.wireValue)\(outcome.code.map { " " + $0 } ?? "")")
                        if outcome.status != .ok { break }
                    } catch {
                        log("sent \(options.action): \(error)")
                        break
                    }
                } else if sent, agent.id == target, agent.record.state != .needsInput {
                    // Watch the agent a little longer, so the log shows the turn that the decision let go on.
                    try? await Task.sleep(for: settle)
                    let after = await client.replica.record(AgentRecord.self, id: agent.id)
                    if let after { log("agent \(agent.id): \(after.state.wireValue) after \(settle)") }
                    status = 0
                    break
                }
            }
            try? await Task.sleep(for: poll)
        }
        if status != 0 { log(sent ? "the agent did not leave Needs you in time" : "no agent reached Needs you in time") }
        await client.stop()
        return status
    }

    /// `true` when 2 paths name one folder. Reason: macOS gives `/tmp` and `/private/tmp` for one folder.
    static func samePath(_ wanted: String) -> (String) -> Bool {
        { path in normalized(path) == normalized(wanted) }
    }

    private static func normalized(_ path: String) -> String {
        path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
    }

    private static func log(_ line: String) {
        let stamp = String(format: "%.3f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1_000))
        print("decide \(stamp): \(line)")
        fflush(stdout)
    }
}

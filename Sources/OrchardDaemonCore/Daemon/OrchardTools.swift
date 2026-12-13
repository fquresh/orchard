import Foundation
import OrchCore
import OrchTransport

#if canImport(Darwin)
import Darwin
#endif

/// The tool verbs of `orchard`: `doctor`, `allow`, `tailnet` and `resolve`. `orchctl` runs them through `orchard`.
///
/// Guarantees:
/// - Each verb calls the Tailscale CLI read only (`status`). None changes the Tailscale config.
/// - `allow` and `tailnet` change only their key of `config.json`, through `ConfigFile`.
/// - `allow` adds a node only when `tailscale status --json` names it, so a typo never reaches the file.
/// - `doctor` changes nothing. Its exit code is 0 when it found no problem, else 1.
public struct OrchardTools: Sendable {
    /// The home folder of the daemon.
    public let home: DaemonHome
    /// The home folder of the user.
    public let userHome: String
    /// The Tailscale CLI. `nil` looks for it in `PATH` and the fixed paths.
    public var cli: TailscaleCLI?
    /// The longest wait for the daemon on the unix socket in `doctor`. Reason: a local daemon answers in a few ms.
    public var daemonTimeoutMs: Int64 = 3_000
    /// Writes one line of normal output.
    public var out: @Sendable (String) -> Void = { line in print(line) }
    /// Writes one line of error output.
    public var err: @Sendable (String) -> Void = { line in FileHandle.standardError.write(Data(("orchard: " + line + "\n").utf8)) }

    /// Creates the tools. The CLI is looked for with `environment` and `runner`.
    public init(home: DaemonHome, userHome: String, environment: [String: String], runner: any ProcessRunner) {
        self.home = home
        self.userHome = userHome
        self.cli = TailscaleCLI.locate(environment: environment, runner: runner)
    }

    /// Runs a tool verb and returns the exit code: 0 success, 1 failure, 64 for `.run`, which is not a tool.
    public func run(_ verb: OrchardCommand.Verb) async -> Int32 {
        switch verb {
        case .run: return 64
        case .doctor: return await doctor()
        case .allow(let target): return allow(target)
        case .tailnet(let on): return setTailnet(on)
        case .resolve(let name): return resolve(name)
        }
    }

    // MARK: - allow, tailnet, resolve

    private func tailnetStatus() -> Result<TailscaleStatus, TailscaleError> {
        guard let cli else { return .failure(.notFound) }
        return cli.status()
    }

    private func allow(_ target: String) -> Int32 {
        let node: TailscaleNode
        switch tailnetStatus().flatMap({ $0.node(named: target) }) {
        case .success(let value): node = value
        case .failure(let error):
            err("cannot resolve \(TextRules.singleLine(target, maxLength: 64)): \(error)")
            return 1
        }
        do {
            try home.prepare()
        } catch {
            err("\(error)")
            return 1
        }
        if node.tagged { err("warning: node \(node.id) has a tag, so the daemon denies it") }
        switch ConfigFile.allow(node: node.id, path: home.configPath, userHome: userHome) {
        case .success(let config):
            out("allowed node \(node.id) (\(node.hostName.isEmpty ? "no host name" : node.hostName)) in \(home.configPath)")
            out("allowed_nodes: \(config.allowedNodes.joined(separator: ", "))")
            out("a running orchard reads it at its next tailnet poll, within \(TailnetListener.pollMs / 1_000) s")
            return 0
        case .failure(let error):
            err("\(error)")
            return 1
        }
    }

    private func setTailnet(_ on: Bool) -> Int32 {
        do {
            try home.prepare()
        } catch {
            err("\(error)")
            return 1
        }
        switch ConfigFile.setTailnet(on, path: home.configPath, userHome: userHome) {
        case .success(let config):
            out("tailnet \(on ? "on" : "off") in \(home.configPath)")
            if on && config.allowedNodes.isEmpty { out("warning: allowed_nodes is empty, so each tailnet peer is denied") }
            return 0
        case .failure(let error):
            err("\(error)")
            return 1
        }
    }

    private func resolve(_ name: String) -> Int32 {
        switch tailnetStatus().flatMap({ $0.node(named: name) }) {
        case .success(let node):
            guard let address = node.ipv4 else {
                err("node \(node.id) has no tailnet IPv4 address")
                return 1
            }
            out(address)
            return 0
        case .failure(let error):
            err("cannot resolve \(TextRules.singleLine(name, maxLength: 64)): \(error)")
            return 1
        }
    }

    // MARK: - doctor

    private func doctor() async -> Int32 {
        var problems: [String] = []
        func line(_ name: String, _ value: String) {
            out(name.padding(toLength: 16, withPad: " ", startingAt: 0) + value)
        }

        line("home", home.path)
        var tailnetOn = false
        var allowed: [String] = []
        switch home.loadConfig(userHome: userHome) {
        case .success(let config):
            tailnetOn = config.tailnet
            allowed = config.allowedNodes
            line("config", "tailnet \(config.tailnet ? "on" : "off"), \(config.allowedNodes.count) allowed nodes")
        case .failure(let error):
            line("config", "\(error)")
            problems.append("config.json is not valid")
        }

        line("tailscale cli", cli.map(\.path) ?? "not found")
        var status: TailscaleStatus?
        switch tailnetStatus() {
        case .success(let value):
            status = value
            line("tailscale", "version \(value.version.isEmpty ? "?" : value.version), state \(value.backendState)")
            line("logged in", value.isRunning ? "yes" : "no")
            line("own ip", value.selfNode?.ipv4 ?? "none")
            line("own node id", value.selfNode?.id ?? "none")
            line("own user id", value.selfNode?.userID.map { String($0) } ?? "none")
            line("own tags", value.selfNode?.tagged == true ? "yes: the daemon serves no tailnet peer" : "none")
            if tailnetOn && !value.isRunning { problems.append("Tailscale is not running or not logged in") }
            if tailnetOn && value.selfNode?.ipv4 == nil { problems.append("this node has no tailnet IPv4 address") }
            if tailnetOn && value.selfNode?.tagged == true { problems.append("this node has a tag") }
        case .failure(let error):
            line("tailscale", "\(error)")
            if tailnetOn { problems.append("the Tailscale CLI gives no status") }
        }

        if allowed.isEmpty {
            line("allowed nodes", "none")
            if tailnetOn { problems.append("allowed_nodes is empty: run orchctl allow <controller host name>") }
        }
        for (index, node) in allowed.enumerated() {
            let known = status.flatMap { try? $0.node(named: node).get() }
            let name = known.map { $0.hostName.isEmpty ? "no host name" : $0.hostName } ?? "not in this tailnet now"
            line(index == 0 ? "allowed nodes" : "", "\(node) (\(name))")
        }

        line("socket", socketDescription())
        if let machine = await daemonMachine() {
            let health = machine.adapters.first { $0.name == TailnetReport.healthName }
            if let health {
                line("listener", health.health.wireValue + (health.detail.map { " - " + $0 } ?? ""))
                if tailnetOn && health.health != .ok { problems.append("the tailnet listener is not ok") }
            } else {
                line("listener", tailnetOn ? "no report yet" : "off by config (orchard tailnet on)")
            }
        } else {
            line("listener", "no daemon answers on the socket")
            problems.append("no daemon answers on \(home.socketPath)")
        }

        if problems.isEmpty {
            out("result: ok")
            return 0
        }
        for problem in problems { out("problem: " + problem) }
        return 1
    }

    private func socketDescription() -> String {
        var info = stat()
        guard lstat(home.socketPath, &info) == 0 else { return "\(home.socketPath): absent" }
        let kind = info.st_mode & S_IFMT == S_IFSOCK ? "socket" : "not a socket"
        return "\(home.socketPath): \(kind), mode " + String(info.st_mode & 0o777, radix: 8)
    }

    /// The `machine` entity of the daemon on the unix socket, or `nil` when no daemon answers in time.
    private func daemonMachine() async -> MachineRecord? {
        guard FileIO.status(home.socketPath) != nil else { return nil }
        let client = DaemonClient(
            connector: NIOConnector(.unixSocket(path: home.socketPath)),
            client: ClientInfo(name: "orchard-doctor", version: OrchardDaemonInfo.version, instance: UUID().uuidString.lowercased()))
        await client.start()
        let timeoutMs = daemonTimeoutMs
        let record: MachineRecord? = await withTaskGroup(of: MachineRecord?.self) { group in
            group.addTask {
                for await batch in await client.replicaBatches() where !batch.replica.isSyncing {
                    if let machine = batch.replica.records(MachineRecord.self).first { return machine.record }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeoutMs) * 1_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        await client.stop()
        return record
    }
}

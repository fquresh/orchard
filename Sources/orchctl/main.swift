// The command line client of orchard. It connects through DaemonClient, so it also tests the client path.
//
// orchctl status|watch|dump|summary [--socket <path> | --host <name or IPv4> [--port <n>]] [--home <path>]
//   status  a table of the agents: state, substate, title, device, branch, tokens, age
//   summary  one read-only JSON snapshot including dormant agents. --names adds project and branch labels.
//   watch   each change as one JSON line, until Ctrl-C
//   dump    the snapshot as one JSON object
//   --host  connects over TCP to the daemon of a tailnet node, port 23947. A name goes through `orchard resolve`.
// orchctl doctor|allow <node-id or host>|tailnet on|off [--home <path>]
//   These verbs run the `orchard` binary in the folder of orchctl with the same verb: orchctl does not link
//   the daemon library, and the Tailscale and config logic lives there with its tests.
// orchctl hooks print [--orch-hook <path>]
//   prints the hook block for `~/.claude/settings.json` that runs `orch-hook`. It never writes that file.
import Foundation
import OrchCore
import OrchTransport

let usage = """
    usage: orchctl status|watch|dump|summary [--socket <path> | --host <name or IPv4> [--port <n>]] [--home <path>]
           --names  include project and branch labels in summary only
           orchctl doctor|allow <node-id or host>|tailnet on|off [--home <path>]
           orchctl fleet|attention|changes
           orchctl hooks print [--orch-hook <path>]
    """
/// How long orchctl waits for the first full sync. Reason: a local daemon answers in a few ms; 5 s covers a busy machine
/// and a tailnet path through a DERP relay.
let connectTimeoutMs: Int64 = 5_000
/// The tailnet port of orchard.
let tailnetPort = 23947

func fail(_ text: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data(("orchctl: " + text + "\n").utf8))
    exit(code)
}

// MARK: - Arguments

/// The `orchard` binary next to this binary, after symbolic links.
func siblingOrchard() -> String {
    let own = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let folder = URL(fileURLWithPath: own).resolvingSymlinksInPath().deletingLastPathComponent().path
    let path = folder + "/orchard"
    guard FileManager.default.isExecutableFile(atPath: path) else { fail("no orchard binary next to orchctl: \(path)", code: 1) }
    return path
}

/// Replaces this process with `orchard` and the given arguments. It returns only on a fault.
func execOrchard(_ arguments: [String]) -> Never {
    let path = siblingOrchard()
    let argv = ([path] + arguments).map { strdup($0) } + [nil]
    execv(path, argv)
    fail("cannot run \(path): errno \(errno)", code: 1)
}

/// The `orch-hook` binary next to this binary, after symbolic links, or `nil` when it is not there.
func siblingOrchHook() -> String? {
    let own = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let folder = URL(fileURLWithPath: own).resolvingSymlinksInPath().deletingLastPathComponent().path
    let path = folder + "/orch-hook"
    return FileManager.default.isExecutableFile(atPath: path) ? path : nil
}

/// `orchctl hooks print`: writes the block to stdout and a note to stderr. It reads nothing and writes no file.
func printHooks(_ rest: ArraySlice<String>) -> Never {
    var rest = rest
    var path: String?
    guard rest.popFirst() == "print" else { fail("hooks needs the word print\n" + usage, code: 64) }
    while let argument = rest.popFirst() {
        guard argument == "--orch-hook", let value = rest.popFirst(), value.hasPrefix("/") else {
            fail("hooks print takes only --orch-hook <absolute path>\n" + usage, code: 64)
        }
        path = value
    }
    let command = path ?? siblingOrchHook()
    if command == nil {
        FileHandle.standardError.write(Data("orchctl: no orch-hook next to orchctl; the block names the bare command orch-hook\n".utf8))
    }
    print(HookBlock.render(orchHook: command ?? "orch-hook"), terminator: "")
    FileHandle.standardError.write(
        Data("orchctl: merge this block into ~/.claude/settings.json yourself; orchctl never writes that file\n".utf8))
    exit(0)
}

var verb: String?
var includeNames = false
var socketFlag: String?
var homeFlag: String?
var hostFlag: String?
var portFlag = tailnetPort
var toolArguments: [String] = []
var arguments = Array(CommandLine.arguments.dropFirst())[...]
if let action = arguments.first, ["fleet", "attention", "changes"].contains(action) {
    guard arguments.count == 1 else { fail("This command takes no arguments.", code: 64) }
    let path = URL.homeDirectory.appending(path: ".orchard/fleet.json")
    let descriptor = open(path.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard descriptor >= 0 else { fail("Open Orchard and enable Share anonymous fleet status in Settings.", code: 1) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var info = stat()
    let limit = 4 * 1024 * 1024
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_uid == getuid(), info.st_mode & 0o077 == 0,
          let data = try? handle.read(upToCount: limit + 1), data.count <= limit,
          let report = try? JSONValue.parse(Array(data)), report["schema"]?.stringValue == "orchard.fleet.v1",
          let timestamp = report["captured_ms"]?.intValue,
          (0...45_000).contains(Date().timeIntervalSince1970 * 1000 - Double(timestamp)),
          let devices = report["devices"]?.arrayValue else {
        fail("No fresh report. Open Orchard and enable Share anonymous fleet status in Settings.", code: 1)
    }
    var output = report
    if action == "changes" {
        output = .object(["captured_ms": .int(timestamp), "changes": report["changes"] ?? .array([])])
    } else if action == "attention" {
        let rows: [JSONValue] = devices.map { device in
            let live = device["live"]?.boolValue == true
            var row: [String: JSONValue] = ["device": device["device"] ?? .null, "live": .bool(live)]
            if live, let agents = device["snapshot"]?["agents"]?.arrayValue {
                row["attention"] = .array(agents.filter {
                    ["needs_input", "failed", "suspect"].contains($0["state"]?.stringValue ?? "")
                })
            }
            return .object(row)
        }
        output = .object(["captured_ms": .int(timestamp), "devices": .array(rows)])
    }
    print(String(decoding: output.encoded(), as: UTF8.self))
    exit(0)
}
if arguments.first == "hooks" { printHooks(arguments.dropFirst()) }
while let argument = arguments.popFirst() {
    switch argument {
    case "doctor", "allow", "tailnet":
        guard verb == nil else { fail("give one command\n" + usage, code: 64) }
        verb = argument
        toolArguments.append(argument)
        if argument != "doctor" {
            guard let value = arguments.popFirst(), !value.hasPrefix("-") else { fail("\(argument) needs a value\n" + usage, code: 64) }
            toolArguments.append(value)
        }
    case "--names":
        includeNames = true
    case "--host":
        guard let value = arguments.popFirst(), !value.isEmpty else { fail("--host needs a name or an address\n" + usage, code: 64) }
        hostFlag = value
    case "--port":
        guard let value = arguments.popFirst().flatMap({ Int($0) }), (1...65_535).contains(value) else {
            fail("--port needs a number from 1 to 65535\n" + usage, code: 64)
        }
        portFlag = value
    case "--socket":
        guard let value = arguments.popFirst(), !value.isEmpty else { fail("--socket needs a path\n" + usage, code: 64) }
        socketFlag = value
    case "--home":
        guard let value = arguments.popFirst(), !value.isEmpty else { fail("--home needs a path\n" + usage, code: 64) }
        homeFlag = value
    case "--help", "-h":
        print(usage)
        exit(0)
    case "status", "watch", "dump", "summary":
        guard verb == nil else { fail("give one command\n" + usage, code: 64) }
        verb = argument
    default:
        fail("unknown argument: \(argument)\n" + usage, code: 64)
    }
}
guard let verb else { fail(usage, code: 64) }
if includeNames && verb != "summary" { fail("--names requires summary", code: 64) }
if !toolArguments.isEmpty {
    guard socketFlag == nil, hostFlag == nil else { fail("\(verb) takes only --home\n" + usage, code: 64) }
    execOrchard(toolArguments + (homeFlag.map { ["--home", $0] } ?? []))
}
if hostFlag != nil && socketFlag != nil { fail("give --socket or --host, not both\n" + usage, code: 64) }

let environment = ProcessInfo.processInfo.environment
let home = homeFlag ?? environment["ORCHARD_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? (NSHomeDirectory() + "/.orchard")
let socketPath = socketFlag ?? (home + "/orchard.sock")

/// `true` for a dotted IPv4 address.
func isIPv4(_ text: String) -> Bool {
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    return parts.count == 4 && parts.allSatisfy { part in !part.isEmpty && part.count <= 3 && UInt8(part) != nil }
}

/// The IPv4 address of a host: the text itself, or the answer of `orchard resolve`.
func resolveHost(_ host: String) -> String {
    if isIPv4(host) { return host }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: siblingOrchard())
    process.arguments = ["resolve", host]
    let output = Pipe()
    process.standardOutput = output
    do {
        try process.run()
    } catch {
        fail("cannot run orchard resolve: \(error)", code: 1)
    }
    // The answer is one address, so a small read is enough.
    let data = output.fileHandleForReading.readDataToEndOfFile().prefix(256)
    process.waitUntilExit()
    let address = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard process.terminationStatus == 0, isIPv4(address) else { fail("cannot resolve the host \(host)", code: 1) }
    return address
}

// MARK: - Connection

let target: NIOConnector.Target
let targetText: String
if let hostFlag {
    let address = resolveHost(hostFlag)
    target = .tcp(host: address, port: portFlag)
    targetText = "\(address):\(portFlag)"
} else {
    target = .unixSocket(path: socketPath)
    targetText = socketPath
}

let client = DaemonClient(
    connector: NIOConnector(target),
    client: ClientInfo(name: "orchctl", version: "0.1.0", instance: UUID().uuidString.lowercased()))
await client.start()

/// Waits for the first complete sync, or ends the program after the timeout.
func firstSync() async -> Replica {
    let replica: Replica? = await withTaskGroup(of: Replica?.self) { group in
        group.addTask {
            for await batch in await client.replicaBatches() {
                let state = await client.status.state
                if state == .live && !batch.replica.isSyncing && batch.replica.count > 0 { return batch.replica }
            }
            return nil
        }
        group.addTask {
            try? await Task.sleep(nanoseconds: UInt64(connectTimeoutMs) * 1_000_000)
            return nil
        }
        group.addTask {
            // A refused dial or a rejected handshake means that no daemon will answer: stop at once.
            for await status in await client.statusUpdates() {
                switch status.lastEnd {
                case .connectFailed(refused: true)?, .rejected?: return nil
                default: continue
                }
            }
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
    guard let replica else {
        let reason = await client.status.lastEnd.map { " (\($0))" } ?? ""
        fail("no daemon answers on \(targetText)\(reason)", code: 1)
    }
    return replica
}

// MARK: - Output

func human(_ value: Int64) -> String {
    switch value {
    case ..<1_000: return "\(value)"
    case ..<1_000_000: return String(format: "%.1fk", Double(value) / 1_000)
    case ..<1_000_000_000: return String(format: "%.1fM", Double(value) / 1_000_000)
    default: return String(format: "%.1fG", Double(value) / 1_000_000_000)
    }
}

func age(_ sinceMs: Int64?, nowMs: Int64) -> String {
    guard let sinceMs else { return "-" }
    let seconds = max(0, (nowMs - sinceMs) / 1_000)
    switch seconds {
    case ..<60: return "\(seconds)s"
    case ..<3_600: return "\(seconds / 60)m"
    case ..<86_400: return "\(seconds / 3_600)h"
    default: return "\(seconds / 86_400)d"
    }
}

func cut(_ text: String, _ width: Int) -> String {
    text.count <= width ? text : String(text.prefix(width - 1)) + "~"
}

func table(_ rows: [[String]]) -> String {
    guard let header = rows.first else { return "" }
    var widths = header.map(\.count)
    for row in rows {
        for (index, cell) in row.enumerated() { widths[index] = max(widths[index], cell.count) }
    }
    return rows.map { row in
        row.enumerated().map { index, cell in
            index == row.count - 1 ? cell : cell.padding(toLength: widths[index], withPad: " ", startingAt: 0)
        }.joined(separator: "  ")
    }.joined(separator: "\n")
}

func status(_ replica: Replica) {
    let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
    let device = replica.records(MachineRecord.self).first?.record.host ?? "-"
    var branches: [String: String] = [:]
    for (id, _, record) in replica.records(WorktreeRecord.self) { branches[id] = record.branch ?? "(detached)" }
    let agents = replica.records(AgentRecord.self).sorted { a, b in
        if a.record.state.rank != b.record.state.rank { return a.record.state.rank < b.record.state.rank }
        return (a.record.title, a.id) < (b.record.title, b.id)
    }
    var rows = [["STATE", "SUBSTATE", "TITLE", "DEVICE", "BRANCH", "TOKENS", "AGE"]]
    for (_, _, agent) in agents {
        let tokens = agent.tokens.map { human($0.input + $0.output + $0.cache) } ?? "-"
        let branch = agent.worktree.flatMap { branches[$0] } ?? "-"
        rows.append([
            agent.state.wireValue + (agent.confidence == .high ? "" : " (\(agent.confidence.wireValue))"),
            agent.substate?.wireValue ?? "-", cut(agent.title, 40), device, cut(branch, 30), tokens, age(agent.sinceMs, nowMs: nowMs),
        ])
    }
    print(table(rows))
    print("\(agents.count) agents")
    for adapter in replica.records(MachineRecord.self).first?.record.adapters ?? [] where adapter.health != .ok {
        print("adapter \(adapter.name): \(adapter.health.wireValue)" + (adapter.detail.map { " - " + $0 } ?? ""))
    }
}

func entityJSON(_ entity: Entity) -> JSONValue {
    .object(["kind": .string(entity.key.kind), "id": .string(entity.key.id), "rev": .int(Int64(entity.rev)), "data": entity.data])
}

func printLine(_ value: JSONValue) {
    print(String(decoding: value.encoded(), as: UTF8.self))
}

func causeName(_ cause: ReplicaUpdate.Cause) -> String {
    switch cause {
    case .snapshot: return "snapshot"
    case .resume: return "resume"
    case .live: return "live"
    }
}

// MARK: - Commands

switch verb {
case "status":
    status(await firstSync())
case "summary":
    let replica = await firstSync()
    let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
    printLine(FleetSummary.snapshot(replica, nowMs: nowMs, includeNames: includeNames))
case "dump":
    let replica = await firstSync()
    let daemon = await client.status.daemon
    var members: [String: JSONValue] = ["entities": .array(replica.allEntities.map(entityJSON))]
    if let daemon {
        members["daemon"] = .object([
            "version": .string(daemon.version), "machine_id": .string(daemon.machineID), "epoch": .string(daemon.epoch),
            "os": .string(daemon.os), "started_ms": .int(daemon.startedMs),
        ])
    }
    printLine(.object(members))
default:
    signal(SIGINT, SIG_DFL)
    _ = await firstSync()
    for await batch in await client.replicaBatches() {
        for update in batch.updates {
            for change in update.changes {
                switch change {
                case .put(let entity):
                    var line = entityJSON(entity)
                    if case .object(var members) = line {
                        members["op"] = .string("put")
                        members["cause"] = .string(causeName(update.cause))
                        line = .object(members)
                    }
                    printLine(line)
                case .removed(let key):
                    printLine(.object([
                        "op": .string("delete"), "cause": .string(causeName(update.cause)), "kind": .string(key.kind),
                        "id": .string(key.id),
                    ]))
                }
            }
            for event in update.events {
                printLine(.object(["op": .string("event"), "name": .string(event.name), "ts_ms": .int(event.tsMs), "data": event.data]))
            }
        }
        if batch.updatesLost { printLine(.object(["op": .string("updates_lost")])) }
        fflush(stdout)
    }
}
await client.stop()
exit(0)

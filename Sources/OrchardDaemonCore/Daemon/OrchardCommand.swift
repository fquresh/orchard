import Dispatch
import Foundation
import OrchCore
import OrchTransport

#if canImport(Darwin)
import Darwin
#endif

/// The command line of `orchard`.
///
/// `orchard [run|doctor|allow <node>|tailnet on|off|resolve <name>] [--foreground] [--home <path>] [--version]`
/// - With no verb, or `run`, the daemon runs. `--foreground` also writes each log line to stderr.
///   The daemon always runs in its own process: launchd starts it the same way.
/// - `doctor`, `allow`, `tailnet` and `resolve` are tools for the user and the install script (`OrchardTools`).
///   They do not take the instance lock, so they work while the daemon runs.
/// - `--home <path>` replaces `ORCHARD_HOME` and `~/.orchard`.
/// - `--version` prints the version and ends.
public enum OrchardCommand {
    /// The parsed flags.
    public struct Flags: Sendable, Equatable {
        /// What to do.
        public var verb = Verb.run
        /// `--foreground`.
        public var foreground = false
        /// `--home`.
        public var home: String?
        /// `--version`.
        public var version = false
        /// `--help`.
        public var help = false

        /// Creates the flags with no flag set.
        public init() {}
    }

    /// The verbs of the command line.
    public enum Verb: Sendable, Equatable {
        /// Run the daemon.
        case run
        /// Print the Tailscale and listener checks.
        case doctor
        /// Add a node to `allowed_nodes`: a node ID or a host name of the tailnet.
        case allow(String)
        /// Set `tailnet` in `config.json`.
        case tailnet(Bool)
        /// Print the tailnet IPv4 address of a node.
        case resolve(String)
    }

    /// The usage text.
    public static let usage =
        "usage: orchard [run|doctor|allow <node-id|host>|tailnet on|off|resolve <host>] [--foreground] [--home <path>] [--version]"

    /// Parses the arguments without the program name.
    public static func parse(_ arguments: [String]) -> Result<Flags, ConfigError> {
        var flags = Flags()
        var index = 0
        var sawVerb = false
        func operand() -> String? {
            index += 1
            guard index < arguments.count, !arguments[index].isEmpty, !arguments[index].hasPrefix("-") else { return nil }
            return arguments[index]
        }
        while index < arguments.count {
            let word = arguments[index]
            if ["run", "doctor", "allow", "tailnet", "resolve"].contains(word) {
                guard !sawVerb else { return .failure(ConfigError("give one verb")) }
                sawVerb = true
            }
            switch word {
            case "run": flags.verb = .run
            case "doctor": flags.verb = .doctor
            case "allow":
                guard let value = operand() else { return .failure(ConfigError("allow needs a node ID or a host name")) }
                flags.verb = .allow(value)
            case "resolve":
                guard let value = operand() else { return .failure(ConfigError("resolve needs a host name")) }
                flags.verb = .resolve(value)
            case "tailnet":
                switch operand() {
                case "on"?: flags.verb = .tailnet(true)
                case "off"?: flags.verb = .tailnet(false)
                default: return .failure(ConfigError("tailnet needs on or off"))
                }
            case "--foreground": flags.foreground = true
            case "--version": flags.version = true
            case "--help", "-h": flags.help = true
            case "--home":
                index += 1
                guard index < arguments.count, !arguments[index].isEmpty else { return .failure(ConfigError("--home needs a path")) }
                flags.home = arguments[index]
            default:
                return .failure(ConfigError("unknown argument: \(TextRules.singleLine(arguments[index], maxLength: 80))"))
            }
            index += 1
        }
        return .success(flags)
    }

    #if canImport(Darwin)
    /// Runs the daemon until `SIGTERM` or `SIGINT`. Returns the exit code.
    public static func main(arguments: [String], environment: [String: String]) async -> Int32 {
        let flags: Flags
        switch parse(arguments) {
        case .success(let value): flags = value
        case .failure(let error):
            printError("orchard: \(error)\n\(usage)")
            return 64
        }
        if flags.help {
            print(usage)
            return 0
        }
        if flags.version {
            print("\(OrchardDaemonInfo.name) \(OrchardDaemonInfo.version)")
            return 0
        }

        let userHome = environment["HOME"] ?? NSHomeDirectory()
        let home = DaemonHome.resolve(flag: flags.home, environment: environment, userHome: userHome)
        if flags.verb != .run {
            let tools = OrchardTools(home: home, userHome: userHome, environment: environment, runner: SystemProcessRunner())
            return await tools.run(flags.verb)
        }
        // The stop signals first: from here on, a SIGTERM during the start is recorded, not lost (`StopSignals`).
        // Before this line the default action still ends the process.
        guard let stopSignals = StopSignals.install([SIGTERM, SIGINT]) else {
            printError("orchard: cannot watch the stop signals")
            return 1
        }
        do {
            try home.prepare()
        } catch {
            printError("orchard: \(error)")
            return 1
        }
        let lock: InstanceLock
        switch InstanceLock.acquire(path: home.lockPath) {
        case .acquired(let value): lock = value
        case .held(let pid):
            let owner = pid.map { " (pid \($0))" } ?? ""
            printError("orchard: another orchard runs with the home \(home.path)\(owner). Stop it first, or give another --home.")
            return 2
        case .failed(let reason):
            printError("orchard: \(reason)")
            return 1
        }
        defer { lock.release() }

        let config: DaemonConfig
        switch home.loadConfig(userHome: userHome) {
        case .success(let value): config = value
        case .failure(let error):
            printError("orchard: \(error)")
            return 78
        }
        let parts = DaemonParts.system
        let log = DaemonLog(
            path: home.logPath, maxBytes: config.logMaxBytes, level: config.logLevel, echo: flags.foreground, clock: parts.clock)
        let machineID: String
        do {
            machineID = try home.machineID()
        } catch {
            log.error("\(error)")
            printError("orchard: \(error)")
            return 1
        }

        signal(SIGPIPE, SIG_IGN)
        var options = RuntimeOptions(
            home: home, config: config, machine: DaemonEngine.MachineFacts(id: machineID, host: hostName(), os: osName()),
            childEnvironment: ProcessEnvironment.child(base: environment))
        options.tailnet.port = config.tailnetPort
        let runtime: DaemonRuntime
        do {
            runtime = try await DaemonRuntime.start(options: options, parts: parts, log: log)
        } catch {
            log.error("cannot listen: \(error)")
            printError("orchard: cannot listen on \(home.socketPath): \(error)")
            return 2
        }

        let number = await stopSignals.wait()
        log.info("signal \(number): stopping")
        await runtime.stop()
        return 0
    }
    #endif

    private static func printError(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    /// The short host name.
    static func hostName() -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else { return "unknown" }
        let name = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return name.split(separator: ".").first.map(String.init) ?? name
    }

    /// The OS name and version, for example `macOS 26.5.1`.
    static func osName() -> String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        #if os(macOS)
        let name = "macOS"
        #else
        let name = "Linux"
        #endif
        return "\(name) \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }
}

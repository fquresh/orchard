import OrchCore

/// The settings of `orchard` from `<home>/config.json`. Each value has a default, so an absent file is valid.
///
/// Keys (each one optional):
/// - `claude_home`: the Claude Code folder. Default `~/.claude`.
/// - `claude_binaries`: the paths where the `claude` binary can be, in order. Default: the usual install paths.
/// - `claude_agents_command`: `false` turns off `claude agents --json`. Default `true`.
/// - `git_path`: the git binary. Default `/usr/bin/git`.
/// - `log_level`: `info` or `debug`. Default `info`. Only `debug` can write names of sessions.
/// - `log_max_bytes`: the size at which the log file starts again. Default 5 MiB.
/// - `tailnet`: `true` opens the TCP listener on the tailnet IPv4 address, port 23947. Default `false`.
/// - `tailnet_port`: the TCP port of the tailnet listener. Default 23947. The daemon reads it at start only.
/// - `allowed_nodes`: the stable node IDs that can connect over the tailnet. Default: none, so each peer is denied.
public struct DaemonConfig: Sendable, Equatable {
    /// The level of the log.
    public enum LogLevel: String, Sendable {
        /// Counts, health and faults. No session text, no title and no path of a session.
        case info
        /// Also the details of each change.
        case debug
    }

    /// The Claude Code folder.
    public var claudeHome: String
    /// The paths where the `claude` binary can be, in order.
    public var claudeBinaries: [String]
    /// Whether the daemon runs `claude agents --json`.
    public var claudeAgentsCommand: Bool
    /// The git binary.
    public var gitPath: String
    /// The level of the log.
    public var logLevel: LogLevel
    /// The size of the log file at which the daemon moves it to `orchard.log.1` and starts a new one.
    /// Reason: two files of 5 MiB hold weeks of `info` lines and stay small on disk.
    public var logMaxBytes: Int64
    /// Whether the daemon listens on its tailnet address.
    public var tailnet: Bool
    /// The TCP port of the tailnet listener.
    public var tailnetPort: Int
    /// The stable node IDs that can connect over the tailnet, in file order, with no repeat.
    public var allowedNodes: [String]

    /// The most entries of `allowed_nodes`. Reason: a personal tailnet has a few controllers; the cap bounds the file.
    public static let maxAllowedNodes = 64

    /// The largest config file that the daemon reads.
    public static let maxFileBytes = 65_536

    /// The defaults for a home folder of the user.
    public static func defaults(userHome: String) -> DaemonConfig {
        DaemonConfig(
            claudeHome: userHome + "/.claude",
            claudeBinaries: [
                userHome + "/.local/bin/claude", userHome + "/.claude/local/claude", "/opt/homebrew/bin/claude",
                "/usr/local/bin/claude",
            ],
            claudeAgentsCommand: true, gitPath: "/usr/bin/git", logLevel: .info, logMaxBytes: 5 * 1_048_576, tailnet: false,
            tailnetPort: TailnetListener.defaultPort, allowedNodes: [])
    }

    /// Reads the config file over the defaults. A value with a wrong type is an error, so a typo does not pass in silence.
    public static func parse(_ bytes: [UInt8], userHome: String) -> Result<DaemonConfig, ConfigError> {
        var config = defaults(userHome: userHome)
        guard bytes.count <= maxFileBytes else { return .failure(ConfigError("config.json is larger than 64 KiB")) }
        guard let value = try? JSONValue.parse(bytes, maxDepth: 8), case .object(let members) = value else {
            return .failure(ConfigError("config.json is not a JSON object"))
        }
        func expand(_ path: String) -> String {
            path == "~" ? userHome : path.hasPrefix("~/") ? userHome + path.dropFirst() : path
        }
        for (key, member) in members {
            switch key {
            case "claude_home":
                guard let text = member.stringValue, !text.isEmpty else { return .failure(ConfigError("claude_home must be a path")) }
                config.claudeHome = expand(text)
            case "claude_binaries":
                guard let list = member.arrayValue?.compactMap(\.stringValue), list.count == member.arrayValue?.count else {
                    return .failure(ConfigError("claude_binaries must be a list of paths"))
                }
                config.claudeBinaries = list.map(expand)
            case "claude_agents_command":
                guard let flag = member.boolValue else { return .failure(ConfigError("claude_agents_command must be true or false")) }
                config.claudeAgentsCommand = flag
            case "git_path":
                guard let text = member.stringValue, text.hasPrefix("/") || text.hasPrefix("~/") else {
                    return .failure(ConfigError("git_path must be an absolute path"))
                }
                config.gitPath = expand(text)
            case "log_level":
                guard let text = member.stringValue, let level = LogLevel(rawValue: text) else {
                    return .failure(ConfigError("log_level must be info or debug"))
                }
                config.logLevel = level
            case "log_max_bytes":
                guard let size = member.intValue, size >= 65_536, size <= 1 << 30 else {
                    return .failure(ConfigError("log_max_bytes must be from 65536 to 1073741824"))
                }
                config.logMaxBytes = size
            case "tailnet":
                guard let flag = member.boolValue else { return .failure(ConfigError("tailnet must be true or false")) }
                config.tailnet = flag
            case "tailnet_port":
                guard let port = member.intValue, (1_024...65_535).contains(port) else {
                    return .failure(ConfigError("tailnet_port must be from 1024 to 65535"))
                }
                config.tailnetPort = Int(port)
            case "allowed_nodes":
                guard let list = member.arrayValue?.compactMap(\.stringValue), list.count == member.arrayValue?.count,
                    list.count <= maxAllowedNodes, list.allSatisfy(TailscaleParse.isNodeID)
                else {
                    return .failure(ConfigError("allowed_nodes must be a list of at most \(maxAllowedNodes) node IDs (letters and digits)"))
                }
                var unique: [String] = []
                for node in list where !unique.contains(node) { unique.append(node) }
                config.allowedNodes = unique
            default:
                // An unknown key is a key of a later version. It is not an error.
                continue
            }
        }
        return .success(config)
    }
}

/// Why the config file is not valid. The text names the key and never holds a value of the file.
public struct ConfigError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The reason.
    public var description: String

    /// Creates the error.
    public init(_ description: String) {
        self.description = description
    }
}

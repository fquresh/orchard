// Where the local daemon listens.
import Foundation

/// The address of the daemon on this Mac.
public nonisolated enum DaemonEndpoint {
    /// The environment variable that replaces the socket path. Tests and the fixture server use it.
    public static let socketEnvironmentKey = "ORCHARD_SOCKET"
    /// The socket path below the home directory.
    public static let defaultSocketRelativePath = ".orchard/orchard.sock"
    /// The default socket path as the UI shows it.
    public static let defaultSocketDisplayPath = "~/" + defaultSocketRelativePath

    /// The socket path of the local daemon: the value of `ORCHARD_SOCKET` when it is set and not empty,
    /// else `~/.orchard/orchard.sock`. A leading `~/` of the value becomes the home directory.
    public static func localSocketPath(environment: [String: String], home: String) -> String {
        let base = home.hasSuffix("/") ? String(home.dropLast()) : home
        guard let value = environment[socketEnvironmentKey], !value.isEmpty else {
            return base + "/" + defaultSocketRelativePath
        }
        if value == "~" { return base }
        if value.hasPrefix("~/") { return base + "/" + value.dropFirst(2) }
        return value
    }
}

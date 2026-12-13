// The daemon logic of Orchard: adapters, the state reducer, the git poller and the daemon runtime.

/// The name and the version of the daemon.
public enum OrchardDaemonInfo {
    /// The name of the daemon binary.
    public static let name = "orchard"
    /// The version that `welcome.daemon.version` and the `machine` entity carry.
    public static let version = "0.1.0"
}

/// The settings of each TCP connection. The unix socket uses none of them.
///
/// Source of each default: A test can set smaller values.
public struct TCPSettings: Sendable, Equatable {
    /// `TCP_NODELAY`. A small control frame must not wait for the Nagle timer.
    public var noDelay = true
    /// The longest time of one dial, in ms.
    public var connectTimeoutMs: Int64 = 5_000
    /// `SO_KEEPALIVE`. The kernel probes are a second guard behind the heartbeat of the protocol.
    public var keepalive = true
    /// `TCP_KEEPALIVE`: the idle time before the first probe, in seconds.
    public var keepaliveIdleSeconds = 10
    /// `TCP_KEEPINTVL`: the time between two probes, in seconds.
    public var keepaliveIntervalSeconds = 5
    /// `TCP_KEEPCNT`: the count of probes with no answer before the kernel drops the connection.
    /// With the values above, the kernel drops a dead peer after 25 s. The heartbeat is earlier, at 15 s.
    public var keepaliveCount = 3
    /// `TCP_RXT_CONNDROPTIME`: the kernel drops a connection whose data stays with no acknowledgement for this time, in seconds.
    /// Without it, macOS sends the data again for about 511 s.
    public var connectionDropSeconds = 15

    /// Creates the settings.
    public init() {}

    /// The settings.
    public static let standard = TCPSettings()
}

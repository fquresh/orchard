import OrchCore
import OrchTransport

/// The daemon side of one stream, as a provider uses it: output, snapshots, size and the end.
///
/// `StreamSink` of the transport conforms to it. A test gives a recording value instead.
/// The calls of one output must come from one task, and each call must finish before the next starts.
public protocol StreamOutput: Sendable {
    /// Gives output bytes. The server keeps the newest bytes and never waits for a client.
    func write(_ bytes: [UInt8]) async
    /// Gives a snapshot of the state after each byte that `write` got before this call.
    func snapshot(_ bytes: [UInt8]) async
    /// Says that the size in effect changed.
    func size(cols: Int, rows: Int) async
    /// Ends the stream. The client gets the bytes that wait, then `stream.closed` with the code.
    func end(_ code: StreamCloseCode) async
}

extension StreamSink: StreamOutput {}

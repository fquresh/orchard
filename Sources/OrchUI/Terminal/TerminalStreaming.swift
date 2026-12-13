// The two protocols that connect a terminal pane to a stream. They use types of OrchCore only.
// The owner of the daemon link implements them. The tests implement them with fakes.
import OrchCore

/// Opens `term` streams. The owner of the link adopts it.
///
/// Guarantees of an implementation:
/// - It delivers the events of one stream in order, on the main actor.
/// - It opens the stream again after a link loss and reports the loss as `StreamEvent.interrupted`.
public protocol TerminalStreamProviding: AnyObject {
    /// Registers a stream. The events arrive through `onEvent`, the first one after the link is live.
    func openTerminalStream(
        _ request: StreamRequest, onEvent: @escaping @MainActor (StreamEvent) -> Void
    ) -> any TerminalStreamControlling
}

/// The control of one open stream, as the pane uses it.
public protocol TerminalStreamControlling: AnyObject {
    /// Reports bytes that the view took. The stream returns credit to the daemon from this count.
    func consumed(_ bytes: Int)
    /// Queues input bytes. Returns `false` when the bytes were not queued.
    func sendInput(_ bytes: [UInt8]) -> Bool
    /// Asks for a new size of the view, in cells.
    func resize(cols: Int, rows: Int)
    /// Closes the stream. No event follows.
    func close()
}

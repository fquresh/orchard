import OrchCore

/// One input of a client for a pane: literal text, or one named key.
public enum PaneInput: Sendable, Equatable {
    /// Literal text. The pane gets it as typed text.
    case text(String)
    /// A key by its name, for example `enter`, `esc` or `ctrl+c`.
    case key(String)
}

/// What a pane source did with a request for another size.
public enum PaneResizeOutcome: Sendable, Equatable {
    /// The pane has the size now.
    case applied(cols: Int, rows: Int)
    /// The source cannot change the size. The note says why. The stream goes on with its old size.
    case ignored(note: String)
}

/// One event of a pane feed.
public enum PaneEvent: Sendable, Equatable {
    /// New terminal bytes. A source gives at most `PaneFeedLimits.maxEventBytes` bytes in one event.
    case bytes([UInt8])
    /// A snapshot of the screen. It answers `requestScreen` and shows the state after each byte that came before it.
    case screen([UInt8])
    /// The size of the pane changed.
    case size(cols: Int, rows: Int)
    /// The process of the pane ended, or the pane is gone.
    case exited
}

/// The limits of a pane feed.
public enum PaneFeedLimits {
    /// The largest byte count of one `bytes` event. Reason: it equals the largest frame of the stream protocol,
    /// so one event never holds more than one frame.
    public static let maxEventBytes = 65_536
}

/// The ordered output of one attached pane.
///
/// The provider reads it with one task. The feed never buffers without bound: it makes the next event
/// when `next` asks for it, or it drops what a slow reader cannot take and says so with a new screen.
public protocol PaneFeed: Sendable {
    /// Waits for the next event. Returns `nil` after `close`, or when the feed cannot continue.
    func next() async -> PaneEvent?
    /// Asks for a screen. It arrives as a `screen` event, in order with the `bytes` events.
    func requestScreen() async
    /// Ends the feed. A waiting `next` returns `nil`.
    func close() async
}

/// An attached pane: its feed and the size in effect.
public struct PaneAttachment: Sendable {
    /// The ordered output of the pane.
    public var feed: any PaneFeed
    /// The width in cells.
    public var cols: Int
    /// The height in cells.
    public var rows: Int

    /// Creates the value.
    public init(feed: any PaneFeed, cols: Int, rows: Int) {
        self.feed = feed
        self.cols = cols
        self.rows = rows
    }
}

/// Why a pane did not attach.
public enum PaneAttachFailure: Error, Sendable, Equatable {
    /// The pane does not exist.
    case notFound
    /// Each other fault. The text has no path and no pane content.
    case failed(String)
}

/// A place that gives the screen and the input of terminal panes. The real one is herdr.
public protocol PaneSource: Sendable {
    /// Attaches to a pane. The feed starts with the current state.
    func attach(pane: PaneKey, cols: Int, rows: Int) async -> Result<PaneAttachment, PaneAttachFailure>
    /// Sends input to a pane, in order. Returns `false` when the pane did not take all of it.
    func send(pane: PaneKey, inputs: [PaneInput]) async -> Bool
    /// Asks for another size. A source that cannot resize returns `ignored`.
    func resize(pane: PaneKey, cols: Int, rows: Int) async -> PaneResizeOutcome
}

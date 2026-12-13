// The state of the diff view: the load phase, the parsed document, the collapsed files and the scroll requests.
// The data comes through the `DiffSource` protocol, so tests run with a fake and the app plugs in the daemon.
import Foundation
import Observation

/// The text of a diff as a daemon sends it.
public nonisolated struct DiffPayload: Sendable, Equatable {
    /// The unified diff text.
    public var text: String
    /// `true` when the sender cut the text.
    public var isTruncated: Bool

    /// Creates a payload.
    public init(text: String, isTruncated: Bool = false) {
        self.text = text
        self.isTruncated = isTruncated
    }
}

/// Where the diff of an agent comes from. The app implements it with the `worktree.diff` command.
public protocol DiffSource: AnyObject, Sendable {
    /// Loads the diff of the worktree of an agent. It throws when the daemon cannot give it.
    func loadDiff(agentID: String) async throws -> DiffPayload
}

/// The model of the diff view.
///
/// Guarantees:
/// - A load that is older than the last call of `load` never changes the state.
/// - The parse runs off the main actor. The main actor builds the layout only.
/// - The layout changes only when the document or the collapsed set changes, and `layoutVersion` then grows by one.
@Observable
public final class DiffModel {
    /// Where the load is.
    public enum Phase: Equatable {
        /// No load yet.
        case idle
        /// A load runs.
        case loading
        /// The diff is here. It can have no file.
        case loaded
        /// The load failed. The text is for the user.
        case failed(String)
    }

    /// A request to scroll to a file. The serial changes with each request, so the same file can be asked twice.
    public struct ScrollRequest: Equatable {
        /// The file index.
        public let file: Int
        /// A counter.
        public let serial: Int
    }

    /// The phase.
    public private(set) var phase: Phase = .idle
    /// The parsed diff.
    public private(set) var document = DiffDocument.empty
    /// The layout of the document with the collapsed files.
    public private(set) var layout = DiffLayout.empty
    /// The files that show their header only.
    public private(set) var collapsed: Set<Int> = []
    /// Grows by one for each new layout. The text view applies a layout once for each version.
    public private(set) var layoutVersion = 0
    /// The last scroll request. The text view clears nothing; it remembers the serial that it handled.
    public private(set) var scrollRequest: ScrollRequest?
    /// The file at the top of the view. The text view reports it while the user scrolls.
    public var currentFile: Int = 0

    private let source: any DiffSource
    private let limits: DiffLimits
    private var generation = 0

    /// Creates a model.
    public init(source: any DiffSource, limits: DiffLimits = .standard) {
        self.source = source
        self.limits = limits
    }

    /// Creates a model that shows a diff text that is already here. For pictures and tests.
    public convenience init(text: String, isTruncated: Bool = false, limits: DiffLimits = .standard) {
        self.init(source: StaticDiffSource(payload: DiffPayload(text: text, isTruncated: isTruncated)), limits: limits)
        show(DiffParser.parse(text, sourceTruncated: isTruncated, limits: limits))
    }

    /// Loads the diff of an agent. A new call replaces a load that still runs.
    public func load(agentID: String) async {
        generation += 1
        let mine = generation
        phase = .loading
        let limits = self.limits
        do {
            let payload = try await source.loadDiff(agentID: agentID)
            let parsed = await Task.detached(priority: .userInitiated) {
                DiffParser.parse(payload.text, sourceTruncated: payload.isTruncated, limits: limits)
            }.value
            guard mine == generation else { return }
            show(parsed)
        } catch {
            guard mine == generation else { return }
            phase = .failed(Self.message(for: error))
        }
    }

    /// The text for the user. A raw error text of a daemon never shows.
    static func message(for error: Error) -> String {
        if error is CancellationError { return "The load stopped." }
        return "The diff could not load."
    }

    private func show(_ parsed: DiffDocument) {
        document = parsed
        collapsed = []
        currentFile = 0
        phase = .loaded
        rebuildLayout()
    }

    private func rebuildLayout() {
        layout = DiffLayout(document: document, collapsed: collapsed)
        layoutVersion += 1
    }

    // MARK: Collapse and scroll

    /// Collapses or expands one file.
    public func toggle(file: Int) {
        guard document.files.indices.contains(file) else { return }
        if collapsed.contains(file) { collapsed.remove(file) } else { collapsed.insert(file) }
        rebuildLayout()
    }

    /// Collapses each file.
    public func collapseAll() {
        collapsed = Set(document.files.indices)
        rebuildLayout()
    }

    /// Expands each file.
    public func expandAll() {
        collapsed = []
        rebuildLayout()
    }

    /// `true` when each file shows its header only.
    public var isAllCollapsed: Bool { !document.files.isEmpty && collapsed.count == document.files.count }

    /// Scrolls to a file and expands it.
    public func focus(file: Int) {
        guard document.files.indices.contains(file) else { return }
        if collapsed.contains(file) {
            collapsed.remove(file)
            rebuildLayout()
        }
        currentFile = file
        scrollRequest = ScrollRequest(file: file, serial: (scrollRequest?.serial ?? 0) + 1)
    }

    /// Scrolls to the file with a path. The Files block of the inspector calls it. A path that is not in the diff does nothing.
    @discardableResult
    public func focus(path: String) -> Bool {
        guard let index = document.files.firstIndex(where: { $0.path == path }) else { return false }
        focus(file: index)
        return true
    }
}

/// A source that gives one payload. Used for pictures and tests.
private final class StaticDiffSource: DiffSource {
    let payload: DiffPayload
    init(payload: DiffPayload) { self.payload = payload }
    func loadDiff(agentID: String) async throws -> DiffPayload { payload }
}

// The state of the command palette: the query, the stage, the rows and the selection.
// The model has no view code. Keys arrive as method calls, so a test drives it without a window.
import Foundation
import Observation

/// One row of the palette list.
public nonisolated struct PaletteRow: Sendable, Equatable, Identifiable {
    /// What the row shows and does.
    public enum Content: Sendable, Equatable {
        case agent(PaletteAgent)
        case action(kind: PaletteActionKind, title: String, command: PaletteCommand?)
    }

    /// A stable key: `agent.<id>`, `action.<kind>` or `option.<kind>.<value>`.
    public let id: String
    /// The row content.
    public let content: Content
    /// The matched positions in the title, for highlighting.
    public let titlePositions: [Int]
    /// The line under the title of an action, for example "for auth-fixes" or the reason of a disabled row.
    public let detail: String?
    /// `false` for an action that cannot run now. The row shows dimmed and Return does nothing.
    public let isEnabled: Bool

    /// The title text of the row.
    public var title: String {
        switch content {
        case .agent(let agent): return agent.title
        case .action(_, let title, _): return title
        }
    }
}

/// The section of a row. The list shows section headers only for an empty query.
public nonisolated enum PaletteSection: String, Sendable, Equatable {
    case agents = "Agents"
    case actions = "Actions"
}

/// What the view does after a key.
public nonisolated enum PaletteOutcome: Sendable, Equatable {
    /// The palette stays open.
    case stay
    /// The palette closes.
    case close
}

/// A key and its meaning in the hint line.
public nonisolated struct PaletteHint: Sendable, Equatable, Identifiable {
    /// The key glyphs, for example "↩".
    public let keys: String
    /// What the key does, for example "Open".
    public let label: String
    public var id: String { keys }
}

/// The model of the command palette.
///
/// Guarantees:
/// - A query change ranks again at once, on the main actor. The cost for 500 agents is under 16 ms.
/// - `activate` sends at most one command to the handler, and only for an enabled row.
/// - `cancel` first leaves a stage, then closes. Closing never sends a command.
/// - The selection is always a valid row index, or 0 when there is no row.
@Observable
public final class PaletteModel {
    /// Where the user is in the palette.
    public enum Stage: Sendable, Equatable {
        /// The agents and the actions.
        case root
        /// Choose the agent for an action.
        case pickAgent(PaletteActionKind)
        /// Choose the value for an action, for example a state.
        case pickOption(PaletteActionKind)
    }

    /// The most rows that the list holds. Reason: 50 rows are far more than a user reads, and each row costs a view.
    public static let maxRows = 50
    /// The count of agents that an empty query shows. Reason: a short list is a menu; a long one is a table.
    public static let suggestedAgents = 8

    /// The text of the search field. A change ranks again.
    public var query: String = "" {
        didSet { if query != oldValue { refresh(keepSelection: false) } }
    }
    /// The stage.
    public private(set) var stage: Stage = .root
    /// The rows of the list, best first.
    public private(set) var rows: [PaletteRow] = []
    /// The index of the selected row.
    public private(set) var selectedIndex = 0

    private var index: PaletteIndex
    private let contextAgentID: String?
    private weak var handler: (any PaletteHandler)?

    /// Creates a palette.
    ///
    /// - Parameters:
    ///   - agents: the agents to search, in the order that an empty query shows them (attention first).
    ///   - contextAgentID: the agent that is selected in the window. Actions on one agent act on it.
    ///   - handler: runs the commands. The model keeps a weak reference.
    public init(agents: [PaletteAgent], contextAgentID: String? = nil, handler: any PaletteHandler) {
        self.index = PaletteIndex(agents: agents)
        self.contextAgentID = contextAgentID
        self.handler = handler
        refresh(keepSelection: false)
    }

    /// Replaces the agent list while the palette is open. The selection stays on the same row when it can.
    public func setAgents(_ agents: [PaletteAgent]) {
        index = PaletteIndex(agents: agents)
        refresh(keepSelection: true)
    }

    /// The agent of the window selection, or `nil`.
    public var contextAgent: PaletteAgent? {
        guard let contextAgentID else { return nil }
        return index.agents.first { $0.id == contextAgentID }
    }

    /// The row under the selection, or `nil` with no row.
    public var selectedRow: PaletteRow? { rows.indices.contains(selectedIndex) ? rows[selectedIndex] : nil }

    /// The section of a row, for the headers of an empty query.
    public func section(of row: PaletteRow) -> PaletteSection {
        if case .agent = row.content { return .agents }
        return .actions
    }

    /// `true` when the list shows a header above each section. Only an empty query at the root does.
    public var showsSectionHeaders: Bool { stage == .root && query.isEmpty }

    /// The text of the search field when it is empty.
    public var placeholder: String {
        switch stage {
        case .root: return "Search agents and actions"
        case .pickAgent(let kind): return "\(kind.title) - choose an agent"
        case .pickOption(let kind): return "\(kind.title) - choose a value"
        }
    }

    /// The text of the list when it has no row.
    public var emptyMessage: String {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { return "No results for “\(trimmed)”" }
        if case .pickAgent(let kind) = stage {
            switch kind {
            case .approve, .deny: return "No agent waits for an answer"
            case .interrupt: return "No agent is running"
            default: return "No agents"
            }
        }
        return "No agents yet"
    }

    /// The keys of the hint line for the selected row.
    public var hints: [PaletteHint] {
        var result = [PaletteHint(keys: "↑↓", label: "Move")]
        if let row = selectedRow, row.isEnabled {
            result.append(PaletteHint(keys: "↩", label: returnLabel(for: row)))
        }
        result.append(PaletteHint(keys: "esc", label: stage == .root ? "Close" : "Back"))
        return result
    }

    private func returnLabel(for row: PaletteRow) -> String {
        switch row.content {
        case .agent:
            if case .pickAgent(let kind) = stage { return kind.title }
            return "Open"
        case .action(let kind, _, let command):
            if command != nil { return "Run" }
            if contextAgent != nil { return kind.title }
            return "Choose agent"
        }
    }

    // MARK: Keys

    /// Moves the selection by `delta` rows. It wraps at both ends, as Raycast does.
    public func moveSelection(by delta: Int) {
        guard !rows.isEmpty else { return }
        let count = rows.count
        selectedIndex = ((selectedIndex + delta) % count + count) % count
    }

    /// Selects the row at an index, for a click. An index outside the list changes nothing.
    public func select(index: Int) {
        if rows.indices.contains(index) { selectedIndex = index }
    }

    /// Runs the selected row.
    @discardableResult
    public func activate() -> PaletteOutcome {
        guard let row = selectedRow, row.isEnabled else { return .stay }
        switch row.content {
        case .agent(let agent):
            if case .pickAgent(let kind) = stage, let command = Self.command(kind, agent: agent.id) {
                return run(command)
            }
            return run(.openAgent(agent.id))
        case .action(let kind, _, let command):
            if let command { return run(command) }
            if kind == .filterByState || kind == .switchView {
                enter(.pickOption(kind))
                return .stay
            }
            if let agent = contextAgent, let command = Self.command(kind, agent: agent.id) { return run(command) }
            enter(.pickAgent(kind))
            return .stay
        }
    }

    /// The Escape key. It leaves a stage, then closes.
    @discardableResult
    public func cancel() -> PaletteOutcome {
        if stage == .root { return .close }
        stage = .root
        query = ""
        refresh(keepSelection: false)
        return .stay
    }

    private func run(_ command: PaletteCommand) -> PaletteOutcome {
        handler?.perform(command)
        return .close
    }

    private func enter(_ next: Stage) {
        stage = next
        let hadQuery = !query.isEmpty
        query = ""
        // A query change ranks again by itself. With no change, rank here.
        if !hadQuery { refresh(keepSelection: false) }
    }

    /// The command for an action kind that acts on one agent. `nil` for the other kinds.
    static func command(_ kind: PaletteActionKind, agent: String) -> PaletteCommand? {
        switch kind {
        case .approve: return .approve(agent)
        case .deny: return .deny(agent)
        case .prompt: return .prompt(agent)
        case .interrupt: return .interrupt(agent)
        case .openTerminal: return .openTerminal(agent)
        case .showDiff: return .showDiff(agent)
        case .filterByState, .switchView: return nil
        }
    }

    // MARK: Ranking

    private func refresh(keepSelection: Bool) {
        let previousID = keepSelection ? selectedRow?.id : nil
        rows = makeRows()
        if let previousID, let found = rows.firstIndex(where: { $0.id == previousID }) {
            selectedIndex = found
        } else {
            selectedIndex = 0
        }
    }

    private func makeRows() -> [PaletteRow] {
        let parsed = FuzzyQuery(query)
        switch stage {
        case .root: return parsed.isEmpty ? suggestedRows() : rankedRows(parsed, agents: true, actions: true, eligible: nil)
        case .pickAgent(let kind):
            let eligible: (PaletteAgent) -> Bool = { kind.availability(for: $0).isAvailable }
            if parsed.isEmpty {
                return index.agents.lazy.filter(eligible).prefix(Self.maxRows).map { agentRow($0) }
            }
            return rankedRows(parsed, agents: true, actions: false, eligible: eligible)
        case .pickOption(let kind): return optionRows(kind, parsed)
        }
    }

    private func agentRow(_ agent: PaletteAgent, positions: [Int] = []) -> PaletteRow {
        PaletteRow(id: "agent.\(agent.id)", content: .agent(agent), titlePositions: positions, detail: nil, isEnabled: true)
    }

    /// The rows of an empty query: the first agents, then the generic actions.
    private func suggestedRows() -> [PaletteRow] {
        var result = index.agents.prefix(Self.suggestedAgents).map { agentRow($0) }
        for entry in index.actions where !entry.isExpansion { result.append(actionRow(entry, positions: [])) }
        return result
    }

    private func rankedRows(
        _ parsed: FuzzyQuery, agents: Bool, actions: Bool, eligible: ((PaletteAgent) -> Bool)?
    ) -> [PaletteRow] {
        index.search(parsed, includeAgents: agents, includeActions: actions, isEligible: eligible, limit: Self.maxRows).map {
            hit in
            switch hit.target {
            case .agent(let position): return agentRow(index.agents[position], positions: hit.titlePositions)
            case .action(let position): return actionRow(index.actions[position], positions: hit.titlePositions)
            }
        }
    }

    private func actionRow(_ entry: PaletteActionEntry, positions: [Int]) -> PaletteRow {
        var detail: String?
        var enabled = true
        if entry.kind.needsAgent, let agent = contextAgent {
            switch entry.kind.availability(for: agent) {
            case .available: detail = "for \(agent.title)"
            case .unavailable(let reason):
                detail = "\(reason): \(agent.title)"
                enabled = false
            }
        }
        let id = entry.isExpansion ? "option.\(entry.kind.rawValue).\(entry.title)" : "action.\(entry.kind.rawValue)"
        return PaletteRow(
            id: id, content: .action(kind: entry.kind, title: entry.title, command: entry.command),
            titlePositions: positions, detail: detail, isEnabled: enabled)
    }

    private func optionRows(_ kind: PaletteActionKind, _ parsed: FuzzyQuery) -> [PaletteRow] {
        let entries = index.actions.filter { $0.kind == kind && $0.isExpansion }
        if parsed.isEmpty { return entries.map { actionRow($0, positions: []) } }
        let ranked: [(PaletteActionEntry, FuzzyMatch)] = entries.compactMap { entry in
            FuzzyMatcher.match(parsed, in: entry.text, wantPositions: true).map { (entry, $0) }
        }
        return ranked.sorted { $0.1.score > $1.1.score }.map { actionRow($0.0, positions: $0.1.positions) }
    }
}

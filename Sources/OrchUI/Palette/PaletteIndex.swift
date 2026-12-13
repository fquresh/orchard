// The search index of the command palette: the agents and the actions in a form that is quick to rank.
// Pure code. It is built when the agent list changes, and it ranks a query without any allocation of text.
import Foundation

/// One ranked hit of the index.
public nonisolated struct PaletteHit: Sendable, Equatable {
    /// What the hit points at.
    public enum Target: Sendable, Equatable {
        /// The index in the agent list that built the index.
        case agent(Int)
        /// The index in `PaletteIndex.actions`.
        case action(Int)
    }
    /// The agent or the action.
    public let target: Target
    /// The score. A higher score ranks first.
    public let score: Int
    /// The matched positions in the title, for highlighting. Empty for an empty query.
    public let titlePositions: [Int]
}

/// An action of the palette in a form that the index can search.
public nonisolated struct PaletteActionEntry: Sendable, Equatable {
    /// The kind of the action.
    public let kind: PaletteActionKind
    /// The title in the list, for example "Approve" or "Filter by state: Failed".
    public let title: String
    /// The command that the action sends with no agent, or `nil` when the action needs an agent.
    public let command: PaletteCommand?
    /// `true` for an entry that shows only when the user types a query, for example "Filter by state: Failed".
    public let isExpansion: Bool
    let text: FuzzyText
}

/// The index over a list of agents and the fixed list of actions.
///
/// Guarantees:
/// - `search` is a pure function of the query and the index. The same input gives the same order.
/// - An equal score keeps the order of the source list, so a ranking never flickers.
public nonisolated struct PaletteIndex: Sendable {
    /// The weight of each agent field, in percent of the score. The title counts most.
    /// Reason: a user who types a word that is in the title wants that agent, not the one that has it in the goal.
    enum FieldWeight {
        static let title = 100
        static let repo = 85
        static let branch = 85
        static let harness = 75
        static let device = 70
        static let goal = 60
    }

    private struct AgentFields: Sendable {
        let title: FuzzyText
        let others: [(weight: Int, text: FuzzyText)]
    }

    /// The agents of the index, in the source order.
    public let agents: [PaletteAgent]
    /// Each action, in the display order. The expansions come after the generic actions.
    public let actions: [PaletteActionEntry]
    private let fields: [AgentFields]

    /// Builds the index. The cost is linear in the size of the agent text.
    public init(agents: [PaletteAgent]) {
        self.agents = agents
        self.fields = agents.map { agent in
            var others: [(weight: Int, text: FuzzyText)] = []
            if let repo = agent.repo { others.append((FieldWeight.repo, FuzzyText(repo))) }
            if let branch = agent.branch { others.append((FieldWeight.branch, FuzzyText(branch))) }
            others.append((FieldWeight.harness, FuzzyText(agent.harness)))
            if let device = agent.device { others.append((FieldWeight.device, FuzzyText(device))) }
            if let goal = agent.goal { others.append((FieldWeight.goal, FuzzyText(goal))) }
            return AgentFields(title: FuzzyText(agent.title), others: others)
        }
        self.actions = Self.makeActions()
    }

    private static func makeActions() -> [PaletteActionEntry] {
        var entries: [PaletteActionEntry] = PaletteActionKind.allCases.map {
            PaletteActionEntry(kind: $0, title: $0.title, command: nil, isExpansion: false, text: FuzzyText($0.title))
        }
        for state in PaletteState.allCases {
            let title = "Filter by state: \(state.label)"
            entries.append(
                PaletteActionEntry(
                    kind: .filterByState, title: title, command: .filterByState(state), isExpansion: true,
                    text: FuzzyText(title)))
        }
        for mode in PaletteViewMode.allCases {
            let title = "Switch view: \(mode.label)"
            entries.append(
                PaletteActionEntry(
                    kind: .switchView, title: title, command: .switchView(mode), isExpansion: true, text: FuzzyText(title)))
        }
        return entries
    }

    /// The best weighted score of one word over the fields of one agent, or `nil` when no field matches.
    private func score(_ token: FuzzyToken, agent index: Int) -> Int? {
        let fields = self.fields[index]
        var best: Int?
        if let match = FuzzyMatcher.match(token, in: fields.title) { best = match.score * FieldWeight.title / 100 }
        for field in fields.others {
            if let match = FuzzyMatcher.match(token, in: field.text) {
                let weighted = match.score * field.weight / 100
                if best == nil || weighted > best! { best = weighted }
            }
        }
        return best
    }

    /// Ranks the agents and the actions for a query.
    ///
    /// - Parameters:
    ///   - query: each word must match a field of an agent, or the title of an action.
    ///   - includeAgents: `false` to leave the agents out.
    ///   - includeActions: `false` to leave the actions out.
    ///   - isEligible: a filter for the agents, for example "waits for an answer". `nil` accepts each agent.
    ///   - limit: the most hits to return.
    /// - Returns: the hits, best first. An empty query gives no hit: the caller shows its own empty state.
    public func search(
        _ query: FuzzyQuery, includeAgents: Bool = true, includeActions: Bool = true,
        isEligible: ((PaletteAgent) -> Bool)? = nil, limit: Int = 50
    ) -> [PaletteHit] {
        if query.isEmpty || limit <= 0 { return [] }
        var scored: [(score: Int, order: Int, target: PaletteHit.Target)] = []
        scored.reserveCapacity(64)
        if includeAgents {
            agentLoop: for index in agents.indices {
                if let isEligible, !isEligible(agents[index]) { continue }
                var total = 0
                for token in query.tokens {
                    guard let value = score(token, agent: index) else { continue agentLoop }
                    total += value
                }
                scored.append((total, index, .agent(index)))
            }
        }
        if includeActions {
            actionLoop: for index in actions.indices {
                var total = 0
                for token in query.tokens {
                    guard let match = FuzzyMatcher.match(token, in: actions[index].text) else { continue actionLoop }
                    total += match.score
                }
                // The actions come after the agents in the source order, so an equal score ranks an agent first.
                scored.append((total, agents.count + index, .action(index)))
            }
        }
        scored.sort { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
        return scored.prefix(limit).map { item in
            PaletteHit(target: item.target, score: item.score, titlePositions: titlePositions(of: item.target, query))
        }
    }

    /// The positions of the query in the title of a target, for highlighting.
    private func titlePositions(of target: PaletteHit.Target, _ query: FuzzyQuery) -> [Int] {
        let text: FuzzyText
        switch target {
        case .agent(let index): text = fields[index].title
        case .action(let index): text = actions[index].text
        }
        return FuzzyMatcher.match(query, in: text, wantPositions: true)?.positions ?? []
    }
}

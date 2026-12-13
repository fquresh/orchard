// The adapter between the fleet store and the command palette: the agent list, the handler of its commands,
// and the host view that keeps the palette out of the window body while it is closed.
import SwiftUI
import OrchCore

extension PaletteState {
    /// The palette state of an agent state.
    init(_ state: AgentState) {
        switch state {
        case .needsInput: self = .needsYou
        case .failed: self = .failed
        case .suspect: self = .suspect
        case .working: self = .working
        case .ready: self = .ready
        case .idle: self = .idle
        case .ended: self = .ended
        case .unknown, .unrecognized: self = .unknown
        }
    }

    /// The agent state of a palette state, for the state filter.
    var agentState: AgentState {
        switch self {
        case .needsYou: return .needsInput
        case .failed: return .failed
        case .suspect: return .suspect
        case .working: return .working
        case .ready: return .ready
        case .idle: return .idle
        case .ended: return .ended
        case .unknown: return .unknown
        }
    }
}

extension FleetStore {
    /// The agents for the palette, in the order of the layout: attention first.
    /// The `id` of each one is the text of its `AgentKey`, so two daemons with the same agent `id` stay apart.
    var paletteAgents: [PaletteAgent] {
        layout.ordered.compactMap { key in
            guard let agent = agent(key) else { return nil }
            return PaletteAgent(
                id: key.description, title: agent.title, goal: agent.digest.goal, repo: agent.repoName, branch: agent.branch,
                harness: agent.digest.harness.name, device: agent.daemon.name, state: PaletteState(agent.record.state))
        }
    }

    /// The key of a palette agent `id`.
    func key(paletteID id: String) -> AgentKey? {
        layout.ordered.first { $0.description == id }
    }
}

/// Runs the commands of the palette on the fleet store and the command path.
final class FleetPaletteHandler: PaletteHandler {
    private let store: FleetStore

    // Capture targets once, before presenting the frozen list of agents.
    private let targets: [AgentKey: String]

    init(store: FleetStore) {
        self.store = store
        var captured: [AgentKey: String] = [:]
        for agent in store.agents where agent.attention.count == 1 {
            captured[agent.key] = agent.decisionID
        }
        targets = captured
    }

    func perform(_ command: PaletteCommand) {
        switch command {
        case .openAgent(let id): show(id, tab: nil)
        case .approve(let id): decide(.approve, id)
        case .deny(let id): decide(.deny, id)
        case .interrupt(let id): decide(.interrupt, id)
        case .prompt(let id), .openTerminal(let id): show(id, tab: .terminal)
        case .showDiff(let id): show(id, tab: .diff)
        case .filterByState(let state): store.updateFilter { $0.state = state.agentState }
        case .switchView(let mode): store.viewMode = mode == .cards ? .cards : .table
        }
    }

    private func show(_ id: String, tab: InspectorTab?) {
        guard let key = store.key(paletteID: id) else { return }
        store.selection = key
        if let tab { store.inspectorTab = tab }
        store.openInspector()
    }

    private func decide(_ decision: FleetActions.Decision, _ id: String) {
        guard let key = store.key(paletteID: id), let actions = store.actions else { return }
        let target = targets[key]
        Task { await actions.decide(decision, for: key, item: target) }
    }
}

/// Holds the command palette over the window.
///
/// While the palette is closed, the body reads only `isPalettePresented`, so an agent update runs no palette code.
/// The agent list is a copy, made when the palette opens. Reason: the palette is open for seconds, and a list that moves
/// under the pointer would change the row that Return runs.
struct FleetPaletteHost: View {
    let store: FleetStore
    @State private var agents: [PaletteAgent] = []
    @State private var context: String?
    @State private var shown = false
    @State private var handler: FleetPaletteHandler?

    var body: some View {
        let _ = FleetTrace.body("FleetPaletteHost")
        let wanted = store.isPalettePresented
        Group {
            if let handler {
                Color.clear
                    .allowsHitTesting(false)
                    .commandPalette(isPresented: $shown, agents: agents, contextAgentID: context, handler: handler)
            } else {
                Color.clear.allowsHitTesting(false)
            }
        }
        .onChange(of: wanted) { _, open in
            if open {
                agents = store.paletteAgents
                context = store.selection?.description
                handler = FleetPaletteHandler(store: store)
            }
            shown = open
        }
        .onChange(of: shown) { _, open in
            if !open, store.isPalettePresented { store.isPalettePresented = false }
        }
    }
}

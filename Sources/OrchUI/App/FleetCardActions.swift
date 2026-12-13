// The runner of the card buttons and the card menu of the grid.
// It sends the same commands as the attention box of the inspector, so a card and the inspector agree.
import OrchCore

/// The card buttons of the fleet window, on the command path of the session.
///
/// Guarantees:
/// - `canRun` reads only observable state: the agent, its link, its attention items and the pending commands.
///   So a card button turns on or off when one of them changes.
/// - The grid runner carries only an agent key. Permission decisions require opening the inspector.
/// - Reply and Retry select the agent and open the Terminal tab of the inspector, where the prompt input is.
/// - No button acts while a command of the same agent waits for its result, or while its device is not live.
public final class FleetCardActions: CardActionRunning {
    private let store: FleetStore
    private let actions: FleetActions

    /// Makes the runner for one store and its command path.
    public init(store: FleetStore, actions: FleetActions) {
        self.store = store
        self.actions = actions
    }

    public func canRun(_ action: AgentCardContent.Action, for key: AgentKey) -> Bool {
        guard let agent = store.agent(key) else { return false }
        let live = agent.daemon.link.isLive
        let busy = actions.pending.contains(key)
        switch action {
        case .open:
            return true
        case .reply, .retry:
            return !busy && PromptAvailability.evaluate(
                capabilities: agent.record.capabilities, state: agent.record.state, linkLive: live).isReady
        case .approve, .deny:
            return false
        case .interrupt:
            return !busy
                && PromptAvailability.canInterrupt(
                    capabilities: agent.record.capabilities, state: agent.record.state, linkLive: live)
        case .notStuck:
            return live && !busy
        }
    }

    public func run(_ action: AgentCardContent.Action, for key: AgentKey) {
        guard canRun(action, for: key) else { return }
        switch action {
        case .open:
            store.selection = key
            store.openInspector()
        case .reply, .retry:
            store.selection = key
            store.inspectorTab = .terminal
            store.openInspector()
        case .approve, .deny: return
        case .interrupt: decide(.interrupt, for: key)
        case .notStuck: decide(.notStuck, for: key)
        }
    }

    private func decide(_ decision: FleetActions.Decision, for key: AgentKey) {
        let actions = actions
        Task { await actions.decide(decision, for: key) }
    }

    /// `true` for a request that Approve and Deny answer: a permission request or a plan to approve.
    nonisolated static func isDecision(_ reason: AttentionReason) -> Bool {
        reason == .permission || reason == .plan
    }
}

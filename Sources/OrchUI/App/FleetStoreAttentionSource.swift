// The adapter that gives the menu bar item, the notifications and the Dock badge their data from the fleet store.
import AppKit
import Observation
import OrchCore

/// Gives the attention surfaces their data from the fleet store.
///
/// Guarantees:
/// - It reads only the agents with an open attention item, so an update of a quiet agent refreshes no surface.
/// - Approve and Deny go through `FleetActions`, with the request `id` of the item.
@MainActor
@Observable
public final class FleetStoreAttentionSource: AttentionSource {
    @ObservationIgnored private let store: FleetStore
    @ObservationIgnored private let actions: FleetActions?
    /// Brings the fleet window to the front. The app sets it.
    @ObservationIgnored public var showFleetWindow: () -> Void = {}

    /// Creates the source.
    /// - Parameter actions: the command path. With `nil`, Approve and Deny fail with a short text.
    public init(store: FleetStore, actions: FleetActions?) {
        self.store = store
        self.actions = actions
    }

    public var items: [AttentionEntry] {
        store.agents.flatMap { agent -> [AttentionEntry] in
            guard !agent.attention.isEmpty else { return [] }
            return agent.attention.map { item in
                AttentionEntry(
                    id: Self.entryID(agent, item), agentID: agent.key.description, agentName: agent.title,
                    harness: agent.digest.harness.id, reason: Self.reason(item.record.reason),
                    detail: Self.detail(item.record, agent: agent),
                    since: Date(timeIntervalSince1970: Double(item.record.sinceMs ?? store.clock.nowMs) / 1_000),
                    canDecide: actions != nil && agent.decisionID != nil)
            }
        }
    }

    public var tally: AttentionTally { AttentionTally(counting: items) }

    public func perform(_ command: AttentionCommand, on itemID: String) async -> AttentionOutcome {
        guard let agent = store.agents.first(where: { agent in
            agent.attention.contains { itemID == Self.entryID(agent, $0) }
        })
        else { return .failed("The request is gone.") }
        switch command {
        case .open:
            store.selection = agent.key
            store.openInspector()
            showFleetWindow()
            return .done
        case .approve, .deny:
            guard let actions else { return .failed("Commands are not connected.") }
            let outcome = await actions.decide(command == .approve ? .approve : .deny, for: agent.key, item: itemID)
            return outcome.status == .ok ? .done : .failed(FleetActions.text(of: outcome))
        }
    }

    private static func entryID(_ agent: AgentModel, _ item: AttentionItem) -> String {
        agent.decisionID ?? "open/\(agent.key)/\(item.id)"
    }

    private static func reason(_ reason: AttentionReason) -> AttentionEntry.Reason {
        switch reason {
        case .permission: return .permission
        case .question: return .question
        case .plan: return .plan
        case .password: return .password
        case .stdin: return .stdin
        case .failure: return .failure
        case .suspect, .unrecognized: return .suspect
        }
    }

    private static func detail(_ record: AttentionRecord, agent: AgentModel) -> String {
        let request = record.request
        for key in ["summary", "question", "command", "text", "tool"] {
            if let text = request?[key]?.stringValue, !text.isEmpty { return Format.activity(text) }
        }
        return agent.digest.activity ?? Format.activity(agent.record.evidence)
    }
}

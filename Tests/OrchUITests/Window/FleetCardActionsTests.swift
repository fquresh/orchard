// The card buttons of the grid run on the command path of the session.
import OrchCore
import Testing

@testable import OrchUI

@MainActor
@Suite struct FleetCardActionsTests {
    /// The fixture store and a runner with no daemon client: a decision goes nowhere, the rules still apply.
    private func runner() throws -> (FleetCardActions, FleetStore) {
        let store = try FleetFixtures.store(for: .fleet1280)
        store.isInspectorPresented = false
        let actions = FleetActions(store: store) { _ in nil }
        return (FleetCardActions(store: store, actions: actions), store)
    }

    private func key(_ id: String, in store: FleetStore) throws -> AgentKey {
        try #require(store.layout.ordered.first { $0.id == id })
    }

    @Test func gridCannotDecideWithAnAgentKeyAlone() throws {
        let (runner, store) = try runner()
        let asking = try key("auth-fixes", in: store)
        #expect(!runner.canRun(.approve, for: asking))
        #expect(!runner.canRun(.deny, for: asking))
        let quiet = try #require(store.layout.ordered.first { store.agent($0)?.attention.isEmpty == true })
        #expect(!runner.canRun(.approve, for: quiet))
        #expect(!runner.canRun(.deny, for: quiet))
    }

    @Test func anUnknownAgentRunsNothing() throws {
        let (runner, _) = try runner()
        let ghost = AgentKey(machine: "m-none", id: "none")
        for action in [AgentCardContent.Action.open, .reply, .retry, .approve, .deny, .interrupt, .notStuck] {
            #expect(!runner.canRun(action, for: ghost))
        }
    }

    @Test func openSelectsTheAgentAndOpensTheInspector() throws {
        let (runner, store) = try runner()
        let target = try #require(store.layout.ordered.last)
        runner.run(.open, for: target)
        #expect(store.selection == target)
        #expect(store.isInspectorPresented)
    }

    @Test(arguments: [AgentCardContent.Action.reply, .retry])
    func replyOpensTheTerminalTab(action: AgentCardContent.Action) throws {
        let (runner, store) = try runner()
        let target = try key("auth-fixes", in: store)
        store.inspectorTab = .progress
        runner.run(action, for: target)
        #expect(store.selection == target)
        #expect(store.inspectorTab == .terminal)
        #expect(store.isInspectorPresented)
    }

    @Test func onlyPermissionAndPlanAreDecisions() {
        #expect(FleetCardActions.isDecision(.permission))
        #expect(FleetCardActions.isDecision(.plan))
        #expect(!FleetCardActions.isDecision(.failure))
        #expect(!FleetCardActions.isDecision(.question))
    }
}

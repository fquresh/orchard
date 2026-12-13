// The palette model: ranking, stages, keys and commands. A fake handler records each command.
import Foundation
import Testing

@testable import OrchUI

@MainActor final class FakeHandler: PaletteHandler {
    var commands: [PaletteCommand] = []
    func perform(_ command: PaletteCommand) { commands.append(command) }
}

@MainActor @Suite("PaletteModel")
struct PaletteModelTests {
    let agents = PaletteFixtures.small

    private func make(context: String? = nil) -> (PaletteModel, FakeHandler) {
        let handler = FakeHandler()
        return (PaletteModel(agents: agents, contextAgentID: context, handler: handler), handler)
    }

    @Test("an empty query shows the first agents, then the 8 actions")
    func emptyQuery() {
        let (model, _) = make()
        let titles = model.rows.map(\.title)
        #expect(titles.prefix(6) == agents.map(\.title)[...])
        #expect(
            titles.suffix(8) == [
                "Approve", "Deny", "Prompt", "Interrupt", "Open terminal", "Show diff", "Filter by state", "Switch view",
            ])
        #expect(model.showsSectionHeaders)
        #expect(model.selectedIndex == 0)
    }

    @Test("a query finds an agent by title, goal, repo, branch, harness and device")
    func fields() {
        let (model, _) = make()
        for (query, id) in [
            ("flaky", "a1"), ("v2 api", "a2"), ("billing-api", "a2"), ("docs/setup", "a4"), ("gemini", "a4"), ("vps", "a5"),
            ("20 runs", "a1"),
        ] {
            model.query = query
            #expect(model.rows.first?.id == "agent.\(id)", "query \(query)")
        }
    }

    @Test("a title match ranks above a goal match")
    func titleBeatsGoal() {
        let handler = FakeHandler()
        let agents = [
            PaletteAgent(id: "g", title: "Other work", goal: "Fix the parser", harness: "Codex", state: .working),
            PaletteAgent(id: "t", title: "Fix the parser", goal: nil, harness: "Codex", state: .working),
        ]
        let model = PaletteModel(agents: agents, handler: handler)
        model.query = "parser"
        #expect(model.rows.map(\.id) == ["agent.t", "agent.g"])
    }

    @Test("a query with no match gives no row and a message")
    func noMatch() {
        let (model, _) = make()
        model.query = "zzzqx"
        #expect(model.rows.isEmpty)
        #expect(model.emptyMessage == "No results for “zzzqx”")
        #expect(model.activate() == .stay)
    }

    @Test("a query also finds actions, and the title positions are set")
    func actionSearch() throws {
        let (model, _) = make()
        model.query = "intr"
        let first = try #require(model.rows.first)
        #expect(first.title == "Interrupt")
        #expect(first.titlePositions == [0, 1, 2, 4])
        #expect(!model.showsSectionHeaders)
    }

    @Test("arrows wrap and the selection stays valid")
    func arrows() {
        let (model, _) = make()
        let count = model.rows.count
        model.moveSelection(by: -1)
        #expect(model.selectedIndex == count - 1)
        model.moveSelection(by: 1)
        #expect(model.selectedIndex == 0)
        model.moveSelection(by: 1)
        model.moveSelection(by: 1)
        #expect(model.selectedIndex == 2)
        model.query = "zzzqx"
        model.moveSelection(by: 5)
        #expect(model.selectedIndex == 0)
        model.select(index: 99)
        #expect(model.selectedIndex == 0)
    }

    @Test("a new query resets the selection to the first row")
    func queryResetsSelection() {
        let (model, _) = make()
        model.moveSelection(by: 3)
        model.query = "a"
        #expect(model.selectedIndex == 0)
    }

    @Test("Return on an agent opens it and closes the palette")
    func openAgent() {
        let (model, handler) = make()
        model.query = "billing"
        #expect(model.activate() == .close)
        #expect(handler.commands == [.openAgent("a2")])
    }

    @Test("with a selected agent, Approve acts on it at once")
    func contextApprove() {
        let (model, handler) = make(context: "a1")
        model.query = "approve"
        #expect(model.rows.first?.detail == "for Fix flaky auth tests")
        #expect(model.activate() == .close)
        #expect(handler.commands == [.approve("a1")])
    }

    @Test("an action that the selected agent cannot take is disabled")
    func contextDisabled() {
        let (model, handler) = make(context: "a2")
        model.query = "approve"
        let row = model.rows.first
        #expect(row?.isEnabled == false)
        #expect(row?.detail == "Not waiting for an answer: Migrate billing to v2")
        #expect(model.activate() == .stay)
        #expect(handler.commands.isEmpty)
        #expect(!model.hints.contains { $0.keys == "↩" })
    }

    @Test("with no selected agent, an agent action asks for an agent, and only eligible agents show")
    func pickAgent() {
        let (model, handler) = make()
        model.query = "approve"
        #expect(model.activate() == .stay)
        #expect(model.stage == .pickAgent(.approve))
        #expect(model.query.isEmpty)
        #expect(model.rows.map(\.id) == ["agent.a1"])
        #expect(model.placeholder == "Approve - choose an agent")
        #expect(handler.commands.isEmpty)
        #expect(model.activate() == .close)
        #expect(handler.commands == [.approve("a1")])
    }

    @Test("a picked agent filters by the query")
    func pickAgentQuery() {
        let (model, handler) = make()
        model.query = "terminal"
        model.activate()
        #expect(model.stage == .pickAgent(.openTerminal))
        model.query = "parser"
        #expect(model.rows.map(\.id) == ["agent.a3"])
        model.activate()
        #expect(handler.commands == [.openTerminal("a3")])
    }

    @Test("no eligible agent gives a message")
    func noEligible() {
        let handler = FakeHandler()
        let model = PaletteModel(agents: [PaletteFixtures.small[1]], handler: handler)
        model.query = "approve"
        model.activate()
        #expect(model.rows.isEmpty)
        #expect(model.emptyMessage == "No agent waits for an answer")
    }

    @Test("Filter by state and Switch view open a value list, and a value sends its command")
    func options() {
        let (model, handler) = make()
        model.query = "filter by state"
        #expect(model.rows.first?.title == "Filter by state")
        model.activate()
        #expect(model.stage == .pickOption(.filterByState))
        #expect(model.rows.count == PaletteState.allCases.count)
        model.query = "fail"
        #expect(model.rows.first?.title == "Filter by state: Failed")
        model.activate()
        #expect(handler.commands == [.filterByState(.failed)])
    }

    @Test("a typed query reaches a value directly")
    func expansions() {
        let (model, handler) = make()
        model.query = "switch table"
        #expect(model.rows.first?.title == "Switch view: Table")
        model.activate()
        #expect(handler.commands == [.switchView(.table)])
    }

    @Test("Escape leaves a stage first, then closes, and never sends a command")
    func escape() {
        let (model, handler) = make()
        model.query = "approve"
        model.activate()
        #expect(model.cancel() == .stay)
        #expect(model.stage == .root)
        #expect(model.query.isEmpty)
        #expect(model.cancel() == .close)
        #expect(handler.commands.isEmpty)
    }

    @Test("an update of the agent list keeps the selected row")
    func liveUpdate() {
        let (model, _) = make()
        model.moveSelection(by: 2)
        let id = model.selectedRow?.id
        var updated = agents
        updated[1].state = .failed
        model.setAgents(updated)
        #expect(model.selectedRow?.id == id)
        model.setAgents([])
        #expect(model.selectedIndex == 0)
    }

    @Test("the hint line says what Return does")
    func hints() {
        let (model, _) = make()
        #expect(model.hints.map(\.label) == ["Move", "Open", "Close"])
        model.query = "approve"
        #expect(model.hints.map(\.label) == ["Move", "Choose agent", "Close"])
        model.activate()
        #expect(model.hints.map(\.label) == ["Move", "Approve", "Back"])
    }

    @Test("the list never holds more than 50 rows")
    func rowLimit() {
        let handler = FakeHandler()
        let model = PaletteModel(agents: PaletteFixtures.agents(count: 500), handler: handler)
        model.query = "a"
        #expect(model.rows.count == PaletteModel.maxRows)
    }
}

// The AppKit card grid on a fixture store, in a window that is not on screen.
import AppKit
import OrchCore
import Testing

@testable import OrchUI

/// A runner of the card buttons that records each run.
@MainActor
private final class RecordingRunner: CardActionRunning {
    var runs: [(AgentCardContent.Action, AgentKey)] = []
    func canRun(_ action: AgentCardContent.Action, for key: AgentKey) -> Bool { true }
    func run(_ action: AgentCardContent.Action, for key: AgentKey) { runs.append((action, key)) }
}

@MainActor
private func hostedGrid(_ scene: FleetScene, size: CGSize = CGSize(width: 1000, height: 600)) throws
    -> (FleetGridController, NSWindow)
{
    let store = try FleetFixtures.store(for: scene)
    let grid = FleetGridController(store: store)
    let window = NSWindow(
        contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    grid.scrollView.frame = CGRect(origin: .zero, size: size)
    window.contentView = grid.scrollView
    window.layoutIfNeeded()
    grid.collectionView.layoutSubtreeIfNeeded()
    return (grid, window)
}

/// Runs the main run loop until `done` holds, for at most 200 turns. The grid reads the store in the blocks
/// phase of the main run loop, and a test does not run that loop by itself.
@MainActor
private func runMainLoop(until done: () -> Bool) -> Bool {
    for _ in 0..<200 {
        if done() { return true }
        _ = CFRunLoopRunInMode(.defaultMode, 0.005, true)
    }
    return done()
}

@MainActor
@Suite struct FleetGridControllerTests {
    @Test func gridShowsThePlanOfTheStore() throws {
        let (grid, window) = try hostedGrid(.twentyAgents)
        defer { grid.stop(); window.close() }
        let layout = grid.store.layout
        let expected = GridPlan.make(
            layout: layout, showsAllActive: false, isIdleExpanded: grid.store.isIdleExpanded,
            isDormantExpanded: grid.store.isDormantExpanded)
        #expect(grid.plan == expected)
        #expect(grid.collectionView.numberOfSections == expected.sections.count)
        #expect(!grid.collectionView.indexPathsForVisibleItems().isEmpty)
    }

    @Test func layoutGivesTheArrowKeysTheColumnCount() throws {
        let (grid, window) = try hostedGrid(.twentyAgents, size: CGSize(width: 1000, height: 600))
        defer { grid.stop(); window.close() }
        #expect(grid.store.gridColumns == GridMetrics(width: 1000).columns)
    }

    @Test func keysMoveOpenAndClose() throws {
        let (grid, window) = try hostedGrid(.twentyAgents)
        defer { grid.stop(); window.close() }
        let store = grid.store
        let first = try #require(store.navigableKeys.first)
        store.selection = first
        #expect(grid.handle(.move(.right)))
        #expect(store.selection == store.navigableKeys[1])
        #expect(grid.handle(.open))
        #expect(store.isInspectorPresented)
        #expect(grid.handle(.close))
        #expect(!store.isInspectorPresented)
        // Escape with a closed inspector is not a key of the grid.
        #expect(!grid.handle(.close))
        #expect(grid.handle(.toggleInspector))
        #expect(store.isInspectorPresented)
        #expect(grid.handle(.toggleInspector))
        #expect(!store.isInspectorPresented)
    }

    @Test func clickSelectsAndDoubleClickOpens() throws {
        let (grid, window) = try hostedGrid(.twentyAgents)
        defer { grid.stop(); window.close() }
        let key = try #require(grid.store.navigableKeys.last)
        grid.select(key)
        #expect(grid.store.selection == key)
        #expect(!grid.store.isInspectorPresented)
        grid.open(key)
        #expect(grid.store.isInspectorPresented)
    }

    @Test func expandingASectionShowsItsRows() throws {
        let (grid, window) = try hostedGrid(.twentyAgents)
        defer { grid.stop(); window.close() }
        let idle = try #require(grid.plan.indexPath(of: .summary(.idleToday)))
        #expect(idle.item == 0)
        grid.store.isIdleExpanded = true
        #expect(runMainLoop { grid.plan.indexPath(of: .rowBox(.idleToday)) != nil })
        #expect(grid.plan.indexPath(of: .summary(.idleToday)) == nil)
    }

    @Test func frameOfARowIsInsideItsBox() throws {
        let (grid, window) = try hostedGrid(.twentyAgents)
        defer { grid.stop(); window.close() }
        grid.store.isIdleExpanded = true
        grid.showAllActive()
        #expect(runMainLoop { grid.plan.indexPath(of: .rowBox(.idleToday)) != nil })
        let layout = grid.store.layout
        let key = try #require(layout.idleToday.last)
        let path = try #require(grid.plan.indexPath(of: .rowBox(.idleToday)))
        grid.collectionView.layoutSubtreeIfNeeded()
        let box = try #require(
            grid.collectionView.collectionViewLayout?.layoutAttributesForItem(
                at: IndexPath(item: path.item, section: path.section))?.frame)
        let row = try #require(grid.frame(of: key))
        #expect(box.contains(row))
        #expect(row.height == GridMetrics.rowHeight)
    }

    @Test func rightClickOnACardSelectsItAndShowsItsMenu() throws {
        let (grid, window) = try hostedGrid(.twentyAgents)
        defer { grid.stop(); window.close() }
        let path = try #require(grid.plan.indexPath(of: grid.plan.sections[1].items[1]))
        guard case .card(let key) = grid.plan.sections[1].items[1] else {
            Issue.record("the second item of the first card section is not a card")
            return
        }
        let frame = try #require(
            grid.collectionView.layoutAttributesForItem(at: IndexPath(item: path.item, section: path.section))?.frame)
        let point = grid.collectionView.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil)
        let event = try #require(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        // A real menu runs a modal loop, so the test keeps the menu and does not show it.
        var shown: NSMenu?
        let present = GridMenuPresenter.present
        GridMenuPresenter.present = { menu, _, _ in shown = menu }
        defer { GridMenuPresenter.present = present }
        #expect(grid.store.selection != key)
        // A window that is not on screen gets no mouse event through `sendEvent`, so the test gives the right
        // click to the view that the window would give it to.
        let hit = try #require(window.contentView?.hitTest(point))
        hit.rightMouseDown(with: event)
        #expect(grid.store.selection == key)
        let titles = shown?.items.filter { !$0.isSeparatorItem }.map(\.title) ?? []
        #expect(titles.first == "Open")
        #expect(titles.count == 10)
    }

    @Test func runnerReachesTheVisibleCards() throws {
        let (grid, window) = try hostedGrid(.attention)
        defer { grid.stop(); window.close() }
        let runner = RecordingRunner()
        grid.actions = runner
        #expect(grid.actions === runner)
        #expect(runner.runs.isEmpty)
    }
}

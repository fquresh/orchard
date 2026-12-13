// The cells of the card grid. Each cell is an `NSCollectionViewItem` with its own `NSHostingView`, so a change of
// one agent runs the SwiftUI update and the display list of one card, not of the window.
import AppKit
import OrchCore
import SwiftUI

/// What a cell can ask of the grid: select an agent, open it, show each card of Active.
@MainActor
protocol GridEvents: AnyObject {
    /// One click: selects the agent and gives the keyboard focus to the grid.
    func select(_ key: AgentKey)
    /// Double click, Return or "Open": selects the agent and shows the inspector.
    func open(_ key: AgentKey)
    /// "Show N More": Active shows each card.
    func showAllActive()
}

/// A hosting view of a cell. It has no automatic size and no safe area, and it never takes the keyboard focus.
/// Reasons: the layout gives each cell its frame, so the size of the content must not reach Auto Layout;
/// and the arrow keys must stay with the grid after a click on a card.
/// Shows the context menu of a card.
@MainActor
enum GridMenuPresenter {
    /// Shows a menu at the place of a mouse event. A test replaces it, because a real menu runs a modal loop.
    static var present: (NSMenu, NSEvent, NSView) -> Void = { menu, event, view in
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }
}

final class GridHostingView<Content: View>: NSHostingView<Content> {
    required init(rootView: Content) {
        super.init(rootView: rootView)
        sizingOptions = []
        safeAreaRegions = []
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var acceptsFirstResponder: Bool { false }

    // Do not override `layout()`. A subclass `layout()` that calls `super.layout()` made the window ask for
    // layout passes without end under the stress fleet, and AppKit stopped the app (measured on 2026-12-11).

    /// A right click opens the menu of the grid. Reason: `NSHostingView` takes the event for its own gestures
    /// and does not ask `menu(for:)`, so with no override a right click on a card showed nothing.
    override func rightMouseDown(with event: NSEvent) {
        guard let menu = menu(for: event) else { return super.rightMouseDown(with: event) }
        GridMenuPresenter.present(menu, event, self)
    }

    /// The context menu comes from the grid, which knows the agent of this cell.
    override func menu(for event: NSEvent) -> NSMenu? {
        var view = superview
        while let current = view, !(current is GridCollectionView) { view = current.superview }
        return view?.menu(for: event)
    }
}

/// One cell of the grid: an item whose view holds one hosting view of `Content`.
/// The hosting view stays when the item is reused; only its root view changes.
final class GridHostingItem<Content: View>: NSCollectionViewItem {
    private var host: GridHostingView<Content>?

    override func loadView() {
        view = NSView()
    }

    /// Shows `root` in the cell. The first call makes the hosting view; each later call replaces its root view.
    func show(_ root: Content) {
        if let host {
            host.rootView = root
            return
        }
        let host = GridHostingView(rootView: root)
        host.frame = view.bounds
        host.autoresizingMask = [.width, .height]
        view.addSubview(host)
        self.host = host
    }

    /// The hosting view, or `nil` before the first `show`. A test reads it.
    var hostingView: NSView? { host }
}

/// The card of one agent, with the clicks of the grid.
struct GridCardCell: View {
    let agent: AgentModel
    let clock: FleetClock
    /// Rule C5: the device shows only when the fleet has 2 or more devices.
    let showsDevice: Bool
    let actions: (any CardActionRunning)?
    let events: any GridEvents

    var body: some View {
        let key = agent.key
        AgentCard(agent: agent, clock: clock, showsDevice: showsDevice, open: { events.open(key) }, actions: actions)
            .onTapGesture { events.select(key) }
            .simultaneousGesture(TapGesture(count: 2).onEnded { events.open(key) })
    }
}

/// The header of a fleet section. It reads the count of its section, so a new count runs this cell only.
struct GridHeaderCell: View {
    let store: FleetStore
    let section: FleetSection

    var body: some View {
        let count = GridHeaderCell.keys(of: section, in: store.layout).count
        switch section {
        case .idleToday:
            SectionHeader(title: section.title, count: count, isExpanded: expansion(\.isIdleExpanded))
        case .dormant:
            SectionHeader(title: section.title, count: count, isExpanded: expansion(\.isDormantExpanded))
        case .needsAttention, .active:
            SectionHeader(title: section.title, count: count)
        }
    }

    private func expansion(_ path: ReferenceWritableKeyPath<FleetStore, Bool>) -> Binding<Bool> {
        let store = store
        return Binding(get: { store[keyPath: path] }, set: { store[keyPath: path] = $0 })
    }

    /// The agents of a fleet section.
    static func keys(of section: FleetSection, in layout: FleetLayout) -> [AgentKey] {
        switch section {
        case .needsAttention: return layout.needsAttention
        case .active: return layout.active
        case .idleToday: return layout.idleToday
        case .dormant: return layout.dormant
        }
    }
}

/// The "Show N More" button of Active (rule L5).
struct GridShowMoreCell: View {
    let store: FleetStore
    let events: any GridEvents

    var body: some View {
        GridShowMoreButton(hidden: store.layout.active.count - GridPlan.activeLimit) { events.showAllActive() }
    }
}

/// The button of `GridShowMoreCell`, alone, so the grid can measure its height.
struct GridShowMoreButton: View {
    let hidden: Int
    let action: () -> Void

    var body: some View {
        Button("Show \(max(0, hidden)) More", action: action)
            .buttonStyle(.link)
            .font(Typeface.sub)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// The collapsed row of Idle Today or Dormant (rule L6).
struct GridSummaryCell: View {
    let store: FleetStore
    let section: FleetSection

    var body: some View {
        let store = store
        let layout = store.layout
        if section == .idleToday {
            IdleSummaryRow(agents: layout.idleToday.compactMap { store.agent($0) }, clock: store.clock) {
                store.isIdleExpanded = true
            }
        } else {
            DormantSummaryRow(layout: layout, contextTokens: store.dormantContextTokens, clock: store.clock) {
                store.isDormantExpanded = true
            }
        }
    }
}

/// The box of rows of an expanded Idle Today or Dormant: one `AgentRow` for each agent.
struct GridRowBoxCell: View {
    let store: FleetStore
    let section: FleetSection
    let showsDevice: Bool
    let events: any GridEvents

    var body: some View {
        let store = store
        let keys = GridHeaderCell.keys(of: section, in: store.layout)
        VStack(spacing: GridMetrics.rowGap) {
            ForEach(keys.compactMap { store.agent($0) }) { agent in
                let key = agent.key
                AgentRow(agent: agent, clock: store.clock, showsDevice: showsDevice)
                    .onTapGesture { events.select(key) }
                    .simultaneousGesture(TapGesture(count: 2).onEnded { events.open(key) })
            }
        }
        .padding(GridMetrics.rowBoxPadding)
        .background(Tokens.Palette.bgRaised.color, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .overlay {
            RoundedRectangle(cornerRadius: Tokens.Radius.card).strokeBorder(Tokens.Palette.borderSubtle.color, lineWidth: 1)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

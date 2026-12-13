// The card grid in AppKit: an `NSCollectionView` with a compositional layout in an `NSScrollView`.
//
// Why: in the SwiftUI grid, each window update laid out and walked the display list of each card, and a scroll to
// the selection laid out the whole grid: 31 to 43 ms for one arrow key.
// Here a scroll moves the clip view, and each card is its own hosting view, so a change runs one card.
import AppKit
import QuartzCore
import OrchCore
import os
import SwiftUI

/// The controller of the card grid.
///
/// Guarantees:
/// - A new plan goes to the collection view only when the order, a section or an expansion changes.
///   A text change of an agent runs the hosting view of its card only, and only while the card shows.
/// - An agent that gets the selection scrolls into full view; a selection in full view scrolls nothing.
/// - The arrow keys, Return, Space and Escape do what `FleetContentView` does with them.
final class FleetGridController: NSObject, GridEvents, NSCollectionViewDelegate {
    let store: FleetStore
    let scrollView = NSScrollView()
    let collectionView = GridCollectionView()
    /// The runner of the card buttons. A new runner shows on each visible card.
    var actions: (any CardActionRunning)? {
        didSet {
            if actions !== oldValue { reconfigureVisibleItems() }
        }
    }

    private(set) var plan = GridPlan()
    private var dataSource: NSCollectionViewDiffableDataSource<GridSectionID, GridItemID>?
    private var showsAllActive = false
    private var showsDevice = false
    private var isPreparePending = false
    private var planLoop: GridObserver<PlanInputs>?
    private var selectionLoop: GridObserver<AgentKey?>?

    /// The values that decide the plan. Only these are observed for it.
    private struct PlanInputs {
        var layout: FleetLayout
        var isIdleExpanded: Bool
        var isDormantExpanded: Bool
    }

    /// The identifiers of the cell kinds.
    private enum Kind {
        static let card = NSUserInterfaceItemIdentifier("grid.card")
        static let header = NSUserInterfaceItemIdentifier("grid.header")
        static let showMore = NSUserInterfaceItemIdentifier("grid.showMore")
        static let summary = NSUserInterfaceItemIdentifier("grid.summary")
        static let rowBox = NSUserInterfaceItemIdentifier("grid.rowBox")
    }

    /// The height of "Show N More", measured once from the button itself.
    private static let showMoreHeight: CGFloat = {
        let probe = NSHostingView(rootView: GridShowMoreButton(hidden: 9) {}.fixedSize())
        return ceil(probe.fittingSize.height)
    }()

    init(store: FleetStore) {
        self.store = store
        super.init()
        setUpViews()
        let source = NSCollectionViewDiffableDataSource<GridSectionID, GridItemID>(collectionView: collectionView) {
            [weak self] collectionView, indexPath, item in
            GridTrace.step("grid.make") { self?.makeItem(item, at: indexPath, in: collectionView) }
        }
        dataSource = source
        planLoop = GridObserver(
            read: { [store] in
                PlanInputs(
                    layout: store.layout, isIdleExpanded: store.isIdleExpanded, isDormantExpanded: store.isDormantExpanded)
            },
            apply: { [weak self] inputs in self?.update(with: inputs) })
        // The first read only arms the loop: like the SwiftUI grid, the grid follows a change of the selection.
        var isFirst = true
        selectionLoop = GridObserver(read: { [store] in store.selection }) { [weak self] selection in
            if isFirst {
                isFirst = false
            } else {
                GridTrace.step("grid.follow") { self?.follow(selection) }
            }
        }
    }

    /// Ends the observation. The window calls it when the grid leaves.
    func stop() {
        NotificationCenter.default.removeObserver(self)
        planLoop?.cancel()
        selectionLoop?.cancel()
        planLoop = nil
        selectionLoop = nil
    }

    // MARK: - Views

    private func setUpViews() {
        let layout = NSCollectionViewCompositionalLayout { [weak self] index, environment in
            self?.section(at: index, width: environment.container.contentSize.width)
        }
        collectionView.collectionViewLayout = layout
        collectionView.isSelectable = false
        // The SwiftUI grid had no focus ring (`focusEffectDisabled`); the outline of the selected card shows focus.
        collectionView.focusRingType = .none
        collectionView.backgroundColors = [.clear]
        collectionView.grid = self
        collectionView.delegate = self
        collectionView.register(GridHostingItem<GridCardCell>.self, forItemWithIdentifier: Kind.card)
        collectionView.register(GridHostingItem<GridHeaderCell>.self, forItemWithIdentifier: Kind.header)
        collectionView.register(GridHostingItem<GridShowMoreCell>.self, forItemWithIdentifier: Kind.showMore)
        collectionView.register(GridHostingItem<GridSummaryCell>.self, forItemWithIdentifier: Kind.summary)
        collectionView.register(GridHostingItem<GridRowBoxCell>.self, forItemWithIdentifier: Kind.rowBox)
        collectionView.setAccessibilityLabel("Fleet cards")

        scrollView.documentView = collectionView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        // The SwiftUI parent places the grid below the count strip; no inset of the window applies.
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsetsZero

        let clip = scrollView.contentView
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(clipDidChange(_:)), name: name, object: clip)
        }
    }

    // MARK: - Prepared rows

    /// The rows above and below the visible rect whose cells the grid makes ahead of time.
    /// Reason: a new cell draws its text into new RenderBox surfaces, and that commit waits for the render server
    /// to show the previous frame: about 8 ms. Made ahead, a scroll by one row only moves layers.
    static let preparedRows: CGFloat = 2

    @objc private func clipDidChange(_ note: Notification) {
        guard !isPreparePending else { return }
        isPreparePending = true
        // The next main-actor turn: after the commit of this frame, so the new cells cost no latency.
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isPreparePending = false
            GridTrace.step("grid.prepare") { self.prepareRows() }
        }
    }

    /// Makes the cells of the rows around the visible rect.
    private func prepareRows() {
        let visible = scrollView.contentView.documentVisibleRect
        guard visible.width > 0 else { return }
        let margin = FleetGridController.preparedRows * (GridMetrics.cardHeight + GridMetrics.gap)
        let rect = visible.insetBy(dx: 0, dy: -margin).intersection(collectionView.bounds)
        guard !rect.isEmpty, collectionView.preparedContentRect != rect else { return }
        collectionView.prepareContent(in: rect)
    }

    /// The layout of one section. It reads the plan that the data source shows.
    private func section(at index: Int, width: CGFloat) -> NSCollectionLayoutSection? {
        guard plan.sections.indices.contains(index) else { return nil }
        let entry = plan.sections[index]
        let metrics = GridMetrics(width: width)
        // A width below the 2 margins happens before the first layout of the window. With the margins, the solver
        // gets a negative width and does not end. Such a layout never shows, so it drops the margins.
        let margin = width > 2 * GridMetrics.margin ? GridMetrics.margin : 0
        let bottom = index == plan.sections.count - 1 ? GridMetrics.margin : 0
        let section: NSCollectionLayoutSection
        switch entry.id {
        case .cards:
            let columns = metrics.columns
            if store.gridColumns != columns { store.gridColumns = columns }
            // A custom group, so each card edge snaps to the device pixel grid as in the SwiftUI grid.
            // A plain group gives each card the same fractional width, and a card edge then moves by 1 pixel.
            let frames = metrics.cardFrames(scale: displayScale)
            let rowWidth = frames.last?.maxX ?? 0
            // A row wider than the section: the scroll view can have a frame of 0 pt before its first layout, as
            // after a switch of the view mode. One full-width card for each row then fits. Such a layout never shows.
            guard rowWidth > 0, rowWidth <= width - 2 * margin else {
                section = fullWidth(height: GridMetrics.cardHeight)
                section.interGroupSpacing = GridMetrics.gap
                section.contentInsets = NSDirectionalEdgeInsets(
                    top: entry.topGap, leading: margin, bottom: bottom, trailing: margin)
                return section
            }
            let group = NSCollectionLayoutGroup.custom(
                layoutSize: NSCollectionLayoutSize(
                    widthDimension: .absolute(rowWidth), heightDimension: .absolute(GridMetrics.cardHeight))
            ) { _ in frames.map { NSCollectionLayoutGroupCustomItem(frame: $0) } }
            section = NSCollectionLayoutSection(group: group)
            section.interGroupSpacing = GridMetrics.gap
        case .header:
            section = fullWidth(height: GridMetrics.headerHeight)
        case .showMore:
            section = fullWidth(height: FleetGridController.showMoreHeight)
        case .rows:
            let height =
                entry.rowCount > 0 ? GridMetrics.rowBoxHeight(count: entry.rowCount) : GridMetrics.summaryHeight
            section = fullWidth(height: height)
        }
        // Each full-width part ends where the row of cards ends. Only for a real width: below the 2 margins the row
        // width is negative, and an inset wider than the section made the solver loop for good (as above).
        var trailing = margin
        if !entry.id.isCards, margin > 0 {
            let row = metrics.rowWidth(scale: displayScale)
            if row > 0 { trailing = max(margin, width - margin - row) }
        }
        section.contentInsets = NSDirectionalEdgeInsets(top: entry.topGap, leading: margin, bottom: bottom, trailing: trailing)
        return section
    }

    /// The pixels per point of the window, 2 before the grid is in a window.
    private var displayScale: CGFloat { collectionView.window?.backingScaleFactor ?? 2 }

    private func fullWidth(height: CGFloat) -> NSCollectionLayoutSection {
        let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(height))
        // Exactly one item in each group. Reason: with a free count, a container of 0 pt fits an endless count of
        // items of 0 pt, and the solver never ends. The scroll view can have a frame of 0 pt before its first layout
        // (ViewModeSwitchTests).
        let group = NSCollectionLayoutGroup.horizontal(
            layoutSize: size, subitem: NSCollectionLayoutItem(layoutSize: size), count: 1)
        return NSCollectionLayoutSection(group: group)
    }

    private func makeItem(_ item: GridItemID, at indexPath: IndexPath, in collectionView: NSCollectionView)
        -> NSCollectionViewItem?
    {
        switch item {
        case .card(let key):
            let cell = collectionView.makeItem(withIdentifier: Kind.card, for: indexPath)
            guard let cell = cell as? GridHostingItem<GridCardCell>, let agent = store.agent(key) else { return cell }
            cell.show(card(for: agent))
            return cell
        case .header(let section):
            let cell = collectionView.makeItem(withIdentifier: Kind.header, for: indexPath)
            (cell as? GridHostingItem<GridHeaderCell>)?.show(GridHeaderCell(store: store, section: section))
            return cell
        case .showMore:
            let cell = collectionView.makeItem(withIdentifier: Kind.showMore, for: indexPath)
            (cell as? GridHostingItem<GridShowMoreCell>)?.show(GridShowMoreCell(store: store, events: self))
            return cell
        case .summary(let section):
            let cell = collectionView.makeItem(withIdentifier: Kind.summary, for: indexPath)
            (cell as? GridHostingItem<GridSummaryCell>)?.show(GridSummaryCell(store: store, section: section))
            return cell
        case .rowBox(let section):
            let cell = collectionView.makeItem(withIdentifier: Kind.rowBox, for: indexPath)
            (cell as? GridHostingItem<GridRowBoxCell>)?.show(
                GridRowBoxCell(store: store, section: section, showsDevice: showsDevice, events: self))
            return cell
        }
    }

    private func card(for agent: AgentModel) -> GridCardCell {
        GridCardCell(agent: agent, clock: store.clock, showsDevice: showsDevice, actions: actions, events: self)
    }

    /// Shows the current values in each visible cell: the device rule or the runner of the buttons changed.
    private func reconfigureVisibleItems() {
        for indexPath in collectionView.indexPathsForVisibleItems() {
            guard let id = dataSource?.itemIdentifier(for: indexPath),
                let item = collectionView.item(at: indexPath)
            else { continue }
            switch id {
            case .card(let key):
                if let agent = store.agent(key) { (item as? GridHostingItem<GridCardCell>)?.show(card(for: agent)) }
            case .rowBox(let section):
                (item as? GridHostingItem<GridRowBoxCell>)?.show(
                    GridRowBoxCell(store: store, section: section, showsDevice: showsDevice, events: self))
            case .header, .showMore, .summary:
                break
            }
        }
    }

    // MARK: - Plan

    private func update(with inputs: PlanInputs) {
        let devices = inputs.layout.devices.count > 1
        let next = GridPlan.make(
            layout: inputs.layout, showsAllActive: showsAllActive, isIdleExpanded: inputs.isIdleExpanded,
            isDormantExpanded: inputs.isDormantExpanded)
        apply(next)
        if devices != showsDevice {
            showsDevice = devices
            reconfigureVisibleItems()
        }
    }

    private func replan() {
        update(
            with: PlanInputs(
                layout: store.layout, isIdleExpanded: store.isIdleExpanded, isDormantExpanded: store.isDormantExpanded))
    }

    /// Shows a plan. An equal plan changes nothing.
    private func apply(_ next: GridPlan) {
        guard next != plan, let dataSource else { return }
        let interval = FleetSignposts.signposter.beginInterval("grid.apply")
        defer { FleetSignposts.signposter.endInterval("grid.apply", interval) }
        let sizesChanged = next.sections.map(\.rowCount) != plan.sections.map(\.rowCount)
            || next.sections.map(\.topGap) != plan.sections.map(\.topGap)
        var snapshot = NSDiffableDataSourceSnapshot<GridSectionID, GridItemID>()
        for section in next.sections {
            snapshot.appendSections([section.id])
            snapshot.appendItems(section.items, toSection: section.id)
        }
        plan = next
        // A batch update with no animation. Reason: `animatingDifferences: false` reloads all the data, so each
        // visible cell is made again; a batch update touches only the moved, new and removed items.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            GridTrace.step("grid.apply") { dataSource.apply(snapshot, animatingDifferences: true) }
        }
        if sizesChanged { collectionView.collectionViewLayout?.invalidateLayout() }
    }

    // MARK: - Selection

    /// Scrolls the selection into full view. A selection behind "Show N More" opens Active first.
    private func follow(_ selection: AgentKey?) {
        defer { commitNow() }
        guard let selection else { return }
        let layout = store.layout
        if !showsAllActive, let index = layout.active.firstIndex(of: selection), index >= GridPlan.activeLimit {
            showsAllActive = true
            replan()
        }
        guard let rect = GridTrace.step("grid.frame", { frame(of: selection) }) else { return }
        GridTrace.step("grid.scroll") { scrollToVisible(rect) }
    }

    /// Lays out the window and commits it now, so a new selection shows at the next vsync.
    /// Reason: on macOS 26 a change waits for the display-link callout, which comes about 0.6 ms before the vsync
    /// at 120 Hz. So any work missed that vsync, and the selection showed 2 frames after the key.
    /// The display cycle after this finds nothing to do.
    private func commitNow() {
        guard let window = collectionView.window, window.isVisible else { return }
        let interval = FleetSignposts.signposter.beginInterval("grid.commit")
        defer { FleetSignposts.signposter.endInterval("grid.commit", interval) }
        window.updateConstraintsIfNeeded()
        window.layoutIfNeeded()
        window.displayIfNeeded()
        GridTrace.step("grid.flush") { CATransaction.flush() }
    }

    /// The frame of the card or the row of an agent in the collection view, or `nil` when the grid does not show it.
    func frame(of key: AgentKey) -> CGRect? {
        let layout = store.layout
        guard let item = plan.item(showing: key, in: layout), let path = plan.indexPath(of: item),
            collectionView.window != nil, scrollView.contentView.bounds.width > 2 * GridMetrics.margin
        else { return nil }
        collectionView.layoutSubtreeIfNeeded()
        guard
            let frame = collectionView.collectionViewLayout?.layoutAttributesForItem(
                at: IndexPath(item: path.item, section: path.section))?.frame
        else { return nil }
        guard case .rowBox(let section) = item, let index = GridHeaderCell.keys(of: section, in: layout).firstIndex(of: key)
        else { return frame }
        return CGRect(
            x: frame.minX, y: frame.minY + GridMetrics.rowTop(index: index), width: frame.width, height: GridMetrics.rowHeight)
    }

    /// Scrolls the least distance that shows `rect` in full. A rect in full view scrolls nothing.
    private func scrollToVisible(_ rect: CGRect) {
        let clip = scrollView.contentView
        let visible = clip.documentVisibleRect
        let y = GridScroll.target(for: rect, visible: visible, contentHeight: collectionView.frame.height)
        guard y != visible.minY else { return }
        clip.scroll(to: CGPoint(x: visible.minX, y: y))
        scrollView.reflectScrolledClipView(clip)
    }

    // MARK: - GridEvents

    func select(_ key: AgentKey) {
        if store.selection != key { store.selection = key }
        focus()
    }

    func open(_ key: AgentKey) {
        if store.selection != key { store.selection = key }
        store.openInspector()
        focus()
    }

    func showAllActive() {
        guard !showsAllActive else { return }
        showsAllActive = true
        replan()
    }

    /// The context menu of the card at a point of the collection view, or `nil` off a card.
    /// A right click selects the card first, as in Finder, so the menu acts on the selection.
    func menu(at point: NSPoint) -> NSMenu? {
        guard let path = collectionView.indexPathForItem(at: point),
            case .card(let key) = dataSource?.itemIdentifier(for: path)
        else { return nil }
        select(key)
        let items = GridMenuItem.items(for: key, isStale: store.agent(key)?.card.isStale ?? true, runner: actions)
        return GridMenuTarget(key: key, grid: self).menu(items)
    }

    /// Gives the keyboard focus to the grid, so the arrow keys move the selection after a click.
    private func focus() {
        guard let window = collectionView.window, window.firstResponder !== collectionView else { return }
        window.makeFirstResponder(collectionView)
    }

    // MARK: - Keys

    /// Runs a key of the grid. Returns `false` for a key that the grid does not use.
    func handle(_ key: GridKey) -> Bool {
        switch key {
        case .move(let direction):
            store.move(direction)
        case .open:
            store.openInspector()
        case .toggleInspector:
            // Space shows or hides the inspector for the selection.
            if store.isInspectorPresented { store.isInspectorPresented = false } else { store.openInspector() }
        case .close:
            guard store.isInspectorPresented else { return false }
            store.isInspectorPresented = false
        }
        return true
    }
}

/// A key that the grid uses.
nonisolated enum GridKey: Equatable, Sendable {
    case move(MoveDirection)
    /// Return: open the agent.
    case open
    /// Space: show or hide the inspector.
    case toggleInspector
    /// Escape: close the inspector.
    case close

    /// The key of a key code with no modifier other than the function and keypad flags, or `nil`.
    init?(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        guard modifiers.intersection([.command, .option, .control, .shift]).isEmpty else { return nil }
        switch keyCode {
        case 123: self = .move(.left)
        case 124: self = .move(.right)
        case 125: self = .move(.down)
        case 126: self = .move(.up)
        case 36, 76: self = .open
        case 49: self = .toggleInspector
        case 53: self = .close
        default: return nil
        }
    }
}

/// The scroll math of the grid.
nonisolated enum GridScroll {
    /// The top of the visible rect that shows `rect` in full with the least scroll.
    /// A rect in full view keeps the current top. A rect taller than the view shows its top.
    static func target(for rect: CGRect, visible: CGRect, contentHeight: CGFloat) -> CGFloat {
        var y = visible.minY
        if rect.minY < visible.minY || rect.height > visible.height {
            y = rect.minY
        } else if rect.maxY > visible.maxY {
            y = rect.maxY - visible.height
        }
        return min(max(0, y), max(0, contentHeight - visible.height))
    }
}

/// The collection view of the grid. It takes the keyboard focus after a click and runs the keys of the grid.
final class GridCollectionView: NSCollectionView {
    weak var grid: FleetGridController?

    override var acceptsFirstResponder: Bool { true }

    /// Takes the keyboard focus when the grid joins a window: at launch and after a switch to the cards.
    /// Reason: AppKit gives the first focus to the first key view before the window shows. That is the sidebar list,
    /// because the grid comes after the launch gate. The arrow keys then moved the sidebar.
    /// A text field that has the focus keeps it.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        // Not now: the grid joins the window inside a SwiftUI update. A run loop block, not the main queue, so a
        // nested run loop (a test, a modal session) also runs it.
        let loop = CFRunLoopGetMain()
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { [weak self, weak window] in
            MainActor.assumeIsolated {
                guard let self, let window, self.window === window, !(window.firstResponder is NSText) else { return }
                window.makeFirstResponder(self)
            }
        }
        CFRunLoopWakeUp(loop)
    }

    override func keyDown(with event: NSEvent) {
        if let key = GridKey(keyCode: event.keyCode, modifiers: event.modifierFlags), grid?.handle(key) == true { return }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        grid?.menu(at: convert(event.locationInWindow, from: nil))
    }
}

/// The card grid as a SwiftUI view. Its body reads nothing that changes: the controller observes the store.
struct FleetGrid: NSViewRepresentable {
    let store: FleetStore
    let actions: (any CardActionRunning)?

    func makeCoordinator() -> FleetGridController {
        FleetGridController(store: store)
    }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.actions = actions
        return context.coordinator.scrollView
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.actions = actions
    }

    static func dismantleNSView(_ view: NSScrollView, coordinator: FleetGridController) {
        coordinator.stop()
    }
}
